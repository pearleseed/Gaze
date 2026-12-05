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
			let original = url.host, let encodedHost = url.encodedHost, encodedHost == original
		else { return nil }
		let host = original.lowercased()
		guard PasskeyWebAuthn.isValidRelyingParty(host), host.contains("."),
			host.split(separator: ".").last?.utf8.contains(where: { (97...122).contains($0) }) == true
		else { return nil }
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
	case invalidWebsite, missingUsername, missingPassword, duplicate, unavailableWebsite, noAccounts, changed,
		faceUnavailable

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

internal struct LiveWebsiteKeychainClient: WebsiteKeychainClient {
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
