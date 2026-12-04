// Adapted from Glance by Jonathan Zhou (MIT License), https://github.com/jonnyoo/glance
// Catches a phone or tablet held up to the camera via its rectangular bezel enclosing
// the face. Only rectangles that frame the face inside the view count; see looksLikeDevice.

import CoreVideo
import Foundation
import Vision

/// Passive device-bezel deny cue.
///
/// Runs `VNDetectRectanglesRequest` over the 224-pixel context crop and measures
/// how much of the face box the largest overlapping
/// rectangle covers. Deny-only: a fired cue rejects the frame, and the cue can never
/// contribute to a pass — absence of a rectangle is not evidence of liveness.
///
/// Counting is cumulative, not consecutive: 3 qualifying frames anywhere within the
/// scan fire the cue, forgiving the single-frame dropouts Vision produces mid-scan.
/// Once fired it latches for the rest of the scan; the owner resets per attempt.
///
/// Deliberately free of `FaceSample`: the cue measures a crop plus a face rect so the
/// regression suite can drive it with synthetic buffers.
package struct DeviceBezelGate: Sendable {

	/// Fraction of the face box a rectangle must cover to count the frame. A phone or
	/// tablet showing a face encloses it, so it reads close to 1. Glance's 0.15 counted
	/// anything that clipped the face box: a second person's head or shoulders beside
	/// the owner, a door frame or a monitor edge, and it rejected real owners that way.
	package static let fireLevel: Float = 0.6
	/// Qualifying frames within the scan that fire the cue (Glance `deviceFrames`).
	package static let fireFrames = 3

	package private(set) var framesCounted = 0
	package private(set) var fired = false
	/// Latest reading, 0…1. Reported as the spoof score on the log line.
	package private(set) var level: Float = 0

	package init() {}

	package mutating func reset() {
		framesCounted = 0
		fired = false
		level = 0
	}

	/// Measure one frame and count it toward firing. `crop` is the anti-spoof context
	/// crop; `faceRect` is the face box in crop pixels, lower-left origin to match
	/// Vision's normalized coordinates. Returns whether the cue has fired (latched).
	package mutating func record(frame crop: CVPixelBuffer, faceRect: CGRect) -> Bool {
		if fired { return true }
		let handler = VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
		return record(on: handler, request: Self.makeRequest(), cropSize: Self.size(of: crop), faceRect: faceRect)
	}

	package mutating func record(
		on handler: VNImageRequestHandler, request: VNDetectRectanglesRequest, cropSize: CGSize, faceRect: CGRect
	) -> Bool {
		if fired { return true }
		level = Self.measure(on: handler, request: request, cropSize: cropSize, faceRect: faceRect)
		if level >= Self.fireLevel {
			framesCounted += 1
			if framesCounted >= Self.fireFrames { fired = true }
		}
		return fired
	}

	package static func makeRequest() -> VNDetectRectanglesRequest {
		let request = VNDetectRectanglesRequest()
		request.minimumConfidence = 0.6
		// Fraction of image area, not width/height.
		request.minimumSize = 0.15
		// Phone-in-portrait through near-square tablet crop.
		request.minimumAspectRatio = 0.35
		request.maximumAspectRatio = 1.0
		// Generous so a phone held at a slight angle still registers.
		request.quadratureTolerance = 30
		request.maximumObservations = 4
		return request
	}

	/// Coverage fraction for one crop, without touching per-scan state.
	package static func measure(crop: CVPixelBuffer, faceRect: CGRect) -> Float {
		let handler = VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
		return measure(on: handler, request: makeRequest(), cropSize: size(of: crop), faceRect: faceRect)
	}

	private static func size(of crop: CVPixelBuffer) -> CGSize {
		CGSize(width: CVPixelBufferGetWidth(crop), height: CVPixelBufferGetHeight(crop))
	}

	private static func measure(
		on handler: VNImageRequestHandler, request: VNDetectRectanglesRequest, cropSize: CGSize, faceRect: CGRect
	) -> Float {
		guard (try? handler.perform([request])) != nil,
			let observations = request.results, !observations.isEmpty
		else { return 0 }
		let width = cropSize.width
		let height = cropSize.height
		let faceArea = faceRect.width * faceRect.height
		guard width > 0, height > 0, faceArea > 0 else { return 0 }
		// Only a rectangle around the face can be a screen showing it: it must contain
		// the face's centre. Coverage is the intersection over the face box, so an
		// enclosing bezel reads 1.
		let centre = CGPoint(x: faceRect.midX, y: faceRect.midY)
		let cropBounds = CGRect(x: 0, y: 0, width: width, height: height)
		var bestCoverage: CGFloat = 0
		for observation in observations {
			let box = observation.boundingBox
			let rect = CGRect(
				x: box.minX * width, y: box.minY * height,
				width: box.width * width, height: box.height * height)
			guard rect.contains(centre), Self.looksLikeDevice(rect, face: faceRect, crop: cropBounds) else { continue }
			let intersection = rect.intersection(faceRect)
			guard !intersection.isNull, !intersection.isEmpty else { continue }
			bestCoverage = max(bestCoverage, (intersection.width * intersection.height) / faceArea)
		}
		guard bestCoverage.isFinite else { return 0 }
		return Float(min(max(bestCoverage, 0), 1))
	}

	/// A screen showing a face frames it: noticeably larger than the face, with a margin
	/// on every side, and inside the camera's view. Real owners were rejected by
	/// rectangles that were neither: the outline of their own head (face-sized, covering
	/// the face completely) and door frames or windows behind them, which run off the
	/// edge of the view.
	package static func looksLikeDevice(_ rect: CGRect, face: CGRect, crop: CGRect) -> Bool {
		guard rect.width * rect.height >= face.width * face.height * minimumAreaRatio else { return false }
		let margin = face.width * minimumFaceMargin
		guard rect.insetBy(dx: margin, dy: margin).contains(face) else { return false }
		let edge = min(crop.width, crop.height) * minimumCropMargin
		return crop.insetBy(dx: edge, dy: edge).contains(rect)
	}

	/// How much larger than the face box a device rectangle must be.
	package static let minimumAreaRatio: CGFloat = 1.8
	/// Clear space between the face and the rectangle, as a fraction of face width.
	package static let minimumFaceMargin: CGFloat = 0.08
	/// Clear space between the rectangle and the edge of the crop, as a fraction of its side.
	package static let minimumCropMargin: CGFloat = 0.02
}
