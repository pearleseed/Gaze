import Foundation
import GazeCore
import GazeRecognition

// The normal app and its browser helper share the app's SecureVault. The
// system AutoFill extension continues to use its provisioned Keychain group.
package struct LocalFillStorage: Sendable {
	package enum Scope: String, Sendable { case website, application }
	private struct Entry: Codable {
		let account: WebsitePasswordAccount
		let secretID: UUID
	}
	private struct Index: Codable {
		var entries: [Entry] = []
		var faces: [PasskeyProfile] = []
	}

	private static let lock = NSLock()
	private let scope: Scope
	package init(scope: Scope) { self.scope = scope }
	private var indexKey: String { "fill-index-v1-\(scope.rawValue)" }
	private func secretKey(_ id: UUID) -> String { "fill-secret-v1-\(scope.rawValue)-\(id.uuidString)" }

	private func index() throws -> Index {
		try SecureVault.load(Index.self, from: indexKey) ?? Index()
	}

	package func list() throws -> [WebsitePasswordStore.Listing] {
		try listings(for: nil)
	}

	package func candidates(host: String) throws -> [WebsitePasswordAccount] {
		try listings(for: host).compactMap { $0.canFill ? $0.account : nil }
	}

	private func listings(for host: String?) throws -> [WebsitePasswordStore.Listing] {
		let snapshot = try index()
		return snapshot.entries.lazy.filter { host == nil || $0.account.host == host }.map { entry in
			let account = entry.account
			return .init(account: account, canFill: snapshot.faces.contains {
				$0.face.id == account.faceID && $0.id == account.profileID
			})
		}.sorted { ($0.account.host, $0.account.username) < ($1.account.host, $1.account.username) }
	}

	package func save(target: String, username: String, password: String?, face: FaceEnrollment,
		replacing previous: WebsitePasswordAccount?) throws {
		try Self.lock.withLock {
			var snapshot = try index()
			let old = snapshot.entries.first(where: { $0.account == previous })
			if previous != nil && old == nil { throw WebsitePasswordError.changed }
			guard !username.isEmpty else { throw WebsitePasswordError.missingUsername }
			guard face.isEnabled else { throw WebsitePasswordError.faceUnavailable }
			if password?.isEmpty != false && (old?.account.host != target || old?.account.username != username) {
				throw WebsitePasswordError.missingPassword
			}
			if snapshot.entries.contains(where: { $0.account.id != previous?.id && $0.account.host == target && $0.account.username == username }) {
				throw WebsitePasswordError.duplicate
			}
			let profile: PasskeyProfile
			if let existing = snapshot.faces.first(where: { $0.face.id == face.id }) { profile = existing }
			else {
				do { profile = try PasskeyProfile(enrollment: face) }
				catch { throw WebsitePasswordError.faceUnavailable }
				snapshot.faces.append(profile)
			}
			let secretID: UUID
			if let password, !password.isEmpty {
				secretID = UUID()
				try SecureVault.store(password, as: secretKey(secretID))
			} else if let old { secretID = old.secretID }
			else { throw WebsitePasswordError.missingPassword }

			let account = WebsitePasswordAccount(id: previous?.id ?? UUID(), host: target, username: username,
				faceID: face.id, profileID: profile.id, revision: UUID())
			snapshot.entries.removeAll { $0.account.id == account.id }
			snapshot.entries.append(Entry(account: account, secretID: secretID))
			discardUnusedFaces(in: &snapshot)
			do { try SecureVault.store(snapshot, as: indexKey) }
			catch {
				if secretID != old?.secretID { try? SecureVault.remove(secretKey(secretID)) }
				throw error
			}
			if let old, old.secretID != secretID { try? SecureVault.remove(secretKey(old.secretID)) }
		}
	}

	package func remove(_ account: WebsitePasswordAccount) throws {
		try Self.lock.withLock {
			var snapshot = try index()
			guard let record = snapshot.entries.first(where: { $0.account == account }) else { throw WebsitePasswordError.changed }
			snapshot.entries.removeAll { $0.account == account }
			discardUnusedFaces(in: &snapshot)
			try SecureVault.store(snapshot, as: indexKey)
			try SecureVault.remove(secretKey(record.secretID))
		}
	}

	package func revokeFaces(_ ids: Set<UUID>?) throws {
		try Self.lock.withLock {
			var snapshot = try index()
			let previousCount = snapshot.faces.count
			snapshot.faces.removeAll { ids?.contains($0.face.id) ?? true }
			if snapshot.faces.count != previousCount { try SecureVault.store(snapshot, as: indexKey) }
		}
	}

	package func profile(for account: WebsitePasswordAccount, target: String) throws -> PasskeyProfile {
		try active(account, target: target, in: index()).1
	}

	package func password(afterVerifying account: WebsitePasswordAccount, target: String) throws -> String {
		let (entry, _) = try active(account, target: target, in: index())
		guard let password = try SecureVault.load(String.self, from: secretKey(entry.secretID)), !password.isEmpty else {
			throw WebsitePasswordError.changed
		}
		_ = try active(account, target: target, in: index())
		return password
	}

	private func active(_ account: WebsitePasswordAccount, target: String, in index: Index) throws -> (Entry, PasskeyProfile) {
		guard account.host == target, let entry = index.entries.first(where: { $0.account == account }),
			let profile = index.faces.first(where: { $0.id == account.profileID && $0.face.id == account.faceID }) else {
			throw WebsitePasswordError.changed
		}
		return (entry, profile)
	}

	private func discardUnusedFaces(in index: inout Index) {
		let used = Set(index.entries.map(\.account.profileID))
		index.faces.removeAll { !used.contains($0.id) }
	}
}
