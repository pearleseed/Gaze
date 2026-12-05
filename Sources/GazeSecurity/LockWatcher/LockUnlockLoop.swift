import AppKit
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

/// Stateful per-frame scan loop for a single `LockWatcher.attemptUnlock` invocation.
@MainActor
internal final class LockUnlockLoop {
	internal enum LoopAction {
		case nextTick
		case finishSearch
		case stopAttempt
	}

	internal enum GazeResolution {
		case ready(PupilLocator.Gaze?)
		case discardFrame
		case stopAttempt
	}

	internal let watcher: LockWatcher
	internal let identifier: UUID
	internal let telemetry: LockAttemptTelemetry
	internal let session: LockWatcher.LockAttemptSession
	internal let attemptDeadline: ContinuousClock.Instant

	internal var freshFrames = RecognitionFrameGate()
	internal var challengeGate: UnlockChallengeGate
	internal var evaluatedContinuity: UInt64?
	/// The enrolled face the current prompt was shown to. The match hold breaks while a
	/// movement rides out a brief interruption, so the hold alone can't say whose it was.
	internal var movementFaceID: UUID?
	/// While set, Follow the light's tick is showing and nothing new is presented.
	internal var lookConfirmedUntil: ContinuousClock.Instant?
	/// When the current unbroken run of matching frames began.
	internal var matchingHold = RecognitionMatchHold()
	internal var rejectionHold = RecognitionRejectionHold()
	/// The last moment a usable (or dim-room blurred, full-size) face was in front of
	/// the camera. Monotonic so NTP clock jumps on wake from Sleep cannot skew timeouts.
	internal var lastFaceAt = ContinuousClock.now
	/// Set after a rejection, so the next try starts from a clean slate.
	internal var cooldownUntil: ContinuousClock.Instant?
	/// When the current run of too-blurred frames began, so a second of them
	/// can ask for light before the search gives up on the face.
	internal var blurredSince: ContinuousClock.Instant?
	/// Box of the last matched face. The next frame's candidates are tried in
	/// overlap order so the tracked subject is re-found without embedding the
	/// other faces when it is still there.
	internal var trackedBox: CGRect?
	internal var resetHoldsAt: ContinuousClock.Instant?

	internal var camera: CameraController { session.camera }
	internal var inputMonitor: LockAttemptInputMonitor { session.inputMonitor }
	internal var evaluator: UnlockFrameEvaluator { session.evaluator }
	internal var challenge: LivenessChallenge? { session.challenge }

	init(
		watcher: LockWatcher,
		identifier: UUID,
		telemetry: LockAttemptTelemetry,
		session: LockWatcher.LockAttemptSession,
		attemptDeadline: ContinuousClock.Instant
	) {
		self.watcher = watcher
		self.identifier = identifier
		self.telemetry = telemetry
		self.session = session
		self.challengeGate = session.challengeGate
		self.attemptDeadline = attemptDeadline
	}

	func run() async {
		while !Task.isCancelled, ContinuousClock.now < attemptDeadline {
			switch await stepTick() {
			case .nextTick:
				continue
			case .finishSearch:
				guard !Task.isCancelled else { return }
				telemetry.finishSearch()
				return
			case .stopAttempt:
				return
			}
		}
		guard !Task.isCancelled else { return }
		telemetry.finishSearch()
	}

