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

protocol WebsiteKeychainClient: Sendable {
	func add(service: String, account: String, generic: Data?, data: Data) -> OSStatus
	func update(
		service: String,
		account: String,
		generic: Data?,
		newAccount: String?,
		newGeneric: Data?,
		newData: Data?
	) -> OSStatus
	func delete(service: String, account: String?, generic: Data?) -> OSStatus
	func readData(service: String, account: String, generic: Data?) throws -> Data?
	func itemExists(service: String, account: String, generic: Data?) throws -> Bool
	func allGenericMetadata(service: String) throws -> [Data]
	func faceValues(service: String) throws -> [Data]
	func readFace(service: String, account: String) throws -> Data?
	func addFace(_ data: Data, service: String, account: String) throws
	func deleteFace(service: String, account: String) throws
}

private struct LiveWebsiteKeychainClient: WebsiteKeychainClient {
	let store: PasskeyStore

	func add(service: String, account: String, generic: Data?, data: Data) -> OSStatus {
		var query = store.query(service: service, account: account)
		query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		if let generic { query[kSecAttrGeneric] = generic }
		query[kSecValueData] = data
		return SecItemAdd(query as CFDictionary, nil)
	}

	func update(
		service: String,
		account: String,
		generic: Data?,
		newAccount: String?,
		newGeneric: Data?,
		newData: Data?
	) -> OSStatus {
		var lookup = store.query(service: service, account: account)
		if let generic { lookup[kSecAttrGeneric] = generic }
		var changes: [CFString: Any] = [:]
		if let newAccount { changes[kSecAttrAccount] = newAccount }
		if let newGeneric { changes[kSecAttrGeneric] = newGeneric }
		if let newData { changes[kSecValueData] = newData }
		return SecItemUpdate(lookup as CFDictionary, changes as CFDictionary)
	}

	func delete(service: String, account: String?, generic: Data?) -> OSStatus {
		var query = store.query(service: service, account: account)
		if let generic { query[kSecAttrGeneric] = generic }
		return SecItemDelete(query as CFDictionary)
	}

	func readData(service: String, account: String, generic: Data?) throws -> Data? {
		var query = store.query(service: service, account: account)
		if let generic { query[kSecAttrGeneric] = generic }
		query[kSecReturnData] = true
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		guard let bytes = result as? Data else { throw WebsitePasswordError.changed }
		return bytes
	}

