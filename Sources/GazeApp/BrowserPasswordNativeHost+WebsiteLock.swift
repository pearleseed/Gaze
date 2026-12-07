import Foundation
import GazeCamera
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

extension BrowserPasswordNativeHost {
	private struct LockMutationRequest {
		let action: BrowserPasswordRequest.MutateLockAction
		let origin: String
		let host: String
		let requestedFaces: [UUID]?
	}

	internal static func handleMutateLockRule(
		request: BrowserPasswordRequest,
		browser: AppFillTargets.Browser
	) async throws {
		let mutation = try validatedLockMutationRequest(request)
		let lockStore = WebsiteLockStore()
		let existingRule = lockStore.rule(forHost: mutation.host)
		var loadedEnrollment: FaceEnrollmentStore?
		if mutation.action != .remove, request.hasAllowedFaceIDs, let requestedFaces = mutation.requestedFaces {
			loadedEnrollment = try validatedEnabledFaceStore(requiring: requestedFaces)
		}

		let proposedRule = try buildProposedLockRule(
			for: mutation,
			hasAllowedFaceIDs: request.hasAllowedFaceIDs,
			existingRule: existingRule,
			defaultRelockPolicy: lockStore.defaultRelockPolicy,
			requestedPolicy: request.relockPolicy
		)

		let needsOwnerAuth = mutateLockRuleRequiresOwnerAuth(
			action: mutation.action,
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
			if mutation.action != .remove, request.hasAllowedFaceIDs, let requestedFaces = mutation.requestedFaces {
				loadedEnrollment = try validatedEnabledFaceStore(requiring: requestedFaces)
			}
		}

		let freshStore = WebsiteLockStore()
		let resultRule = try applyLockMutation(
			mutation,
			hasAllowedFaceIDs: request.hasAllowedFaceIDs,
			requestedPolicy: request.relockPolicy,
			needsOwnerAuth: needsOwnerAuth,
			freshStore: freshStore
		)
		let ruleSummary = buildMutatedRuleSummary(rule: resultRule, loadedEnrollment: loadedEnrollment)

		try reply(
			BrowserMutateLockRuleResponse(
				ok: true,
				action: mutation.action,
				origin: mutation.origin,
				enabled: freshStore.isEnabled,
				lockEpoch: freshStore.lockEpoch,
				rulesRevision: freshStore.rulesRevision,
				rule: ruleSummary
			))
	}

	private static func validatedLockMutationRequest(
		_ request: BrowserPasswordRequest
	) throws -> LockMutationRequest {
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
		return LockMutationRequest(
			action: action,
			origin: origin,
			host: host,
			requestedFaces: normalizeFaceIDs(request.allowedFaceIDs)
		)
	}

