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

	private static let passwordService = "com.pearleseed.Gaze.WebsitePasswords.account"
	private static let faceService = "com.pearleseed.Gaze.WebsitePasswords.face"
	private let keychain: PasskeyStore?
	private let local = LocalFillStorage(scope: .website)

	package init(keychain: PasskeyStore?) { self.keychain = keychain }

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

	package func save(website: String, username: String, password: String?, face: FaceEnrollment,
		replacing previous: WebsitePasswordAccount?) throws {
		guard let host = WebsitePasswordSite.host(fromInput: website) else { throw WebsitePasswordError.invalidWebsite }
		let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
		guard let keychain else { return try local.save(target: host, username: username, password: password, face: face, replacing: previous) }
		guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
		if password?.isEmpty != false && (previous?.host != host || previous?.username != username) {
			throw WebsitePasswordError.missingPassword
		}
		guard face.isEnabled else { throw WebsitePasswordError.faceUnavailable }
		let profile = try profile(for: face.id) ?? enroll(face)
		let updated = WebsitePasswordAccount(id: previous?.id ?? UUID(), host: host, username: username,
			faceID: face.id, profileID: profile.id, revision: UUID())
		let metadata = try updated.metadata()
		var lookup = keychain.query(service: Self.passwordService, account: previous?.storageKey ?? updated.storageKey)
		let status: OSStatus
		if let previous {
			lookup[kSecAttrGeneric] = try previous.metadata()
			var changes: [CFString: Any] = [kSecAttrGeneric: metadata]
			if previous.storageKey != updated.storageKey { changes[kSecAttrAccount] = updated.storageKey }
			if let password, !password.isEmpty { changes[kSecValueData] = Data(password.utf8) }
			status = SecItemUpdate(lookup as CFDictionary, changes as CFDictionary)
		} else {
			guard let password else { throw WebsitePasswordError.missingPassword }
			lookup[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
			lookup[kSecAttrGeneric] = metadata
			lookup[kSecValueData] = Data(password.utf8)
			status = SecItemAdd(lookup as CFDictionary, nil)
		}
		try checkWriteStatus(status)
	}

	package func remove(_ account: WebsitePasswordAccount) throws {
		guard let keychain else { return try local.remove(account) }
		var query = keychain.query(service: Self.passwordService, account: account.storageKey)
		query[kSecAttrGeneric] = try account.metadata()
		try checkWriteStatus(SecItemDelete(query as CFDictionary))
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

	package func candidates(host: String) throws -> [WebsitePasswordAccount] {
		guard keychain != nil else {
			return try local.candidates(host: host)
		}
		// Restrict metadata to the requesting host before touching matching face profiles.
		return try accounts().filter { account in
			guard account.host == host, let profile = try profile(for: account.faceID) else { return false }
			return account.matches(host: host, profileID: profile.id)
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
		var query = keychain.query(service: Self.passwordService, account: account.storageKey)
		query[kSecAttrGeneric] = try account.metadata()
		query[kSecReturnData] = true
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { throw WebsitePasswordError.changed }
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		guard let bytes = result as? Data, let password = String(data: bytes, encoding: .utf8),
			!password.isEmpty else { throw WebsitePasswordError.changed }
		_ = try verifiedProfile(for: account, host: host)
		return ASPasswordCredential(user: account.username, password: password)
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