	private func stepTick() async -> LoopAction {
		let waitUntil = min(attemptDeadline, resetHoldsAt ?? attemptDeadline)
		_ = await camera.waitForNextFrame(
			after: freshFrames.lastExaminedFrameID,
			timeout: min(ContinuousClock.now.duration(to: waitUntil), .milliseconds(120)))
		guard inputMonitor.requestIsCurrentWhileScanning() else { return .stopAttempt }
		let tick = telemetry.beginTick()
		defer { telemetry.endTick(start: tick.start, gapMs: tick.gapMs, frameID: camera.frameID) }
		let now = ContinuousClock.now
		guard now < attemptDeadline else { return .finishSearch }
		guard camera.state == .running, camera.boundDeviceID == inputMonitor.context.pinnedCamera else {
			telemetry.recordCameraStalled(camera: camera, freshFrames: freshFrames)
			watcher.cameraFailed = true
			return .stopAttempt
		}
		if let waitAction = observeFrameArrival(now: now) {
			return waitAction
		}
		if challengeGate.expired(at: .now) {
			telemetry.recordChallengeTimedOut(photo: camera.sample?.pixelBuffer, lookPasses: challenge?.lookPassLog)
			resetForNextAttempt()
			return .nextTick
		}
		telemetry.ticks += 1
		enableDarkRoomLightIfNeeded()
		guard let rawSample = acquireUsableOrHandleAbsence() else {
			return shouldFinishForAbsence() ? .finishSearch : .nextTick
		}
		watcher.updateLastFacePixelBuffer(rawSample.pixelBuffer)
		if let until = cooldownUntil {
			guard ContinuousClock.now >= until else { return .nextTick }
			cooldownUntil = nil
			telemetry.recordCooldownEnded()
		}
		guard let usable = selectUsableCandidates(from: rawSample) else {
			return shouldFinishForUnusableFrame(rawSample: rawSample) ? .finishSearch : .nextTick
		}
		lastFaceAt = .now
		blurredSince = nil
		return await evaluateAndProcess(usable: usable)
	}

