import GazeCamera
import GazeCore
import GazeDesign
import GazeRecognition
import SwiftUI

internal struct RecognitionFaceLabel: Equatable {
	var box: CGRect
	var text: String
	var matched: Bool
}

internal struct RecognitionFaceBoxOverlay: View {
	let faceLabels: [RecognitionFaceLabel]
	let frameSize: CGSize

	var body: some View {
		GeometryReader { geometry in
			ZStack {
				ForEach(faceLabels.indices, id: \.self) { index in
					let label = faceLabels[index]
					let rect = Self.mappedBox(label.box, frame: frameSize, in: geometry.size)
					RoundedRectangle(cornerRadius: 8, style: .continuous)
						.strokeBorder(label.matched ? Theme.faceID : Color.white.opacity(0.7), lineWidth: 2)
						.frame(width: rect.width, height: rect.height)
						.position(x: rect.midX, y: rect.midY)
					Text(label.text)
						.font(.caption.weight(.semibold))
						.foregroundStyle(.white)
						.padding(.horizontal, 8).padding(.vertical, 4)
						.background(.black.opacity(0.55), in: Capsule())
						.position(
							x: min(max(rect.minX + 30, 34), geometry.size.width - 34),
							y: max(rect.minY - 14, 14))
				}
			}
		}
		.accessibilityHidden(true)
	}

	/// Vision's normalized box (origin lower-left) into view points for the mirrored
	/// aspect-fill preview.
	private static func mappedBox(_ box: CGRect, frame: CGSize, in size: CGSize) -> CGRect {
		guard frame.width > 0, frame.height > 0, size.width > 0, size.height > 0 else { return .zero }
		let scale = max(size.width / frame.width, size.height / frame.height)
		let drawn = CGSize(width: frame.width * scale, height: frame.height * scale)
		let offset = CGSize(width: (size.width - drawn.width) / 2, height: (size.height - drawn.height) / 2)
		let left = box.minX * frame.width * scale
		let width = box.width * frame.width * scale
		let bottom = box.minY * frame.height * scale
		let height = box.height * frame.height * scale
		return CGRect(
			x: offset.width + drawn.width - left - width,
			y: offset.height + drawn.height - bottom - height,
			width: width, height: height)
	}
}

internal actor RecognitionTestWorker {
	private let evaluator: UnlockFrameEvaluator
	private let spoof: SpoofDetector?

	init(embedder: any FaceEmbedder, faces: [FaceEnrollment], spoof: SpoofDetector?) {
		// The diagnostic view can stay open between scans. Let the model unload when idle.
		evaluator = UnlockFrameEvaluator(
			embedder: embedder, faces: faces,
			antiSpoof: AntiSpoofGate(spoof: spoof), cachesSpoofRequest: false)
		self.spoof = spoof
	}

	func reset() async {
		await evaluator.resetSpoofCues()
	}

	/// Scores every face in view and picks the first that matches, else the first. The
	/// verdict is read from the chosen face; the deny cues count every evaluated frame.
	func evaluate(_ samples: [FaceSample]) async -> ([UnlockFrameEvaluator.Result], Int, Float?) {
		var results: [UnlockFrameEvaluator.Result] = []
		for sample in samples { results.append(await evaluator.evaluate(sample)) }
		let chosen = results.firstIndex { $0.matched && $0.failure == nil } ?? 0
		let chosenResult = results[chosen]
		guard !Task.isCancelled, chosenResult.failure == nil else { return (results, chosen, nil) }
		let confidence =
			chosenResult.didRunSpoofClassifier
			? chosenResult.spoofConfidence
			: spoof?.spoofConfidence(samples[chosen])
		return (results, chosen, confidence)
	}
}
