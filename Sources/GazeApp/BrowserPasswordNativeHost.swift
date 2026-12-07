import AppKit
import Darwin
import Foundation
import GazeCamera
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

@MainActor
public enum BrowserPasswordNativeHost {
	public static func startIfRequested() -> Bool {
		guard let argument = CommandLine.arguments.dropFirst().first, argument.hasPrefix("chrome-extension:") else {
			return false
		}
		// Avoid crashing with SIGPIPE if Chrome closes the native messaging pipe mid-response.
		Darwin.signal(SIGPIPE, SIG_IGN)
		guard argument == BrowserPasswordConnection.extensionOrigin,
			let browser = AppFillTargets.signedBrowser(pid: getppid())
		else { return true }
		guard BrowserPasswordConnection.isRegistered(browser) else {
			try? reply(
				BrowserHostFailure(
					error: "Gaze is not connected to \(browser.title). Reconnect it in Gaze Settings.",
					errorCode: .hostUnregistered,
					settingsTarget: SettingsTargets.browserConnection
				))
			return true
		}

		let input = FileHandle.standardInput
		guard let length = BrowserPasswordMessage.length(input.readData(ofLength: 4)),
			let request = BrowserPasswordMessage.decode(input.readData(ofLength: length), length: length)
		else {
			try? reply(
				BrowserHostFailure(
					error: "Invalid browser request.",
					errorCode: .validationFailed,
					settingsTarget: nil
				))
			return true
		}
		if !requiresAppKitRunLoop(request.command) {
			respondHeadless(to: request, browser: browser)
			return true
		}
		let app = NSApplication.shared
		app.setActivationPolicy(.accessory)
		let job = Task { @MainActor in
			await respond(to: request, browser: browser)
			Darwin.exit(0)
		}
		// Chrome closes the pipe when the extension popup closes. Drain EOF and clear
		// the handler so DispatchSourceRead does not busy-spin while the scan winds down.
		input.readabilityHandler = { handle in
			if handle.availableData.isEmpty {
				handle.readabilityHandler = nil
				job.cancel()
			}
		}
		app.run()
		return true
	}

