import CoreVideo
import os

/// The latest scene brightness from the camera, face or no face.
///
/// Written on the capture queue for every few frames, read by the unlock loop. In a
/// truly dark room Vision finds no face at all, so a brightness read only from face
/// samples never saw the dark it was meant to light.
package enum SceneBrightness {
	private static let latest = OSAllocatedUnfairLock<(value: Float, at: ContinuousClock.Instant)?>(initialState: nil)
	/// When the current run of dark readings began, and when this camera session's
	/// first reading arrived.
	private static let streak = OSAllocatedUnfairLock<
		(darkSince: ContinuousClock.Instant?, firstAt: ContinuousClock.Instant?)
	>(
		initialState: (nil, nil))

	/// Mean brightness below which the room counts as dark.
	package static let darkThreshold: Float = 0.12
	private static let counter = OSAllocatedUnfairLock(initialState: 0)

	/// Samples every fourth frame; each read touches a few thousand bytes.
	package static func record(_ buffer: CVPixelBuffer, at time: ContinuousClock.Instant) {
		let due = counter.withLock { count -> Bool in
			count &+= 1
			return count % 4 == 1
		}
		guard due, let value = FrameBrightness.mean(buffer) else { return }
		latest.withLock { $0 = (value, time) }
		streak.withLock { state in
			if state.firstAt == nil { state.firstAt = time }
			state.darkSince = value < darkThreshold ? (state.darkSince ?? time) : nil
		}
	}

	/// Whether the room is really dark, not just a camera still waking up.
	///
	/// A camera's first frames are dark in any room while its exposure settles, which
	/// turned the edge light on in bright rooms. So this ignores the first 0.9 s of a
	/// session and then needs a full second of unbroken dark readings.
	package static func isDark(now: ContinuousClock.Instant = .now) -> Bool {
		guard let reading = current(now: now), reading < darkThreshold else { return false }
		return streak.withLock { state in
			guard let firstAt = state.firstAt, let darkSince = state.darkSince else { return false }
			// 0.4 s settle and 0.25 s of darkness: the light came on 1.4 s into a dark-room
			// unlock, spent on frames too dark to use. Auto-exposure has mostly settled by
			// 0.4 s; a bright room that read dark for a moment still clears the streak.
			let settledAt = firstAt.advanced(by: .milliseconds(400))
			let from = max(darkSince, settledAt)
			return now >= from && from.duration(to: now) >= .milliseconds(250)
		}
	}

	/// The most recent reading, if it is no older than a second.
	package static func current(now: ContinuousClock.Instant = .now) -> Float? {
		latest.withLock { reading in
			guard let reading, reading.at <= now, reading.at.duration(to: now) <= .seconds(1) else { return nil }
			return reading.value
		}
	}

	package static func reset() {
		latest.withLock { $0 = nil }
		streak.withLock { $0 = (nil, nil) }
	}
}

/// Mean brightness of a camera frame, 0 (black) to 1 (white).
///
/// The unlock loop samples this before the expensive embed to decide whether the
/// scene is dark enough to need the edge light. Native 420f frames use plane 0
/// and packed BGRA frames average their colour channels. Either way the buffer is
/// read strided — a 1080p frame touches a few thousand bytes, not two million.
public enum FrameBrightness {

	public static func mean(_ pixelBuffer: CVPixelBuffer) -> Float? {
		guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
			return nil
		}
		defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
		if CVPixelBufferGetPlaneCount(pixelBuffer) > 0 {
			return meanOfPlane0(pixelBuffer)
		}
		return meanOfPacked(pixelBuffer)
	}

	private static func meanOfPlane0(_ pixelBuffer: CVPixelBuffer) -> Float? {
		guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
		let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
		let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
		let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
		guard width > 0, height > 0, rowBytes >= width else { return nil }
		return sampledMean(base, width: width, height: height, rowBytes: rowBytes, pixelBytes: 1)
	}

	private static func meanOfPacked(_ pixelBuffer: CVPixelBuffer) -> Float? {
		guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
		let width = CVPixelBufferGetWidth(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
		guard width > 0, height > 0 else { return nil }
		// BGRA pixels are four bytes even when the row has alignment padding.
		let pixelBytes = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
			? 4 : rowBytes / width
		guard pixelBytes >= 3, rowBytes / width >= pixelBytes else { return nil }
		return sampledMean(base, width: width, height: height, rowBytes: rowBytes, pixelBytes: pixelBytes)
	}

	@inline(__always)
	private static func sampledMean(
		_ base: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int, pixelBytes: Int
	) -> Float {
		let rowStep = max(1, height / 64)
		let columnStep = max(1, width / 64)
		let rows = 1 + (height - 1) / rowStep
		let columns = 1 + (width - 1) / columnStep
		let byteStep = columnStep * pixelBytes
		let pixels = base.assumingMemoryBound(to: UInt8.self)
		// At most 127 samples per axis, each contributing at most 3 * 255.
		var sum = 0
		for y in 0..<rows {
			let row = pixels + y * rowStep * rowBytes
			for x in 0..<columns {
				let offset = x &* byteStep
				sum &+= Int(row[offset])
				if pixelBytes != 1 {
					sum &+= Int(row[offset &+ 1]) &+ Int(row[offset &+ 2])
				}
			}
		}
		return Float(sum) / Float(rows * columns * (pixelBytes == 1 ? 1 : 3)) / 255
	}
}
