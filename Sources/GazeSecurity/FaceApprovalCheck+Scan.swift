import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

extension FaceApprovalCheck {
	internal struct ApprovalSetup {
		let allowedFaces: [FaceEnrollment]
		let pinnedCameraID: String
		let usedBuiltInFallback: Bool
		let embedder: any FaceEmbedder
		let spoof: SpoofDetector?
		let detector: AntiSpoofGate
		let faceIDs: [UUID]
		let initialStorePinnedCamera: String?
		let allowExternalDevices: Bool?
	}

	@MainActor
	internal final class ApprovalSessionState {
		let setup: ApprovalSetup
		let session: AutofillSessionLease
		let camera: CameraController
		let panel: NotchCapsuleController
		let sheet: ApprovalDetailsPanel?
		let allowWhilePaused: Bool
		let recordsGlobalLockout: Bool
		let isStillWanted: @MainActor () -> Bool
		let store: FaceEnrollmentStore
		let lockout: LockoutManager

		var finished = false
		var dismissed = false
		var lastWantedCheck = ContinuousClock.now
		var wanted = true

		let challenge = LivenessChallenge(action: .nod, allowsLook: false)
		var gate = UnlockChallengeGate(requiredActions: 1)
		var frames = RecognitionFrameGate()
		var hold = RecognitionMatchHold()
		var lastContinuity: UInt64?
		var returning = false

		init(
			setup: ApprovalSetup,
			session: AutofillSessionLease,
			camera: CameraController,
			panel: NotchCapsuleController,
			sheet: ApprovalDetailsPanel?,
			allowWhilePaused: Bool,
			recordsGlobalLockout: Bool,
			isStillWanted: @escaping @MainActor () -> Bool,
			store: FaceEnrollmentStore,
			lockout: LockoutManager
		) {
			self.setup = setup
			self.session = session
			self.camera = camera
			self.panel = panel
			self.sheet = sheet
			self.allowWhilePaused = allowWhilePaused
			self.recordsGlobalLockout = recordsGlobalLockout
			self.isStillWanted = isStillWanted
			self.store = store
			self.lockout = lockout
		}

		func contextIsCurrent() -> Bool {
			!dismissed && !Task.isCancelled && !store.isCorrupted
				&& (allowWhilePaused || !Preferences.shared.isPaused)
				&& store.faces.filter(\.isEnabled).map(\.id) == setup.faceIDs
				&& store.pinnedCameraID == setup.initialStorePinnedCamera
				&& (!recordsGlobalLockout || !lockout.isLockedOut)
		}

		func current(whileScanning: Bool = false) -> Bool {
			guard contextIsCurrent() else { return false }
			// Checked twice a second, not per frame: a slow check here starves the camera.
			if lastWantedCheck.duration(to: .now) > .milliseconds(500) {
				lastWantedCheck = .now
				wanted = isStillWanted()
				guard contextIsCurrent() else { return false }
			}
			return wanted && (whileScanning ? session.isValidWhileScanning() : session.isValid)
		}

		func restart(panel: NotchCapsuleController) {
			hold.reset()
			challenge.reset()
			gate.reset()
			if returning || gate.isPresented { panel.update(phase: .scanning) }
			returning = false
		}
	}

