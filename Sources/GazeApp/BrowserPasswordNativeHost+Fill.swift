import Darwin
import Foundation
import GazeCamera
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

extension BrowserPasswordNativeHost {
	internal struct ValidatedVerifyTarget {
		let origin: String
		let requestHost: String
		let accountID: UUID
		let resolvedHost: String
	}

	internal static func verifyAccountWithFace(
		request: BrowserPasswordRequest,
		browser: AppFillTargets.Browser,
		requiresTOTP: Bool,
		actionForRelated: (Bool) -> String,
		onApproved: @MainActor (WebsitePasswordStore, WebsitePasswordAccount, String, String) throws -> Void
	) async throws {
		let target = try validatedVerifyTarget(request: request)
		let (vault, account, profile) = try resolveAccountForVerify(target: target, requiresTOTP: requiresTOTP)

		let enrollment = FaceEnrollmentStore()
		let lockout = LockoutManager()
		if let failure = readinessFailure(from: readinessSnapshot(enrollment: enrollment, lockout: lockout).snapshot) {
			throw failure
		}
		guard let assignedFace = enrollment.faces.first(where: { $0.id == profile.face.id && $0.isEnabled }) else {
			throw BrowserHostFailure(
				error: "The face assigned to this account was removed or disabled. Reassign a face in Gaze Settings.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websitePasswords
			)
		}
		_ = try CameraDevice.trusted(pinnedID: assignedFace.cameraID)
		_ = try CameraDevice.trusted(pinnedID: profile.face.cameraID)

		let registrationMonitor = RegistrationMonitor(browser: browser)
		let isRelated = target.resolvedHost != target.requestHost
		let rows: [(label: String, value: String)] =
			isRelated
			? [("Account", account.username), ("Saved for", target.resolvedHost)]
			: [("Account", account.username)]
		let details = FaceApprovalCheck.Details(
			name: target.requestHost,
			action: actionForRelated(isRelated),
			rows: rows
		)

		var releaseError: (any Error)?
		var outcome: FaceApprovalCheck.Outcome = .unavailable
		try await withBrowserFillLock {
			let check = FaceApprovalCheck(store: enrollment, lockout: lockout)
			outcome = await check.run(
				subject: target.requestHost,
				details: details,
				verificationFace: profile.face,
				isStillWanted: { registrationMonitor.isCurrent() },
				onApproved: {
					guard registrationMonitor.isCurrent(forceRegistrationCheck: true) else { return false }
					do {
						try onApproved(vault, account, target.origin, target.resolvedHost)
						return true
					} catch {
						releaseError = error
						return false
					}
				})
		}

		let postFailure: BrowserHostFailure?
		if outcome == .unavailable {
			postFailure = readinessFailure(from: readinessSnapshot(enrollment: enrollment, lockout: lockout).snapshot)
		} else {
			if outcome == .failed { _ = lockout.refreshAndMayAttempt() }
			postFailure = nil
		}
		try resolveVerificationOutcome(
			outcome,
			releaseError: releaseError,
			isStillCurrent: registrationMonitor.isCurrent(forceRegistrationCheck: true),
			isRegistered: BrowserPasswordConnection.isRegistered(browser),
			isLockedOut: lockout.isLockedOut,
			browserTitle: browser.title,
			readinessFailure: postFailure
		)
	}

	private static func validatedVerifyTarget(request: BrowserPasswordRequest) throws -> ValidatedVerifyTarget {
		guard let origin = request.origin, let requestHost = request.exactHost else {
			throw BrowserHostFailure(
				error: "Gaze can verify credentials only on valid HTTPS websites.",
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		}
		guard let accountID = request.accountID else {
			throw BrowserHostFailure(
				error: "Choose an account before verifying your face.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		guard
			let resolvedHost = BrowserPasswordRequest.validateTargetHost(
				request.targetHost, forRequestHost: requestHost)
		else {
			throw BrowserHostFailure(
				error: "The selected account is not valid for \(requestHost).",
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		}
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before using Gaze in the browser.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		return ValidatedVerifyTarget(
			origin: origin,
			requestHost: requestHost,
			accountID: accountID,
			resolvedHost: resolvedHost
		)
	}

	private static func resolveAccountForVerify(
		target: ValidatedVerifyTarget,
		requiresTOTP: Bool
	) throws -> (WebsitePasswordStore, WebsitePasswordAccount, PasskeyProfile) {
		let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
		let activeCandidates = try vault.candidates(matchingHost: target.resolvedHost, includeRelated: false)
		let account: WebsitePasswordAccount
		if let matched = activeCandidates.first(where: { $0.account.id == target.accountID }) {
			account = matched.account
		} else if try vault.list().contains(where: {
			$0.account.id == target.accountID && $0.account.host == target.resolvedHost && !$0.canFill
		}) {
			throw BrowserHostFailure(
				error: "The face assigned to this account was removed or disabled. Reassign a face in Gaze Settings.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websitePasswords
			)
		} else {
			throw BrowserHostFailure(
				error: "No active matching account is saved for \(target.resolvedHost) in Gaze.",
				errorCode: .noMatchingAccount,
				settingsTarget: SettingsTargets.websitePasswords
			)
		}
		if requiresTOTP && !account.hasTOTP {
			throw BrowserHostFailure(
				error: "This account does not have a 2FA secret saved in Gaze.",
				errorCode: .validationFailed,
				settingsTarget: SettingsTargets.websitePasswords
			)
		}
		let profile = try vault.verifiedProfile(for: account, host: target.resolvedHost)
		return (vault, account, profile)
	}

	internal static func withBrowserFillLock(_ body: () async throws -> Void) async throws {
		let lockPath = FileManager.default.temporaryDirectory
			.appendingPathComponent("com.pearleseed.Gaze.browser-fill.lock").path
		let fd = open(lockPath, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, S_IRUSR | S_IWUSR)
		guard fd >= 0 else { throw PasskeyError.temporarilyUnavailable }
		defer { close(fd) }
		guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PasskeyError.temporarilyUnavailable }
		try await body()
	}
}
