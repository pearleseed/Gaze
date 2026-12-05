import AppKit
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

/// One face check for approving something while the Mac is unlocked: an admin
/// prompt, `sudo`, a Shortcut. Shared so every one of them has the same rules.
///
/// The rules, in order: an enrolled face held for two seconds, anti-spoof, then a
/// nod. The nod is the consent, not just liveness: the panel names what is being
/// approved while it asks for it, so looking at the screen is never enough on its
/// own. Something that pops up a request while you happen to be in front of the
/// camera still needs you to read it and nod.
///
/// The check is shown in the notch panel, the same one as the lock screen.
@MainActor
package final class FaceApprovalCheck {
	package enum Outcome: Equatable, Sendable {
		case approved
		/// Nothing was checked: Gaze isn't set up for it, it's paused, or it's locked out.
		case unavailable
		/// The request went away or the user stopped it. Not counted as a failure.
		case cancelled
		/// Ran out of time without a matching face and a nod. Counts toward lockout.
		case failed
	}

	package struct ApprovalContext: Equatable, Sendable {
		package let allowedFaces: [FaceEnrollment]
		package let pinnedCameraID: String
		package let usedBuiltInFallback: Bool

		package static func == (lhs: ApprovalContext, rhs: ApprovalContext) -> Bool {
			lhs.allowedFaces.map(\.id) == rhs.allowedFaces.map(\.id)
				&& lhs.allowedFaces.map(\.cameraID) == rhs.allowedFaces.map(\.cameraID)
				&& lhs.pinnedCameraID == rhs.pinnedCameraID
				&& lhs.usedBuiltInFallback == rhs.usedBuiltInFallback
		}
	}

	private let store: FaceEnrollmentStore
	private let lockout: LockoutManager
	/// Kept here so its fold-away animation can finish after `run` returns.
	private var panel: NotchCapsuleController?
	private var busy = false
	private var detailsPanel: ApprovalDetailsPanel?
	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "FaceApproval")

	/// What the person is consenting to, shown in full beside the notch while the
	/// check runs. The notch headline has room for one short line; this does not.
	package typealias Details = ApprovalDetails

	package init(store: FaceEnrollmentStore, lockout: LockoutManager) {
		self.store = store
		self.lockout = lockout
	}

	package var isBusy: Bool { busy }

	/// Whether a check could run now, without starting one.
	package var isReady: Bool {
		!busy && store.isEnrolled && !store.isCorrupted && UnlockGuard.embedderBlocker() == nil
			&& store.pinnedCameraID?.isEmpty == false && lockout.refreshAndMayAttempt()
			&& !Preferences.shared.isPaused && SpoofDetector.isAvailable
			&& AutofillConsoleSession.current() != nil
	}

	/// Resolves the eligible faces and trusted camera for a face approval check.
	package nonisolated static func resolveApprovalContext(
		enabled: [FaceEnrollment],
		verificationFace: FaceEnrollment? = nil,
		allowedFaceIDs: Set<UUID>? = nil,
		pinnedCameraID: String?,
		allowWhilePaused: Bool = false,
		isPaused: Bool,
		isLockedOut: Bool,
		recordsGlobalLockout: Bool = true,
		resolveBuiltInCameraID: () -> String? = { try? CameraDevice.trusted(pinnedID: nil).uniqueID }
	) -> ApprovalContext? {
		guard allowWhilePaused || !isPaused else { return nil }
		guard !recordsGlobalLockout || !isLockedOut else { return nil }

		if let verificationFace {
			guard enabled.contains(where: { $0.id == verificationFace.id && $0.cameraID == verificationFace.cameraID }),
				!verificationFace.cameraID.isEmpty else { return nil }
			if let allowedFaceIDs, !allowedFaceIDs.contains(verificationFace.id) { return nil }
			return ApprovalContext(
				allowedFaces: [verificationFace],
				pinnedCameraID: verificationFace.cameraID,
				usedBuiltInFallback: false
			)
		}

		let allowed = allowedFaceIDs.map { ids in enabled.filter { ids.contains($0.id) } } ?? enabled
		guard !allowed.isEmpty else { return nil }

		if let pinnedCameraID, !pinnedCameraID.isEmpty {
			return ApprovalContext(
				allowedFaces: allowed,
				pinnedCameraID: pinnedCameraID,
				usedBuiltInFallback: false
			)
		}
		if let sharedCamera = allowed.first?.cameraID,
			!sharedCamera.isEmpty,
			allowed.allSatisfy({ $0.cameraID == sharedCamera }) {
			return ApprovalContext(
				allowedFaces: allowed,
				pinnedCameraID: sharedCamera,
				usedBuiltInFallback: false
			)
		}
		if let builtInCamera = resolveBuiltInCameraID(), !builtInCamera.isEmpty {
			return ApprovalContext(
				allowedFaces: allowed,
				pinnedCameraID: builtInCamera,
				usedBuiltInFallback: true
			)
		}
		return nil
	}

	package func recordFailureIfNeeded(recordsGlobalLockout: Bool) {
		guard recordsGlobalLockout else { return }
		lockout.recordFailure()
	}

	package func recordSuccessIfNeeded(recordsGlobalLockout: Bool) {
		guard recordsGlobalLockout else { return }
		lockout.recordSuccess()
	}

	/// Runs the check.
	///
	/// - Parameters:
	///   - subject: what is being approved, as the user should read it, e.g.
	///     "Installer wants to make changes". Shown in the panel with the nod prompt.
	///   - details: shown in full in a panel under the notch while the check runs,
	///     with a Don't Allow button. Dismissing it ends the check as cancelled.
	///   - isStillWanted: polled about twice a second; return false when the request
	///     went away (prompt closed, process exited) and the check stops as cancelled.
	///   - onApproved: runs once, while the panel still shows the check, after the
	///     face and nod passed. Return false if acting on it failed; the panel then
	///     closes without a tick.
	package func run(subject: String, details: Details? = nil, verificationFace: FaceEnrollment? = nil,
		isStillWanted: @escaping @MainActor () -> Bool,
		onApproved: @MainActor () async -> Bool) async -> Outcome {
		await run(
			subject: subject,
			details: details,
			verificationFace: verificationFace,
			allowedFaceIDs: nil,
			allowWhilePaused: false,
			recordsGlobalLockout: true,
			isStillWanted: isStillWanted,
			onApprovedFace: { _ in await onApproved() }
		)
	}

	/// Runs the check with optional policy overrides (such as Website Lock) and passes the matched face to `onApprovedFace`.
	package func run(
		subject: String,
		details: Details? = nil,
		verificationFace: FaceEnrollment? = nil,
		allowedFaceIDs: Set<UUID>? = nil,
		allowWhilePaused: Bool = false,
		recordsGlobalLockout: Bool = true,
		isStillWanted: @escaping @MainActor () -> Bool,
		onApprovedFace: @MainActor (FaceEnrollment) async -> Bool
	) async -> Outcome {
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
		else { return .unavailable }
		guard isStillWanted(), !Task.isCancelled else { return .cancelled }

		let allowed = context.allowedFaces
		let pinnedCamera = context.pinnedCameraID
		let embedder: any FaceEmbedder
		if let verificationFace {
			guard let strict = Embedders.best() as? CoreMLEmbedder,
				strict.identifier == verificationFace.embedder,
				(try? CameraDevice.trusted(pinnedID: pinnedCamera)) != nil
			else { return .unavailable }
			embedder = strict
		} else {
			embedder = store.embedder
		}
		let spoof = SpoofDetector.shared
		let detector = AntiSpoofGate(spoof: spoof)
		guard detector.isActive else { return .unavailable }
		let session = AutofillSessionLease()
		guard session.isValid else { return .unavailable }
		busy = true
		defer { busy = false; session.invalidate() }

		let faceIDs = enabled.map(\.id)
		let initialStorePinnedCamera = store.pinnedCameraID
		let allowExternalDevices: Bool? = (verificationFace != nil || context.usedBuiltInFallback) ? false : nil
		let camera = CameraController(
			allowsBystanders: verificationFace == nil ? nil : false,
			allowExternalDevices: allowExternalDevices
		)
		let panel = self.panel ?? NotchCapsuleController(usesLockScreenSpace: false)
		self.panel = panel
		var finished = false
		var dismissed = false
		if let details {
			let sheet = detailsPanel ?? ApprovalDetailsPanel()
			detailsPanel = sheet
			sheet.show(details, onDismiss: { dismissed = true })
		}
		let sheet = detailsPanel
		session.onInvalidation = { camera.stop(); panel.hide(); sheet?.hide() }
		defer { session.onInvalidation = nil; camera.stop(); sheet?.hide(); if !finished { panel.hide() } }

		var lastWantedCheck = ContinuousClock.now
		var wanted = true
		func contextIsCurrent() -> Bool {
			!dismissed && !Task.isCancelled && !store.isCorrupted
				&& (allowWhilePaused || !Preferences.shared.isPaused)
				&& store.faces.filter(\.isEnabled).map(\.id) == faceIDs
				&& store.pinnedCameraID == initialStorePinnedCamera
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
		guard current() else { return .cancelled }
		panel.show(phase: .scanning)
		Self.logger.notice("Face approval started.")
		let embedderWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { embedder.warmUp() }
		}
		let spoofWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { spoof?.warmUp() }
		}
		defer { embedderWarmUp.cancel(); spoofWarmUp.cancel() }
		await camera.start(pinnedDeviceID: pinnedCamera)
		guard current(), camera.state == .running, camera.boundDeviceID == pinnedCamera else {
			Self.logger.notice("Face approval stopped before scanning: camera=\(String(describing: camera.state), privacy: .public)")
			return .cancelled
		}

		let evaluator = UnlockFrameEvaluator(embedder: embedder, faces: allowed, antiSpoof: detector)
		// Always a nod: it reads as "yes", and it is the one movement nobody makes by
		// accident while reading something else on screen.
		let challenge = LivenessChallenge(action: .nod, allowsLook: false)
		// Exactly one movement, whatever the lock-screen setting: the nod is consent.
		var gate = UnlockChallengeGate(requiredActions: 1)
		var frames = RecognitionFrameGate()
		var hold = RecognitionMatchHold()
		var lastContinuity: UInt64?
		let deadline = ContinuousClock.now.advanced(by: .seconds(30))
		var returning = false
		let consentPrompt = "Nod to approve: \(subject)"
		func restart() {
			hold.reset(); challenge.reset(); gate.reset()
			if returning || gate.isPresented { panel.update(phase: .scanning) }
			returning = false
		}
		while ContinuousClock.now < deadline {
			_ = await camera.waitForNextFrame(after: frames.lastExaminedFrameID,
				timeout: min(ContinuousClock.now.duration(to: deadline), .milliseconds(150)))
			guard current(whileScanning: true), camera.state == .running, camera.boundDeviceID == pinnedCamera else {
				Self.logger.notice("Face approval cancelled: the request went away or Gaze's state changed.")
				return .cancelled
			}
			guard ContinuousClock.now < deadline else { break }
			switch frames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: .now) {
			case .stalled:
				Self.logger.notice("Face approval stopped: the camera stopped sending frames.")
				return .cancelled
			case .waiting: continue
			case .fresh(let continuous): if !continuous { restart() }
			}
			guard !gate.expired(at: .now) else {
				Self.logger.notice("Face approval failed: no nod in time.")
				recordFailureIfNeeded(recordsGlobalLockout: recordsGlobalLockout)
				return .failed
			}
			guard let sample = camera.sample, FrameQuality.rejection(sample) == nil,
				let capturedAt = camera.lastFrameCapturedAt else { restart(); continue }
			let frameID = frames.lastExaminedFrameID
			let continuity = camera.evidenceContinuity.revision
			if lastContinuity != continuity { restart() }
			lastContinuity = continuity
			let result = await evaluator.evaluate(sample)
			guard current(whileScanning: true) else { return .cancelled }
			guard ContinuousClock.now < deadline else { break }
			guard camera.evidenceContinuity.permits(continuity, at: .now),
				capturedAt <= .now, capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge else { restart(); continue }
			// A frame the photo classifier doubts is skipped, not held against the hold.
			if case .suspect = result.spoofDecision { continue }
			guard result.permitsMatchHold(requiresAntiSpoof: true), let face = result.face else { restart(); continue }
			if hold.faceID != face.id { challenge.reset(); gate.reset() }
			let held = hold.consume(faceID: face.id, now: capturedAt, required: .seconds(2))
			if !gate.isPresented && !gate.isVerified { challenge.prepareBaseline(sample) }
			guard held || gate.isPresented else { continue }
			if !gate.isVerified {
				if !gate.isPresented {
					guard challenge.isBaselineReady else { continue }
					gate.present(at: .now, frameID: frameID)
					let hint = challenge.guidanceHint
					panel.update(phase: .challenge(prompt: consentPrompt,
						symbol: challenge.guidanceSymbol, hintX: hint.x, hintY: hint.y, pulses: hint.pulses))
					continue
				}
				guard gate.admits(frameID: frameID, capturedAt: capturedAt, now: .now) else { continue }
				let wasReturning = challenge.isReturningToRest
				let consumption = challenge.consume(sample)
				if consumption.poseSourceInvalidated { restart(); continue }
				if challenge.isReturningToRest && !wasReturning {
					returning = true
					let hint = challenge.guidanceHint
					panel.update(phase: .challenge(prompt: challenge.guidancePrompt,
						symbol: challenge.guidanceSymbol, hintX: hint.x, hintY: hint.y, pulses: hint.pulses,
						isReturningToRest: true))
				}
				guard challenge.isComplete else { continue }
				gate.completeAction()
				if !gate.isVerified { challenge.reset(); continue }
			}
			guard held, gate.isVerified, contextIsCurrent(),
				camera.state == .running, camera.boundDeviceID == pinnedCamera,
				camera.evidenceContinuity.permits(continuity, at: .now),
				capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge else {
				Self.logger.notice("Face approval cancelled: the last frame went stale.")
				return .cancelled
			}
			camera.stop()
			sheet?.hide()
			guard isStillWanted(), contextIsCurrent(),
				(!recordsGlobalLockout || lockout.refreshAndMayAttempt()),
				session.isValid, ContinuousClock.now < deadline,
				capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge,
				await onApprovedFace(face) else { return .cancelled }
			recordSuccessIfNeeded(recordsGlobalLockout: recordsGlobalLockout)
			finished = true
			panel.update(phase: .success)
			panel.hide(after: 0.9)
			Self.logger.notice("Face approval approved.")
			return .approved
		}
		Self.logger.notice("Face approval failed: timed out after 30 seconds.")
		recordFailureIfNeeded(recordsGlobalLockout: recordsGlobalLockout)
		return .failed
	}
}