	func itemExists(service: String, account: String, generic: Data?) throws -> Bool {
		var query = store.query(service: service, account: account)
		if let generic { query[kSecAttrGeneric] = generic }
		query[kSecReturnAttributes] = true
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return false }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		return true
	}

	func allGenericMetadata(service: String) throws -> [Data] {
		var query = store.query(service: service)
		query[kSecReturnAttributes] = true
		query[kSecMatchLimit] = kSecMatchLimitAll
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [] }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		guard let entries = result as? [[String: Any]] else { throw WebsitePasswordError.changed }
		return try entries.map { entry in
			guard let data = entry[kSecAttrGeneric as String] as? Data else { throw WebsitePasswordError.changed }
			return data
		}
	}

	func faceValues(service: String) throws -> [Data] {
		try store.values(service: service)
	}

	func readFace(service: String, account: String) throws -> Data? {
		try store.read(service: service, account: account)
	}

	func addFace(_ data: Data, service: String, account: String) throws {
		try store.add(data, service: service, account: account)
	}

	func deleteFace(service: String, account: String) throws {
		try store.delete(service: service, account: account)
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
	private let keychain: (any WebsiteKeychainClient)?
	private let local: LocalFillStorage
	private let makeProfile: @Sendable (FaceEnrollment) throws -> PasskeyProfile

	package init(keychain: PasskeyStore?) {
		self.keychain = keychain.map { LiveWebsiteKeychainClient(store: $0) }
		self.local = LocalFillStorage(scope: .website)
		self.makeProfile = { try PasskeyProfile(enrollment: $0) }
	}

	init(
		keychainClient: (any WebsiteKeychainClient)?,
		local: LocalFillStorage = LocalFillStorage(scope: .website),
		makeProfile: @escaping @Sendable (FaceEnrollment) throws -> PasskeyProfile = { try PasskeyProfile(enrollment: $0) }
	) {
		self.keychain = keychainClient
		self.local = local
		self.makeProfile = makeProfile
	}

	init(keychain: PasskeyStore?, local: LocalFillStorage) {
		self.keychain = keychain.map { LiveWebsiteKeychainClient(store: $0) }
		self.local = local
		self.makeProfile = { try PasskeyProfile(enrollment: $0) }
	}

	package var supportsSystemAutoFill: Bool { keychain != nil }

	package func list() throws -> [Listing] {
		guard let keychain else { return try local.list() }
		var profiles: [UUID: UUID] = [:]
		for value in try keychain.faceValues(service: Self.faceService) {
			let profile = try JSONDecoder().decode(PasskeyProfile.self, from: value)
			profiles[profile.face.id] = profile.id
		}
		return try accounts(keychain: keychain).map { account in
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
		let profile = try profile(for: face.id, keychain: keychain) ?? enroll(face, keychain: keychain)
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
		if let previous {
			let previousMetadata = try previous.metadata()
			let newPasswordData: Data?
			let previousPasswordData: Data?
			if let password, !password.isEmpty {
				guard let existingData = try keychain.readData(
					service: Self.passwordService,
					account: previous.storageKey,
					generic: previousMetadata
				) else {
					throw WebsitePasswordError.changed
				}
				previousPasswordData = existingData
				newPasswordData = Data(password.utf8)
			} else {
				previousPasswordData = nil
				newPasswordData = nil
			}
			try checkWriteStatus(keychain.update(
				service: Self.passwordService,
				account: previous.storageKey,
				generic: previousMetadata,
				newAccount: previous.storageKey != updated.storageKey ? updated.storageKey : nil,
				newGeneric: metadata,
				newData: newPasswordData
			))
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
				_ = keychain.update(
					service: Self.passwordService,
					account: updated.storageKey,
					generic: metadata,
					newAccount: previous.storageKey != updated.storageKey ? previous.storageKey : nil,
					newGeneric: previousMetadata,
					newData: previousPasswordData
				)
				throw error
			}
		} else {
			guard let password, !password.isEmpty else { throw WebsitePasswordError.missingPassword }
			try checkWriteStatus(keychain.add(
				service: Self.passwordService,
				account: updated.storageKey,
				generic: metadata,
				data: Data(password.utf8)
			))
			if let parsedTOTP {
				do {
					try addKeychainTOTP(parsedTOTP, keychain: keychain, account: updated, metadata: metadata)
				} catch {
					_ = keychain.delete(service: Self.passwordService, account: updated.storageKey, generic: metadata)
					throw error
				}
			}
		}
	}

	private func addKeychainTOTP(
		_ configuration: TOTPConfiguration,
		keychain: any WebsiteKeychainClient,
		account: WebsitePasswordAccount,
		metadata: Data
	) throws {
		try checkWriteStatus(keychain.add(
			service: Self.totpService,
			account: account.storageKey,
			generic: metadata,
			data: try JSONEncoder().encode(configuration)
		))
	}

	private func syncKeychainTOTP(
		_ update: TOTPUpdate,
		parsed: TOTPConfiguration?,
		keychain: any WebsiteKeychainClient,
		previous: WebsitePasswordAccount,
		previousMetadata: Data,
		updated: WebsitePasswordAccount,
		metadata: Data
	) throws {
		let movedAccount = previous.storageKey != updated.storageKey ? updated.storageKey : nil
		switch update {
		case .keep:
			guard previous.hasTOTP else { return }
			try checkWriteStatus(keychain.update(
				service: Self.totpService,
				account: previous.storageKey,
				generic: previousMetadata,
				newAccount: movedAccount,
				newGeneric: metadata,
				newData: nil
			))
		case .clear:
			guard previous.hasTOTP else { return }
			let status = keychain.delete(
				service: Self.totpService,
				account: previous.storageKey,
				generic: previousMetadata
			)
			guard status == errSecSuccess || status == errSecItemNotFound else {
				throw PasskeyError.keychain(status)
			}
		case .set:
			guard let parsed else { return }
			let encoded = try JSONEncoder().encode(parsed)
			if previous.hasTOTP {
				let status = keychain.update(
					service: Self.totpService,
					account: previous.storageKey,
					generic: previousMetadata,
					newAccount: movedAccount,
					newGeneric: metadata,
					newData: encoded
				)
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
		try checkWriteStatus(keychain.delete(
			service: Self.passwordService,
			account: account.storageKey,
			generic: metadata
		))
		if account.hasTOTP {
			let status = keychain.delete(
				service: Self.totpService,
				account: account.storageKey,
				generic: metadata
			)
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
			for id in ids { try keychain.deleteFace(service: Self.faceService, account: id.uuidString) }
		} else {
			let status = keychain.delete(service: Self.faceService, account: nil, generic: nil)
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
		guard let keychain else {
			return try local.candidates(matchingHost: host, includeRelated: includeRelated)
		}
		// Restrict metadata to matching hosts before touching matching face profiles.
		let ranked = Self.rankMatches(try accounts(keychain: keychain), forHost: host, includeRelated: includeRelated)
		var profilesByFaceID: [UUID: PasskeyProfile?] = [:]
		return try ranked.filter { match in
			let account = match.account
			let profile: PasskeyProfile?
			if let cached = profilesByFaceID[account.faceID] {
				profile = cached
			} else {
				profile = try self.profile(for: account.faceID, keychain: keychain)
				profilesByFaceID[account.faceID] = profile
			}
			guard let profile else { return false }
			return account.matches(host: account.host, profileID: profile.id)
		}
	}

	package func verifiedProfile(for account: WebsitePasswordAccount, host: String) throws -> PasskeyProfile {
		guard let keychain else { return try local.profile(for: account, target: host) }
		guard account.host == host, let profile = try profile(for: account.faceID, keychain: keychain),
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
		guard let bytes = try keychain.readData(
			service: Self.passwordService,
			account: account.storageKey,
			generic: try account.metadata()
		), let password = String(data: bytes, encoding: .utf8),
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
		try verifyKeychainAccount(account, host: host, keychain: keychain)
		guard account.hasTOTP else { return nil }
		guard let bytes = try keychain.readData(
			service: Self.totpService,
			account: account.storageKey,
			generic: try account.metadata()
		) else {
			throw WebsitePasswordError.changed
		}
		let configuration = try JSONDecoder().decode(TOTPConfiguration.self, from: bytes)
		try verifyKeychainAccount(account, host: host, keychain: keychain)
		return configuration.code(at: date)
	}

	private func verifyKeychainAccount(_ account: WebsitePasswordAccount, host: String, keychain: any WebsiteKeychainClient) throws {
		_ = try verifiedProfile(for: account, host: host)
		guard try keychain.itemExists(
			service: Self.passwordService,
			account: account.storageKey,
			generic: try account.metadata()
		) else {
			throw WebsitePasswordError.changed
		}
	}

	private func accounts(keychain: any WebsiteKeychainClient) throws -> [WebsitePasswordAccount] {
		try keychain.allGenericMetadata(service: Self.passwordService).map { data in
			try JSONDecoder().decode(WebsitePasswordAccount.self, from: data)
		}.sorted { ($0.host, $0.username, $0.id.uuidString) < ($1.host, $1.username, $1.id.uuidString) }
	}

	private func profile(for faceID: UUID, keychain: any WebsiteKeychainClient) throws -> PasskeyProfile? {
		try keychain.readFace(service: Self.faceService, account: faceID.uuidString).map {
			let profile = try JSONDecoder().decode(PasskeyProfile.self, from: $0)
			guard profile.face.id == faceID else { throw WebsitePasswordError.changed }
			return profile
		}
	}

	private func enroll(_ face: FaceEnrollment, keychain: any WebsiteKeychainClient) throws -> PasskeyProfile {
		let profile: PasskeyProfile
		do { profile = try makeProfile(face) }
		catch { throw WebsitePasswordError.faceUnavailable }
		do {
			try keychain.addFace(JSONEncoder().encode(profile), service: Self.faceService, account: face.id.uuidString)
			return profile
		} catch PasskeyError.keychain(errSecDuplicateItem) {
			guard let current = try self.profile(for: face.id, keychain: keychain) else { throw WebsitePasswordError.changed }
			return current
		}
	}
}