	internal func prepareApprovalSetup(
		verificationFace: FaceEnrollment?,
		allowedFaceIDs: Set<UUID>?,
		allowWhilePaused: Bool,
		recordsGlobalLockout: Bool
	) -> ApprovalSetup? {
		let canAttemptLockout = recordsGlobalLockout ? lockout.refreshAndMayAttempt() : true
		let enabled = store.faces.filter(\.isEnabled)
		guard !busy,
			store.isEnrolled,
			!store.isCorrupted,
			UnlockGuard.embedderBlocker() == nil,
			SpoofDetector.isAvailable,
			AutofillConsoleSession.current() != nil,
			let context = Self.resolveApprovalContext(
				enabled: enabled,
				verificationFace: verificationFace,
				allowedFaceIDs: allowedFaceIDs,
				pinnedCameraID: store.pinnedCameraID,
				allowWhilePaused: allowWhilePaused,
				isPaused: Preferences.shared.isPaused,
				isLockedOut: !canAttemptLockout,
				recordsGlobalLockout: recordsGlobalLockout
			)
		else { return nil }

		let pinnedCamera = context.pinnedCameraID
		let embedder: any FaceEmbedder
		if let verificationFace {
			guard let strict = Embedders.best() as? CoreMLEmbedder,
				strict.identifier == verificationFace.embedder,
				(try? CameraDevice.trusted(pinnedID: pinnedCamera)) != nil
			else { return nil }
			embedder = strict
		} else {
			embedder = store.embedder
		}
		let spoof = SpoofDetector.shared
		let detector = AntiSpoofGate(spoof: spoof)
		guard detector.isActive else { return nil }
		return ApprovalSetup(
			allowedFaces: context.allowedFaces,
			pinnedCameraID: pinnedCamera,
			usedBuiltInFallback: context.usedBuiltInFallback,
			embedder: embedder,
			spoof: spoof,
			detector: detector,
			faceIDs: enabled.map(\.id),
			initialStorePinnedCamera: store.pinnedCameraID,
			allowExternalDevices: (verificationFace != nil || context.usedBuiltInFallback) ? false : nil
		)
	}

	internal func runApprovalScanLoop(
		state: ApprovalSessionState,
		subject: String,
		onApprovedFace: @MainActor (FaceEnrollment) async -> Bool
	) async -> Outcome {
		let setup = state.setup
		let evaluator = UnlockFrameEvaluator(
			embedder: setup.embedder,
			faces: setup.allowedFaces,
			antiSpoof: setup.detector
		)
		let deadline = ContinuousClock.now.advanced(by: .seconds(30))
		let consentPrompt = "Nod to approve: \(subject)"

		while ContinuousClock.now < deadline {
			_ = await state.camera.waitForNextFrame(
				after: state.frames.lastExaminedFrameID,
				timeout: min(ContinuousClock.now.duration(to: deadline), .milliseconds(150)))
			guard state.current(whileScanning: true),
				state.camera.state == .running,
				state.camera.boundDeviceID == setup.pinnedCameraID
			else {
				Self.logger.notice("Face approval cancelled: the request went away or Gaze's state changed.")
				return .cancelled
			}
			guard ContinuousClock.now < deadline else { break }
			switch state.frames.observe(
				id: state.camera.frameID, capturedAt: state.camera.lastFrameCapturedAt, now: .now
			) {
			case .stalled:
				Self.logger.notice("Face approval stopped: the camera stopped sending frames.")
				return .cancelled
			case .waiting:
				continue
			case .fresh(let continuous):
				if !continuous { state.restart(panel: state.panel) }
			}
			guard !state.gate.expired(at: .now) else {
				Self.logger.notice("Face approval failed: no nod in time.")
				recordFailureIfNeeded(recordsGlobalLockout: state.recordsGlobalLockout)
				return .failed
			}
			if let outcome = await evaluateApprovalSample(
				state: state,
				evaluator: evaluator,
				deadline: deadline,
				consentPrompt: consentPrompt,
				onApprovedFace: onApprovedFace
			) {
				return outcome
			}
		}
		Self.logger.notice("Face approval failed: timed out after 30 seconds.")
		recordFailureIfNeeded(recordsGlobalLockout: state.recordsGlobalLockout)
		return .failed
	}

