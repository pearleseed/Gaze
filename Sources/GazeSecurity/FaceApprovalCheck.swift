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

	internal let store: FaceEnrollmentStore
	internal let lockout: LockoutManager
	/// Kept here so its fold-away animation can finish after `run` returns.
	internal var panel: NotchCapsuleController?
	internal var busy = false
	internal var detailsPanel: ApprovalDetailsPanel?
	internal static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "FaceApproval")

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
				!verificationFace.cameraID.isEmpty
			else { return nil }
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
			allowed.allSatisfy({ $0.cameraID == sharedCamera })
		{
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
	package func run(
		subject: String, details: Details? = nil, verificationFace: FaceEnrollment? = nil,
		isStillWanted: @escaping @MainActor () -> Bool,
		onApproved: @MainActor () async -> Bool
	) async -> Outcome {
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
		guard
			let setup = prepareApprovalSetup(
				verificationFace: verificationFace,
				allowedFaceIDs: allowedFaceIDs,
				allowWhilePaused: allowWhilePaused,
				recordsGlobalLockout: recordsGlobalLockout
			)
		else { return .unavailable }
		guard isStillWanted(), !Task.isCancelled else { return .cancelled }

		let session = AutofillSessionLease()
		guard session.isValid else { return .unavailable }
		busy = true
		defer {
			busy = false
			session.invalidate()
		}

		let camera = CameraController(
			allowsBystanders: verificationFace == nil ? nil : false,
			allowExternalDevices: setup.allowExternalDevices
		)
		let panel = self.panel ?? NotchCapsuleController(usesLockScreenSpace: false)
		self.panel = panel
		let sheet: ApprovalDetailsPanel?
		if details != nil {
			let created = detailsPanel ?? ApprovalDetailsPanel()
			detailsPanel = created
			sheet = created
		} else {
			sheet = detailsPanel
		}
		let state = ApprovalSessionState(
			setup: setup,
			session: session,
			camera: camera,
			panel: panel,
			sheet: sheet,
			allowWhilePaused: allowWhilePaused,
			recordsGlobalLockout: recordsGlobalLockout,
			isStillWanted: isStillWanted,
			store: store,
			lockout: lockout
		)
		if let details, let sheet {
			sheet.show(details, onDismiss: { state.dismissed = true })
		}
		session.onInvalidation = {
			camera.stop()
			panel.hide()
			sheet?.hide()
		}
		defer {
			session.onInvalidation = nil
			camera.stop()
			sheet?.hide()
			if !state.finished { panel.hide() }
		}

		guard state.current() else { return .cancelled }
		panel.show(phase: .scanning)
		Self.logger.notice("Face approval started.")
		let embedder = setup.embedder
		let spoof = setup.spoof
		let embedderWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { embedder.warmUp() }
		}
		let spoofWarmUp = Task.detached(priority: .userInitiated) {
			if !Task.isCancelled { spoof?.warmUp() }
		}
		defer {
			embedderWarmUp.cancel()
			spoofWarmUp.cancel()
		}
		await camera.start(pinnedDeviceID: setup.pinnedCameraID)
		guard state.current(), camera.state == .running, camera.boundDeviceID == setup.pinnedCameraID else {
			Self.logger.notice(
				"Face approval stopped before scanning: camera=\(String(describing: camera.state), privacy: .public)")
			return .cancelled
		}
		return await runApprovalScanLoop(state: state, subject: subject, onApprovedFace: onApprovedFace)
	}
}