	private static func buildProposedLockRule(
		for mutation: LockMutationRequest,
		hasAllowedFaceIDs: Bool,
		existingRule: WebsiteLockRule?,
		defaultRelockPolicy: WebsiteLockRelockPolicy,
		requestedPolicy: WebsiteLockRelockPolicy?
	) throws -> WebsiteLockRule? {
		switch mutation.action {
		case .add:
			let policy = requestedPolicy ?? defaultRelockPolicy
			return WebsiteLockRule(
				id: existingRule?.id ?? UUID(),
				host: mutation.host,
				allowedFaceIDs: mutation.requestedFaces,
				relockPolicy: policy
			)
		case .update:
			guard let existingRule else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(mutation.host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			let targetFaces = hasAllowedFaceIDs ? mutation.requestedFaces : existingRule.allowedFaceIDs
			let targetPolicy = requestedPolicy ?? existingRule.relockPolicy
			return WebsiteLockRule(
				id: existingRule.id,
				host: mutation.host,
				allowedFaceIDs: targetFaces,
				relockPolicy: targetPolicy
			)
		case .remove:
			guard existingRule != nil else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(mutation.host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			return nil
		}
	}

	private static func applyLockMutation(
		_ mutation: LockMutationRequest,
		hasAllowedFaceIDs: Bool,
		requestedPolicy: WebsiteLockRelockPolicy?,
		needsOwnerAuth: Bool,
		freshStore: WebsiteLockStore
	) throws -> WebsiteLockRule? {
		switch mutation.action {
		case .add:
			let effectivePolicy = requestedPolicy ?? freshStore.defaultRelockPolicy
			if let freshExisting = freshStore.rule(forHost: mutation.host) {
				let freshProposed = WebsiteLockRule(
					id: freshExisting.id,
					host: mutation.host,
					allowedFaceIDs: mutation.requestedFaces,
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
			guard
				let saved = freshStore.add(
					host: mutation.host,
					allowedFaceIDs: mutation.requestedFaces,
					relockPolicy: effectivePolicy
				)
			else {
				throw BrowserHostFailure(
					error: "Gaze can lock only valid HTTPS websites.",
					errorCode: .invalidOrigin,
					settingsTarget: nil
				)
			}
			freshStore.isEnabled = true
			return saved
		case .update:
			guard let freshExisting = freshStore.rule(forHost: mutation.host) else {
				throw BrowserHostFailure(
					error: "No Website Lock rule exists for \(mutation.host).",
					errorCode: .validationFailed,
					settingsTarget: SettingsTargets.websiteLock
				)
			}
			let targetFaces = hasAllowedFaceIDs ? mutation.requestedFaces : freshExisting.allowedFaceIDs
			let targetPolicy = requestedPolicy ?? freshExisting.relockPolicy
			let freshProposed = WebsiteLockRule(
				id: freshExisting.id,
				host: mutation.host,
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
			return freshStore.rule(forHost: mutation.host) ?? freshProposed
		case .remove:
			freshStore.remove(host: mutation.host)
			return nil
		}
	}

	private static func buildMutatedRuleSummary(
		rule: WebsiteLockRule?,
		loadedEnrollment: FaceEnrollmentStore?
	) -> BrowserLockRuleSummary? {
		guard let rule else { return nil }
		let faceNames: [UUID: String]
		if rule.allowedFaceIDs != nil {
			faceNames = faceNamesByID(from: loadedEnrollment ?? FaceEnrollmentStore())
		} else {
			faceNames = [:]
		}
		return BrowserLockRuleSummary(rule: rule, faceNames: faceNames)
	}

	internal static func handleUnlockSite(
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

		switch request.mode ?? .face {
		case .ownerAuth:
			try await handleOwnerAuthUnlockSite(origin: origin, host: host, browser: browser)
		case .face:
			try await handleFaceUnlockSite(origin: origin, host: host, rule: rule, browser: browser)
		}
	}

	private static func handleOwnerAuthUnlockSite(
		origin: String,
		host: String,
		browser: AppFillTargets.Browser
	) async throws {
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
		try reply(
			BrowserUnlockSiteResponse(
				unlocked: true,
				origin: origin,
				lockEpoch: freshStore.lockEpoch,
				verifiedFaceName: "Mac Owner",
				relockPolicy: freshRule.relockPolicy,
				ttlSeconds: freshRule.relockPolicy.ttlSeconds
			))
	}

	private static func handleFaceUnlockSite(
		origin: String,
		host: String,
		rule: WebsiteLockRule,
		browser: AppFillTargets.Browser
	) async throws {
		let enrollment = FaceEnrollmentStore()
		let lockout = LockoutManager()
		let initialSnapshot = websiteLockReadinessSnapshot(enrollment: enrollment, rule: rule)
		if let failure = websiteLockReadinessFailure(from: initialSnapshot) {
			throw failure
		}

		let allowedIDs = rule.allowedFaceIDs.map(Set.init)
		let enabledFaces = enrollment.faces.filter(\.isEnabled)
		let matchingFaces = allowedIDs.map { ids in enabledFaces.filter { ids.contains($0.id) } } ?? enabledFaces
		let rows: [(label: String, value: String)] =
			rule.allowedFaceIDs != nil
			? [
				("Relock", rule.relockPolicy.title),
				("Allowed faces", matchingFaces.map(\.name).joined(separator: ", ")),
			]
			: [("Relock", rule.relockPolicy.title)]
		let details = FaceApprovalCheck.Details(name: host, action: "Unlock protected website", rows: rows)

		let registrationMonitor = RegistrationMonitor(browser: browser)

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
				isStillWanted: { registrationMonitor.isCurrent() },
				onApprovedFace: { face in
					guard registrationMonitor.isCurrent(forceRegistrationCheck: true) else { return false }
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
						try reply(
							BrowserUnlockSiteResponse(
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
				})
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
			isStillCurrent: registrationMonitor.isCurrent(forceRegistrationCheck: true),
			isRegistered: BrowserPasswordConnection.isRegistered(browser),
			isLockedOut: false,
			browserTitle: browser.title,
			readinessFailure: postFailure
		)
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

	internal static func ensureSessionAndRegisteredBrowser(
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

}