	private func evaluateApprovalSample(
		state: ApprovalSessionState,
		evaluator: UnlockFrameEvaluator,
		deadline: ContinuousClock.Instant,
		consentPrompt: String,
		onApprovedFace: @MainActor (FaceEnrollment) async -> Bool
	) async -> Outcome? {
		guard let sample = state.camera.sample, FrameQuality.rejection(sample) == nil,
			let capturedAt = state.camera.lastFrameCapturedAt
		else {
			state.restart(panel: state.panel)
			return nil
		}
		let frameID = state.frames.lastExaminedFrameID
		let continuity = state.camera.evidenceContinuity.revision
		if state.lastContinuity != continuity { state.restart(panel: state.panel) }
		state.lastContinuity = continuity

		let result = await evaluator.evaluate(sample)
		guard state.current(whileScanning: true) else { return .cancelled }
		guard ContinuousClock.now < deadline else { return nil }
		guard state.camera.evidenceContinuity.permits(continuity, at: .now),
			capturedAt <= .now, capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge
		else {
			state.restart(panel: state.panel)
			return nil
		}
		// A frame the photo classifier doubts is skipped, not held against the hold.
		if case .suspect = result.spoofDecision { return nil }
		guard result.permitsMatchHold(requiresAntiSpoof: true), let face = result.face else {
			state.restart(panel: state.panel)
			return nil
		}
		if state.hold.faceID != face.id {
			state.challenge.reset()
			state.gate.reset()
		}
		let held = state.hold.consume(faceID: face.id, now: capturedAt, required: .seconds(2))
		if !state.gate.isPresented && !state.gate.isVerified { state.challenge.prepareBaseline(sample) }
		guard held || state.gate.isPresented else { return nil }
		if !state.gate.isVerified {
			guard
				advanceApprovalChallenge(
					state: state, sample: sample, frameID: frameID, capturedAt: capturedAt, consentPrompt: consentPrompt
				)
			else { return nil }
		}
		guard held, state.gate.isVerified, state.contextIsCurrent(),
			state.camera.state == .running, state.camera.boundDeviceID == state.setup.pinnedCameraID,
			state.camera.evidenceContinuity.permits(continuity, at: .now),
			capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge
		else {
			Self.logger.notice("Face approval cancelled: the last frame went stale.")
			return .cancelled
		}
		return await finalizeApproval(
			state: state, face: face, capturedAt: capturedAt, deadline: deadline, onApprovedFace: onApprovedFace)
	}

	private func advanceApprovalChallenge(
		state: ApprovalSessionState,
		sample: FaceSample,
		frameID: UInt64,
		capturedAt: ContinuousClock.Instant,
		consentPrompt: String
	) -> Bool {
		if !state.gate.isPresented {
			guard state.challenge.isBaselineReady else { return false }
			state.gate.present(at: .now, frameID: frameID)
			let hint = state.challenge.guidanceHint
			state.panel.update(
				phase: .challenge(
					prompt: consentPrompt,
					symbol: state.challenge.guidanceSymbol, hintX: hint.x, hintY: hint.y, pulses: hint.pulses))
			return false
		}
		guard state.gate.admits(frameID: frameID, capturedAt: capturedAt, now: .now) else { return false }
		let wasReturning = state.challenge.isReturningToRest
		let consumption = state.challenge.consume(sample)
		if consumption.poseSourceInvalidated {
			state.restart(panel: state.panel)
			return false
		}
		if state.challenge.isReturningToRest && !wasReturning {
			state.returning = true
			let hint = state.challenge.guidanceHint
			state.panel.update(
				phase: .challenge(
					prompt: state.challenge.guidancePrompt,
					symbol: state.challenge.guidanceSymbol, hintX: hint.x, hintY: hint.y, pulses: hint.pulses,
					isReturningToRest: true))
		}
		guard state.challenge.isComplete else { return false }
		state.gate.completeAction()
		if !state.gate.isVerified {
			state.challenge.reset()
			return false
		}
		return true
	}

	private func finalizeApproval(
		state: ApprovalSessionState,
		face: FaceEnrollment,
		capturedAt: ContinuousClock.Instant,
		deadline: ContinuousClock.Instant,
		onApprovedFace: @MainActor (FaceEnrollment) async -> Bool
	) async -> Outcome {
		state.camera.stop()
		state.sheet?.hide()
		guard state.isStillWanted(), state.contextIsCurrent(),
			!state.recordsGlobalLockout || state.lockout.refreshAndMayAttempt(),
			state.session.isValid, ContinuousClock.now < deadline,
			capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge,
			await onApprovedFace(face)
		else { return .cancelled }
		recordSuccessIfNeeded(recordsGlobalLockout: state.recordsGlobalLockout)
		state.finished = true
		state.panel.update(phase: .success)
		state.panel.hide(after: 0.9)
		Self.logger.notice("Face approval approved.")
		return .approved
	}
}
