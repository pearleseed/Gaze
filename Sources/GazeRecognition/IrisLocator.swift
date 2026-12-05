import CoreImage
import CoreML
import CoreVideo
import Foundation
import GazeCamera
import Synchronization
import Vision

/// Finds the pupil with Google's MediaPipe Iris model (Apache 2.0, see
/// ThirdParty/MediaPipeIris). A 64x64 crop around each eye goes in; the iris centre
/// and the eye's own corners come out, so the pupil's place inside the eye is measured
/// by one model rather than two rough estimates.
package enum IrisLocator {

	private static let side = 64
	/// The crop is wider than the eye, as MediaPipe crops it: the eye is about half of it.
	private static let cropScale: CGFloat = 2.0

	private static let slot = ModelSlot<MLModel> {
		guard let url = Bundle.main.url(forResource: "IrisLandmarks", withExtension: "mlmodelc") else { return nil }
		return try? MLModel(contentsOf: url)
	}

	private struct State {
		var warming = false
		/// The last frame's token and answer, so the same sample read twice runs the model once
		/// without retaining its `CVPixelBuffer`.
		var lastFrameToken: UInt64 = 0
		var lastResult: Gaze?
		var generation: UInt64 = 0

		/// The outer optional distinguishes a cache miss from a cached nil gaze.
		func cachedGaze(for token: UInt64) -> Gaze?? {
			guard token != 0, token == lastFrameToken else { return nil }
			return .some(lastResult)
		}
	}

	private static let state = Mutex(State())
	/// The buffer stays inside the render lock through both rendering and prediction.
	private struct Scratch: @unchecked Sendable { var buffer: CVPixelBuffer? }
	private static let scratch = Mutex(Scratch())

	/// Where the pupils sit inside the eyes, averaged over both eyes and scaled by eye
	/// width. x is positive toward image +x (the person's own left), the same polarity
	/// as `LivenessChallenge.gazeOffset`; y is positive looking up.
	package struct Gaze: Sendable {
		package var x: Double
		package var y: Double

		package init(x: Double, y: Double) {
			self.x = x
			self.y = y
		}
	}

	/// Loads the model and compiles it for the Neural Engine off the main thread.
	/// That first load takes seconds; doing it on a camera frame froze the window.
	package static func warmUp() {
		let start = state.withLock { state -> Bool in
			guard !state.warming else { return false }
			state.warming = true
			return true
		}
		guard start else { return }
		Task.detached(priority: .userInitiated) {
			_ = slot.warmUpOnce { model in
				var buffer: CVPixelBuffer?
				guard
					CVPixelBufferCreate(
						kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA,
						[kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer
					) == kCVReturnSuccess,
					let buffer,
					let input = try? MLDictionaryFeatureProvider(dictionary: [
						"eye": MLFeatureValue(pixelBuffer: buffer)
					])
				else { return false }
				return (try? model.prediction(from: input)) != nil
			}
			state.withLock { $0.warming = false }
		}
	}

	/// Mean horizontal pupil offset over both eyes, as (iris.x - eyeCentre.x) / eyeWidth.
	/// Positive is toward image +x, the same polarity as `LivenessChallenge.gazeOffset`.
	/// Nil when the model is missing or no eye could be read.
	package static func horizontalOffset(_ sample: FaceSample) -> Double? { gaze(sample)?.x }

	/// Drops the remembered gaze result.
	package static func forgetFrame() {
		state.withLock { state in
			state.lastFrameToken = 0
			state.lastResult = nil
			state.generation &+= 1
		}
	}

	package static var cachedFrameTokenForTesting: UInt64 {
		state.withLock { $0.lastFrameToken }
	}

	package static func seedCachedGazeForTesting(token: UInt64, gaze: Gaze?) {
		state.withLock { state in
			state.lastFrameToken = token
			state.lastResult = gaze
			state.generation &+= 1
		}
	}

	package static func gaze(_ sample: FaceSample) -> Gaze? {
		guard let landmarks = sample.landmarks else { return nil }
		let token = sample.frameToken
		let (generation, hit) = state.withLock { ($0.generation, $0.cachedGaze(for: token)) }
		if let hit { return hit }
		return scratch.withLock { scratch in
			// A concurrent caller may have measured this frame while we waited for the scratch buffer.
			if let hit = state.withLock({ $0.cachedGaze(for: token) }) { return hit }
			let result = measure(sample, landmarks: landmarks, scratch: &scratch)
			if token != 0 {
				state.withLock { state in
					guard state.generation == generation else { return }
					state.lastFrameToken = token
					state.lastResult = result
				}
			}
			return result
		}
	}

	@concurrent
	package static func measureOffMain(_ sample: FaceSample) async -> Gaze? {
		guard !Task.isCancelled else { return nil }
		return gaze(sample)
	}

	private static func measure(_ sample: FaceSample, landmarks: VNFaceLandmarks2D, scratch: inout Scratch) -> Gaze? {
		// The load can take seconds. Until it completes, callers use the pixel fallback.
		guard slot.ifLoaded({ _ in true }) == true else {
			warmUp()
			return nil
		}
		let buffer = sample.pixelBuffer
		let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
		guard size.width > 0, size.height > 0 else { return nil }
		let image = CIImage(cvPixelBuffer: buffer)
		// MediaPipe runs one eye as-is and the other mirrored, the way the model was trained.
		let eyes = [(landmarks.leftEye?.normalizedPoints, false), (landmarks.rightEye?.normalizedPoints, true)]
		let offsets = eyes.compactMap { outline, mirrored -> Gaze? in
			guard let outline, outline.count >= 3 else { return nil }
			// Vision image coordinates: origin bottom-left, like Core Image's.
			let points = outline.map { point in
				CGPoint(
					x: (sample.boundingBox.minX + point.x * sample.boundingBox.width) * size.width,
					y: (sample.boundingBox.minY + point.y * sample.boundingBox.height) * size.height)
			}
			return offset(eye: points, in: image, mirrored: mirrored, scratch: &scratch)
		}
		guard !offsets.isEmpty else { return nil }
		let n = Double(offsets.count)
		return Gaze(x: offsets.map(\.x).reduce(0, +) / n, y: offsets.map(\.y).reduce(0, +) / n)
	}

	private static func offset(eye points: [CGPoint], in source: CIImage, mirrored: Bool, scratch: inout Scratch)
		-> Gaze?
	{
		let xValues = points.map(\.x)
		let yValues = points.map(\.y)
		guard let minX = xValues.min(), let maxX = xValues.max(), let minY = yValues.min(), let maxY = yValues.max(),
			maxX - minX >= 6
		else { return nil }
		let centre = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
		// Sized by eye width, not height, so narrow eyes still get a full-size crop.
		let span = (maxX - minX) * cropScale
		let crop = CGRect(x: centre.x - span / 2, y: centre.y - span / 2, width: span, height: span)

		guard let target = scratchBuffer(in: &scratch) else { return nil }
		let scale = CGFloat(side) / span
		var image = source.cropped(to: crop)
			.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
			.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
		if mirrored {
			image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(side), y: 0))
		}
		FaceAligner.sharedCIContext.render(image, to: target)
		guard
			let output = slot.ifLoaded({ model in
				try? model.prediction(
					from: MLDictionaryFeatureProvider(dictionary: ["eye": MLFeatureValue(pixelBuffer: target)]))
			}).flatMap({ $0 }),
			let irisArray = output.featureValue(for: "iris")?.multiArrayValue,
			let contourArray = output.featureValue(for: "contour")?.multiArrayValue,
			irisArray.count >= 15, contourArray.count >= 16 * 3
		else { return nil }
		let iris = CoreMLEmbedder.extractFloats(from: irisArray)
		let contour = CoreMLEmbedder.extractFloats(from: contourArray)
		// Contour points 0...15 are the lid outline. Its extremes are the eye corners,
		// and its mean height is the eye's middle.
		var cornerMin = Double.greatestFiniteMagnitude
		var cornerMax = -Double.greatestFiniteMagnitude
		var lidY = 0.0
		for index in 0..<16 {
			let x = Double(contour[index * 3])
			cornerMin = min(cornerMin, x)
			cornerMax = max(cornerMax, x)
			lidY += Double(contour[index * 3 + 1]) / 16
		}
		let width = cornerMax - cornerMin
		guard width > 4 else { return nil }
		// Average the centre point with the middle of the four edge points.
		var edgeX = 0.0
		var edgeY = 0.0
		for index in 1...4 {
			edgeX += Double(iris[index * 3]) / 4
			edgeY += Double(iris[index * 3 + 1]) / 4
		}
		let irisX = (Double(iris[0]) + edgeX) / 2
		let irisY = (Double(iris[1]) + edgeY) / 2
		// The crop is rendered upright, so the model's y runs down the eye: up is negative.
		let gaze = Gaze(
			x: (irisX - (cornerMin + cornerMax) / 2) / width * (mirrored ? -1 : 1),
			y: -(irisY - lidY) / width)
		return gaze.x.isFinite && gaze.y.isFinite ? gaze : nil
	}

	private static func scratchBuffer(in scratch: inout Scratch) -> CVPixelBuffer? {
		if let buffer = scratch.buffer { return buffer }
		var buffer: CVPixelBuffer?
		guard
			CVPixelBufferCreate(
				kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA,
				[kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess
		else { return nil }
		scratch.buffer = buffer
		return buffer
	}
}