	private func observeFrameArrival(now: ContinuousClock.Instant) -> LoopAction? {
		switch freshFrames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: now) {
		case .stalled:
			telemetry.recordCameraStalled(camera: camera, freshFrames: freshFrames)
			watcher.cameraFailed = true
			return .stopAttempt
		case .waiting:
			// Preserve the former ten 33 ms polls as elapsed time, independent of
			// how many frame notifications or timeouts occurred in that interval.
			telemetry.consecutiveWaits += 1
			if let expiration = resetHoldsAt, now >= expiration {
				matchingHold.reset()
				rejectionHold.reset()
				resetHoldsAt = nil
			}
			return .nextTick
		case .fresh(let continuous):
			telemetry.consecutiveWaits = 0
			resetHoldsAt = now.advanced(by: .milliseconds(330))
			telemetry.recordFirstFrameIfNeeded(cameraRequestedAt: session.requestedAt, camera: camera)
			if !continuous { resetTracking(reason: "frame gap") }
			return nil
		}
	}

	private func enableDarkRoomLightIfNeeded() {
		// The screen is the only lamp a locked Mac has. Checked before the face, since
		// in a dark enough room there is no face to find until the light is on.
		if Preferences.shared.screenGlowInDark, !LockScreenLight.shared.isShowing, SceneBrightness.isDark() {
			LockScreenLight.shared.show()
			LockWatcher.lightNeededAt = Date()
		}
	}

	private func acquireUsableOrHandleAbsence() -> FaceSample? {
		guard !camera.faceMissing, let sample = camera.sample else {
			telemetry.lastAbsence = camera.absence?.summary ?? "no sample"
			return nil
		}
		return sample
	}

	private func shouldFinishForAbsence() -> Bool {
		// Lost for a moment mid-movement: a nod can tip the face out of detection.
		// A second face in frame is never ridden out.
		let secondFace = if case .multipleFaces? = camera.absence { true } else { false }
		if !secondFace, ridesOutInterruption("face unavailable") { return false }
		// Face left the frame — both runs are broken and start again from zero.
		resetTracking(reason: "face unavailable")
		return lastFaceAt.duration(to: .now) >= .seconds(LockWatcher.searchWindow)
	}

	private func selectUsableCandidates(from sample: FaceSample) -> [FaceSample]? {
		// Every face in the frame is a candidate, largest first, with the tracked
		// subject reordered to the front: overlap re-finds it without embedding
		// the other faces when it is still there.
		var candidates = [sample] + sample.bystanders
		if let trackedBox {
			candidates.sort {
				LockWatcher.overlap($0.boundingBox, trackedBox) > LockWatcher.overlap($1.boundingBox, trackedBox)
			}
		}
		telemetry.recordFaceAndCandidateMetrics(candidates)
		let usable = candidates.filter { FrameQuality.rejection($0) == nil }
		return usable.isEmpty ? nil : usable
	}

	private func shouldFinishForUnusableFrame(rawSample: FaceSample) -> Bool {
		// Motion blur mid-movement is the movement, not a new attempt.
		if !ridesOutInterruption("frame quality") {
			matchingHold.reset()
			rejectionHold.reset()
			resetMovementGuidance(reason: "frame quality")
		}
		let qualityRejection = FrameQuality.rejection(rawSample)
		telemetry.recordQualityRejection(qualityRejection)
		if case .tooBlurred = qualityRejection {
			// A full-size face blurred by a dim room still counts as present while
			// the edge light warms up; tiny distant posters (.tooSmall) do not.
			lastFaceAt = .now
			let since = blurredSince ?? .now
			blurredSince = since
			// Only in a dim room: in daylight a blurred face is just movement.
			if Preferences.shared.screenGlowInDark, !LockScreenLight.shared.isShowing,
				since.duration(to: .now) >= .seconds(1),
				let brightness = SceneBrightness.current(), brightness < 0.25
			{
				LockScreenLight.shared.show()
			}
			return false
		}
		return lastFaceAt.duration(to: .now) >= .seconds(LockWatcher.searchWindow)
	}

	private func evaluateAndProcess(usable: [FaceSample]) async -> LoopAction {
		let sampleFrameID = camera.frameID
		let sampleContinuity = camera.evidenceContinuity.revision
		if evaluatedContinuity != sampleContinuity {
			resetTracking(reason: "camera continuity")
			evaluatedContinuity = sampleContinuity
		}
		guard let sampleCapturedAt = camera.lastFrameCapturedAt else { return .nextTick }
		let settlingExposure =
			watcher.firstFrameAt.map { $0.duration(to: .now) < LockWatcher.exposureSettleWindow } ?? true
		let inferenceStarted = ContinuousClock.now
		var sample = usable[0]
		var result = await evaluator.evaluate(usable[0], settlingExposure: settlingExposure)
		var frameBest = result.score
		var matchedSample: FaceSample? = result.matched ? usable[0] : nil
		// The tracked subject is tried first and the rest are skipped when it
		// matches, so a held look costs one embedding a frame. Otherwise every
		// usable face is tried until one matches; only a frame where none match
		// counts as a miss, so a stranger beside the owner never fails the frame.
		// Every later check (anti-spoof, movement) runs on the matched face.
		if matchedSample == nil {
			for candidate in usable.dropFirst() {
				let next = await evaluator.evaluate(candidate, settlingExposure: settlingExposure)
				frameBest = max(frameBest, next.score)
				if next.matched {
					result = next
					matchedSample = candidate
					break
				}
			}
		}
		// Candidates come from the same camera frame, so sampleFrameID captured
		// above is still correct after the swap.
		if let matchedSample { sample = matchedSample }
		telemetry.recordInferenceDuration(since: inferenceStarted)
		guard inputMonitor.requestIsCurrentWhileScanning() else { return .stopAttempt }
		guard camera.state == .running, camera.boundDeviceID == inputMonitor.context.pinnedCamera else {
			telemetry.recordCameraStalled(camera: camera, freshFrames: freshFrames)
			watcher.cameraFailed = true
			return .stopAttempt
		}
		let evaluatedAt = ContinuousClock.now
		guard evaluatedAt < attemptDeadline else { return .finishSearch }
		let age = sampleCapturedAt.duration(to: evaluatedAt)
		let continuityIntact = camera.evidenceContinuity.permits(sampleContinuity, at: evaluatedAt)
		guard continuityIntact, age <= CameraFrameLease.maximumAge else {
			if challengeGate.isPresented {
				telemetry.recordStaleInference(
					continuityIntact: continuityIntact, age: age,
					inferenceStarted: inferenceStarted, evaluatedAt: evaluatedAt)
			}
			resetTracking(reason: "stale inference")
			return .nextTick
		}
		telemetry.recordFrameBest(frameBest)
		guard result.matched, let face = result.face else {
			return await handleUnmatchedSample(
				sample, result: result, sampleFrameID: sampleFrameID,
				sampleCapturedAt: sampleCapturedAt, sampleContinuity: sampleContinuity)
		}
		return await handleMatchedSample(
			sample, face: face, result: result, sampleFrameID: sampleFrameID,
			sampleCapturedAt: sampleCapturedAt, sampleContinuity: sampleContinuity)
	}

	private func handleUnmatchedSample(
		_ sample: FaceSample,
		result: UnlockFrameEvaluator.Result,
		sampleFrameID: UInt64,
		sampleCapturedAt: ContinuousClock.Instant,
		sampleContinuity: UInt64
	) async -> LoopAction {
		// A head turned for the requested movement scores below the match
		// threshold, so a near-miss on the tracked face feeds the challenge
		// instead of wiping it. Anything else keeps the rejection path below.
		let turningScoreFloor = watcher.store.embedder.matchThreshold - 0.15
		let trackedContinuity = trackedBox.map {
			LockWatcher.overlap(sample.boundingBox, $0) >= LockWatcher.subjectChangeOverlap
		}
		let isSameFaceTurning =
			result.comparedIdentity && result.failure == nil
			&& result.score >= turningScoreFloor && (trackedContinuity ?? true)
		if isSameFaceTurning, let challenge, challengeGate.isPresented, !challengeGate.isVerified {
			let resolution = await resolveGaze(
				sample, challenge: challenge, frameID: sampleFrameID,
				capturedAt: sampleCapturedAt, continuity: sampleContinuity)
			switch resolution {
			case .ready(let gaze):
				guard challengeGate.admits(frameID: sampleFrameID, capturedAt: sampleCapturedAt, now: .now) else {
					return .nextTick
				}
				telemetry.logMovementProgress(kind: "turning", challenge: challenge, score: result.score)
				challengeGate.resume()
				let action = challenge.action
				guard consumeChallengeSample(sample, challenge: challenge, gaze: gaze, resetHoldsOnInvalidation: true)
				else { return .nextTick }
				if challenge.isComplete { _ = completeChallengeAction(action, challenge: challenge) }
				return .nextTick
			case .discardFrame:
				return .nextTick
			case .stopAttempt:
				return .stopAttempt
			}
		}
		if isSameFaceTurning { return .nextTick }
		// Further below the match than a turn goes, but still the tracked face and still
		// mid-movement the requested way: a nod tips the face away from the enrolled
		// prints. These frames feed the outward half of the movement, inside the
		// interruption grace only. They can never complete it, since completion is the
		// return to the starting pose, where the face has to match again, and they never
		// count toward the match hold. A low score at rest is still a different person.
		let isTrackedFaceMoving =
			result.comparedIdentity && result.failure == nil
			&& result.score >= watcher.store.embedder.matchThreshold - LockWatcher.movementExcursionScoreDrop
			&& trackedContinuity == true
		if isTrackedFaceMoving, let challenge, challengeGate.isPresented, !challengeGate.isVerified,
			challenge.isMovingAsAsked(sample.pose), ridesOutInterruption("movement excursion")
		{
			guard challengeGate.admits(frameID: sampleFrameID, capturedAt: sampleCapturedAt, now: .now) else {
				return .nextTick
			}
			telemetry.logMovementProgress(kind: "excursion", challenge: challenge, score: result.score)
			_ = consumeChallengeSample(sample, challenge: challenge, gaze: nil, resetHoldsOnInvalidation: false)
			return .nextTick
		}
		matchingHold.reset()
		if challengeGate.isPresented, let challenge {
			telemetry.recordMovementFailure(challenge: challenge, result: result, sample: sample)
		}
		resetMovementGuidance(reason: "identity mismatch")

		// Long enough looking at a face that is not yours to call it a rejection.
		// Comfortably longer than the match has to hold, or a real face would be
		// turned away before it had the chance to succeed.
		if rejectionHold.consume(capturedAt: sampleCapturedAt, required: .seconds(LockWatcher.rejectAfter)) {
			telemetry.recordUnknownFace(photo: sample.pixelBuffer, score: result.score)
			resetForNextAttempt()
		}
		return .nextTick
	}
}
