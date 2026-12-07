import AuthenticationServices
import Foundation
import GazeRecognition
import Security

extension WebsitePasswordStore {
	package static func rankMatches(
		_ accounts: [WebsitePasswordAccount],
		forHost host: String,
		includeRelated: Bool
	) -> [Match] {
		let exactHost = WebsitePasswordSite.host(fromInput: host) ?? host
		let targetDomain = includeRelated ? WebsiteDomainMatcher.registrableDomain(for: exactHost) : nil
		return accounts.compactMap { account in
			if account.host == exactHost {
				return Match(account: account, matchKind: .exact)
			}
			if let targetDomain,
				WebsiteDomainMatcher.isSameRegistrableDomain(host: account.host, targetDomain: targetDomain)
			{
				return Match(account: account, matchKind: .related)
			}
			return nil
		}.sorted { lhs, rhs in
			if lhs.matchKind != rhs.matchKind {
				return lhs.matchKind == .exact
			}
			return areAccountsOrdered(lhs.account, rhs.account)
		}
	}

	package func candidates(host: String) throws -> [WebsitePasswordAccount] {
		try candidates(matchingHost: host, includeRelated: false).map(\.account)
	}

	package func candidates(matchingHost host: String, includeRelated: Bool = true) throws -> [Match] {
		guard let keychain else {
			return try local.candidates(matchingHost: host, includeRelated: includeRelated)
		}
		// Restrict metadata to matching hosts before touching matching face profiles.
		let ranked = Self.rankMatches(
			try unsortedAccounts(keychain: keychain), forHost: host, includeRelated: includeRelated)
		let decoder = JSONDecoder()
		var profilesByFaceID: [UUID: PasskeyProfile?] = [:]
		return try ranked.filter { match in
			let account = match.account
			let profile: PasskeyProfile?
			if let cached = profilesByFaceID[account.faceID] {
				profile = cached
			} else {
				profile = try self.profile(for: account.faceID, keychain: keychain, decoder: decoder)
				profilesByFaceID[account.faceID] = profile
			}
			guard let profile else { return false }
			return account.matches(host: account.host, profileID: profile.id)
		}
	}

	package func verifiedProfile(for account: WebsitePasswordAccount, host: String) throws -> PasskeyProfile {
		guard let keychain else { return try local.profile(for: account, target: host) }
		guard account.host == host, let profile = try profile(for: account.faceID, keychain: keychain),
			account.matches(host: host, profileID: profile.id)
		else { throw WebsitePasswordError.changed }
		return profile
	}

	// Call only from the one-shot callback after the face check. Match the exact metadata
	// in the Keychain query so a changed password cannot be released by an older request.
	package func credential(
		afterVerifying account: WebsitePasswordAccount,
		host: String
	) throws -> ASPasswordCredential {
		guard let keychain else {
			return ASPasswordCredential(
				user: account.username, password: try local.password(afterVerifying: account, target: host))
		}
		_ = try verifiedProfile(for: account, host: host)
		guard
			let bytes = try keychain.readData(
				service: Self.passwordService,
				account: account.storageKey,
				generic: try account.metadata()
			), let password = String(data: bytes, encoding: .utf8),
			!password.isEmpty
		else { throw WebsitePasswordError.changed }
		_ = try verifiedProfile(for: account, host: host)
		return ASPasswordCredential(user: account.username, password: password)
	}

	package func totpCode(
		afterVerifying account: WebsitePasswordAccount,
		host: String,
		at date: Date = Date()
	) throws -> TOTPCode? {
		guard let keychain else {
			return try local.totp(afterVerifying: account, target: host, at: date)
		}
		try verifyKeychainAccount(account, host: host, keychain: keychain)
		guard account.hasTOTP else { return nil }
		guard
			let bytes = try keychain.readData(
				service: Self.totpService,
				account: account.storageKey,
				generic: try account.metadata()
			)
		else {
			throw WebsitePasswordError.changed
		}
		let configuration = try JSONDecoder().decode(TOTPConfiguration.self, from: bytes)
		try verifyKeychainAccount(account, host: host, keychain: keychain)
		return configuration.code(at: date)
	}

	internal func verifyKeychainAccount(
		_ account: WebsitePasswordAccount, host: String, keychain: any WebsiteKeychainClient
	) throws {
		_ = try verifiedProfile(for: account, host: host)
		guard
			try keychain.itemExists(
				service: Self.passwordService,
				account: account.storageKey,
				generic: try account.metadata()
			)
		else {
			throw WebsitePasswordError.changed
		}
	}

	internal func unsortedAccounts(keychain: any WebsiteKeychainClient) throws -> [WebsitePasswordAccount] {
		let decoder = JSONDecoder()
		return try keychain.allGenericMetadata(service: Self.passwordService).map { data in
			try decoder.decode(WebsitePasswordAccount.self, from: data)
		}
	}

	internal func accounts(keychain: any WebsiteKeychainClient) throws -> [WebsitePasswordAccount] {
		try unsortedAccounts(keychain: keychain).sorted(by: Self.areAccountsOrdered)
	}

	internal static func areAccountsOrdered(_ lhs: WebsitePasswordAccount, _ rhs: WebsitePasswordAccount) -> Bool {
		if lhs.host != rhs.host { return lhs.host < rhs.host }
		if lhs.username != rhs.username { return lhs.username < rhs.username }
		return isOrderedBefore(lhs.id, rhs.id)
	}

	private static func isOrderedBefore(_ lhs: UUID, _ rhs: UUID) -> Bool {
		withUnsafeBytes(of: lhs.uuid) { lhsBytes in
			withUnsafeBytes(of: rhs.uuid) { rhsBytes in
				lhsBytes.lexicographicallyPrecedes(rhsBytes)
			}
		}
	}

	internal func profile(
		for faceID: UUID,
		keychain: any WebsiteKeychainClient,
		decoder: JSONDecoder = JSONDecoder()
	) throws -> PasskeyProfile? {
		try keychain.readFace(service: Self.faceService, account: faceID.uuidString).map {
			let profile = try decoder.decode(PasskeyProfile.self, from: $0)
			guard profile.face.id == faceID else { throw WebsitePasswordError.changed }
			return profile
		}
	}

	internal func enroll(_ face: FaceEnrollment, keychain: any WebsiteKeychainClient) throws -> PasskeyProfile {
		let profile: PasskeyProfile
		do { profile = try makeProfile(face) } catch { throw WebsitePasswordError.faceUnavailable }
		do {
			try keychain.addFace(JSONEncoder().encode(profile), service: Self.faceService, account: face.id.uuidString)
			return profile
		} catch PasskeyError.keychain(errSecDuplicateItem) {
			guard let current = try self.profile(for: face.id, keychain: keychain) else {
				throw WebsitePasswordError.changed
			}
			return current
		}
	}
}
