import AppKit
import AVFoundation
import Darwin
import Foundation
import GazeCamera
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

struct BrowserConnectionHealth: Equatable, Sendable {
	let extensionPresent: Bool
	let installedBrowsers: [AppFillTargets.Browser]
	let registeredBrowsers: [AppFillTargets.Browser]
	let hasBuiltInFace: Bool
	let cameraAuthorized: Bool
	let isPaused: Bool
	let isLockedOut: Bool

	var isReady: Bool {
		extensionPresent && !registeredBrowsers.isEmpty && hasBuiltInFace && cameraAuthorized && !isPaused && !isLockedOut
	}
}

struct BrowserPasswordConnection {
	static let extensionID = "hoheimnlobcbodibboojfkingiloblmf"
	static let extensionOrigin = "chrome-extension://\(extensionID)/"
	static let hostName = "com.pearleseed.gaze"
	static var extensionFolder: URL? { Bundle.main.url(forResource: "BrowserExtension", withExtension: nil) }

	private struct Manifest: Codable {
		let name: String
		let description: String
		let path: String
		let type: String
		let allowed_origins: [String]
	}

	static func register(_ browser: AppFillTargets.Browser) throws {
		guard let executable = Bundle.main.executableURL, extensionFolder != nil,
			FileManager.default.isExecutableFile(atPath: executable.path) else { throw Error.missingBundle }
		let destination = manifestURL(for: browser)
		let manifest = Manifest(name: hostName, description: "Gaze Password Fill", path: executable.path,
			type: "stdio", allowed_origins: [extensionOrigin])
		try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
		try JSONEncoder().encode(manifest).write(to: destination, options: .atomic)
	}

	static func unregister(_ browser: AppFillTargets.Browser) throws {
		guard isRegistered(browser) else { return }
		try FileManager.default.removeItem(at: manifestURL(for: browser))
	}

	static func isRegistered(_ browser: AppFillTargets.Browser) -> Bool {
		guard let bytes = try? Data(contentsOf: manifestURL(for: browser)),
			let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes) else { return false }
		return manifest.name == hostName && manifest.type == "stdio"
			&& manifest.path == Bundle.main.executableURL?.path && manifest.allowed_origins == [extensionOrigin]
	}

	static func checkHealth(
		hasBuiltInFace: Bool,
		cameraAuthorized: Bool,
		isPaused: Bool,
		isLockedOut: Bool
	) -> BrowserConnectionHealth {
		BrowserConnectionHealth(
			extensionPresent: extensionFolder != nil,
			installedBrowsers: AppFillTargets.Browser.allCases.filter(\.isInstalled),
			registeredBrowsers: AppFillTargets.Browser.allCases.filter(isRegistered),
			hasBuiltInFace: hasBuiltInFace,
			cameraAuthorized: cameraAuthorized,
			isPaused: isPaused,
			isLockedOut: isLockedOut
		)
	}

	static func manifestURL(
		for browser: AppFillTargets.Browser,
		homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
	) -> URL {
		homeDirectory
			.appendingPathComponent("Library/Application Support/\(browser.settingsFolder)/NativeMessagingHosts", isDirectory: true)
			.appendingPathComponent(hostName + ".json")
	}

	private enum Error: LocalizedError {
		case missingBundle
		var errorDescription: String? { "Open a built copy of Gaze to connect a browser." }
	}
}

@MainActor
public enum BrowserPasswordNativeHost {
	private enum SettingsTargets {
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

