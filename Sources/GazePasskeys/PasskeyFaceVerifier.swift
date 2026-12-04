import Foundation
import GazeCamera
import GazeCore
import GazeRecognition

@MainActor
final class PasskeyFaceVerifier {
	private static var scanning = false

	func run<Result>(profile: PasskeyProfile, isCurrent: () -> Bool,
		progress: (String) -> Void, onVerified: () throws -> Result) async throws -> Result {
		guard !Self.scanning else { throw PasskeyError.temporarilyUnavailable }
		guard let embedder = Embedders.best() as? CoreMLEmbedder,
			embedder.identifier == profile.face.embedder, let spoof = SpoofDetector.shared,
			(try? CameraDevice.trusted(pinnedID: profile.face.cameraID)) != nil else { throw PasskeyError.faceUnavailable }
		let antiSpoof = AntiSpoofGate(spoof: spoof)
		guard antiSpoof.isActive else { throw PasskeyError.faceUnavailable }
		let session = AutofillSessionLease()
		func active(whileScanning: Bool = false) -> Bool {
			!Task.isCancelled && isCurrent() && (whileScanning ? session.isValidWhileScanning() : session.isValid)
		}
		guard active() else { throw CancellationError() }
		let camera = CameraController(allowsBystanders: false, allowExternalDevices: false)
		Self.scanning = true
		session.onInvalidation = { camera.stop() }
		defer {
			session.onInvalidation = nil
			session.invalidate()
			camera.stop()
			Self.scanning = false
		}

		progress("Starting the camera…")
		let embedderWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { embedder.warmUp() }
		}
		let spoofWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { spoof.warmUp() }
		}
		defer { embedderWarmUp.cancel(); spoofWarmUp.cancel() }
		await camera.start(pinnedDeviceID: profile.face.cameraID)
		guard active() else { throw CancellationError() }
		guard camera.state == .running, camera.boundDeviceID == profile.face.cameraID else {
			throw PasskeyError.faceUnavailable
		}
		let evaluator = UnlockFrameEvaluator(embedder: embedder, faces: [profile.face], antiSpoof: antiSpoof)
		let challenge = LivenessChallenge(action: [.turnLeft, .turnRight, .nod].randomElement(), allowsLook: false)
		var gate = UnlockChallengeGate(requiredActions: 1)
		var frames = RecognitionFrameGate()
		var hold = RecognitionMatchHold()
		var lastContinuity: UInt64?
		let deadline = ContinuousClock.now.advanced(by: .seconds(30))
		let look = "Look at the camera. Keep your face in view."
		progress(look)

		func reset() {
			hold.reset()
			if gate.reset() { progress(look) }
			challenge.reset()
		}

		while ContinuousClock.now < deadline {
			_ = await camera.waitForNextFrame(after: frames.lastExaminedFrameID,
				timeout: min(ContinuousClock.now.duration(to: deadline), .milliseconds(150)))
			guard active(whileScanning: true) else { throw CancellationError() }
			guard camera.state == .running, camera.boundDeviceID == profile.face.cameraID else {
				throw PasskeyError.faceUnavailable
			}
			guard ContinuousClock.now < deadline else { break }
			guard !gate.expired(at: .now) else { throw PasskeyError.faceFailed }
			switch frames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: .now) {
			case .stalled: throw PasskeyError.faceUnavailable
			case .waiting: continue
			case .fresh(let continuous): if !continuous { reset() }
			}
			guard let sample = camera.sample, let capturedAt = camera.lastFrameCapturedAt,
				FrameQuality.rejection(sample) == nil else { reset(); continue }
			let continuity = camera.evidenceContinuity.revision
			if lastContinuity != continuity { reset() }
			lastContinuity = continuity
			let frameID = frames.lastExaminedFrameID
			let result = await evaluator.evaluate(sample)
			guard active(whileScanning: true) else { throw CancellationError() }
			guard ContinuousClock.now < deadline else { break }
			guard camera.evidenceContinuity.permits(continuity, at: .now), capturedAt <= .now,
				capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge else { reset(); continue }
			if case .spoof = result.spoofDecision { throw PasskeyError.faceFailed }
			guard result.permitsMatchHold(requiresAntiSpoof: true), result.face?.id == profile.face.id else {
				if !gate.tolerates(interruptionAt: .now) { reset() }
				continue
			}
			gate.resume()
			let held = hold.consume(faceID: profile.face.id, now: capturedAt, required: .seconds(2))
			if !gate.isPresented {
				challenge.prepareBaseline(sample)
				if held, challenge.isBaselineReady {
					gate.present(at: .now, frameID: frameID)
					progress(challenge.guidancePrompt)
				}
				continue
			}
			guard gate.admits(frameID: frameID, capturedAt: capturedAt, now: .now) else { continue }
			let wasReturning = challenge.isReturningToRest
			if challenge.consume(sample).poseSourceInvalidated { reset(); continue }
			if !wasReturning, challenge.isReturningToRest { progress(challenge.guidancePrompt) }
			guard challenge.isComplete else { continue }
			gate.completeAction()
			guard held, gate.isVerified, active(), ContinuousClock.now < deadline,
				camera.state == .running, camera.boundDeviceID == profile.face.cameraID,
				camera.evidenceContinuity.permits(continuity, at: .now),
				capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge else { throw CancellationError() }
			// The operation receives no reusable approval. It runs synchronously in this request.
			return try onVerified()
		}
		throw PasskeyError.faceFailed
	}
}
