import AuthenticationServices
import CryptoKit
import Foundation
import GazeCamera
import GazeRecognition
import Security

package struct PasskeyProfile: Sendable, Codable {
	package let id: UUID
	package let face: FaceEnrollment

	package init(enrollment: FaceEnrollment) throws {
		guard enrollment.isEnabled, enrollment.embedder.hasPrefix("coreml:"),
			enrollment.prints.count >= 2,
			enrollment.prints.allSatisfy({ $0.source == enrollment.embedder }),
			(try? CameraDevice.trusted(pinnedID: enrollment.cameraID)) != nil
		else {
			throw PasskeyError.faceUnavailable
		}
		id = UUID()
		// Snapshot only the original full-face templates. App unlock learning never authorizes a passkey.
		face = FaceEnrollment(
			id: enrollment.id, name: enrollment.name, prints: enrollment.prints,
			embedder: enrollment.embedder, cameraID: enrollment.cameraID, enrolledAt: enrollment.enrolledAt)
	}
}

package struct GazePasskey: Codable, Sendable, Identifiable, Equatable {
	package let id: Data
	package let relyingParty: String
	package let username: String
	package let userHandle: Data
	let profileID: UUID

	package func isAuthorized(by profile: PasskeyProfile?) -> Bool { profileID == profile?.id }

	func matches(relyingParty: String, profileID: UUID, allowedIDs: Set<Data> = [], userHandle: Data? = nil) -> Bool {
		self.relyingParty == relyingParty && self.profileID == profileID
			&& (allowedIDs.isEmpty || allowedIDs.contains(id))
			&& (userHandle == nil || self.userHandle == userHandle)
	}

	var keychainAccount: String { id.base64EncodedString() }

	package func identity() -> ASPasskeyCredentialIdentity {
		ASPasskeyCredentialIdentity(
			relyingPartyIdentifier: relyingParty, userName: username,
			credentialID: id, userHandle: userHandle, recordIdentifier: keychainAccount)
	}
}

package enum PasskeyError: LocalizedError {
	case unavailable, faceUnavailable, noProfile, profileChanged, keyUnavailable, invalidRequest
	case faceFailed, temporarilyUnavailable, credentialMissing, excluded
	case keychain(OSStatus)

	package var errorDescription: String? {
		switch self {
		case .unavailable: "This build of Gaze does not have access to the Passkeys Keychain group."
		case .faceUnavailable:
			"Face verification needs an enrolled face, the recognition models, and the Mac’s built-in camera."
		case .noProfile: "Open Gaze Settings → Security to set up a face for Passkeys."
		case .profileChanged: "The face authorized for Passkeys changed. Close this request and try again."
		case .keyUnavailable: "Gaze needs the Secure Enclave to use this passkey."
		case .invalidRequest: "Gaze can’t complete this passkey request."
		case .faceFailed: "Gaze couldn’t verify your face. Try again or choose another sign-in method."
		case .temporarilyUnavailable: "Wait a moment before starting another face check."
		case .credentialMissing: "This passkey isn’t available for this account and website."
		case .excluded: "This account already has a matching passkey in Gaze."
		case .keychain(let status): "The Gaze Keychain returned error \(status)."
		}
	}
}