	private static func respond(to request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async {
		do {
			switch request.command {
			case .status, .list, .openSettings, .hostIndex, .lockEpoch, .lockRules:
				respondHeadless(to: request, browser: browser)
			case .fill:
				try await handleFill(request: request, browser: browser)
			case .totp:
				try await handleTOTP(request: request, browser: browser)
			case .save:
				try await handleSave(request: request, browser: browser)
			case .mutateLockRule:
				try await handleMutateLockRule(request: request, browser: browser)
			case .unlockSite:
				try await handleUnlockSite(request: request, browser: browser)
			}
		} catch {
			try? reply(mapFailure(error))
		}
	}

	private static func handleStatus(browser: AppFillTargets.Browser) throws {
		let enrollment = FaceEnrollmentStore()
		let lockout = LockoutManager()
		let lockStore = WebsiteLockStore()
		let (snapshot, enrolledSummaries) = readinessSnapshot(enrollment: enrollment, lockout: lockout)
		let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

		try reply(
			makeStatusResponse(
				browserTitle: browser.title,
				appVersion: appVersion,
				snapshot: snapshot,
				enrolledFaces: enrolledSummaries,
				websiteLockEnabled: lockStore.isEnabled,
				lockedSiteCount: lockStore.rules.count,
				lockEpoch: lockStore.lockEpoch
			))
	}

	nonisolated static func makeStatusResponse(
		browserTitle: String,
		appVersion: String,
		snapshot: ReadinessSnapshot,
		enrolledFaces: [BrowserEnrolledFaceSummary],
		websiteLockEnabled: Bool,
		lockedSiteCount: Int,
		lockEpoch: String?
	) -> BrowserStatusResponse {
		let issue = readinessFailure(from: snapshot)
		return BrowserStatusResponse(
			protocolVersion: 2,
			ready: issue == nil,
			readinessIssue: issue?.error,
			readinessTarget: issue?.settingsTarget,
			appVersion: appVersion,
			browserTitle: browserTitle,
			isPaused: snapshot.isPaused,
			isLockedOut: snapshot.isLockedOut,
			cameraAuthorized: snapshot.cameraAuthorized,
			enrolledFaces: enrolledFaces,
			websiteLockEnabled: websiteLockEnabled,
			lockedSiteCount: lockedSiteCount,
			lockEpoch: lockEpoch
		)
	}

	private static func handleList(request: BrowserPasswordRequest) throws {
		guard let origin = request.origin, let host = request.exactHost else {
			throw BrowserHostFailure(
				error: "Gaze can only access passwords on valid HTTPS websites.",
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
		let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
		let matches = try vault.candidates(matchingHost: host, includeRelated: request.includeRelated)
		let enrollment = FaceEnrollmentStore()
		let faceNames = faceNamesByID(from: enrollment)
		let summaries = matches.prefix(100).map { match in
			BrowserAccountSummary(
				account: match.account,
				faceName: faceNames[match.account.faceID] ?? "Enrolled Face",
				matchKind: match.matchKind
			)
		}
		let lockStore = WebsiteLockStore()
		let siteLock = listSiteLockSummary(forHost: host, store: lockStore, faceNames: faceNames)
		try reply(BrowserListResponse(origin: origin, accounts: summaries, siteLock: siteLock))
	}

	private static func handleFill(request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async throws {
		try await verifyAccountWithFace(
			request: request,
			browser: browser,
			requiresTOTP: false,
			actionForRelated: { $0 ? "Fill related-site password" : "Fill website password" },
			onApproved: { vault, account, origin, resolvedHost in
				let credential = try vault.credential(afterVerifying: account, host: resolvedHost)
				let totpPayload: BrowserTOTPCodePayload?
				if account.hasTOTP {
					guard let totp = try vault.totpCode(afterVerifying: account, host: resolvedHost) else {
						throw WebsitePasswordError.changed
					}
					totpPayload = BrowserTOTPCodePayload(totp)
				} else {
					totpPayload = nil
				}
				try reply(
					BrowserFilledResponse(
						origin: origin,
						username: credential.user,
						password: credential.password,
						totp: totpPayload
					))
			})
	}

	private static func handleTOTP(request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async throws {
		try await verifyAccountWithFace(
			request: request,
			browser: browser,
			requiresTOTP: true,
			actionForRelated: { _ in "Fill 2FA verification code" },
			onApproved: { vault, account, origin, resolvedHost in
				guard let totp = try vault.totpCode(afterVerifying: account, host: resolvedHost) else {
					throw WebsitePasswordError.changed
				}
				try reply(BrowserTOTPResponse(origin: origin, totp: totp))
			})
	}

	private static func handleSave(request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async throws {
		guard let host = request.exactHost else {
			throw BrowserHostFailure(
				error: "Gaze can save credentials only for HTTPS websites.",
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		}
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before saving a website password.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		let username = (request.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
		guard let faceID = request.faceID else {
			throw BrowserHostFailure(
				error: "Choose an enrolled face for this website password.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		_ = try validatedBuiltInFace(id: faceID)

		let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
		let listings = try vault.list()
		let previous = try resolvedAccountToReplace(
			request: request, host: host, username: username, listings: listings)
		let totpUpdate = try validatedSaveTOTPUpdate(request: request)

		let ownerApproved = await BiometricGate.require(.saveWebsitePassword, keepAccessoryPolicy: true)
		try validateOwnerApproval(approved: ownerApproved, isCancelled: Task.isCancelled)
		try ensureSessionAndRegisteredBrowser(
			browser,
			lockedMessage: "Unlock your Mac before saving a website password."
		)

		// Re-read FaceEnrollmentStore and re-verify camera trust after awaiting Touch ID
		// so a face disabled or removed mid-prompt cannot be re-enrolled into storage.
		let freshFace = try validatedBuiltInFace(id: faceID)
		try vault.save(
			website: host,
			username: username,
			password: request.password,
			totp: totpUpdate,
			face: freshFace,
			replacing: previous
		)

		guard
			let saved = try vault.list().first(where: {
				$0.account.host == host && $0.account.username == username
			})?.account
		else {
			throw WebsitePasswordError.changed
		}
		try reply(
			BrowserSaveResponse(
				saved: true,
				account: BrowserAccountSummary(account: saved, faceName: freshFace.name, matchKind: .exact)
			))
	}

	private static func resolvedAccountToReplace(
		request: BrowserPasswordRequest,
		host: String,
		username: String,
		listings: [WebsitePasswordStore.Listing]
	) throws -> WebsitePasswordAccount? {
		let previous: WebsitePasswordAccount?
		if let replaceID = request.replaceAccountID {
			guard
				let matched = listings.first(where: { $0.account.id == replaceID && $0.account.host == host })?.account
			else {
				throw BrowserHostFailure(
					error: "The account you tried to update is no longer available for \(host).",
					errorCode: .noMatchingAccount,
					settingsTarget: SettingsTargets.websitePasswords
				)
			}
			previous = matched
		} else {
			previous = nil
		}
		if let previous {
			if request.password?.isEmpty != false && (previous.host != host || previous.username != username) {
				throw WebsitePasswordError.missingPassword
			}
		} else if request.password?.isEmpty != false {
			throw WebsitePasswordError.missingPassword
		}
		if listings.contains(where: {
			$0.account.id != previous?.id && $0.account.host == host && $0.account.username == username
		}) {
			throw WebsitePasswordError.duplicate
		}
		return previous
	}

	private static func validatedSaveTOTPUpdate(request: BrowserPasswordRequest) throws -> TOTPUpdate {
		let trimmedTOTP = request.totpSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
		let hasRawTOTP = trimmedTOTP.map { !$0.isEmpty } ?? false
		if request.clearTOTP && hasRawTOTP {
			throw BrowserHostFailure(
				error: "Cannot both clear and set a 2FA secret in the same request.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		if request.clearTOTP {
			return .clear
		}
		if let trimmedTOTP, !trimmedTOTP.isEmpty {
			_ = try TOTPConfiguration.parse(trimmedTOTP)
			return .set(trimmedTOTP)
		}
		return .keep
	}

	private static func validatedBuiltInFace(id: UUID) throws -> FaceEnrollment {
		let enrollment = FaceEnrollmentStore()
		guard !enrollment.isCorrupted else {
			throw BrowserHostFailure(
				error: "Gaze could not read your enrolled faces. Re-enroll in Gaze Settings.",
				errorCode: .internalError,
				settingsTarget: SettingsTargets.face
			)
		}
		let enabledFaces = enrollment.faces.filter(\.isEnabled)
		guard !enabledFaces.isEmpty else {
			throw BrowserHostFailure(
				error: "Enroll or enable a face in Gaze Settings before saving a website password.",
				errorCode: .noEnrolledFace,
				settingsTarget: SettingsTargets.face
			)
		}
		guard let face = enabledFaces.first(where: { $0.id == id }) else {
			throw BrowserHostFailure(
				error: "The selected face is no longer enabled. Choose another face in Gaze Settings.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.face
			)
		}
		_ = try CameraDevice.trusted(pinnedID: face.cameraID)
		return face
	}

	nonisolated static func validateOwnerApproval(approved: Bool, isCancelled: Bool) throws {
		guard !isCancelled else { throw CancellationError() }
		guard approved else {
			throw BrowserHostFailure(
				error: "Owner verification was cancelled.",
				errorCode: .ownerAuthCancelled,
				settingsTarget: nil
			)
		}
	}

	private static func handleOpenSettings(request: BrowserPasswordRequest) throws {
		guard let pane = request.pane,
			let section = request.section,
			let url = SettingsURLAction.url(pane: pane, section: section)
		else {
			throw BrowserHostFailure(
				error: "Unsupported Gaze Settings destination.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		guard NSWorkspace.shared.open(url) else {
			throw BrowserHostFailure(
				error: "Gaze could not open Settings.",
				errorCode: .internalError,
				settingsTarget: nil
			)
		}
		try reply(BrowserOpenSettingsResponse(opened: true))
	}

	private static func handleHostIndex() throws {
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before using Gaze in the browser.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
		let hosts = try vault.list().filter(\.canFill).map(\.account.host)
		try reply(BrowserHostIndexBuilder.build(hosts: hosts))
	}

	// Reads only UserDefaults via WebsiteLockStore; must never touch FaceEnrollmentStore or SecureVault.
	private static func handleLockEpoch() throws {
		try reply(lockEpochResponse(from: WebsiteLockStore()))
	}

	private static func handleLockRules() throws {
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before reading Website Lock rules.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		let lockStore = WebsiteLockStore()
		let enrollment = FaceEnrollmentStore()
		try reply(lockRulesResponse(from: lockStore, faceNames: faceNamesByID(from: enrollment)))
	}

	internal static func reply(_ body: some Encodable) throws {
		try FileHandle.standardOutput.write(contentsOf: BrowserPasswordMessage.frame(body))
	}
}

extension BrowserPasswordNativeHost {
	nonisolated static func requiresAppKitRunLoop(_ command: BrowserPasswordRequest.Command) -> Bool {
		switch command {
		case .status, .list, .openSettings, .hostIndex, .lockEpoch, .lockRules:
			false
		case .fill, .totp, .save, .mutateLockRule, .unlockSite:
			true
		}
	}

	static func respondHeadless(to request: BrowserPasswordRequest, browser: AppFillTargets.Browser) {
		do {
			switch request.command {
			case .status:
				try handleStatus(browser: browser)
			case .list:
				try handleList(request: request)
			case .openSettings:
				try handleOpenSettings(request: request)
			case .hostIndex:
				try handleHostIndex()
			case .lockEpoch:
				try handleLockEpoch()
			case .lockRules:
				try handleLockRules()
			case .fill, .totp, .save, .mutateLockRule, .unlockSite:
				return
			}
		} catch {
			try? reply(mapFailure(error))
		}
	}

	internal final class RegistrationMonitor {
		private let browserPID: pid_t
		private let minimumCheckInterval: Duration
		private let now: () -> ContinuousClock.Instant
		private let checkRegistration: () -> Bool
		private var lastCheckInstant: ContinuousClock.Instant?
		private var lastRegistered = false

		convenience init(browser: AppFillTargets.Browser, browserPID: pid_t = getppid()) {
			self.init(
				browserPID: browserPID,
				minimumCheckInterval: .seconds(1),
				now: { ContinuousClock.now },
				checkRegistration: { BrowserPasswordConnection.isRegistered(browser) }
			)
		}

		init(
			browserPID: pid_t,
			minimumCheckInterval: Duration = .seconds(1),
			now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
			checkRegistration: @escaping () -> Bool
		) {
			self.browserPID = browserPID
			self.minimumCheckInterval = minimumCheckInterval
			self.now = now
			self.checkRegistration = checkRegistration
		}

		func isCurrent(forceRegistrationCheck: Bool = false) -> Bool {
			guard !Task.isCancelled, getppid() == browserPID else { return false }
			let currentTime = now()
			let shouldCheck =
				forceRegistrationCheck
				|| lastCheckInstant.map { $0.duration(to: currentTime) >= minimumCheckInterval } ?? true
			if shouldCheck {
				lastRegistered = checkRegistration()
				lastCheckInstant = currentTime
			}
			return lastRegistered
		}
	}
}
