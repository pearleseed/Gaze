import AuthenticationServices
import Foundation
import GazeRecognition
import Security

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

	internal static let passwordService = "com.pearleseed.Gaze.WebsitePasswords.account"
	internal static let totpService = "com.pearleseed.Gaze.WebsitePasswords.totp"
	internal static let faceService = "com.pearleseed.Gaze.WebsitePasswords.face"
	internal let keychain: (any WebsiteKeychainClient)?
	internal let local: LocalFillStorage
	internal let makeProfile: @Sendable (FaceEnrollment) throws -> PasskeyProfile

	package init(keychain: PasskeyStore?) {
		self.keychain = keychain.map { LiveWebsiteKeychainClient(store: $0) }
		self.local = LocalFillStorage(scope: .website)
		self.makeProfile = { try PasskeyProfile(enrollment: $0) }
	}

	init(
		keychainClient: (any WebsiteKeychainClient)?,
		local: LocalFillStorage = LocalFillStorage(scope: .website),
		makeProfile: @escaping @Sendable (FaceEnrollment) throws -> PasskeyProfile = {
			try PasskeyProfile(enrollment: $0)
		}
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
		let decoder = JSONDecoder()
		var profiles: [UUID: UUID] = [:]
		for value in try keychain.faceValues(service: Self.faceService) {
			let profile = try decoder.decode(PasskeyProfile.self, from: value)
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
			return try local.save(
				target: host, username: username, password: password, totp: totp, face: face, replacing: previous)
		}
		guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
		if password?.isEmpty != false && (previous?.host != host || previous?.username != username) {
			throw WebsitePasswordError.missingPassword
		}
		let parsedTOTP: TOTPConfiguration? =
			switch totp {
			case .keep, .clear: nil
			case .set(let rawSecret): try TOTPConfiguration.parse(rawSecret)
			}
		guard face.isEnabled else { throw WebsitePasswordError.faceUnavailable }
		let profile = try profile(for: face.id, keychain: keychain) ?? enroll(face, keychain: keychain)
		let hasTOTP: Bool =
			switch totp {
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
			try updateKeychainEntry(
				previous: previous,
				updated: updated,
				metadata: metadata,
				password: password,
				totp: totp,
				parsedTOTP: parsedTOTP,
				keychain: keychain
			)
		} else {
			guard let password, !password.isEmpty else { throw WebsitePasswordError.missingPassword }
			try checkWriteStatus(
				keychain.add(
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

	private func updateKeychainEntry(
		previous: WebsitePasswordAccount,
		updated: WebsitePasswordAccount,
		metadata: Data,
		password: String?,
		totp: TOTPUpdate,
		parsedTOTP: TOTPConfiguration?,
		keychain: any WebsiteKeychainClient
	) throws {
		let previousMetadata = try previous.metadata()
		let willTouchTOTP =
			switch totp {
			case .keep, .clear: previous.hasTOTP
			case .set: true
			}
		let newPasswordData: Data?
		let previousPasswordData: Data?
		if let password, !password.isEmpty {
			if willTouchTOTP {
				guard
					let existingData = try keychain.readData(
						service: Self.passwordService,
						account: previous.storageKey,
						generic: previousMetadata
					)
				else {
					throw WebsitePasswordError.changed
				}
				previousPasswordData = existingData
			} else {
				previousPasswordData = nil
			}
			newPasswordData = Data(password.utf8)
		} else {
			previousPasswordData = nil
			newPasswordData = nil
		}
		try checkWriteStatus(
			keychain.update(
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
	}

	private func addKeychainTOTP(
		_ configuration: TOTPConfiguration,
		keychain: any WebsiteKeychainClient,
		account: WebsitePasswordAccount,
		metadata: Data
	) throws {
		try checkWriteStatus(
			keychain.add(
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
			try checkWriteStatus(
				keychain.update(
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
		try checkWriteStatus(
			keychain.delete(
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
}
