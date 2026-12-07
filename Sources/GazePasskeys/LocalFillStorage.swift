import Darwin
import Foundation
import GazeCore
import GazeRecognition

protocol LocalFillVault: Sendable {
	func load<T: Decodable>(_ type: T.Type, from key: String) throws -> T?
	func store<T: Encodable>(_ value: T, as key: String) throws
	func remove(_ key: String) throws
}

private struct LiveLocalFillVault: LocalFillVault {
	func load<T: Decodable>(_ type: T.Type, from key: String) throws -> T? {
		try SecureVault.load(type, from: key)
	}

	func store<T: Encodable>(_ value: T, as key: String) throws {
		try SecureVault.store(value, as: key)
	}

	func remove(_ key: String) throws {
		try SecureVault.remove(key)
	}
}

// The normal app and its browser helper share the app's SecureVault. The
// system AutoFill extension continues to use its provisioned Keychain group.
package struct LocalFillStorage: Sendable {
	package enum Scope: String, Sendable { case website, application }
	private struct Entry: Codable {
		let account: WebsitePasswordAccount
		let secretID: UUID
		let totpSecretID: UUID?

		init(account: WebsitePasswordAccount, secretID: UUID, totpSecretID: UUID? = nil) {
			self.account = account
			self.secretID = secretID
			self.totpSecretID = totpSecretID
		}

		init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			account = try container.decode(WebsitePasswordAccount.self, forKey: .account)
			secretID = try container.decode(UUID.self, forKey: .secretID)
			totpSecretID = try container.decodeIfPresent(UUID.self, forKey: .totpSecretID)
		}
	}
	private struct FaceRef: Codable, Equatable {
		let faceID: UUID
		let profileID: UUID
	}
	private struct Index: Codable {
		var entries: [Entry] = []
		var faces: [PasskeyProfile] = []
		var faceRefs: [FaceRef]?

		init(entries: [Entry] = [], faces: [PasskeyProfile] = [], faceRefs: [FaceRef]? = nil) {
			self.entries = entries
			self.faces = faces
			self.faceRefs = faceRefs
		}

		init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			entries = try container.decodeIfPresent([Entry].self, forKey: .entries) ?? []
			faces = try container.decodeIfPresent([PasskeyProfile].self, forKey: .faces) ?? []
			faceRefs = try container.decodeIfPresent([FaceRef].self, forKey: .faceRefs)
		}
	}

	private static let websiteLock = NSLock()
	private static let applicationLock = NSLock()
	private let scope: Scope
	private let vault: any LocalFillVault
	private let lockDirectory: URL
	private let makeProfile: @Sendable (FaceEnrollment) throws -> PasskeyProfile

	private var scopeLock: NSLock {
		switch scope {
		case .website: Self.websiteLock
		case .application: Self.applicationLock
		}
	}

	package init(scope: Scope) {
		self.init(scope: scope, vault: LiveLocalFillVault())
	}

	init(
		scope: Scope,
		vault: any LocalFillVault = LiveLocalFillVault(),
		lockDirectory: URL = FileManager.default.temporaryDirectory,
		makeProfile: @escaping @Sendable (FaceEnrollment) throws -> PasskeyProfile = {
			try PasskeyProfile(enrollment: $0)
		}
	) {
		self.scope = scope
		self.vault = vault
		self.lockDirectory = lockDirectory
		self.makeProfile = makeProfile
	}

	private var indexKey: String { "fill-index-v1-\(scope.rawValue)" }
	private func secretKey(_ id: UUID) -> String { "fill-secret-v1-\(scope.rawValue)-\(id.uuidString)" }
	private func totpKey(_ id: UUID) -> String { "fill-totp-v1-\(scope.rawValue)-\(id.uuidString)" }
	private func faceKey(_ profileID: UUID) -> String { "fill-face-v1-\(scope.rawValue)-\(profileID.uuidString)" }
	private var lockFileURL: URL {
		lockDirectory.appendingPathComponent("com.pearleseed.Gaze.local-fill-\(scope.rawValue).lock")
	}

	func withFileLock<T>(_ body: () throws -> T) throws -> T {
		let fd = open(lockFileURL.path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, S_IRUSR | S_IWUSR)
		guard fd >= 0 else {
			throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
		}
		defer {
			_ = flock(fd, LOCK_UN)
			close(fd)
		}
		while flock(fd, LOCK_EX) != 0 {
			if errno == EINTR { continue }
			throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
		}
		return try body()
	}

	private func index() throws -> Index {
		try vault.load(Index.self, from: indexKey) ?? Index()
	}

	package func list() throws -> [WebsitePasswordStore.Listing] {
		try listings(for: nil)
	}

	package func candidates(host: String) throws -> [WebsitePasswordAccount] {
		try candidates(matchingHost: host, includeRelated: false).map(\.account)
	}

	package func candidates(matchingHost host: String, includeRelated: Bool = true) throws -> [WebsitePasswordStore
		.Match]
	{
		let activeAccounts = try listings(for: nil).compactMap { $0.canFill ? $0.account : nil }
		return WebsitePasswordStore.rankMatches(activeAccounts, forHost: host, includeRelated: includeRelated)
	}

	private func effectiveFaceRefs(in snapshot: Index) -> [FaceRef] {
		snapshot.faceRefs ?? snapshot.faces.map { FaceRef(faceID: $0.face.id, profileID: $0.id) }
	}

	private func listings(for host: String?) throws -> [WebsitePasswordStore.Listing] {
		let snapshot = try index()
		let refs = effectiveFaceRefs(in: snapshot)
		return snapshot.entries.lazy.filter { host == nil || $0.account.host == host }.map { entry in
			let account = entry.account
			return .init(
				account: account,
				canFill: refs.contains {
					$0.faceID == account.faceID && $0.profileID == account.profileID
				})
		}.sorted { ($0.account.host, $0.account.username) < ($1.account.host, $1.account.username) }
	}

	package func save(
		target: String,
		username: String,
		password: String?,
		totp: TOTPUpdate = .keep,
		face: FaceEnrollment,
		replacing previous: WebsitePasswordAccount?
	) throws {
		try scopeLock.withLock {
			try withFileLock {
				var snapshot = try index()
				let old = snapshot.entries.first(where: { $0.account == previous })
				if previous != nil && old == nil { throw WebsitePasswordError.changed }
				guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
				guard face.isEnabled else { throw WebsitePasswordError.faceUnavailable }
				if password?.isEmpty != false && (old?.account.host != target || old?.account.username != username) {
					throw WebsitePasswordError.missingPassword
				}
				if snapshot.entries.contains(where: {
					$0.account.id != previous?.id && $0.account.host == target && $0.account.username == username
				}) {
					throw WebsitePasswordError.duplicate
				}
				let parsedTOTP: TOTPConfiguration? =
					switch totp {
					case .keep, .clear: nil
					case .set(let rawSecret): try TOTPConfiguration.parse(rawSecret)
					}

				let previousRefs = effectiveFaceRefs(in: snapshot)
				var refs = previousRefs
				var rollbackKeys: [String] = []
				let secretID: UUID
				let totpSecretID: UUID?
				do {
					let profileID = try resolveProfileID(
						for: face,
						in: snapshot,
						refs: &refs,
						rollbackKeys: &rollbackKeys
					)

					if let password, !password.isEmpty {
						secretID = UUID()
						let key = secretKey(secretID)
						try vault.store(password, as: key)
						rollbackKeys.append(key)
					} else if let old {
						secretID = old.secretID
					} else {
						throw WebsitePasswordError.missingPassword
					}

					switch totp {
					case .keep:
						totpSecretID = old?.totpSecretID
					case .clear:
						totpSecretID = nil
					case .set:
						guard let parsedTOTP else { throw TOTPError.invalidSecret }
						let newTOTPID = UUID()
						let key = totpKey(newTOTPID)
						try vault.store(parsedTOTP, as: key)
						rollbackKeys.append(key)
						totpSecretID = newTOTPID
					}

					let account = WebsitePasswordAccount(
						id: previous?.id ?? UUID(),
						host: target,
						username: username,
						faceID: face.id,
						profileID: profileID,
						revision: UUID(),
						hasTOTP: totpSecretID != nil
					)
					snapshot.entries.removeAll { $0.account.id == account.id }
					snapshot.entries.append(Entry(account: account, secretID: secretID, totpSecretID: totpSecretID))
					let usedProfileIDs = Set(snapshot.entries.map(\.account.profileID))
					refs.removeAll { !usedProfileIDs.contains($0.profileID) }
					try storeMigratedIndex(&snapshot, refs: refs, rollbackKeys: &rollbackKeys)
				} catch {
					rollbackStoredKeys(rollbackKeys)
					throw error
				}
				if let old, old.secretID != secretID { try? vault.remove(secretKey(old.secretID)) }
				if let oldTOTPID = old?.totpSecretID, oldTOTPID != totpSecretID {
					try? vault.remove(totpKey(oldTOTPID))
				}
				var cleanupError: (any Error)?
				removeUnusedFaceBlobs(previousRefs: previousRefs, keptRefs: refs, firstError: &cleanupError)
			}
		}
	}

	package func remove(_ account: WebsitePasswordAccount) throws {
		try scopeLock.withLock {
			try withFileLock {
				var snapshot = try index()
				guard let record = snapshot.entries.first(where: { $0.account == account }) else {
					throw WebsitePasswordError.changed
				}
				let previousRefs = effectiveFaceRefs(in: snapshot)
				snapshot.entries.removeAll { $0.account == account }
				let usedProfileIDs = Set(snapshot.entries.map(\.account.profileID))
				let remainingRefs = previousRefs.filter { usedProfileIDs.contains($0.profileID) }
				try commitMigratedIndex(&snapshot, refs: remainingRefs)
				var removalError: (any Error)?
				do { try vault.remove(secretKey(record.secretID)) } catch { removalError = error }
				if let totpSecretID = record.totpSecretID {
					do { try vault.remove(totpKey(totpSecretID)) } catch {
						if removalError == nil { removalError = error }
					}
				}
				removeUnusedFaceBlobs(previousRefs: previousRefs, keptRefs: remainingRefs, firstError: &removalError)
				if let removalError { throw removalError }
			}
		}
	}

	package func revokeFaces(_ ids: Set<UUID>?) throws {
		try scopeLock.withLock {
			try withFileLock {
				var snapshot = try index()
				let previousRefs = effectiveFaceRefs(in: snapshot)
				let remainingRefs = previousRefs.filter { !(ids?.contains($0.faceID) ?? true) }
				guard !snapshot.faces.isEmpty || remainingRefs.count != previousRefs.count else { return }
				try commitMigratedIndex(&snapshot, refs: remainingRefs)
				var removalError: (any Error)?
				removeUnusedFaceBlobs(previousRefs: previousRefs, keptRefs: remainingRefs, firstError: &removalError)
				if let removalError { throw removalError }
			}
		}
	}

	package func profile(for account: WebsitePasswordAccount, target: String) throws -> PasskeyProfile {
		let snapshot = try index()
		_ = try activeRef(account, target: target, in: snapshot)
		let loaded =
			try vault.load(PasskeyProfile.self, from: faceKey(account.profileID))
			?? snapshot.faces.first(where: { $0.id == account.profileID && $0.face.id == account.faceID })
		guard let profile = loaded, profile.id == account.profileID, profile.face.id == account.faceID else {
			throw WebsitePasswordError.changed
		}
		return profile
	}

	package func password(afterVerifying account: WebsitePasswordAccount, target: String) throws -> String {
		let entry = try activeRef(account, target: target, in: index())
		guard let password = try vault.load(String.self, from: secretKey(entry.secretID)), !password.isEmpty else {
			throw WebsitePasswordError.changed
		}
		_ = try activeRef(account, target: target, in: index())
		return password
	}

	package func totp(afterVerifying account: WebsitePasswordAccount, target: String, at date: Date = Date()) throws
		-> TOTPCode?
	{
		let entry = try activeRef(account, target: target, in: index())
		guard let totpSecretID = entry.totpSecretID else {
			if account.hasTOTP { throw WebsitePasswordError.changed }
			return nil
		}
		guard let configuration = try vault.load(TOTPConfiguration.self, from: totpKey(totpSecretID)) else {
			throw WebsitePasswordError.changed
		}
		_ = try activeRef(account, target: target, in: index())
		return configuration.code(at: date)
	}

	private func activeRef(_ account: WebsitePasswordAccount, target: String, in index: Index) throws -> Entry {
		let refs = effectiveFaceRefs(in: index)
		guard account.host == target,
			let entry = index.entries.first(where: { $0.account == account }),
			refs.contains(where: { $0.profileID == account.profileID && $0.faceID == account.faceID })
		else {
			throw WebsitePasswordError.changed
		}
		return entry
	}

	private func resolveProfileID(
		for face: FaceEnrollment,
		in snapshot: Index,
		refs: inout [FaceRef],
		rollbackKeys: inout [String]
	) throws -> UUID {
		if let legacy = snapshot.faces.first(where: { $0.face.id == face.id }) {
			if !refs.contains(where: { $0.profileID == legacy.id }) {
				refs.append(FaceRef(faceID: face.id, profileID: legacy.id))
			}
			return legacy.id
		}
		if let existingRef = refs.first(where: { $0.faceID == face.id }) {
			if let existing = try vault.load(PasskeyProfile.self, from: faceKey(existingRef.profileID)),
				existing.id == existingRef.profileID,
				existing.face.id == face.id
			{
				return existingRef.profileID
			}
			refs.removeAll { $0.profileID == existingRef.profileID }
		}
		let profile: PasskeyProfile
		do { profile = try makeProfile(face) } catch { throw WebsitePasswordError.faceUnavailable }
		let key = faceKey(profile.id)
		try vault.store(profile, as: key)
		rollbackKeys.append(key)
		refs.append(FaceRef(faceID: face.id, profileID: profile.id))
		return profile.id
	}

	private func commitMigratedIndex(_ snapshot: inout Index, refs: [FaceRef]) throws {
		var rollbackKeys: [String] = []
		do {
			try storeMigratedIndex(&snapshot, refs: refs, rollbackKeys: &rollbackKeys)
		} catch {
			rollbackStoredKeys(rollbackKeys)
			throw error
		}
	}

	private func storeMigratedIndex(
		_ snapshot: inout Index,
		refs: [FaceRef],
		rollbackKeys: inout [String]
	) throws {
		try migrateRemainingLegacyFaces(in: snapshot, keeping: refs, rollbackKeys: &rollbackKeys)
		snapshot.faceRefs = refs
		snapshot.faces = []
		try vault.store(snapshot, as: indexKey)
	}

	private func removeUnusedFaceBlobs(
		previousRefs: [FaceRef],
		keptRefs: [FaceRef],
		firstError: inout (any Error)?
	) {
		let keptProfileIDs = Set(keptRefs.map(\.profileID))
		for ref in previousRefs where !keptProfileIDs.contains(ref.profileID) {
			do { try vault.remove(faceKey(ref.profileID)) } catch {
				if firstError == nil { firstError = error }
			}
		}
	}

	private func migrateRemainingLegacyFaces(
		in snapshot: Index,
		keeping refs: [FaceRef],
		rollbackKeys: inout [String]
	) throws {
		guard !snapshot.faces.isEmpty else { return }
		let keptIDs = Set(refs.map(\.profileID))
		let alreadyStored = Set(rollbackKeys)
		for legacyProfile in snapshot.faces where keptIDs.contains(legacyProfile.id) {
			let key = faceKey(legacyProfile.id)
			guard !alreadyStored.contains(key) else { continue }
			try vault.store(legacyProfile, as: key)
			rollbackKeys.append(key)
		}
	}

	private func rollbackStoredKeys(_ keys: [String]) {
		for key in keys {
			try? vault.remove(key)
		}
	}
}
