import AppKit
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

extension LockUnlockLoop {
	internal func handleMatchedSample(
		_ sample: FaceSample,
		face: FaceEnrollment,
		result: UnlockFrameEvaluator.Result,
		sampleFrameID: UInt64,
		sampleCapturedAt: ContinuousClock.Instant,
		sampleContinuity: UInt64
	) async -> LoopAction {
		rejectionHold.reset()
		if watcher.firstMatchAt == nil { watcher.firstMatchAt = .now }

		// Remember the matched frame for learning, but only a full-face match —
		// a mask-path print lives in the same space but describes half a face,
		// and learned prints must stay comparable with the originals.
		if !result.viaUpperFace, let matchedPrint = result.matchedPrint {
			watcher.pendingLearnedPrint = (matchedPrint, face.id)
		}

		if let spoofAction = await handleSpoofDecision(result.spoofDecision, photo: sample.pixelBuffer) {
			return spoofAction
		}
		guard result.permitsMatchHold(requiresAntiSpoof: true) else {
			telemetry.recordMatchHoldBlocked()
			matchingHold.reset()
			challenge?.reset()
			challengeGate.reset()
			return .stopAttempt
		}
		updateSubjectTracking(sample: sample, faceID: face.id)

		var gaze: PupilLocator.Gaze?
		if let challenge, !challengeGate.isVerified {
			let resolution = await resolveGaze(
				sample, challenge: challenge, frameID: sampleFrameID,
				capturedAt: sampleCapturedAt, continuity: sampleContinuity)
			switch resolution {
			case .ready(let measurement): gaze = measurement
			case .discardFrame: return .nextTick
			case .stopAttempt: return .stopAttempt
			}
		}
		challengeGate.resume()
		trackedBox = sample.boundingBox
		let heldMatch = consumeMatchHold(faceID: face.id, capturedAt: sampleCapturedAt)
		let readyToAsk =
			inputMonitor.context.movementCount != .none
			&& matchingHold.consume(faceID: face.id, now: sampleCapturedAt, required: LockWatcher.challengeLead)
		if !challengeGate.isPresented && !challengeGate.isVerified {
			challenge?.prepareBaseline(sample, gaze: gaze)
		}
		guard heldMatch || readyToAsk || challengeGate.isPresented else { return .nextTick }

		if let challengeAction = advanceChallengeIfNeeded(
			sample: sample, faceID: face.id, gaze: gaze,
			sampleFrameID: sampleFrameID, sampleCapturedAt: sampleCapturedAt)
		{
			return challengeAction
		}
		guard heldMatch, challengeGate.isVerified,
			lookConfirmedUntil.map({ ContinuousClock.now >= $0 }) ?? true
		else { return .nextTick }

		submitPasswordIfReady(sampleContinuity: sampleContinuity, sampleCapturedAt: sampleCapturedAt)
		return .stopAttempt
	}

	private func handleSpoofDecision(_ decision: AntiSpoofGate.Decision?, photo: CVPixelBuffer) async -> LoopAction? {
		guard let decision else { return nil }
		// One frame the classifier doubts: skip it without counting it either way.
		// Only a frame that passes every check can complete the hold below.
		if case .suspect(let score) = decision {
			challengeGate.resume()
			telemetry.recordSuspectFrame(score: score)
			matchingHold.reset()
			return .nextTick
		}
		if case .unavailable = decision {
			telemetry.recordAntiSpoofInferenceFailed()
			return .stopAttempt
		}
		if case .spoof(let reason, let score) = decision {
			telemetry.recordSpoofRejected(photo: photo, reason: reason, score: score)
			await evaluator.resetSpoofCues()
			resetForNextAttempt()
			return .nextTick
		}
		return nil
	}

	private func updateSubjectTracking(sample: FaceSample, faceID: UUID) {
		// A hold broken by an interruption the movement rode out still belongs to the
		// face the prompt was shown to.
		let heldFaceID = matchingHold.faceID ?? (challengeGate.isPresented ? movementFaceID : nil)
		if heldFaceID != faceID {
			resetMovementGuidance(reason: "identity changed")
		} else if let trackedBox,
			LockWatcher.overlap(sample.boundingBox, trackedBox) < LockWatcher.subjectChangeOverlap
		{
			// Same enrolled face, different physical subject: it must not inherit the hold.
			matchingHold.reset()
			resetMovementGuidance(reason: "subject changed")
		}
	}

