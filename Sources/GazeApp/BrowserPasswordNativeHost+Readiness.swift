import AVFoundation
import Foundation
import GazeCamera
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

extension BrowserPasswordNativeHost {
	internal enum SettingsTargets {
		static let face = SettingsDestinationTarget(pane: "face", section: "hero")
		static let permissions = SettingsDestinationTarget(pane: "security", section: "permissionsSection")
		static let websitePasswords = SettingsDestinationTarget(pane: "security", section: "websitePasswordsSection")
		static let browserConnection = SettingsDestinationTarget(pane: "security", section: "browserConnectionSection")
		static let websiteLock = SettingsDestinationTarget(pane: "apps", section: "websiteLockSection")
	}

	struct ReadinessSnapshot: Sendable {
		let hasConsoleSession: Bool
		let enrollmentCorrupted: Bool
		let isPaused: Bool
		let isLockedOut: Bool
		let cameraAuthorized: Bool
		let hasBuiltInCamera: Bool
		let hasEnabledFaces: Bool
		let hasBuiltInFace: Bool
		let hasConsistentPinnedCamera: Bool
		let modelsAvailable: Bool
	}

	struct WebsiteLockReadinessSnapshot: Sendable {
		let hasConsoleSession: Bool
		let enrollmentCorrupted: Bool
		let cameraAuthorized: Bool
		let hasEnabledFaces: Bool
		let hasAllowedActiveFace: Bool
		let hasTrustedCamera: Bool
		let modelsAvailable: Bool
	}

