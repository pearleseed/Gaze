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
	private struct Index: Codable {
		var entries: [Entry] = []
		var faces: [PasskeyProfile] = []
	}

	private static let lock = NSLock()
	private let scope: Scope
	private let vault: any LocalFillVault
	private let lockDirectory: URL
	private let makeProfile: @Sendable (FaceEnrollment) throws -> PasskeyProfile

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

	private func listings(for host: String?) throws -> [WebsitePasswordStore.Listing] {
		let snapshot = try index()
		return snapshot.entries.lazy.filter { host == nil || $0.account.host == host }.map { entry in
			let account = entry.account
			return .init(
				account: account,
				canFill: snapshot.faces.contains {
					$0.face.id == account.faceID && $0.id == account.profileID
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
		try Self.lock.withLock {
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

				let profile: PasskeyProfile
				if let existing = snapshot.faces.first(where: { $0.face.id == face.id }) {
					profile = existing
				} else {
					do { profile = try makeProfile(face) } catch { throw WebsitePasswordError.faceUnavailable }
					snapshot.faces.append(profile)
				}

				let secretID: UUID
				if let password, !password.isEmpty {
					secretID = UUID()
					try vault.store(password, as: secretKey(secretID))
				} else if let old {
					secretID = old.secretID
				} else {
					throw WebsitePasswordError.missingPassword
				}

				let totpSecretID: UUID?
				switch totp {
				case .keep:
					totpSecretID = old?.totpSecretID
				case .clear:
					totpSecretID = nil
				case .set:
					guard let parsedTOTP else { throw TOTPError.invalidSecret }
					let newTOTPID = UUID()
					do {
						try vault.store(parsedTOTP, as: totpKey(newTOTPID))
					} catch {
						if secretID != old?.secretID { try? vault.remove(secretKey(secretID)) }
						throw error
					}
					totpSecretID = newTOTPID
				}

				let account = WebsitePasswordAccount(
					id: previous?.id ?? UUID(),
					host: target,
					username: username,
					faceID: face.id,
					profileID: profile.id,
					revision: UUID(),
					hasTOTP: totpSecretID != nil
				)
				snapshot.entries.removeAll { $0.account.id == account.id }
				snapshot.entries.append(Entry(account: account, secretID: secretID, totpSecretID: totpSecretID))
				discardUnusedFaces(in: &snapshot)
				do { try vault.store(snapshot, as: indexKey) } catch {
					if secretID != old?.secretID { try? vault.remove(secretKey(secretID)) }
					if let totpSecretID, totpSecretID != old?.totpSecretID { try? vault.remove(totpKey(totpSecretID)) }
					throw error
				}
				if let old, old.secretID != secretID { try? vault.remove(secretKey(old.secretID)) }
				if let oldTOTPID = old?.totpSecretID, oldTOTPID != totpSecretID {
					try? vault.remove(totpKey(oldTOTPID))
				}
			}
		}
	}

	package func remove(_ account: WebsitePasswordAccount) throws {
		try Self.lock.withLock {
			try withFileLock {
				var snapshot = try index()
				guard let record = snapshot.entries.first(where: { $0.account == account }) else {
					throw WebsitePasswordError.changed
				}
				snapshot.entries.removeAll { $0.account == account }
				discardUnusedFaces(in: &snapshot)
				try vault.store(snapshot, as: indexKey)
				var removalError: (any Error)?
				do { try vault.remove(secretKey(record.secretID)) } catch { removalError = error }
				if let totpSecretID = record.totpSecretID {
					do { try vault.remove(totpKey(totpSecretID)) } catch {
						if removalError == nil { removalError = error }
					}
				}
				if let removalError { throw removalError }
			}
		}
	}

	package func revokeFaces(_ ids: Set<UUID>?) throws {
		try Self.lock.withLock {
			try withFileLock {
				var snapshot = try index()
				let previousCount = snapshot.faces.count
				snapshot.faces.removeAll { ids?.contains($0.face.id) ?? true }
				if snapshot.faces.count != previousCount { try vault.store(snapshot, as: indexKey) }
			}
		}
	}

	package func profile(for account: WebsitePasswordAccount, target: String) throws -> PasskeyProfile {
		try active(account, target: target, in: index()).1
	}

	package func password(afterVerifying account: WebsitePasswordAccount, target: String) throws -> String {
		let (entry, _) = try active(account, target: target, in: index())
		guard let password = try vault.load(String.self, from: secretKey(entry.secretID)), !password.isEmpty else {
			throw WebsitePasswordError.changed
		}
		_ = try active(account, target: target, in: index())
		return password
	}

	package func totp(afterVerifying account: WebsitePasswordAccount, target: String, at date: Date = Date()) throws
		-> TOTPCode?
	{
		let (entry, _) = try active(account, target: target, in: index())
		guard let totpSecretID = entry.totpSecretID else {
			if account.hasTOTP { throw WebsitePasswordError.changed }
			return nil
		}
		guard let configuration = try vault.load(TOTPConfiguration.self, from: totpKey(totpSecretID)) else {
			throw WebsitePasswordError.changed
		}
		_ = try active(account, target: target, in: index())
		return configuration.code(at: date)
	}

	private func active(_ account: WebsitePasswordAccount, target: String, in index: Index) throws -> (
		Entry, PasskeyProfile
	) {
		guard account.host == target, let entry = index.entries.first(where: { $0.account == account }),
			let profile = index.faces.first(where: { $0.id == account.profileID && $0.face.id == account.faceID })
		else {
			throw WebsitePasswordError.changed
		}
		return (entry, profile)
	}

	private func discardUnusedFaces(in index: inout Index) {
		let used = Set(index.entries.map(\.account.profileID))
		index.faces.removeAll { !used.contains($0.id) }
	}
}
