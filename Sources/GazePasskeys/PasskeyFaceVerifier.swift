import Foundation
import GazeCamera
import GazeCore
import GazeRecognition

@MainActor
final class PasskeyFaceVerifier {
	private static var scanning = false

	func run<Result>(
		profile: PasskeyProfile,
		isCurrent: () -> Bool,
		progress: (String) -> Void,
		onVerified: () throws -> Result
	) async throws -> Result {
		let dependencies = try validatedDependencies(for: profile)
		let session = AutofillSessionLease()
		func active(whileScanning: Bool = false) -> Bool {
			!Task.isCancelled && isCurrent() && (whileScanning ? session.isValidWhileScanning() : session.isValid)
		}
		guard active() else { throw CancellationError() }

		let camera = CameraController(allowsBystanders: false, allowExternalDevices: false, fastFrames: true)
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
			if !Task.isCancelled { dependencies.embedder.warmUp() }
		}
		let spoofWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { dependencies.spoof.warmUp() }
		}
		defer {
			embedderWarmUp.cancel()
			spoofWarmUp.cancel()
		}

		await camera.start(pinnedDeviceID: profile.face.cameraID)
		guard active() else { throw CancellationError() }
		guard camera.state == .running, camera.boundDeviceID == profile.face.cameraID else {
			throw PasskeyError.faceUnavailable
		}

		let loop = VerificationLoop(
			profile: profile,
			camera: camera,
			evaluator: UnlockFrameEvaluator(
				embedder: dependencies.embedder,
				faces: [profile.face],
				antiSpoof: dependencies.antiSpoof
			)
		)
		try await loop.awaitVerifiedMatch(active: active, progress: progress)
		// The operation receives no reusable approval. It runs synchronously in this request.
		return try onVerified()
	}

	private func validatedDependencies(
		for profile: PasskeyProfile
	) throws -> (embedder: CoreMLEmbedder, spoof: SpoofDetector, antiSpoof: AntiSpoofGate) {
		guard !Self.scanning else { throw PasskeyError.temporarilyUnavailable }
		guard let embedder = Embedders.best() as? CoreMLEmbedder,
			embedder.identifier == profile.face.embedder,
			let spoof = SpoofDetector.shared,
			(try? CameraDevice.trusted(pinnedID: profile.face.cameraID)) != nil
		else { throw PasskeyError.faceUnavailable }
		let antiSpoof = AntiSpoofGate(spoof: spoof)
		guard antiSpoof.isActive else { throw PasskeyError.faceUnavailable }
		return (embedder, spoof, antiSpoof)
	}
}

@MainActor
private final class VerificationLoop {
	private static let lookPrompt = "Look at the camera. Keep your face in view."

	private let profile: PasskeyProfile
	private let camera: CameraController
	private let evaluator: UnlockFrameEvaluator
	private let challenge = LivenessChallenge(
		action: [.turnLeft, .turnRight, .nod].randomElement(),
		allowsLook: false
	)
	private var gate = UnlockChallengeGate(requiredActions: 1)
	private var frames = RecognitionFrameGate()
	private var hold = RecognitionMatchHold()
	private var lastContinuity: UInt64?
	private let deadline = ContinuousClock.now.advanced(by: .seconds(30))

	init(profile: PasskeyProfile, camera: CameraController, evaluator: UnlockFrameEvaluator) {
		self.profile = profile
		self.camera = camera
		self.evaluator = evaluator
	}

	func awaitVerifiedMatch(active: (Bool) -> Bool, progress: (String) -> Void) async throws {
		progress(Self.lookPrompt)
		while ContinuousClock.now < deadline {
			if try await stepTick(active: active, progress: progress) {
				return
			}
		}
		throw PasskeyError.faceFailed
	}

	private func stepTick(active: (Bool) -> Bool, progress: (String) -> Void) async throws -> Bool {
		_ = await camera.waitForNextFrame(
			after: frames.lastExaminedFrameID,
			timeout: min(ContinuousClock.now.duration(to: deadline), .milliseconds(150))
		)
		guard active(true) else { throw CancellationError() }
		guard camera.state == .running, camera.boundDeviceID == profile.face.cameraID else {
			throw PasskeyError.faceUnavailable
		}
		guard ContinuousClock.now < deadline else { throw PasskeyError.faceFailed }
		guard !gate.expired(at: .now) else { throw PasskeyError.faceFailed }

		switch frames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: .now) {
		case .stalled: throw PasskeyError.faceUnavailable
		case .waiting: return false
		case .fresh(let continuous): if !continuous { reset(progress: progress) }
		}
		guard let sample = camera.sample, let capturedAt = camera.lastFrameCapturedAt,
			FrameQuality.rejection(sample) == nil
		else {
			reset(progress: progress)
			return false
		}
		let continuity = camera.evidenceContinuity.revision
		if lastContinuity != continuity { reset(progress: progress) }
		lastContinuity = continuity
		let frameID = frames.lastExaminedFrameID
		let result = await evaluator.evaluate(sample)
		guard active(true) else { throw CancellationError() }
		guard ContinuousClock.now < deadline else { throw PasskeyError.faceFailed }
		guard camera.evidenceContinuity.permits(continuity, at: .now), capturedAt <= .now,
			capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge
		else {
			reset(progress: progress)
			return false
		}
		return try processEvaluatedSample(
			sample,
			result: result,
			frameID: frameID,
			capturedAt: capturedAt,
			continuity: continuity,
			active: active,
			progress: progress
		)
	}

	private func processEvaluatedSample(
		_ sample: FaceSample,
		result: UnlockFrameEvaluator.Result,
		frameID: UInt64,
		capturedAt: ContinuousClock.Instant,
		continuity: UInt64,
		active: (Bool) -> Bool,
		progress: (String) -> Void
	) throws -> Bool {
		if case .spoof = result.spoofDecision { throw PasskeyError.faceFailed }
		guard result.permitsMatchHold(requiresAntiSpoof: true), result.face?.id == profile.face.id else {
			if !gate.tolerates(interruptionAt: .now) { reset(progress: progress) }
			return false
		}
		gate.resume()
		let held = hold.consume(faceID: profile.face.id, now: capturedAt, required: .seconds(2))
		if !gate.isPresented {
			challenge.prepareBaseline(sample)
			if held, challenge.isBaselineReady {
				gate.present(at: .now, frameID: frameID)
				progress(challenge.guidancePrompt)
			}
			return false
		}
		guard gate.admits(frameID: frameID, capturedAt: capturedAt, now: .now) else { return false }
		let wasReturning = challenge.isReturningToRest
		if challenge.consume(sample).poseSourceInvalidated {
			reset(progress: progress)
			return false
		}
		if !wasReturning, challenge.isReturningToRest { progress(challenge.guidancePrompt) }
		guard challenge.isComplete else { return false }
		gate.completeAction()
		guard held, gate.isVerified, active(false), ContinuousClock.now < deadline,
			camera.state == .running, camera.boundDeviceID == profile.face.cameraID,
			camera.evidenceContinuity.permits(continuity, at: .now),
			capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge
		else { throw CancellationError() }
		return true
	}

	private func reset(progress: (String) -> Void) {
		hold.reset()
		if gate.reset() { progress(Self.lookPrompt) }
		challenge.reset()
	}
}
