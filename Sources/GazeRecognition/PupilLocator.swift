import CoreVideo
import Foundation
import GazeCamera
import Vision

/// Pixel-based pupil locator. Vision's pupil landmark is too coarse for the
/// look-left/look-right challenge, so the dark pupil mass is found directly
/// from the frame's pixels inside each eye outline.
package enum PupilLocator {
	package typealias Gaze = (x: Double, y: Double?)

	/// Mean eye width in camera pixels, or nil when the eyes can't be measured.
	package static func eyeWidthPixels(_ sample: FaceSample) -> Double? {
		guard let landmarks = sample.landmarks else { return nil }
		let width = Double(CVPixelBufferGetWidth(sample.pixelBuffer))
		let widths = [landmarks.leftEye, landmarks.rightEye].compactMap { region -> Double? in
			guard let xValues = region?.normalizedPoints.map(\.x), let lo = xValues.min(), let hi = xValues.max()
			else { return nil }
			return Double(hi - lo) * Double(sample.boundingBox.width) * width
		}
		return widths.isEmpty ? nil : widths.reduce(0, +) / Double(widths.count)
	}

	/// Both axes from MediaPipe Iris when it is loaded; otherwise only x, from the pixel search.
	package static func gaze(_ sample: FaceSample) -> Gaze? {
		guard let landmarks = sample.landmarks else { return nil }
		if let iris = IrisLocator.gaze(sample) { return (iris.x, iris.y) }
		return horizontalOffset(
			pixelBuffer: sample.pixelBuffer, faceBox: sample.boundingBox,
			landmarks: landmarks
		).map { ($0, nil) }
	}

	@concurrent
	package static func gazeOffMain(_ sample: FaceSample) async -> Gaze? {
		guard !Task.isCancelled else { return nil }
		return gaze(sample)
	}

	/// MediaPipe Iris when its model is bundled, else the pixel search below.
	package static func horizontalOffset(_ sample: FaceSample) -> Double? {
		guard let landmarks = sample.landmarks else { return nil }
		return IrisLocator.horizontalOffset(sample)
			?? horizontalOffset(
				pixelBuffer: sample.pixelBuffer, faceBox: sample.boundingBox,
				landmarks: landmarks)
	}

	package static func horizontalOffset(
		pixelBuffer: CVPixelBuffer, faceBox: CGRect,
		landmarks: VNFaceLandmarks2D
	) -> Double? {
		let size = CGSize(
			width: CVPixelBufferGetWidth(pixelBuffer),
			height: CVPixelBufferGetHeight(pixelBuffer))
		guard size.width > 0, size.height > 0 else { return nil }
		let eyes = [landmarks.leftEye?.normalizedPoints, landmarks.rightEye?.normalizedPoints]
			.compactMap { $0 }
		let offsets = eyes.compactMap { outline -> Double? in
			guard outline.count >= 3 else { return nil }
			return offset(
				inEye: outline.map { Self.pixelPoint($0, faceBox: faceBox, size: size) },
				pixelBuffer: pixelBuffer)
		}
		guard !offsets.isEmpty else { return nil }
		return offsets.reduce(0, +) / Double(offsets.count)
	}

	/// Pupil shift within one eye outline, as (centroid.x - boxMid.x) / boxWidth.
	/// Positive is toward image +x — the same polarity as `LivenessChallenge.gazeOffset`.
	package static func offset(inEye outline: [CGPoint], pixelBuffer: CVPixelBuffer) -> Double? {
		guard outline.count >= 3, outline.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
		let planar: Bool
		switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
		case kCVPixelFormatType_32BGRA:
			planar = false
		case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
			guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0 else { return nil }
			planar = true
		default:
			return nil
		}
		let width = CVPixelBufferGetWidth(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		var minX = CGFloat.greatestFiniteMagnitude
		var maxX = -CGFloat.greatestFiniteMagnitude
		var minY = CGFloat.greatestFiniteMagnitude
		var maxY = -CGFloat.greatestFiniteMagnitude
		for point in outline {
			minX = min(minX, point.x)
			maxX = max(maxX, point.x)
			minY = min(minY, point.y)
			maxY = max(maxY, point.y)
		}
		// Shrink vertically: lid rows and lashes are dark and would pull the centroid.
		let midY = (minY + maxY) / 2
		let halfH = (maxY - minY) / 2 * 0.85
		let boxWidth = maxX - minX
		guard boxWidth.isFinite, boxWidth >= 12, width > 0, height > 0 else { return nil }
		let minRow = max(0, (midY - halfH).rounded(.down))
		let maxRow = min(CGFloat(height - 1), (midY + halfH).rounded(.up))
		guard minRow <= maxRow else { return nil }
		let spans = scanlineSpans(outline, rows: Int(minRow)...Int(maxRow), width: width)
		guard !spans.isEmpty, CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
			return nil
		}
		defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
		guard
			let base = planar
				? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
				: CVPixelBufferGetBaseAddress(pixelBuffer)
		else { return nil }
		let rowBytes =
			planar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : CVPixelBufferGetBytesPerRow(pixelBuffer)
		let pixels = base.assumingMemoryBound(to: UInt8.self)

		func luminance(x: Int, row: UnsafePointer<UInt8>) -> Int {
			if planar { return Int(row[x]) }
			let pixel = row + x * 4
			return (29 * Int(pixel[0]) + 150 * Int(pixel[1]) + 77 * Int(pixel[2])) >> 8
		}
		// First pass: histogram the outline's pixels to find the pupil darkness cutoff.
		return withUnsafeTemporaryAllocation(of: Int.self, capacity: 256) { histogram in
			histogram.initialize(repeating: 0)
			var count = 0
			for (y, columns) in spans {
				let row = pixels + y * rowBytes
				for x in columns { histogram[luminance(x: x, row: row)] += 1 }
				count += columns.count
			}
			guard count >= 20 else { return nil }
			var cumulative = 0
			let target = max(1, count * 18 / 100)
			var threshold = 255
			for lum in histogram.indices {
				cumulative += histogram[lum]
				if cumulative >= target {
					threshold = lum
					break
				}
			}
			// Second pass: weighted centroid of the dark pixels, darker weighing more.
			var sumX = 0.0
			var sumW = 0.0
			for (y, columns) in spans {
				let row = pixels + y * rowBytes
				for x in columns {
					let lum = luminance(x: x, row: row)
					guard lum <= threshold else { continue }
					let weight = Double(threshold - lum + 1)
					sumX += Double(x) * weight
					sumW += weight
				}
			}
			guard sumW > 0 else { return nil }
			return (sumX / sumW - (minX + maxX) / 2) / boxWidth
		}
	}

	/// Vision normalized point (relative to faceBox, origin bottom-left) to pixel
	/// coords (top-left origin).
	private static func pixelPoint(_ point: CGPoint, faceBox: CGRect, size: CGSize) -> CGPoint {
		CGPoint(
			x: (faceBox.minX + point.x * faceBox.width) * size.width,
			y: (1 - (faceBox.minY + point.y * faceBox.height)) * size.height)
	}

	/// Each crossing pair is one even-odd span. Include pixel centers on its left
	/// edge and exclude centers on its right, as in the point-in-polygon test.
	private static func scanlineSpans(_ outline: [CGPoint], rows: ClosedRange<Int>, width: Int) -> [(Int, Range<Int>)] {
		var spans: [(Int, Range<Int>)] = []
		spans.reserveCapacity(rows.count)
		var crossings: [CGFloat] = []
		crossings.reserveCapacity(outline.count)
		for y in rows {
			crossings.removeAll(keepingCapacity: true)
			let centerY = CGFloat(y) + 0.5
			var previous = outline[outline.count - 1]
			for point in outline {
				if (point.y > centerY) != (previous.y > centerY) {
					let x = (previous.x - point.x) * (centerY - point.y) / (previous.y - point.y) + point.x
					crossings.append(x)
				}
				previous = point
			}
			crossings.sort()
			for i in stride(from: 0, to: crossings.count, by: 2) {
				let start = max(0, min(CGFloat(width), ceil(crossings[i] - 0.5)))
				let end = max(0, min(CGFloat(width), ceil(crossings[i + 1] - 0.5)))
				if start < end { spans.append((y, Int(start)..<Int(end))) }
			}
		}
		return spans
	}
}