	nonisolated static func resolveVerificationOutcome(
		_ outcome: FaceApprovalCheck.Outcome,
		releaseError: (any Error)?,
		isStillCurrent: Bool,
		isRegistered: Bool,
		isLockedOut: Bool,
		browserTitle: String,
		readinessFailure: BrowserHostFailure?
	) throws {
		switch outcome {
		case .approved:
			return
		case .cancelled:
			if let releaseError, isStillCurrent {
				throw releaseError
			}
			if !isRegistered {
				throw BrowserHostFailure(
					error: "Gaze is not connected to \(browserTitle). Reconnect it in Gaze Settings.",
					errorCode: .hostUnregistered,
					settingsTarget: SettingsTargets.browserConnection
				)
			}
			throw BrowserHostFailure(
				error: "Face verification was cancelled.",
				errorCode: .cancelled,
				settingsTarget: nil
			)
		case .failed:
			if isLockedOut {
				throw BrowserHostFailure(
					error:
						"Face verification is locked out after too many failed attempts. Unlock your Mac with your password to continue.",
					errorCode: .lockedOut,
					settingsTarget: SettingsTargets.face
				)
			}
			throw BrowserHostFailure(
				error: "Gaze could not confirm your face in time. Try again.",
				errorCode: .cancelled,
				settingsTarget: nil
			)
		case .unavailable:
			if let readinessFailure {
				throw readinessFailure
			}
			throw BrowserHostFailure(
				error: "Face verification is temporarily unavailable. Try again.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
	}

	internal static func faceNamesByID(from enrollment: FaceEnrollmentStore) -> [UUID: String] {
		Dictionary(enrollment.faces.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
	}

	internal static func websiteLockReadinessSnapshot(
		enrollment: FaceEnrollmentStore,
		rule: WebsiteLockRule
	) -> WebsiteLockReadinessSnapshot {
		let enabledFaces = enrollment.faces.filter(\.isEnabled)
		let allowedIDs = rule.allowedFaceIDs.map(Set.init)
		let matchingFaces = allowedIDs.map { ids in enabledFaces.filter { ids.contains($0.id) } } ?? enabledFaces
		let approvalContext = FaceApprovalCheck.resolveApprovalContext(
			enabled: enabledFaces,
			verificationFace: nil,
			allowedFaceIDs: allowedIDs,
			pinnedCameraID: enrollment.pinnedCameraID,
			allowWhilePaused: true,
			isPaused: Preferences.shared.isPaused,
			isLockedOut: false,
			recordsGlobalLockout: false
		)
		let hasTrustedCamera: Bool
		if let approvalContext {
			if approvalContext.usedBuiltInFallback {
				hasTrustedCamera = true
			} else {
				hasTrustedCamera =
					(try? CameraDevice.trusted(
						pinnedID: approvalContext.pinnedCameraID,
						allowExternal: Preferences.shared.allowExternalCamera
					)) != nil
			}
		} else {
			hasTrustedCamera = false
		}
		return WebsiteLockReadinessSnapshot(
			hasConsoleSession: AutofillConsoleSession.current() != nil,
			enrollmentCorrupted: enrollment.isCorrupted,
			cameraAuthorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
			hasEnabledFaces: !enabledFaces.isEmpty,
			hasAllowedActiveFace: !matchingFaces.isEmpty,
			hasTrustedCamera: hasTrustedCamera,
			modelsAvailable: UnlockGuard.embedderBlocker() == nil && SpoofDetector.isAvailable
		)
	}

	nonisolated static func websiteLockReadinessFailure(
		from snapshot: WebsiteLockReadinessSnapshot
	) -> BrowserHostFailure? {
		if !snapshot.hasConsoleSession {
			return BrowserHostFailure(
				error: "Unlock your Mac before unlocking a protected website.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		if snapshot.enrollmentCorrupted {
			return BrowserHostFailure(
				error: "Gaze could not read your enrolled faces. Re-enroll in Gaze Settings.",
				errorCode: .internalError,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.cameraAuthorized {
			return BrowserHostFailure(
				error: "Camera access is required. Allow Camera in Gaze Settings.",
				errorCode: .cameraUnauthorized,
				settingsTarget: SettingsTargets.permissions
			)
		}
		if !snapshot.hasEnabledFaces {
			return BrowserHostFailure(
				error: "Enroll or enable a face in Gaze Settings, or unlock with Touch ID / Mac password.",
				errorCode: .noEnrolledFace,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.hasAllowedActiveFace {
			return BrowserHostFailure(
				error:
					"None of the faces allowed for this website are enabled. Update the rule in Gaze Settings or unlock with Touch ID / Mac password.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websiteLock
			)
		}
		if !snapshot.hasTrustedCamera {
			return BrowserHostFailure(
				error:
					"A trusted camera is unavailable for Website Lock. Check Camera settings or unlock with Touch ID / Mac password.",
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.modelsAvailable {
			return BrowserHostFailure(
				error: "Face recognition models are currently unavailable in Gaze.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		return nil
	}

	internal static func readinessSnapshot(
		enrollment: FaceEnrollmentStore,
		lockout: LockoutManager
	) -> (snapshot: ReadinessSnapshot, enrolledSummaries: [BrowserEnrolledFaceSummary]) {
		_ = lockout.refreshAndMayAttempt()
		let enabledFaces = enrollment.faces.filter(\.isEnabled)
		let enrolledSummaries = enabledFaces.map { face in
			BrowserEnrolledFaceSummary(
				id: face.id,
				name: face.name,
				builtInCamera: (try? CameraDevice.trusted(pinnedID: face.cameraID)) != nil
			)
		}
		let snapshot = ReadinessSnapshot(
			hasConsoleSession: AutofillConsoleSession.current() != nil,
			enrollmentCorrupted: enrollment.isCorrupted,
			isPaused: Preferences.shared.isPaused,
			isLockedOut: lockout.isLockedOut,
			cameraAuthorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
			hasBuiltInCamera: CameraDevice.builtIn() != nil,
			hasEnabledFaces: !enabledFaces.isEmpty,
			hasBuiltInFace: enrolledSummaries.contains(where: \.builtInCamera),
			hasConsistentPinnedCamera: enrollment.pinnedCameraID?.isEmpty == false,
			modelsAvailable: UnlockGuard.embedderBlocker() == nil && SpoofDetector.isAvailable
		)
		return (snapshot, enrolledSummaries)
	}

	nonisolated static func readinessFailure(from snapshot: ReadinessSnapshot) -> BrowserHostFailure? {
		if !snapshot.hasConsoleSession {
			return BrowserHostFailure(
				error: "Unlock your Mac before using Gaze in the browser.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		if snapshot.enrollmentCorrupted {
			return BrowserHostFailure(
				error: "Gaze could not read your enrolled faces. Re-enroll in Gaze Settings.",
				errorCode: .internalError,
				settingsTarget: SettingsTargets.face
			)
		}
		if snapshot.isPaused {
			return BrowserHostFailure(
				error: "Gaze is paused. Resume Gaze in Settings to verify your face.",
				errorCode: .gazePaused,
				settingsTarget: SettingsTargets.face
			)
		}
		if snapshot.isLockedOut {
			return BrowserHostFailure(
				error: "Face verification is locked out. Unlock your Mac with your password to continue.",
				errorCode: .lockedOut,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.cameraAuthorized {
			return BrowserHostFailure(
				error: "Camera access is required. Allow Camera in Gaze Settings.",
				errorCode: .cameraUnauthorized,
				settingsTarget: SettingsTargets.permissions
			)
		}
		if !snapshot.hasEnabledFaces {
			return BrowserHostFailure(
				error: "Enroll or enable a face in Gaze Settings to verify website passwords.",
				errorCode: .noEnrolledFace,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.hasBuiltInCamera {
			return BrowserHostFailure(
				error: "No built-in camera was found. Gaze requires your Mac’s built-in camera.",
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.hasBuiltInFace {
			return BrowserHostFailure(
				error: "Enroll or enable a face with your Mac’s built-in camera in Gaze Settings.",
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.hasConsistentPinnedCamera {
			return BrowserHostFailure(
				error: "All enrolled faces must use your Mac’s built-in camera to verify website credentials.",
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
		if !snapshot.modelsAvailable {
			return BrowserHostFailure(
				error: "Face recognition models are currently unavailable in Gaze.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		return nil
	}

	nonisolated static func mapFailure(_ error: any Error) -> BrowserHostFailure {
		if let failure = error as? BrowserHostFailure {
			return failure
		}
		if error is CancellationError {
			return BrowserHostFailure(
				error: "The request was cancelled.",
				errorCode: .cancelled,
				settingsTarget: nil
			)
		}
		if let totpError = error as? TOTPError {
			return BrowserHostFailure(
				error: totpError.localizedDescription,
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		if let trustFailure = error as? CameraDevice.TrustFailure {
			return BrowserHostFailure(
				error: trustFailure.description,
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
		if let passwordError = error as? WebsitePasswordError {
			return mapWebsitePasswordError(passwordError)
		}
		if let passkeyError = error as? PasskeyError {
			return mapPasskeyError(passkeyError)
		}
		return BrowserHostFailure(
			error: "Gaze could not complete the browser request.",
			errorCode: .internalError,
			settingsTarget: nil
		)
	}

	nonisolated private static func mapWebsitePasswordError(
		_ error: WebsitePasswordError
	) -> BrowserHostFailure {
		switch error {
		case .invalidWebsite, .unavailableWebsite:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		case .missingUsername, .missingPassword, .duplicate:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		case .noAccounts:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .noMatchingAccount,
				settingsTarget: SettingsTargets.websitePasswords
			)
		case .changed:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		case .faceUnavailable:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		}
	}

	nonisolated private static func mapPasskeyError(_ error: PasskeyError) -> BrowserHostFailure {
		switch error {
		case .temporarilyUnavailable:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		case .faceUnavailable:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .builtInCameraRequired,
				settingsTarget: SettingsTargets.face
			)
		case .faceFailed:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .cancelled,
				settingsTarget: nil
			)
		case .profileChanged:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websitePasswords
			)
		case .invalidRequest:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		case .credentialMissing, .noProfile:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .noMatchingAccount,
				settingsTarget: SettingsTargets.websitePasswords
			)
		case .unavailable, .keyUnavailable, .excluded, .keychain:
			return BrowserHostFailure(
				error: error.localizedDescription,
				errorCode: .internalError,
				settingsTarget: nil
			)
		}
	}
}