	private func consumeMatchHold(faceID: UUID, capturedAt: ContinuousClock.Instant) -> Bool {
		let requiredDuration: Duration =
			inputMonitor.context.instantUnlock
			? .zero
			: .seconds(
				inputMonitor.context.movementCount == .none
					? LockWatcher.requiredMatchDuration : LockWatcher.requiredMatchDurationWithChallenge)
		return matchingHold.consume(faceID: faceID, now: capturedAt, required: requiredDuration)
	}

	private func advanceChallengeIfNeeded(
		sample: FaceSample,
		faceID: UUID,
		gaze: PupilLocator.Gaze?,
		sampleFrameID: UInt64,
		sampleCapturedAt: ContinuousClock.Instant
	) -> LoopAction? {
		// The movement challenge, if one was asked for.
		//
		// After the match and after anti-spoof, because there is no point asking a
		// stranger to blink — the demand is only meaningful once the face is already
		// accepted, and putting it earlier would show a prompt to anybody who walked
		// past. It is the last thing between recognition and the password.
		guard let challenge, !challengeGate.isVerified else { return nil }
		if !challengeGate.isPresented {
			guard challenge.isBaselineReady, lookConfirmedUntil.map({ ContinuousClock.now >= $0 }) ?? true else {
				return .nextTick
			}
			guard watcher.capsule.canPresentGuidance else {
				telemetry.recordGuidanceUnavailable()
				return .stopAttempt
			}
			challengeGate.present(at: .now, frameID: sampleFrameID)
			movementFaceID = faceID
			telemetry.recordMovementPresented(challenge: challenge, gate: challengeGate)
			return .nextTick
		}
		guard challengeGate.admits(frameID: sampleFrameID, capturedAt: sampleCapturedAt, now: .now) else {
			return .nextTick
		}
		let action = challenge.action
		guard consumeChallengeSample(sample, challenge: challenge, gaze: gaze, resetHoldsOnInvalidation: true),
			challenge.isComplete
		else { return .nextTick }
		guard completeChallengeAction(action, challenge: challenge) else { return .nextTick }
		telemetry.recordMovementCompleted(challenge)
		return nil
	}

	private func submitPasswordIfReady(
		sampleContinuity: UInt64,
		sampleCapturedAt: ContinuousClock.Instant
	) {
		let evidenceIsCurrent = { [self] in
			ContinuousClock.now < attemptDeadline
				&& inputMonitor.evidenceIsCurrent(
					camera: camera,
					sampleContinuity: sampleContinuity, sampleCapturedAt: sampleCapturedAt,
					challengeGate: challengeGate)
		}
		let proofStillCurrent = { [self] in
			ContinuousClock.now < attemptDeadline
				&& inputMonitor.proofStillCurrent(
					camera: camera,
					sampleContinuity: sampleContinuity, sampleCapturedAt: sampleCapturedAt,
					challengeGate: challengeGate)
		}
		guard watcher.lockout.refreshAndMayAttempt(), proofStillCurrent() else {
			LockWatcher.logger.notice(
				"Proof became invalid before password submission: guidance=\(self.watcher.capsule.canPresentGuidance) running=\(self.camera.state == .running) verified=\(self.challengeGate.isVerified)."
			)
			watcher.capsule.hide()
			return
		}
		guard UnlockExecutionPolicy.current.permitsPasswordSubmission else {
			telemetry.recordScanOnlyPassed(requiredActions: challengeGate.requiredActions)
			return
		}

		guard LockWatcher.submissionBudget.reserve() else { return }
		do {
			try KeystrokeUnlockBackend().submitPassword(if: proofStillCurrent, evidenceIsCurrent: evidenceIsCurrent)
		} catch {
			telemetry.recordSubmissionFailed(error)
			return
		}
		let receiptID = telemetry.recordSubmissionPending()
		watcher.scheduleSubmissionConfirmationCheck(receiptID: receiptID, identifier: identifier)
	}