	public static func startIfRequested() -> Bool {
		guard let argument = CommandLine.arguments.dropFirst().first, argument.hasPrefix("chrome-extension:") else { return false }
		// Avoid crashing with SIGPIPE if Chrome closes the native messaging pipe mid-response.
		Darwin.signal(SIGPIPE, SIG_IGN)
		guard argument == BrowserPasswordConnection.extensionOrigin,
			let browser = AppFillTargets.Browser.allCases.first(where: {
				AppFillTargets.isSigned(pid: getppid(), identifiers: $0.identifiers, team: $0.team)
			}) else { return true }
		guard BrowserPasswordConnection.isRegistered(browser) else {
			try? reply(BrowserHostFailure(
				error: "Gaze is not connected to \(browser.title). Reconnect it in Gaze Settings.",
				errorCode: .hostUnregistered,
				settingsTarget: SettingsTargets.browserConnection
			))
			return true
		}

		let input = FileHandle.standardInput
		guard let length = BrowserPasswordMessage.length(input.readData(ofLength: 4)),
			let request = BrowserPasswordMessage.decode(input.readData(ofLength: length), length: length) else {
			try? reply(BrowserHostFailure(
				error: "Invalid browser request.",
				errorCode: .validationFailed,
				settingsTarget: nil
			))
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
			case .status:
				try handleStatus(browser: browser)
			case .list:
				try handleList(request: request)
			case .fill:
				try await handleFill(request: request, browser: browser)
			case .totp:
				try await handleTOTP(request: request, browser: browser)
			case .save:
				try await handleSave(request: request, browser: browser)
			case .openSettings:
				try handleOpenSettings(request: request)
			case .hostIndex:
				try handleHostIndex()
			case .lockEpoch:
				try handleLockEpoch()
			case .lockRules:
				try handleLockRules()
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

		try reply(makeStatusResponse(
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
			actionForRelated: { $0 ? "Fill related-site password" : "Fill website password" }
		) { vault, account, origin, resolvedHost in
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
			try reply(BrowserFilledResponse(
				origin: origin,
				username: credential.user,
				password: credential.password,
				totp: totpPayload
			))
		}
	}

	private static func handleTOTP(request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async throws {
		try await verifyAccountWithFace(
			request: request,
			browser: browser,
			requiresTOTP: true,
			actionForRelated: { _ in "Fill 2FA verification code" }
		) { vault, account, origin, resolvedHost in
			guard let totp = try vault.totpCode(afterVerifying: account, host: resolvedHost) else {
				throw WebsitePasswordError.changed
			}
			try reply(BrowserTOTPResponse(origin: origin, totp: totp))
		}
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
		let previous: WebsitePasswordAccount?
		if let replaceID = request.replaceAccountID {
			guard let matched = listings.first(where: { $0.account.id == replaceID && $0.account.host == host })?.account else {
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

		let trimmedTOTP = request.totpSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
		let hasRawTOTP = trimmedTOTP.map { !$0.isEmpty } ?? false
		if request.clearTOTP && hasRawTOTP {
			throw BrowserHostFailure(
				error: "Cannot both clear and set a 2FA secret in the same request.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		let totpUpdate: TOTPUpdate
		if request.clearTOTP {
			totpUpdate = .clear
		} else if let trimmedTOTP, !trimmedTOTP.isEmpty {
			_ = try TOTPConfiguration.parse(trimmedTOTP)
			totpUpdate = .set(trimmedTOTP)
		} else {
			totpUpdate = .keep
		}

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

		guard let saved = try vault.list().first(where: {
			$0.account.host == host && $0.account.username == username
		})?.account else {
			throw WebsitePasswordError.changed
		}

		try reply(BrowserSaveResponse(
			saved: true,
			account: BrowserAccountSummary(account: saved, faceName: freshFace.name, matchKind: .exact)
		))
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

	private static func handleMutateLockRule(
		request: BrowserPasswordRequest,
		browser: AppFillTargets.Browser
	) async throws {
		guard let action = request.action else {
			throw BrowserHostFailure(
				error: "Specify a Website Lock action.",
				errorCode: .validationFailed,
				settingsTarget: nil
			)
		}
		guard let origin = request.origin,
			let host = request.exactHost,
			WebsiteLockStore.normalizeHost(host) == host
		else {
			throw BrowserHostFailure(
				error: "Gaze can lock only valid HTTPS websites.",
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		}
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before changing Website Lock.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}

		let lockStore = WebsiteLockStore()
		let existingRule = lockStore.rule(forHost: host)
		let requestedFaces = normalizeFaceIDs(request.allowedFaceIDs)
		var loadedEnrollment: FaceEnrollmentStore?
		if action != .remove, request.hasAllowedFaceIDs, let requestedFaces {
			loadedEnrollment = try validatedEnabledFaceStore(requiring: requestedFaces)
		}

		let proposedRule: WebsiteLockRule?
		switch action {
		case .add:
			let policy = request.relockPolicy ?? lockStore.defaultRelockPolicy
			proposedRule = WebsiteLockRule(
				id: existingRule?.id ?? UUID(),
				host: host,
				allowedFaceIDs: requestedFaces,
				relockPolicy: policy
			)
		case .update:
			guard let existingRule else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			let targetFaces = request.hasAllowedFaceIDs ? requestedFaces : existingRule.allowedFaceIDs
			let targetPolicy = request.relockPolicy ?? existingRule.relockPolicy
			proposedRule = WebsiteLockRule(
				id: existingRule.id,
				host: host,
				allowedFaceIDs: targetFaces,
				relockPolicy: targetPolicy
			)
		case .remove:
			guard existingRule != nil else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			proposedRule = nil
		}

		let needsOwnerAuth = mutateLockRuleRequiresOwnerAuth(
			action: action,
			existingRule: existingRule,
			proposedRule: proposedRule
		)
		if needsOwnerAuth {
			let ownerApproved = await BiometricGate.require(.changeWebsiteLock, keepAccessoryPolicy: true)
			try validateOwnerApproval(approved: ownerApproved, isCancelled: Task.isCancelled)
			try ensureSessionAndRegisteredBrowser(
				browser,
				lockedMessage: "Unlock your Mac before changing Website Lock."
			)
			if action != .remove, request.hasAllowedFaceIDs, let requestedFaces {
				loadedEnrollment = try validatedEnabledFaceStore(requiring: requestedFaces)
			}
		}

		let freshStore = WebsiteLockStore()
		let resultRule: WebsiteLockRule?
		switch action {
		case .add:
			let freshExisting = freshStore.rule(forHost: host)
			let effectivePolicy = request.relockPolicy ?? freshStore.defaultRelockPolicy
			if let freshExisting {
				let freshProposed = WebsiteLockRule(
					id: freshExisting.id,
					host: host,
					allowedFaceIDs: requestedFaces,
					relockPolicy: effectivePolicy
				)
				// Re-check weakening after Touch ID in case another writer tightened the rule mid-prompt.
				if !needsOwnerAuth && WebsiteLockStore.isWeakening(from: freshExisting, to: freshProposed) {
					throw BrowserHostFailure(
						error: "Website Lock rules changed while saving. Try again.",
						errorCode: .temporarilyUnavailable,
						settingsTarget: SettingsTargets.websiteLock
					)
				}
			}
			guard let saved = freshStore.add(
				host: host,
				allowedFaceIDs: requestedFaces,
				relockPolicy: effectivePolicy
			) else {
				throw BrowserHostFailure(
					error: "Gaze can lock only valid HTTPS websites.",
					errorCode: .invalidOrigin,
					settingsTarget: nil
				)
			}
			freshStore.isEnabled = true
			resultRule = saved
		case .update:
			guard let freshExisting = freshStore.rule(forHost: host) else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			let targetFaces = request.hasAllowedFaceIDs ? requestedFaces : freshExisting.allowedFaceIDs
			let targetPolicy = request.relockPolicy ?? freshExisting.relockPolicy
			let freshProposed = WebsiteLockRule(
				id: freshExisting.id,
				host: host,
				allowedFaceIDs: targetFaces,
				relockPolicy: targetPolicy
			)
			if !needsOwnerAuth && WebsiteLockStore.isWeakening(from: freshExisting, to: freshProposed) {
				throw BrowserHostFailure(
					error: "Website Lock rules changed while updating. Try again.",
					errorCode: .temporarilyUnavailable,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			freshStore.update(freshProposed)
			resultRule = freshStore.rule(forHost: host) ?? freshProposed
		case .remove:
			freshStore.remove(host: host)
			resultRule = nil
		}

		let ruleSummary: BrowserLockRuleSummary?
		if let resultRule {
			let faceNames: [UUID: String]
			if resultRule.allowedFaceIDs != nil {
				let enrollment = loadedEnrollment ?? FaceEnrollmentStore()
				faceNames = faceNamesByID(from: enrollment)
			} else {
				faceNames = [:]
			}
			ruleSummary = BrowserLockRuleSummary(rule: resultRule, faceNames: faceNames)
		} else {
			ruleSummary = nil
		}

		try reply(BrowserMutateLockRuleResponse(
			ok: true,
			action: action,
			origin: origin,
			enabled: freshStore.isEnabled,
			lockEpoch: freshStore.lockEpoch,
			rulesRevision: freshStore.rulesRevision,
			rule: ruleSummary
		))
	}

	private static func handleUnlockSite(
		request: BrowserPasswordRequest,
		browser: AppFillTargets.Browser
	) async throws {
		guard let origin = request.origin, let host = request.exactHost else {
			throw BrowserHostFailure(
				error: "Gaze can unlock only valid HTTPS websites.",
				errorCode: .invalidOrigin,
				settingsTarget: nil
			)
		}
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: "Unlock your Mac before unlocking a protected website.",
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		let lockStore = WebsiteLockStore()
		guard lockStore.isEnabled, let rule = lockStore.rule(forHost: host) else {
			throw BrowserHostFailure(
				error: "\(host) is not currently locked by Gaze.",
				errorCode: .validationFailed,
				settingsTarget: SettingsTargets.websiteLock
			)
		}

		let mode = request.mode ?? .face
		switch mode {
		case .ownerAuth:
			let ownerApproved = await BiometricGate.require(.unlockWebsite, keepAccessoryPolicy: true)
			try validateOwnerApproval(approved: ownerApproved, isCancelled: Task.isCancelled)
			try ensureSessionAndRegisteredBrowser(
				browser,
				lockedMessage: "Unlock your Mac before unlocking a protected website."
			)
			let freshStore = WebsiteLockStore()
			guard freshStore.isEnabled, let freshRule = freshStore.rule(forHost: host) else {
				throw BrowserHostFailure(
					error: "\(host) is no longer locked by Gaze.",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			try reply(BrowserUnlockSiteResponse(
				unlocked: true,
				origin: origin,
				lockEpoch: freshStore.lockEpoch,
				verifiedFaceName: "Mac Owner",
				relockPolicy: freshRule.relockPolicy,
				ttlSeconds: freshRule.relockPolicy.ttlSeconds
			))
		case .face:
			let enrollment = FaceEnrollmentStore()
			let lockout = LockoutManager()
			let initialSnapshot = websiteLockReadinessSnapshot(enrollment: enrollment, rule: rule)
			if let failure = websiteLockReadinessFailure(from: initialSnapshot) {
				throw failure
			}

			let allowedIDs = rule.allowedFaceIDs.map(Set.init)
			let enabledFaces = enrollment.faces.filter(\.isEnabled)
			let matchingFaces = allowedIDs.map { ids in enabledFaces.filter { ids.contains($0.id) } } ?? enabledFaces
			let rows: [(label: String, value: String)]
			if rule.allowedFaceIDs != nil {
				rows = [
					("Relock", rule.relockPolicy.title),
					("Allowed faces", matchingFaces.map(\.name).joined(separator: ", ")),
				]
			} else {
				rows = [("Relock", rule.relockPolicy.title)]
			}
			let details = FaceApprovalCheck.Details(
				name: host,
				action: "Unlock protected website",
				rows: rows
			)

			let browserPID = getppid()
			func current() -> Bool {
				!Task.isCancelled && getppid() == browserPID && BrowserPasswordConnection.isRegistered(browser)
			}

			var releaseError: (any Error)?
			var outcome: FaceApprovalCheck.Outcome = .unavailable
			try await withBrowserFillLock {
				let check = FaceApprovalCheck(store: enrollment, lockout: lockout)
				outcome = await check.run(
					subject: host,
					details: details,
					allowedFaceIDs: allowedIDs,
					allowWhilePaused: true,
					recordsGlobalLockout: false,
					isStillWanted: { current() }
				) { face in
					guard current() else { return false }
					let freshStore = WebsiteLockStore()
					guard freshStore.isEnabled, let freshRule = freshStore.rule(forHost: host) else {
						releaseError = BrowserHostFailure(
							error: "\(host) is no longer locked by Gaze.",
							errorCode: .validationFailed,
							settingsTarget: SettingsTargets.websiteLock
						)
						return false
					}
					if let freshAllowed = freshRule.allowedFaceIDs, !freshAllowed.contains(face.id) {
						releaseError = BrowserHostFailure(
							error: "This face is no longer allowed to unlock \(host).",
							errorCode: .faceRevoked,
							settingsTarget: SettingsTargets.websiteLock
						)
						return false
					}
					do {
						try reply(BrowserUnlockSiteResponse(
							unlocked: true,
							origin: origin,
							lockEpoch: freshStore.lockEpoch,
							verifiedFaceName: face.name,
							relockPolicy: freshRule.relockPolicy,
							ttlSeconds: freshRule.relockPolicy.ttlSeconds
						))
						return true
					} catch {
						releaseError = error
						return false
					}
				}
			}

			let postFailure: BrowserHostFailure?
			if outcome == .unavailable {
				let latestRule = WebsiteLockStore().rule(forHost: host) ?? rule
				postFailure = websiteLockReadinessFailure(
					from: websiteLockReadinessSnapshot(enrollment: enrollment, rule: latestRule)
				)
			} else {
				postFailure = nil
			}
			try resolveVerificationOutcome(
				outcome,
				releaseError: releaseError,
				isStillCurrent: current(),
				isRegistered: BrowserPasswordConnection.isRegistered(browser),
				isLockedOut: false,
				browserTitle: browser.title,
				readinessFailure: postFailure
			)
		}
	}

	private static func verifyAccountWithFace(
		request: BrowserPasswordRequest,
		browser: AppFillTargets.Browser,
		requiresTOTP: Bool,
		actionForRelated: (Bool) -> String,
		onApproved: @MainActor (WebsitePasswordStore, WebsitePasswordAccount, String, String) throws -> Void
	) async throws {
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
		guard let resolvedHost = BrowserPasswordRequest.validateTargetHost(request.targetHost, forRequestHost: requestHost) else {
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

		let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
		let activeCandidates = try vault.candidates(matchingHost: resolvedHost, includeRelated: false)
		let account: WebsitePasswordAccount
		if let matched = activeCandidates.first(where: { $0.account.id == accountID }) {
			account = matched.account
		} else if try vault.list().contains(where: {
			$0.account.id == accountID && $0.account.host == resolvedHost && !$0.canFill
		}) {
			throw BrowserHostFailure(
				error: "The face assigned to this account was removed or disabled. Reassign a face in Gaze Settings.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websitePasswords
			)
		} else {
			throw BrowserHostFailure(
				error: "No active matching account is saved for \(resolvedHost) in Gaze.",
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

		let profile = try vault.verifiedProfile(for: account, host: resolvedHost)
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

		let browserPID = getppid()
		let isRelated = resolvedHost != requestHost
		let rows: [(label: String, value: String)] = isRelated
			? [("Account", account.username), ("Saved for", resolvedHost)]
			: [("Account", account.username)]
		let details = FaceApprovalCheck.Details(
			name: requestHost,
			action: actionForRelated(isRelated),
			rows: rows
		)
		func current() -> Bool {
			!Task.isCancelled && getppid() == browserPID && BrowserPasswordConnection.isRegistered(browser)
		}

		var releaseError: (any Error)?
		var outcome: FaceApprovalCheck.Outcome = .unavailable
		try await withBrowserFillLock {
			let check = FaceApprovalCheck(store: enrollment, lockout: lockout)
			outcome = await check.run(
				subject: requestHost,
				details: details,
				verificationFace: profile.face,
				isStillWanted: { current() }
			) {
				guard current() else { return false }
				do {
					try onApproved(vault, account, origin, resolvedHost)
					return true
				} catch {
					releaseError = error
					return false
				}
			}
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
			isStillCurrent: current(),
			isRegistered: BrowserPasswordConnection.isRegistered(browser),
			isLockedOut: lockout.isLockedOut,
			browserTitle: browser.title,
			readinessFailure: postFailure
		)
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
					error: "Face verification is locked out after too many failed attempts. Unlock your Mac with your password to continue.",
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

	nonisolated static func lockEpochResponse(from store: WebsiteLockStore) -> BrowserLockEpochResponse {
		BrowserLockEpochResponse(
			enabled: store.isEnabled,
			lockEpoch: store.lockEpoch,
			rulesRevision: store.rulesRevision
		)
	}

	nonisolated static func lockRulesResponse(
		from store: WebsiteLockStore,
		faceNames: [UUID: String]
	) -> BrowserLockRulesResponse {
		BrowserLockRulesResponse(
			enabled: store.isEnabled,
			lockEpoch: store.lockEpoch,
			rulesRevision: store.rulesRevision,
			defaultRelockPolicy: store.defaultRelockPolicy,
			rules: store.rules.map { BrowserLockRuleSummary(rule: $0, faceNames: faceNames) }
		)
	}

	nonisolated static func listSiteLockSummary(
		forHost host: String,
		store: WebsiteLockStore,
		faceNames: [UUID: String]
	) -> BrowserSiteLockSummary {
		let enabled = store.isEnabled
		let matchedRule = store.rule(forHost: host)
		return BrowserSiteLockSummary(
			enabled: enabled,
			locked: enabled && matchedRule != nil,
			rule: matchedRule.map { BrowserLockRuleSummary(rule: $0, faceNames: faceNames) },
			lockEpoch: store.lockEpoch
		)
	}

	nonisolated static func mutateLockRuleRequiresOwnerAuth(
		action: BrowserPasswordRequest.MutateLockAction,
		existingRule: WebsiteLockRule?,
		proposedRule: WebsiteLockRule?
	) -> Bool {
		switch action {
		case .remove:
			return true
		case .add, .update:
			guard let existingRule, let proposedRule else { return false }
			return WebsiteLockStore.isWeakening(from: existingRule, to: proposedRule)
		}
	}

	nonisolated static func normalizeFaceIDs(_ ids: [UUID]?) -> [UUID]? {
		guard let ids, !ids.isEmpty else { return nil }
		var seen = Set<UUID>()
		var deduplicated: [UUID] = []
		deduplicated.reserveCapacity(ids.count)
		for id in ids where seen.insert(id).inserted {
			deduplicated.append(id)
		}
		return deduplicated.isEmpty ? nil : deduplicated
	}

	private static func faceNamesByID(from enrollment: FaceEnrollmentStore) -> [UUID: String] {
		Dictionary(enrollment.faces.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
	}

	private static func validatedEnabledFaceStore(requiring requestedFaces: [UUID]) throws -> FaceEnrollmentStore {
		let enrollment = FaceEnrollmentStore()
		guard !enrollment.isCorrupted else {
			throw BrowserHostFailure(
				error: "Gaze could not read your enrolled faces. Re-enroll in Gaze Settings.",
				errorCode: .internalError,
				settingsTarget: SettingsTargets.face
			)
		}
		let enabledIDs = Set(enrollment.faces.filter(\.isEnabled).map(\.id))
		guard !enabledIDs.isEmpty else {
			throw BrowserHostFailure(
				error: "Enroll or enable a face in Gaze Settings before assigning faces to Website Lock.",
				errorCode: .noEnrolledFace,
				settingsTarget: SettingsTargets.face
			)
		}
		guard Set(requestedFaces).isSubset(of: enabledIDs) else {
			throw BrowserHostFailure(
				error: "One or more selected faces are no longer enabled in Gaze Settings.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.face
			)
		}
		return enrollment
	}

	private static func ensureSessionAndRegisteredBrowser(
		_ browser: AppFillTargets.Browser,
		lockedMessage: String
	) throws {
		guard AutofillConsoleSession.current() != nil else {
			throw BrowserHostFailure(
				error: lockedMessage,
				errorCode: .temporarilyUnavailable,
				settingsTarget: nil
			)
		}
		guard BrowserPasswordConnection.isRegistered(browser) else {
			throw BrowserHostFailure(
				error: "Gaze is not connected to \(browser.title). Reconnect it in Gaze Settings.",
				errorCode: .hostUnregistered,
				settingsTarget: SettingsTargets.browserConnection
			)
		}
	}

	private static func withBrowserFillLock(_ body: () async throws -> Void) async throws {
		let lockPath = FileManager.default.temporaryDirectory
			.appendingPathComponent("com.pearleseed.Gaze.browser-fill.lock").path
		let fd = open(lockPath, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, S_IRUSR | S_IWUSR)
		guard fd >= 0 else { throw PasskeyError.temporarilyUnavailable }
		defer { close(fd) }
		guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PasskeyError.temporarilyUnavailable }
		try await body()
	}

	private static func websiteLockReadinessSnapshot(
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
				hasTrustedCamera = (try? CameraDevice.trusted(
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
				error: "None of the faces allowed for this website are enabled. Update the rule in Gaze Settings or unlock with Touch ID / Mac password.",
				errorCode: .faceRevoked,
				settingsTarget: SettingsTargets.websiteLock
			)
		}
		if !snapshot.hasTrustedCamera {
			return BrowserHostFailure(
				error: "A trusted camera is unavailable for Website Lock. Check Camera settings or unlock with Touch ID / Mac password.",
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

	private static func readinessSnapshot(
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
			switch passwordError {
			case .invalidWebsite, .unavailableWebsite:
				return BrowserHostFailure(
					error: passwordError.localizedDescription,
					errorCode: .invalidOrigin,
					settingsTarget: nil
				)
			case .missingUsername, .missingPassword, .duplicate:
				return BrowserHostFailure(
					error: passwordError.localizedDescription,
					errorCode: .validationFailed,
					settingsTarget: nil
				)
			case .noAccounts:
				return BrowserHostFailure(
					error: passwordError.localizedDescription,
					errorCode: .noMatchingAccount,
					settingsTarget: SettingsTargets.websitePasswords
				)
			case .changed:
				return BrowserHostFailure(
					error: passwordError.localizedDescription,
					errorCode: .temporarilyUnavailable,
					settingsTarget: nil
				)
			case .faceUnavailable:
				return BrowserHostFailure(
					error: passwordError.localizedDescription,
					errorCode: .builtInCameraRequired,
					settingsTarget: SettingsTargets.face
				)
			}
		}
		if let passkeyError = error as? PasskeyError {
			switch passkeyError {
			case .temporarilyUnavailable:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .temporarilyUnavailable,
					settingsTarget: nil
				)
			case .faceUnavailable:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .builtInCameraRequired,
					settingsTarget: SettingsTargets.face
				)
			case .faceFailed:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .cancelled,
					settingsTarget: nil
				)
			case .profileChanged:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .faceRevoked,
					settingsTarget: SettingsTargets.websitePasswords
				)
			case .invalidRequest:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .validationFailed,
					settingsTarget: nil
				)
			case .credentialMissing, .noProfile:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .noMatchingAccount,
					settingsTarget: SettingsTargets.websitePasswords
				)
			case .unavailable, .keyUnavailable, .excluded, .keychain:
				return BrowserHostFailure(
					error: passkeyError.localizedDescription,
					errorCode: .internalError,
					settingsTarget: nil
				)
			}
		}
		return BrowserHostFailure(
			error: "Gaze could not complete the browser request.",
			errorCode: .internalError,
			settingsTarget: nil
		)
	}

	private static func reply(_ body: some Encodable) throws {
		try FileHandle.standardOutput.write(contentsOf: BrowserPasswordMessage.frame(body))
	}
}
