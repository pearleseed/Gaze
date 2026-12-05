import CoreML
import CoreVideo
import Foundation
import GazeCamera
import Vision

/// Face-crop classification anti-spoof.
///
/// Runs the live/spoof classifier (`Tools/Scripts/train-spoof-classifier.swift`) on the face crop and
/// reports how confidently it sees a *spoof* — a held phone, a screen, a printed photo.
/// Class `"1"` is a spoof and `"0"` is a live face.
///
/// The classifier uses `contextCrop` to keep nearby signals such as a screen bezel or
/// paper border in frame and limit the influence of background clutter.
package struct SpoofDetector: Sendable {

	/// The dataset's spoof class. `"0"` is a live face.
	package static let spoofLabel = "1"

	/// Shared instance: loading the model is expensive and was previously done per scan.
	package static let shared: SpoofDetector? = SpoofDetector()

	private struct LoadedModel {
		let vision: VNCoreMLModel
		let side: Int
	}

	private let slot: ModelSlot<LoadedModel>

	package init?() {
		guard let url = Bundle.main.url(forResource: "Spoof", withExtension: "mlmodelc") else { return nil }
		self.init(modelURL: url)
	}

	package init?(modelURL: URL) {
		guard FileManager.default.fileExists(atPath: modelURL.path) else { return nil }
		self.slot = ModelSlot {
			guard let model = try? MLModel(contentsOf: modelURL) else { return nil }
			let images = model.modelDescription.inputDescriptionsByName.values.compactMap(\.imageConstraint)
			// FaceAligner renders a square crop at the classifier's native side.
			guard images.count == 1, let image = images.first,
				image.pixelsWide == image.pixelsHigh, (16...1024).contains(image.pixelsWide),
				let vision = try? VNCoreMLModel(for: model)
			else { return nil }
			return LoadedModel(vision: vision, side: image.pixelsWide)
		}
	}

	package static var isAvailable: Bool {
		Bundle.main.url(forResource: "Spoof", withExtension: "mlmodelc") != nil
	}

	/// Loads and validates the classifier on demand. Call off the main thread.
	package var inputSide: Int? { slot.withModel(\.side) }
	package var isLoadedForTesting: Bool { slot.ifLoaded { _ in true } ?? false }

	/// Runs one throwaway request so the first matched frame doesn't pay for loading the model.
	package func warmUp() {
		slot.warmUpOnce { model in
			var buffer: CVPixelBuffer?
			guard
				CVPixelBufferCreate(
					kCFAllocatorDefault, model.side, model.side, kCVPixelFormatType_32BGRA, nil, &buffer
				) == kCVReturnSuccess,
				let buffer
			else { return false }
			let request = Self.makeRequest(model: model.vision)
			do {
				try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
				return true
			} catch {
				return false
			}
		}
	}

	package func spoofConfidence(_ sample: FaceSample) -> Float? {
		var request: VNCoreMLRequest?
		return spoofConfidence(sample, reusableRequest: &request)
	}

	func spoofConfidence(_ sample: FaceSample, reusableRequest: inout VNCoreMLRequest?) -> Float? {
		classify(reusableRequest: &reusableRequest) { side in
			guard let crop = FaceAligner.contextCrop(sample, side: side) else { return nil }
			return VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
		}
	}

	/// Runs the classifier on a pre-rendered native-size BGRA context crop.
	package func spoofConfidence(preRenderedCrop crop: CVPixelBuffer) -> Float? {
		var request: VNCoreMLRequest?
		let handler = VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
		return spoofConfidence(on: handler, reusableRequest: &request)
	}

	package func spoofConfidence(on handler: VNImageRequestHandler, reusableRequest: inout VNCoreMLRequest?) -> Float? {
		classify(reusableRequest: &reusableRequest) { _ in handler }
	}

	private static func makeRequest(model: VNCoreMLModel) -> VNCoreMLRequest {
		let request = VNCoreMLRequest(model: model)
		request.imageCropAndScaleOption = .scaleFill
		return request
	}

	private func classify(
		reusableRequest: inout VNCoreMLRequest?, makeHandler: (Int) -> VNImageRequestHandler?
	) -> Float? {
		guard let model = slot.withModel({ $0 }) else {
			reusableRequest = nil
			return nil
		}
		guard let handler = makeHandler(model.side) else { return nil }
		let request: VNCoreMLRequest
		if let cached = reusableRequest, cached.model === model.vision {
			request = cached
		} else {
			request = Self.makeRequest(model: model.vision)
			reusableRequest = request
		}
		do { try handler.perform([request]) } catch {
			reusableRequest = nil
			return nil
		}
		guard let classes = request.results as? [VNClassificationObservation] else { return nil }
		guard let spoof = classes.first(where: { $0.identifier == Self.spoofLabel }) else { return nil }
		guard spoof.confidence.isFinite, (0...1).contains(spoof.confidence) else { return nil }
		return spoof.confidence
	}
}
