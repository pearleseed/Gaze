import AuthenticationServices
import CryptoKit
import Foundation
import GazeRecognition
import Security

package enum WebsitePasswordSite {
	package static func host(fromInput input: String) -> String? {
		let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
		return httpsHost(address.contains("://") ? address : "https://\(address)")
	}

	static func requestedHost(_ identifiers: [ASCredentialServiceIdentifier]) -> String? {
		guard let requested = identifiers.first, requested.type == .URL else { return nil }
		return httpsHost(requested.identifier)
	}

	package static func httpsHost(_ address: String) -> String? {
		guard !address.contains("\\"), !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
			let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
			url.user == nil, url.password == nil, url.port == nil || url.port == 443,
			let original = url.host, let encodedHost = url.encodedHost, encodedHost == original else { return nil }
		let host = original.lowercased()
		guard PasskeyWebAuthn.isValidRelyingParty(host), host.contains("."),
			host.split(separator: ".").last?.utf8.contains(where: { (97...122).contains($0) }) == true else { return nil }
		return host
	}
}

package struct WebsitePasswordAccount: Codable, Equatable, Identifiable, Sendable {
	package let id: UUID
	package let host: String
	package let username: String
	package let faceID: UUID
	let profileID: UUID
	let revision: UUID
	package let hasTOTP: Bool

	private enum CodingKeys: String, CodingKey {
		case id, host, username, faceID, profileID, revision, hasTOTP
	}

	init(
		id: UUID,
		host: String,
		username: String,
		faceID: UUID,
		profileID: UUID,
		revision: UUID,
		hasTOTP: Bool = false
	) {
		self.id = id
		self.host = host
		self.username = username
		self.faceID = faceID
		self.profileID = profileID
		self.revision = revision
		self.hasTOTP = hasTOTP
	}

	package init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decode(UUID.self, forKey: .id)
		host = try container.decode(String.self, forKey: .host)
		username = try container.decode(String.self, forKey: .username)
		faceID = try container.decode(UUID.self, forKey: .faceID)
		profileID = try container.decode(UUID.self, forKey: .profileID)
		revision = try container.decode(UUID.self, forKey: .revision)
		hasTOTP = try container.decodeIfPresent(Bool.self, forKey: .hasTOTP) ?? false
	}

	package func encode(to encoder: any Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(id, forKey: .id)
		try container.encode(host, forKey: .host)
		try container.encode(username, forKey: .username)
		try container.encode(faceID, forKey: .faceID)
		try container.encode(profileID, forKey: .profileID)
		try container.encode(revision, forKey: .revision)
		// Omit false so pre-v0.21 Keychain kSecAttrGeneric metadata stays byte-identical.
		if hasTOTP {
			try container.encode(true, forKey: .hasTOTP)
		}
	}

	func matches(host: String, profileID: UUID) -> Bool { self.host == host && self.profileID == profileID }

	// Hostnames never contain newlines. Using this digest as the Keychain account
	// lets Keychain atomically enforce one credential for a website and username.
	var storageKey: String {
		Data(SHA256.hash(data: Data("\(host)\n\(username)".utf8))).base64EncodedString()
	}

	func metadata() throws -> Data {
		let encoder = JSONEncoder()
		encoder.outputFormatting = .sortedKeys
		return try encoder.encode(self)
	}
}

package enum TOTPUpdate: Equatable, Sendable {
	case keep
	case clear
	case set(String)
}

package enum WebsiteMatchKind: String, Codable, Equatable, Sendable {
	case exact
	case related
}

package enum WebsitePasswordError: LocalizedError {
	case invalidWebsite, missingUsername, missingPassword, duplicate, unavailableWebsite, noAccounts, changed, faceUnavailable

	package var errorDescription: String? {
		switch self {
		case .invalidWebsite: "Enter an HTTPS website such as login.example.com."
		case .missingUsername: "Enter a username or email."
		case .missingPassword: "Enter a password."
		case .duplicate: "This username already has a password saved for this website. Edit that entry."
		case .unavailableWebsite: "AutoFill did not provide a supported HTTPS website."
		case .noAccounts: "No active password is saved for this website in Gaze."
		case .changed: "This password or its assigned face changed. Reopen AutoFill and try again."
		case .faceUnavailable: "Choose an active face enrolled with the built-in camera."
		}
	}
}