package struct PasskeyStore: Sendable {
	private struct Record: Codable {
		let credential: GazePasskey
		let wrappedKey: Data
	}

	private static let service = "com.pearleseed.Gaze.Passkeys"
	private static let profileAccount = "face-for-passkeys"
	private static let credentialService = service + ".credential"
	private static let attemptService = service + ".attempt"

	private static let cachedAccessGroup: String? = {
		guard let task = SecTaskCreateFromSelf(nil),
			let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String]
		else {
			return nil
		}
		return groups.first(where: { $0.hasSuffix("." + service) })
	}()

	private let accessGroup: String

	package init() throws {
		guard let group = Self.cachedAccessGroup else {
			throw PasskeyError.unavailable
		}
		accessGroup = group
	}

	package func profile() throws -> PasskeyProfile? {
		try read(service: Self.service, account: Self.profileAccount).map {
			try JSONDecoder().decode(PasskeyProfile.self, from: $0)
		}
	}

	package func setUp(_ profile: PasskeyProfile) throws {
		// Creating is exclusive. There is no implicit replacement of the signing authority.
		try add(JSONEncoder().encode(profile), service: Self.service, account: Self.profileAccount)
	}

	package func disableFace(associatedWith faceIDs: Set<UUID>? = nil) throws {
		guard let current = try profile(), faceIDs?.contains(current.face.id) ?? true else { return }
		try delete(service: Self.service, account: Self.profileAccount)
		ASCredentialIdentityStore.shared.removeAllCredentialIdentities { _, _ in }
	}

	package func credentials() throws -> [GazePasskey] {
		let decoder = JSONDecoder()
		return try values(service: Self.credentialService).map {
			try decoder.decode(Record.self, from: $0).credential
		}.sorted(by: Self.areOrdered)
	}

	package func credentials(forIDs ids: [Data]) throws -> [GazePasskey] {
		try Self.credentials(forIDs: ids) { account in
			try read(service: Self.credentialService, account: account)
		}
	}

	static func credentials(
		forIDs ids: [Data],
		read: (String) throws -> Data?
	) throws -> [GazePasskey] {
		guard !ids.isEmpty else { return [] }
		let decoder = JSONDecoder()
		var seen = Set<Data>()
		var matches: [GazePasskey] = []
		for id in ids where seen.insert(id).inserted {
			guard let data = try read(id.base64EncodedString()) else { continue }
			let record = try decoder.decode(Record.self, from: data)
			if record.credential.id == id {
				matches.append(record.credential)
			}
		}
		return matches.sorted(by: areOrdered)
	}

	private static func areOrdered(_ lhs: GazePasskey, _ rhs: GazePasskey) -> Bool {
		(lhs.relyingParty, lhs.username, lhs.keychainAccount)
			< (rhs.relyingParty, rhs.username, rhs.keychainAccount)
	}

	package func remove(_ credential: GazePasskey) throws {
		try delete(service: Self.credentialService, account: credential.keychainAccount)
	}

	func credential(id: Data, relyingParty: String, profileID: UUID, userHandle: Data? = nil) throws -> GazePasskey {
		try record(id: id, relyingParty: relyingParty, profileID: profileID, userHandle: userHandle).credential
	}

	func register(
		relyingParty: String, username: String, userHandle: Data, excluded: [Data],
		clientDataHash: Data, profileID: UUID
	) throws -> (GazePasskey, ASPasskeyRegistrationCredential) {
		guard try profile()?.id == profileID else { throw PasskeyError.profileChanged }
		try checkExclusions(excluded, relyingParty: relyingParty)
		guard SecureEnclave.isAvailable else { throw PasskeyError.keyUnavailable }
		let key = try SecureEnclave.P256.Signing.PrivateKey()
		var bytes = [UInt8](repeating: 0, count: 32)
		let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
		let credential = GazePasskey(
			id: Data(bytes), relyingParty: relyingParty, username: username,
			userHandle: userHandle, profileID: profileID)
		let attestation = try PasskeyWebAuthn.attestation(
			relyingParty: relyingParty, credentialID: credential.id,
			publicKey: key.publicKey.x963Representation)
		let response = ASPasskeyRegistrationCredential(
			relyingParty: relyingParty, clientDataHash: clientDataHash,
			credentialID: credential.id, attestationObject: attestation)
		let record = try JSONEncoder().encode(Record(credential: credential, wrappedKey: key.dataRepresentation))
		try add(record, service: Self.credentialService, account: credential.keychainAccount)
		return (credential, response)
	}

	func assert(_ credential: GazePasskey, clientDataHash: Data) throws -> ASPasskeyAssertionCredential {
		guard try profile()?.id == credential.profileID else { throw PasskeyError.profileChanged }
		let record = try record(
			id: credential.id, relyingParty: credential.relyingParty,
			profileID: credential.profileID, userHandle: credential.userHandle)
		let authData = try PasskeyWebAuthn.assertionData(relyingParty: credential.relyingParty)
		let input = try PasskeyWebAuthn.signatureInput(authenticatorData: authData, clientDataHash: clientDataHash)
		let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: record.wrappedKey)
		let signature = try key.signature(for: input).derRepresentation
		return ASPasskeyAssertionCredential(
			userHandle: credential.userHandle, relyingParty: credential.relyingParty,
			signature: signature, clientDataHash: clientDataHash, authenticatorData: authData,
			credentialID: credential.id)
	}

	func checkExclusions(_ excluded: [Data], relyingParty: String) throws {
		try Self.checkExclusions(excluded, relyingParty: relyingParty) { account in
			try read(service: Self.credentialService, account: account)
		}
	}

	static func checkExclusions(
		_ excluded: [Data],
		relyingParty: String,
		read: (String) throws -> Data?
	) throws {
		guard !excluded.isEmpty else { return }
		let decoder = JSONDecoder()
		var seen = Set<Data>()
		for id in excluded where seen.insert(id).inserted {
			guard let data = try read(id.base64EncodedString()) else { continue }
			let record = try decoder.decode(Record.self, from: data)
			if record.credential.id == id && record.credential.relyingParty == relyingParty {
				throw PasskeyError.excluded
			}
		}
	}

	// A five-second time slot is claimed atomically in the Keychain. A browser process
	// restart cannot clear it and distinct extension instances cannot reserve the same slot.
	func reserveScan(now: Date = .now) throws {
		let slot = Int64(now.timeIntervalSince1970 / 5)
		do {
			try add(Data([1]), service: Self.attemptService, account: String(slot))
		} catch PasskeyError.keychain(errSecDuplicateItem) {
			throw PasskeyError.temporarilyUnavailable
		}
		let query = query(service: Self.attemptService).merging([
			kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
		]) { _, new in new }
		var result: CFTypeRef?
		if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
			let records = result as? [[String: Any]]
		{
			for account in records.compactMap({ $0[kSecAttrAccount as String] as? String }) {
				if let time = Int64(account), time < slot - 1 {
					try? delete(service: Self.attemptService, account: account)
				}
			}
		}
	}

	private func record(id: Data, relyingParty: String, profileID: UUID, userHandle: Data?) throws -> Record {
		guard id.count == 32, let value = try read(service: Self.credentialService, account: id.base64EncodedString())
		else {
			throw PasskeyError.credentialMissing
		}
		let record = try JSONDecoder().decode(Record.self, from: value)
		guard record.credential.id == id,
			record.credential.matches(relyingParty: relyingParty, profileID: profileID, userHandle: userHandle)
		else {
			throw PasskeyError.credentialMissing
		}
		return record
	}

	func query(service: String, account: String? = nil) -> [CFString: Any] {
		var query: [CFString: Any] = [
			kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: accessGroup,
			kSecUseDataProtectionKeychain: true,
		]
		if let account { query[kSecAttrAccount] = account }
		return query
	}

	func read(service: String, account: String) throws -> Data? {
		var query = query(service: service, account: account)
		query[kSecReturnData] = true
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let data = result as? Data else { throw PasskeyError.keychain(status) }
		return data
	}

	func values(service: String) throws -> [Data] {
		var query = query(service: service)
		query[kSecReturnData] = true
		query[kSecMatchLimit] = kSecMatchLimitAll
		var result: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		if status == errSecItemNotFound { return [] }
		guard status == errSecSuccess, let data = result as? [Data] else { throw PasskeyError.keychain(status) }
		return data
	}

	func add(_ data: Data, service: String, account: String) throws {
		var query = query(service: service, account: account)
		query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		query[kSecValueData] = data
		let status = SecItemAdd(query as CFDictionary, nil)
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
	}

	func delete(service: String, account: String) throws {
		let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
		guard status == errSecSuccess || status == errSecItemNotFound else { throw PasskeyError.keychain(status) }
	}
}