	internal func resolveGaze(
		_ sample: FaceSample, challenge: LivenessChallenge, frameID: UInt64,
		capturedAt: ContinuousClock.Instant, continuity: UInt64
	) async -> GazeResolution {
		let started = ContinuousClock.now
		guard challenge.needsPupilGaze(sample),
			!challengeGate.isPresented
				|| challengeGate.canAdmit(frameID: frameID, capturedAt: capturedAt, now: started)
		else { return .ready(nil) }
		let gaze = await PupilLocator.gazeOffMain(sample)
		guard inputMonitor.requestIsCurrentWhileScanning() else { return .stopAttempt }
		guard camera.state == .running, camera.boundDeviceID == inputMonitor.context.pinnedCamera else {
			telemetry.recordCameraStalled(camera: camera, freshFrames: freshFrames)
			watcher.cameraFailed = true
			return .stopAttempt
		}
		let now = ContinuousClock.now
		guard now < attemptDeadline else { return .discardFrame }
		if challengeGate.expired(at: now) {
			telemetry.recordChallengeTimedOut(photo: camera.sample?.pixelBuffer, lookPasses: challenge.lookPassLog)
			resetForNextAttempt()
			return .discardFrame
		}
		let age = capturedAt.duration(to: now)
		let continuityIntact = camera.evidenceContinuity.permits(continuity, at: now)
		guard continuityIntact, capturedAt <= now, age <= CameraFrameLease.maximumAge else {
			if challengeGate.isPresented {
				telemetry.recordStaleInference(
					continuityIntact: continuityIntact, age: age,
					inferenceStarted: started, evaluatedAt: now)
			}
			resetTracking(reason: "stale gaze inference")
			return .discardFrame
		}
		return .ready(gaze)
	}

	internal func resetMovementGuidance(reason: String) {
		challenge?.reset()
		lookConfirmedUntil = nil
		guard challengeGate.reset() else { return }
		telemetry.recordMovementWithdrawn(reason: reason)
	}

	internal func resetTracking(reason: String) {
		matchingHold.reset()
		rejectionHold.reset()
		trackedBox = nil
		resetMovementGuidance(reason: reason)
	}

	/// Whether a presented movement rides out this frame instead of being withdrawn
	/// (see `UnlockChallengeGate.interruptionGrace`). The holds still break, so the
	/// unlock needs a fresh continuous match afterwards; the tracked box is kept, so the
	/// face that comes back must be the same subject.
	internal func ridesOutInterruption(_ reason: String) -> Bool {
		guard challengeGate.tolerates(interruptionAt: .now) else { return false }
		matchingHold.reset()
		rejectionHold.reset()
		LockWatcher.logger.notice("Movement kept through a brief interruption. reason=\(reason, privacy: .public)")
		return true
	}

	/// Follow the light gets a brief tick when it passes, so the person knows it worked
	/// before the next prompt or the unlock.
	private func confirmLookIfNeeded(_ action: LivenessChallenge.Action) {
		guard action.isLook else { return }
		telemetry.showLookConfirmed()
		lookConfirmedUntil = ContinuousClock.now.advanced(by: LockWatcher.lookConfirmation)
	}

	internal func consumeChallengeSample(
		_ sample: FaceSample, challenge: LivenessChallenge, gaze: PupilLocator.Gaze?,
		resetHoldsOnInvalidation: Bool
	) -> Bool {
		let wasReturningToRest = challenge.isReturningToRest
		let consumption = challenge.consume(sample, gaze: gaze)
		if consumption.poseSourceInvalidated {
			if resetHoldsOnInvalidation {
				matchingHold.reset()
				rejectionHold.reset()
			}
			resetMovementGuidance(reason: "pose source changed")
			return false
		}
		if challenge.isReturningToRest && !wasReturningToRest {
			telemetry.recordMovementReturn(challenge: challenge)
		}
		return true
	}

	internal func completeChallengeAction(_ action: LivenessChallenge.Action, challenge: LivenessChallenge) -> Bool {
		challengeGate.completeAction()
		confirmLookIfNeeded(action)
		if !challengeGate.isVerified {
			challenge.next()
			return false
		}
		return true
	}

	internal func resetForNextAttempt() {
		challenge?.next()
		challengeGate.reset()
		matchingHold.reset()
		rejectionHold.reset()
		cooldownUntil = ContinuousClock.now.advanced(by: .milliseconds(Int(LockWatcher.retryCooldown * 1000)))
	}
}