package struct WebsitePasswordStore: Sendable {
	package struct Listing: Identifiable, Sendable {
		package var id: UUID { account.id }
		package let account: WebsitePasswordAccount
		package let canFill: Bool
	}

	package struct Match: Identifiable, Equatable, Sendable {
		package var id: UUID { account.id }
		package let account: WebsitePasswordAccount
		package let matchKind: WebsiteMatchKind
	}

	private static let passwordService = "com.pearleseed.Gaze.WebsitePasswords.account"
	private static let totpService = "com.pearleseed.Gaze.WebsitePasswords.totp"
	private static let faceService = "com.pearleseed.Gaze.WebsitePasswords.face"
	private let keychain: PasskeyStore?
	private let local: LocalFillStorage

	package init(keychain: PasskeyStore?) {
		self.keychain = keychain
		self.local = LocalFillStorage(scope: .website)
	}

	init(keychain: PasskeyStore?, local: LocalFillStorage) {
		self.keychain = keychain
		self.local = local
	}

	package var supportsSystemAutoFill: Bool { keychain != nil }

	package func list() throws -> [Listing] {
		guard let keychain else { return try local.list() }
		var profiles: [UUID: UUID] = [:]
		for value in try keychain.values(service: Self.faceService) {
			let profile = try JSONDecoder().decode(PasskeyProfile.self, from: value)
			profiles[profile.face.id] = profile.id
		}
		return try accounts().map { account in
			Listing(account: account, canFill: profiles[account.faceID] == account.profileID)
		}
	}

	package func save(
		website: String,
		username: String,
		password: String?,
		totp: TOTPUpdate = .keep,
		face: FaceEnrollment,
		replacing previous: WebsitePasswordAccount?
	) throws {
		guard let host = WebsitePasswordSite.host(fromInput: website) else { throw WebsitePasswordError.invalidWebsite }
		let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
		guard let keychain else {
			return try local.save(target: host, username: username, password: password, totp: totp, face: face, replacing: previous)
		}
		guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
		if password?.isEmpty != false && (previous?.host != host || previous?.username != username) {
			throw WebsitePasswordError.missingPassword
		}
		let parsedTOTP: TOTPConfiguration? = switch totp {
		case .keep, .clear: nil
		case .set(let rawSecret): try TOTPConfiguration.parse(rawSecret)
		}
		guard face.isEnabled else { throw WebsitePasswordError.faceUnavailable }
		let profile = try profile(for: face.id) ?? enroll(face)
		let hasTOTP: Bool = switch totp {
		case .keep: previous?.hasTOTP ?? false
		case .clear: false
		case .set: true
		}
		let updated = WebsitePasswordAccount(
			id: previous?.id ?? UUID(),
			host: host,
			username: username,
			faceID: face.id,
			profileID: profile.id,
			revision: UUID(),
			hasTOTP: hasTOTP
		)
		let metadata = try updated.metadata()
		var lookup = keychain.query(service: Self.passwordService, account: previous?.storageKey ?? updated.storageKey)
		if let previous {
			let previousMetadata = try previous.metadata()
			lookup[kSecAttrGeneric] = previousMetadata
			var changes: [CFString: Any] = [kSecAttrGeneric: metadata]
			if previous.storageKey != updated.storageKey { changes[kSecAttrAccount] = updated.storageKey }
			if let password, !password.isEmpty { changes[kSecValueData] = Data(password.utf8) }
			try checkWriteStatus(SecItemUpdate(lookup as CFDictionary, changes as CFDictionary))
			do {
				try syncKeychainTOTP(
					totp,
					parsed: parsedTOTP,
					keychain: keychain,
					previous: previous,
					previousMetadata: previousMetadata,
					updated: updated,
					metadata: metadata
				)
			} catch {
				if password?.isEmpty != false {
					var revertLookup = keychain.query(service: Self.passwordService, account: updated.storageKey)
					revertLookup[kSecAttrGeneric] = metadata
					var revertChanges: [CFString: Any] = [kSecAttrGeneric: previousMetadata]
					if previous.storageKey != updated.storageKey { revertChanges[kSecAttrAccount] = previous.storageKey }
					_ = SecItemUpdate(revertLookup as CFDictionary, revertChanges as CFDictionary)
				}
				throw error
			}
		} else {
			guard let password, !password.isEmpty else { throw WebsitePasswordError.missingPassword }
			lookup[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
			lookup[kSecAttrGeneric] = metadata
			lookup[kSecValueData] = Data(password.utf8)
			try checkWriteStatus(SecItemAdd(lookup as CFDictionary, nil))
			if let parsedTOTP {
				do {
					try addKeychainTOTP(parsedTOTP, keychain: keychain, account: updated, metadata: metadata)
				} catch {
					var rollback = keychain.query(service: Self.passwordService, account: updated.storageKey)
					rollback[kSecAttrGeneric] = metadata
					_ = SecItemDelete(rollback as CFDictionary)
					throw error
				}
			}
		}
	}

	private func addKeychainTOTP(
		_ configuration: TOTPConfiguration,
		keychain: PasskeyStore,
		account: WebsitePasswordAccount,
		metadata: Data
	) throws {
		var query = keychain.query(service: Self.totpService, account: account.storageKey)
		query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		query[kSecAttrGeneric] = metadata
		query[kSecValueData] = try JSONEncoder().encode(configuration)
		try checkWriteStatus(SecItemAdd(query as CFDictionary, nil))
	}

	private func syncKeychainTOTP(
		_ update: TOTPUpdate,
		parsed: TOTPConfiguration?,
		keychain: PasskeyStore,
		previous: WebsitePasswordAccount,
		previousMetadata: Data,
		updated: WebsitePasswordAccount,
		metadata: Data
	) throws {
		switch update {
		case .keep:
			guard previous.hasTOTP else { return }
			var query = keychain.query(service: Self.totpService, account: previous.storageKey)
			query[kSecAttrGeneric] = previousMetadata
			var changes: [CFString: Any] = [kSecAttrGeneric: metadata]
			if previous.storageKey != updated.storageKey { changes[kSecAttrAccount] = updated.storageKey }
			try checkWriteStatus(SecItemUpdate(query as CFDictionary, changes as CFDictionary))
		case .clear:
			guard previous.hasTOTP else { return }
			var query = keychain.query(service: Self.totpService, account: previous.storageKey)
			query[kSecAttrGeneric] = previousMetadata
			let status = SecItemDelete(query as CFDictionary)
			guard status == errSecSuccess || status == errSecItemNotFound else {
				throw PasskeyError.keychain(status)
			}
		case .set:
			guard let parsed else { return }
			let encoded = try JSONEncoder().encode(parsed)
			if previous.hasTOTP {
				var query = keychain.query(service: Self.totpService, account: previous.storageKey)
				query[kSecAttrGeneric] = previousMetadata
				var changes: [CFString: Any] = [kSecAttrGeneric: metadata, kSecValueData: encoded]
				if previous.storageKey != updated.storageKey { changes[kSecAttrAccount] = updated.storageKey }
				let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
				if status == errSecItemNotFound {
					try addKeychainTOTP(parsed, keychain: keychain, account: updated, metadata: metadata)
				} else {
					try checkWriteStatus(status)
				}
			} else {
				try addKeychainTOTP(parsed, keychain: keychain, account: updated, metadata: metadata)
			}
		}
	}

	package func remove(_ account: WebsitePasswordAccount) throws {
		guard let keychain else { return try local.remove(account) }
		let metadata = try account.metadata()
		var query = keychain.query(service: Self.passwordService, account: account.storageKey)
		query[kSecAttrGeneric] = metadata
		try checkWriteStatus(SecItemDelete(query as CFDictionary))
		if account.hasTOTP {
			var totpQuery = keychain.query(service: Self.totpService, account: account.storageKey)
			totpQuery[kSecAttrGeneric] = metadata
			let status = SecItemDelete(totpQuery as CFDictionary)
			guard status == errSecSuccess || status == errSecItemNotFound else {
				throw PasskeyError.keychain(status)
			}
		}
	}

	private func checkWriteStatus(_ status: OSStatus) throws {
		if status == errSecDuplicateItem { throw WebsitePasswordError.duplicate }
		if status == errSecItemNotFound { throw WebsitePasswordError.changed }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
	}

	package func revokeFaces(_ ids: Set<UUID>?) throws {
		guard let keychain else { return try local.revokeFaces(ids) }
		if let ids {
			for id in ids { try keychain.delete(service: Self.faceService, account: id.uuidString) }
		} else {
			let status = SecItemDelete(keychain.query(service: Self.faceService) as CFDictionary)
			guard status == errSecItemNotFound || status == errSecSuccess else { throw PasskeyError.keychain(status) }
		}
	}

	package static func rankMatches(
		_ accounts: [WebsitePasswordAccount],
		forHost host: String,
		includeRelated: Bool
	) -> [Match] {
		let exactHost = WebsitePasswordSite.host(fromInput: host) ?? host
		return accounts.compactMap { account in
			if account.host == exactHost {
				return Match(account: account, matchKind: .exact)
			}
			if includeRelated, WebsiteDomainMatcher.isSameRegistrableDomain(account.host, exactHost) {
				return Match(account: account, matchKind: .related)
			}
			return nil
		}.sorted { lhs, rhs in
			if lhs.matchKind != rhs.matchKind {
				return lhs.matchKind == .exact
			}
			return (lhs.account.host, lhs.account.username, lhs.account.id.uuidString)
				< (rhs.account.host, rhs.account.username, rhs.account.id.uuidString)
		}
	}

	package func candidates(host: String) throws -> [WebsitePasswordAccount] {
		try candidates(matchingHost: host, includeRelated: false).map(\.account)
	}

	package func candidates(matchingHost host: String, includeRelated: Bool = true) throws -> [Match] {
		guard keychain != nil else {
			return try local.candidates(matchingHost: host, includeRelated: includeRelated)
		}
		// Restrict metadata to matching hosts before touching matching face profiles.
		let ranked = Self.rankMatches(try accounts(), forHost: host, includeRelated: includeRelated)
		var profilesByFaceID: [UUID: PasskeyProfile?] = [:]
		return try ranked.filter { match in
			let account = match.account
			let profile: PasskeyProfile?
			if let cached = profilesByFaceID[account.faceID] {
				profile = cached
			} else {
				profile = try self.profile(for: account.faceID)
				profilesByFaceID[account.faceID] = profile
			}
			guard let profile else { return false }
			return account.matches(host: account.host, profileID: profile.id)
		}
	}

	package func verifiedProfile(for account: WebsitePasswordAccount, host: String) throws -> PasskeyProfile {
		guard keychain != nil else { return try local.profile(for: account, target: host) }
		guard account.host == host, let profile = try profile(for: account.faceID),
			account.matches(host: host, profileID: profile.id) else { throw WebsitePasswordError.changed }
		return profile
	}

	// Call only from the one-shot callback after the face check. Match the exact metadata
	// in the Keychain query so a changed password cannot be released by an older request.
	package func credential(afterVerifying account: WebsitePasswordAccount, host: String) throws -> ASPasswordCredential {
		guard let keychain else {
			return ASPasswordCredential(user: account.username, password: try local.password(afterVerifying: account, target: host))
		}
		_ = try verifiedProfile(for: account, host: host)
		let bytes = try readKeychainData(service: Self.passwordService, for: account, keychain: keychain)
		guard let password = String(data: bytes, encoding: .utf8),
			!password.isEmpty else { throw WebsitePasswordError.changed }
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
		_ = try verifiedProfile(for: account, host: host)
		guard account.hasTOTP else { return nil }
		let bytes = try readKeychainData(service: Self.totpService, for: account, keychain: keychain)
		let configuration = try JSONDecoder().decode(TOTPConfiguration.self, from: bytes)
		_ = try verifiedProfile(for: account, host: host)
		return configuration.code(at: date)
	}

	private func readKeychainData(service: String, for account: WebsitePasswordAccount, keychain: PasskeyStore) throws -> Data {
		var query = keychain.query(service: service, account: account.storageKey)
		query[kSecAttrGeneric] = try account.metadata()
		query[kSecReturnData] = true
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { throw WebsitePasswordError.changed }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		guard let bytes = result as? Data else { throw WebsitePasswordError.changed }
		return bytes
	}

	private func accounts() throws -> [WebsitePasswordAccount] {
		guard let keychain else { throw PasskeyError.unavailable }
		var query = keychain.query(service: Self.passwordService)
		query[kSecReturnAttributes] = true
		query[kSecMatchLimit] = kSecMatchLimitAll
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [] }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		guard let entries = result as? [[String: Any]] else { throw WebsitePasswordError.changed }
		return try entries.map { entry in
			guard let data = entry[kSecAttrGeneric as String] as? Data else { throw WebsitePasswordError.changed }
			return try JSONDecoder().decode(WebsitePasswordAccount.self, from: data)
		}.sorted { ($0.host, $0.username, $0.id.uuidString) < ($1.host, $1.username, $1.id.uuidString) }
	}

	private func profile(for faceID: UUID) throws -> PasskeyProfile? {
		guard let keychain else { throw PasskeyError.unavailable }
		return try keychain.read(service: Self.faceService, account: faceID.uuidString).map {
			let profile = try JSONDecoder().decode(PasskeyProfile.self, from: $0)
			guard profile.face.id == faceID else { throw WebsitePasswordError.changed }
			return profile
		}
	}

	private func enroll(_ face: FaceEnrollment) throws -> PasskeyProfile {
		guard let keychain else { throw PasskeyError.unavailable }
		let profile: PasskeyProfile
		do { profile = try PasskeyProfile(enrollment: face) }
		catch { throw WebsitePasswordError.faceUnavailable }
		do {
			try keychain.add(JSONEncoder().encode(profile), service: Self.faceService, account: face.id.uuidString)
			return profile
		} catch PasskeyError.keychain(errSecDuplicateItem) {
			guard let current = try self.profile(for: face.id) else { throw WebsitePasswordError.changed }
			return current
		}
	}
}
