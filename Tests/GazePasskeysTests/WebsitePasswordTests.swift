import AuthenticationServices
import Darwin
import Foundation
import Synchronization
import Testing

@testable import GazePasskeys

private final class InMemoryLocalFillVault: LocalFillVault, Sendable {
	private struct State: Sendable {
		var blobs: [String: Data] = [:]
		var onLoad: (@Sendable (String) -> Void)?
		var failStoreKeyPrefix: String?
	}

	struct SimulatedStoreError: Error {}

	private let state = Mutex(State())

	func seedRaw(_ data: Data, for key: String) {
		state.withLock { $0.blobs[key] = data }
	}

	func rawBlob(for key: String) -> Data? {
		state.withLock { $0.blobs[key] }
	}

	func allKeys() -> [String] {
		state.withLock { Array($0.blobs.keys).sorted() }
	}

	func setOnLoad(_ hook: (@Sendable (String) -> Void)?) {
		state.withLock { $0.onLoad = hook }
	}

	func setFailStoreKeyPrefix(_ prefix: String?) {
		state.withLock { $0.failStoreKeyPrefix = prefix }
	}

	func load<T: Decodable>(_ type: T.Type, from key: String) throws -> T? {
		let hook = state.withLock { $0.onLoad }
		hook?(key)
		let data = state.withLock { $0.blobs[key] }
		guard let data else { return nil }
		return try JSONDecoder().decode(type, from: data)
	}

	func store<T: Encodable>(_ value: T, as key: String) throws {
		if let prefix = state.withLock({ $0.failStoreKeyPrefix }), key.hasPrefix(prefix) {
			throw SimulatedStoreError()
		}
		let data = try JSONEncoder().encode(value)
		state.withLock { $0.blobs[key] = data }
	}

	func remove(_ key: String) throws {
		state.withLock { _ = $0.blobs.removeValue(forKey: key) }
	}
}

private final class InMemoryWebsiteKeychainClient: WebsiteKeychainClient, Sendable {
	struct Item: Sendable {
		var account: String
		var generic: Data?
		var data: Data
	}

	private struct State: Sendable {
		var items: [String: [Item]] = [:]  // keyed by service
		var forcedWriteStatus: [String: OSStatus] = [:]  // service -> status
		var onRead: (@Sendable (String, String) -> Void)?
	}

	private let state = Mutex(State())

	func setForcedWriteStatus(_ status: OSStatus?, forService service: String) {
		state.withLock { $0.forcedWriteStatus[service] = status }
	}

	func setOnRead(_ hook: (@Sendable (String, String) -> Void)?) {
		state.withLock { $0.onRead = hook }
	}

	func seedItem(service: String, account: String, generic: Data?, data: Data) {
		state.withLock {
			$0.items[service, default: []].append(Item(account: account, generic: generic, data: data))
		}
	}

	func items(forService service: String) -> [Item] {
		state.withLock { $0.items[service] ?? [] }
	}

	func add(service: String, account: String, generic: Data?, data: Data) -> OSStatus {
		state.withLock { state in
			if let forced = state.forcedWriteStatus[service] { return forced }
			let existing = state.items[service] ?? []
			if existing.contains(where: { $0.account == account }) {
				return errSecDuplicateItem
			}
			state.items[service, default: []].append(Item(account: account, generic: generic, data: data))
			return errSecSuccess
		}
	}

	func update(
		service: String,
		account: String,
		generic: Data?,
		newAccount: String?,
		newGeneric: Data?,
		newData: Data?
	) -> OSStatus {
		state.withLock { state in
			if let forced = state.forcedWriteStatus[service] { return forced }
			var list = state.items[service] ?? []
			guard
				let index = list.firstIndex(where: {
					$0.account == account && (generic == nil || $0.generic == generic)
				})
			else {
				return errSecItemNotFound
			}
			let targetAccount = newAccount ?? list[index].account
			if targetAccount != account, list.contains(where: { $0.account == targetAccount }) {
				return errSecDuplicateItem
			}
			list[index].account = targetAccount
			if let newGeneric { list[index].generic = newGeneric }
			if let newData { list[index].data = newData }
			state.items[service] = list
			return errSecSuccess
		}
	}

	func delete(service: String, account: String?, generic: Data?) -> OSStatus {
		state.withLock { state in
			if let forced = state.forcedWriteStatus[service] { return forced }
			let list = state.items[service] ?? []
			let remaining = list.filter { item in
				let matchesAccount = account == nil || item.account == account
				let matchesGeneric = generic == nil || item.generic == generic
				return !(matchesAccount && matchesGeneric)
			}
			if remaining.count == list.count { return errSecItemNotFound }
			state.items[service] = remaining
			return errSecSuccess
		}
	}

	func readData(service: String, account: String, generic: Data?) throws -> Data? {
		let hook = state.withLock { $0.onRead }
		hook?(service, account)
		return state.withLock { state in
			state.items[service]?.first(where: {
				$0.account == account && (generic == nil || $0.generic == generic)
			})?.data
		}
	}

	func itemExists(service: String, account: String, generic: Data?) throws -> Bool {
		state.withLock { state in
			state.items[service]?.contains(where: {
				$0.account == account && (generic == nil || $0.generic == generic)
			}) ?? false
		}
	}

	func allGenericMetadata(service: String) throws -> [Data] {
		state.withLock { state in
			(state.items[service] ?? []).compactMap(\.generic)
		}
	}

	func faceValues(service: String) throws -> [Data] {
		state.withLock { state in
			(state.items[service] ?? []).map(\.data)
		}
	}

	func readFace(service: String, account: String) throws -> Data? {
		state.withLock { state in
			state.items[service]?.first(where: { $0.account == account })?.data
		}
	}

	func addFace(_ data: Data, service: String, account: String) throws {
		let status = add(service: service, account: account, generic: nil, data: data)
		guard status == errSecSuccess else { throw PasskeyError.keychain(status) }
	}

	func deleteFace(service: String, account: String) throws {
		let status = delete(service: service, account: account, generic: nil)
		guard status == errSecSuccess || status == errSecItemNotFound else { throw PasskeyError.keychain(status) }
	}
}

private func makeFixtureProfile(
	id: UUID = UUID(),
	faceID: UUID = UUID(),
	name: String = "Owner",
	isEnabled: Bool = true
) throws -> PasskeyProfile {
	let json = """
		{
		  "id": "\(id.uuidString)",
		  "face": {
		    "id": "\(faceID.uuidString)",
		    "name": "\(name)",
		    "prints": [
		      {"values": [0.5, 0.5, 0.5, 0.5], "source": "coreml:test"},
		      {"values": [0.6, 0.4, 0.5, 0.5], "source": "coreml:test"}
		    ],
		    "embedder": "coreml:test",
		    "cameraID": "built-in-test",
		    "enrolledAt": 0,
		    "isEnabled": \(isEnabled)
		  }
		}
		"""
	return try JSONDecoder().decode(PasskeyProfile.self, from: Data(json.utf8))
}

struct WebsitePasswordTests {
	@Test func settingsNormalizesHTTPSAndPreservesSubdomains() {
		#expect(WebsitePasswordSite.host(fromInput: " HTTPS://Login.Example.com:443/path ") == "login.example.com")
		#expect(WebsitePasswordSite.host(fromInput: "www.example.com") == "www.example.com")
		for invalid in [
			"http://example.com", "https://example.com:444", "https://example.com@other.com", "https://example.com./",
			"https://127.0.0.1", "local", "https://example.com\\other.com",
		] {
			#expect(WebsitePasswordSite.host(fromInput: invalid) == nil)
		}
	}

	@Test func autoFillUsesOnlyMostSpecificHTTPSOrigin() {
		let parent = ASCredentialServiceIdentifier(identifier: "https://example.com/", type: .URL)
		let child = ASCredentialServiceIdentifier(identifier: "https://auth.example.com/login", type: .URL)
		let domain = ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)
		let insecure = ASCredentialServiceIdentifier(identifier: "http://auth.example.com/", type: .URL)
		#expect(WebsitePasswordSite.requestedHost([child, parent]) == "auth.example.com")
		#expect(WebsitePasswordSite.requestedHost([domain, parent]) == nil)
		#expect(WebsitePasswordSite.requestedHost([insecure, parent]) == nil)
		#expect(WebsitePasswordSite.requestedHost([]) == nil)
	}

	@Test func accountRequiresExactSiteFaceAndCurrentRevision() {
		let id = UUID()
		let face = UUID()
		let generation = UUID()
		let revision = UUID()
		let saved = WebsitePasswordAccount(
			id: id, host: "example.com", username: "person", faceID: face,
			profileID: generation, revision: revision)
		#expect(saved.matches(host: "example.com", profileID: generation))
		#expect(!saved.matches(host: "auth.example.com", profileID: generation))
		#expect(!saved.matches(host: "example.com", profileID: UUID()))
		let anotherAssignment = WebsitePasswordAccount(
			id: id, host: saved.host, username: saved.username, faceID: UUID(),
			profileID: UUID(), revision: UUID())
		let anotherWebsite = WebsitePasswordAccount(
			id: id, host: "other.example.com", username: saved.username, faceID: face,
			profileID: generation, revision: revision)
		#expect(anotherAssignment != saved)
		#expect(anotherAssignment.storageKey == saved.storageKey)
		#expect(anotherWebsite.storageKey != saved.storageKey)
	}

	@Test func legacyAccountJSONWithoutHasTOTPDecodesAsFalse() throws {
		let id = UUID()
		let face = UUID()
		let profile = UUID()
		let revision = UUID()
		let legacyJSON = """
			{"faceID":"\(face.uuidString)","host":"login.example.com","id":"\(id.uuidString)",\
			"profileID":"\(profile.uuidString)","revision":"\(revision.uuidString)","username":"alice"}
			"""
		let decoded = try JSONDecoder().decode(WebsitePasswordAccount.self, from: Data(legacyJSON.utf8))
		#expect(decoded.id == id)
		#expect(decoded.hasTOTP == false)
		// Metadata for accounts without TOTP must stay byte-identical to pre-v0.21 Keychain attributes.
		#expect(String(bytes: try decoded.metadata(), encoding: .utf8) == legacyJSON)

		let withTOTP = WebsitePasswordAccount(
			id: id,
			host: "login.example.com",
			username: "alice",
			faceID: face,
			profileID: profile,
			revision: revision,
			hasTOTP: true
		)
		let roundTripped = try JSONDecoder().decode(WebsitePasswordAccount.self, from: try withTOTP.metadata())
		#expect(roundTripped == withTOTP)
		#expect(roundTripped.hasTOTP == true)
	}

	@Test func matchRankingPlacesExactHostsBeforeRelatedHosts() throws {
		let face = UUID()
		let profile = UUID()
		let exact = WebsitePasswordAccount(
			id: UUID(), host: "login.example.com", username: "a", faceID: face, profileID: profile, revision: UUID(),
			hasTOTP: true)
		let related = WebsitePasswordAccount(
			id: UUID(), host: "example.com", username: "b", faceID: face, profileID: profile, revision: UUID())
		let unrelated = WebsitePasswordAccount(
			id: UUID(), host: "other.com", username: "c", faceID: face, profileID: profile, revision: UUID())
		let matches = WebsitePasswordStore.rankMatches(
			[unrelated, related, exact], forHost: "login.example.com", includeRelated: true)
		#expect(matches.map(\.account.id) == [exact.id, related.id])
		#expect(matches.map(\.matchKind) == [.exact, .related])
		let exactOnly = WebsitePasswordStore.rankMatches(
			[unrelated, related, exact], forHost: "login.example.com", includeRelated: false)
		#expect(exactOnly.map(\.account.id) == [exact.id])

		let tenantA = WebsitePasswordAccount(
			id: UUID(), host: "alice.github.io", username: "a", faceID: face, profileID: profile, revision: UUID())
		let tenantB = WebsitePasswordAccount(
			id: UUID(), host: "bob.github.io", username: "b", faceID: face, profileID: profile, revision: UUID())
		let sharedMatches = WebsitePasswordStore.rankMatches(
			[tenantA, tenantB], forHost: "alice.github.io", includeRelated: true)
		#expect(sharedMatches.map(\.account.id) == [tenantA.id])
		#expect(sharedMatches.map(\.matchKind) == [.exact])

		// Same host and username break ties deterministically by UUID big-endian order (matching uuidString).
		let lowID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000009"))
		let highID = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000A"))
		let lowAccount = WebsitePasswordAccount(
			id: lowID, host: "tie.example.com", username: "same", faceID: face, profileID: profile, revision: UUID())
		let highAccount = WebsitePasswordAccount(
			id: highID, host: "tie.example.com", username: "same", faceID: face, profileID: profile, revision: UUID())
		let tied = WebsitePasswordStore.rankMatches(
			[highAccount, lowAccount], forHost: "tie.example.com", includeRelated: false)
		#expect(tied.map(\.account.id) == [lowID, highID])
	}

	@Test func legacyLocalFillStorageIndexDecodesWithoutTOTPSecretIDAndKeepsPassword() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let profile = try makeFixtureProfile()
		let accountID = UUID()
		let revision = UUID()
		let secretID = UUID()
		let profileData = try JSONEncoder().encode(profile)
		let profileJSON = try #require(String(bytes: profileData, encoding: .utf8))
		let legacyIndexJSON = """
			{
			  "entries": [
			    {
			      "account": {
			        "id": "\(accountID.uuidString)",
			        "host": "login.example.com",
			        "username": "alice",
			        "faceID": "\(profile.face.id.uuidString)",
			        "profileID": "\(profile.id.uuidString)",
			        "revision": "\(revision.uuidString)"
			      },
			      "secretID": "\(secretID.uuidString)"
			    }
			  ],
			  "faces": [\(profileJSON)]
			}
			"""
		vault.seedRaw(Data(legacyIndexJSON.utf8), for: "fill-index-v1-website")
		try vault.store("s3cret-legacy-pw", as: "fill-secret-v1-website-\(secretID.uuidString)")

		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in profile }
		let store = WebsitePasswordStore(keychain: nil, local: local)

		let listed = try store.list()
		#expect(listed.count == 1)
		#expect(listed[0].canFill == true)
		#expect(listed[0].account.id == accountID)
		#expect(listed[0].account.hasTOTP == false)

		let credential = try store.credential(afterVerifying: listed[0].account, host: "login.example.com")
		#expect(credential.user == "alice")
		#expect(credential.password == "s3cret-legacy-pw")
		#expect(
			try store.totpCode(
				afterVerifying: listed[0].account, host: "login.example.com", at: Date(timeIntervalSince1970: 59))
				== nil)

		// Upgrading a legacy entry with empty password and .set(...) keeps the legacy password intact.
		try store.save(
			website: "login.example.com", username: "alice", password: "",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: profile.face, replacing: listed[0].account)
		let upgraded = try #require(try store.list().first?.account)
		#expect(upgraded.hasTOTP == true)
		#expect(
			try store.credential(afterVerifying: upgraded, host: "login.example.com").password == "s3cret-legacy-pw")
		#expect(
			try store.totpCode(
				afterVerifying: upgraded, host: "login.example.com", at: Date(timeIntervalSince1970: 59))?.code
				== "287082")
	}

	@Test func totpLifecycleSetKeepClearAndValidation() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let profile = try makeFixtureProfile()
		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in profile }
		let store = WebsitePasswordStore(keychain: nil, local: local)
		let rfcBase32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
		let otherBase32 = "JBSWY3DPEHPK3PXP"
		let checkDate = Date(timeIntervalSince1970: 59)

		// Reject invalid TOTP secret without leaving partial vault entries.
		#expect(throws: TOTPError.invalidSecret) {
			try store.save(
				website: "login.example.com", username: "alice", password: "pw1", totp: .set("not-valid-base32!"),
				face: profile.face, replacing: nil)
		}
		#expect(vault.allKeys().isEmpty)

		// Save with TOTP.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw1", totp: .set(rfcBase32), face: profile.face,
			replacing: nil)
		let created = try #require(try store.list().first?.account)
		#expect(created.hasTOTP == true)
		let code1 = try #require(try store.totpCode(afterVerifying: created, host: "login.example.com", at: checkDate))
		#expect(code1.code == "287082")
		#expect(code1.secondsRemaining == 1)
		#expect(code1.period == 30)
		let firstTOTPKeys = vault.allKeys().filter { $0.hasPrefix("fill-totp-v1-website-") }
		#expect(firstTOTPKeys.count == 1)

		// Update with empty password and .keep preserves password and TOTP, but rotates revision.
		try store.save(
			website: "login.example.com", username: "alice", password: "", totp: .keep, face: profile.face,
			replacing: created)
		let kept = try #require(try store.list().first?.account)
		#expect(kept.hasTOTP == true)
		#expect(kept != created)
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(afterVerifying: created, host: "login.example.com", at: checkDate)
		}
		#expect(try store.credential(afterVerifying: kept, host: "login.example.com").password == "pw1")
		#expect(try store.totpCode(afterVerifying: kept, host: "login.example.com", at: checkDate)?.code == "287082")

		// Invalid TOTP on update preserves previous valid state.
		#expect(throws: TOTPError.invalidSecret) {
			try store.save(
				website: "login.example.com", username: "alice", password: "", totp: .set("bad"), face: profile.face,
				replacing: kept)
		}
		#expect(try store.list().first?.account == kept)
		#expect(try store.totpCode(afterVerifying: kept, host: "login.example.com", at: checkDate)?.code == "287082")

		// Replace TOTP with empty password and .set(newSecret); old TOTP blob is cleaned up.
		try store.save(
			website: "login.example.com", username: "alice", password: nil, totp: .set(otherBase32), face: profile.face,
			replacing: kept)
		let replaced = try #require(try store.list().first?.account)
		#expect(replaced.hasTOTP == true)
		let expectedOtherCode = try TOTPConfiguration.parse(otherBase32).code(at: checkDate)
		#expect(
			try store.totpCode(afterVerifying: replaced, host: "login.example.com", at: checkDate) == expectedOtherCode)
		#expect(try store.credential(afterVerifying: replaced, host: "login.example.com").password == "pw1")
		let secondTOTPKeys = vault.allKeys().filter { $0.hasPrefix("fill-totp-v1-website-") }
		#expect(secondTOTPKeys.count == 1)
		#expect(secondTOTPKeys != firstTOTPKeys)

		// Clear TOTP with empty password and .clear; TOTP blob is removed, password remains intact.
		try store.save(
			website: "login.example.com", username: "alice", password: "", totp: .clear, face: profile.face,
			replacing: replaced)
		let cleared = try #require(try store.list().first?.account)
		#expect(cleared.hasTOTP == false)
		#expect(!vault.allKeys().contains { $0.hasPrefix("fill-totp-v1-website-") })
		#expect(try store.totpCode(afterVerifying: cleared, host: "login.example.com", at: checkDate) == nil)
		#expect(try store.credential(afterVerifying: cleared, host: "login.example.com").password == "pw1")

		// Re-add TOTP then remove account: both password and TOTP blobs are removed.
		try store.save(
			website: "login.example.com", username: "alice", password: "", totp: .set(rfcBase32), face: profile.face,
			replacing: cleared)
		let reAdded = try #require(try store.list().first?.account)
		try store.remove(reAdded)
		#expect(try store.list().isEmpty)
		#expect(!vault.allKeys().contains { $0.hasPrefix("fill-secret-v1-website-") })
		#expect(!vault.allKeys().contains { $0.hasPrefix("fill-totp-v1-website-") })
	}

	@Test func totpReadsFailClosedOnRevocationHostMismatchAndTOCTOU() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let profile = try makeFixtureProfile()
		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in profile }
		let store = WebsitePasswordStore(keychain: nil, local: local)
		try store.save(
			website: "login.example.com", username: "alice", password: "pw1",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: profile.face, replacing: nil)
		let account = try #require(try store.list().first?.account)

		// Related host does not pass verified host check; caller must pass resolvedHost (account.host).
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(afterVerifying: account, host: "example.com", at: Date(timeIntervalSince1970: 59))
		}

		// Simulate TOCTOU mutation while reading the TOTP secret from vault: post-read check fails closed.
		let totpKey = try #require(vault.allKeys().first { $0.hasPrefix("fill-totp-v1-website-") })
		vault.setOnLoad { key in
			if key == totpKey {
				try? vault.remove("fill-index-v1-website")
			}
		}
		#expect(throws: WebsitePasswordError.changed) {
			_ = try local.totp(
				afterVerifying: account, target: "login.example.com", at: Date(timeIntervalSince1970: 59))
		}
		vault.setOnLoad(nil)

		// Revoking the face omits the account from candidates and blocks TOTP code generation.
		try store.save(
			website: "example.com", username: "bob", password: "pw2", totp: .set("JBSWY3DPEHPK3PXP"),
			face: profile.face, replacing: nil)
		let activeAccount = try #require(
			try store.candidates(matchingHost: "example.com", includeRelated: false).first?.account)
		try store.revokeFaces([profile.face.id])
		#expect(try store.candidates(matchingHost: "example.com", includeRelated: true).isEmpty)
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(
				afterVerifying: activeAccount, host: "example.com", at: Date(timeIntervalSince1970: 59))
		}
	}

	@Test func storeCandidatesRanksExactBeforeRelatedAndRespectsFaceStatus() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let activeProfile = try makeFixtureProfile(name: "Active")
		let revokedProfile = try makeFixtureProfile(name: "Revoked")
		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { face in
			face.id == activeProfile.face.id ? activeProfile : revokedProfile
		}
		let store = WebsitePasswordStore(keychain: nil, local: local)

		try store.save(
			website: "example.com", username: "root", password: "p1", face: activeProfile.face, replacing: nil)
		try store.save(
			website: "login.example.com", username: "exact", password: "p2",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: activeProfile.face, replacing: nil)
		try store.save(
			website: "app.example.com", username: "revoked", password: "p3", face: revokedProfile.face, replacing: nil)
		try store.save(
			website: "other.org", username: "other", password: "p4", face: activeProfile.face, replacing: nil)
		try store.revokeFaces([revokedProfile.face.id])

		let withRelated = try store.candidates(matchingHost: "login.example.com", includeRelated: true)
		#expect(withRelated.map(\.account.username) == ["exact", "root"])
		#expect(withRelated.map(\.matchKind) == [.exact, .related])
		#expect(withRelated.map(\.account.hasTOTP) == [true, false])

		let exactOnly = try store.candidates(matchingHost: "login.example.com", includeRelated: false)
		#expect(exactOnly.map(\.account.username) == ["exact"])
		#expect(exactOnly.map(\.matchKind) == [.exact])
	}

	@Test func withFileLockCreatesSecureLockFileRejectsSymlinkAndSerializesAccess() async throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let profile = try makeFixtureProfile()
		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in profile }
		let expectedLockURL = lockDir.appendingPathComponent("com.pearleseed.Gaze.local-fill-website.lock")

		let value = try local.withFileLock { 42 }
		#expect(value == 42)
		let attrs = try FileManager.default.attributesOfItem(atPath: expectedLockURL.path)
		let permissions = attrs[.posixPermissions] as? Int
		#expect(permissions == 0o600)

		// Concurrent callers on separate fds must serialize via flock rather than overlapping.
		let activeCount = Mutex(0)
		let maxConcurrent = Mutex(0)
		try await withThrowingTaskGroup(of: Void.self) { group in
			for _ in 0..<6 {
				group.addTask {
					try local.withFileLock {
						let current = activeCount.withLock { count -> Int in
							count += 1
							return count
						}
						maxConcurrent.withLock { $0 = max($0, current) }
						Thread.sleep(forTimeInterval: 0.015)
						activeCount.withLock { $0 -= 1 }
					}
				}
			}
			try await group.waitForAll()
		}
		#expect(maxConcurrent.withLock { $0 } == 1)

		// Symlink at lock path must fail closed due to O_NOFOLLOW.
		try FileManager.default.removeItem(at: expectedLockURL)
		let decoy = lockDir.appendingPathComponent("decoy")
		try Data().write(to: decoy)
		try FileManager.default.createSymbolicLink(at: expectedLockURL, withDestinationURL: decoy)
		#expect(throws: (any Error).self) {
			try local.withFileLock {}
		}
	}

	@Test func saveRollsBackNewSecretsOnVaultWriteFailureAndPreservesTOTPOnRename() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let profile = try makeFixtureProfile()
		let local = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in profile }
		let store = WebsitePasswordStore(keychain: nil, local: local)
		let rfcBase32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
		let checkDate = Date(timeIntervalSince1970: 59)

		// If TOTP write fails after password write, the newly created password secret must be rolled back.
		vault.setFailStoreKeyPrefix("fill-totp-v1-website-")
		#expect(throws: InMemoryLocalFillVault.SimulatedStoreError.self) {
			try store.save(
				website: "login.example.com", username: "alice", password: "pw1", totp: .set(rfcBase32),
				face: profile.face, replacing: nil)
		}
		#expect(vault.allKeys().isEmpty)

		// If index write fails, both newly created password and TOTP secrets must be rolled back.
		vault.setFailStoreKeyPrefix("fill-index-v1-website")
		#expect(throws: InMemoryLocalFillVault.SimulatedStoreError.self) {
			try store.save(
				website: "login.example.com", username: "alice", password: "pw1", totp: .set(rfcBase32),
				face: profile.face, replacing: nil)
		}
		#expect(vault.allKeys().isEmpty)
		vault.setFailStoreKeyPrefix(nil)

		// Save valid entry, then verify host/username change requires password and keeps TOTP when password is provided.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw1", totp: .set(rfcBase32), face: profile.face,
			replacing: nil)
		let initial = try #require(try store.list().first?.account)
		#expect(throws: WebsitePasswordError.missingPassword) {
			try store.save(
				website: "auth.example.com", username: "alice", password: "", totp: .keep, face: profile.face,
				replacing: initial)
		}
		try store.save(
			website: "auth.example.com", username: "alice-renamed", password: "pw2", totp: .keep, face: profile.face,
			replacing: initial)
		let renamed = try #require(try store.list().first?.account)
		#expect(renamed.host == "auth.example.com")
		#expect(renamed.username == "alice-renamed")
		#expect(renamed.hasTOTP == true)
		#expect(try store.credential(afterVerifying: renamed, host: "auth.example.com").password == "pw2")
		#expect(try store.totpCode(afterVerifying: renamed, host: "auth.example.com", at: checkDate)?.code == "287082")
	}

	@Test func keychainSaveRollsBackPasswordDataMetadataAndStorageKeyWhenTOTPSyncFails() throws {
		let keychain = InMemoryWebsiteKeychainClient()
		let profile = try makeFixtureProfile()
		let store = WebsitePasswordStore(keychainClient: keychain) { _ in profile }
		let totpService = "com.pearleseed.Gaze.WebsitePasswords.totp"
		let rfcBase32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
		let checkDate = Date(timeIntervalSince1970: 59)

		// 1. Existing entry without TOTP updated with BOTH new password + new host + .set(TOTP); force TOTP failure.
		try store.save(
			website: "login.example.com", username: "alice", password: "old-password", face: profile.face,
			replacing: nil)
		let original = try #require(try store.list().first?.account)

		keychain.setForcedWriteStatus(errSecIO, forService: totpService)
		#expect(throws: PasskeyError.self) {
			try store.save(
				website: "auth.example.com",
				username: "alice-new",
				password: "new-password",
				totp: .set(rfcBase32),
				face: profile.face,
				replacing: original
			)
		}
		keychain.setForcedWriteStatus(nil, forService: totpService)

		// Original account metadata, storageKey, and old password bytes must all be restored.
		let restored = try #require(try store.list().first?.account)
		#expect(restored == original)
		#expect(restored.hasTOTP == false)
		let cred = try store.credential(afterVerifying: original, host: "login.example.com")
		#expect(cred.password == "old-password")
		#expect(keychain.items(forService: totpService).isEmpty)

		// 2. Entry WITH TOTP updated with BOTH new password + .keep (changed revision/host); force TOTP failure.
		try store.save(
			website: "login.example.com", username: "alice", password: "", totp: .set(rfcBase32), face: profile.face,
			replacing: original)
		let withTOTP = try #require(try store.list().first?.account)
		#expect(withTOTP.hasTOTP == true)

		keychain.setForcedWriteStatus(errSecIO, forService: totpService)
		#expect(throws: PasskeyError.self) {
			try store.save(
				website: "vault.example.com",
				username: "alice-v2",
				password: "pw-v2",
				totp: .keep,
				face: profile.face,
				replacing: withTOTP
			)
		}
		keychain.setForcedWriteStatus(nil, forService: totpService)

		#expect(try store.list().first?.account == withTOTP)
		#expect(try store.credential(afterVerifying: withTOTP, host: "login.example.com").password == "old-password")
		#expect(
			try store.totpCode(afterVerifying: withTOTP, host: "login.example.com", at: checkDate)?.code == "287082")
	}

	@Test func keychainTOTPCodeVerifiesPasswordServiceBeforeAndAfterReadingTOTP() throws {
		let keychain = InMemoryWebsiteKeychainClient()
		let profile = try makeFixtureProfile()
		let store = WebsitePasswordStore(keychainClient: keychain) { _ in profile }
		let passwordService = "com.pearleseed.Gaze.WebsitePasswords.account"
		let totpService = "com.pearleseed.Gaze.WebsitePasswords.totp"
		let checkDate = Date(timeIntervalSince1970: 59)

		// 1. Account with hasTOTP == false returns nil when active, but fails closed if stale/deleted/modified in passwordService.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw1", face: profile.face, replacing: nil)
		let noTOTPAccount = try #require(try store.list().first?.account)
		#expect(noTOTPAccount.hasTOTP == false)
		#expect(try store.totpCode(afterVerifying: noTOTPAccount, host: "login.example.com", at: checkDate) == nil)

		// Updating password rotates revision; old noTOTPAccount must fail closed with .changed instead of returning nil.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw2", face: profile.face,
			replacing: noTOTPAccount)
		let updatedNoTOTP = try #require(try store.list().first?.account)
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(afterVerifying: noTOTPAccount, host: "login.example.com", at: checkDate)
		}
		try store.remove(updatedNoTOTP)
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(afterVerifying: updatedNoTOTP, host: "login.example.com", at: checkDate)
		}

		// 2. Account with hasTOTP == true detects mid-flight passwordService deletion/mutation during TOTP read.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw3",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: profile.face, replacing: nil)
		let activeWithTOTP = try #require(try store.list().first?.account)
		#expect(
			try store.totpCode(afterVerifying: activeWithTOTP, host: "login.example.com", at: checkDate)?.code
				== "287082")

		keychain.setOnRead { service, account in
			if service == totpService {
				_ = keychain.delete(service: passwordService, account: account, generic: nil)
			}
		}
		#expect(throws: WebsitePasswordError.changed) {
			_ = try store.totpCode(afterVerifying: activeWithTOTP, host: "login.example.com", at: checkDate)
		}
		keychain.setOnRead(nil)

		// 3. Pre-v0.21 Keychain passwordService item (no hasTOTP key in kSecAttrGeneric) works end-to-end.
		let legacyID = UUID()
		let legacyRevision = UUID()
		let legacyJSON = """
			{"faceID":"\(profile.face.id.uuidString)","host":"legacy.example.com","id":"\(legacyID.uuidString)",\
			"profileID":"\(profile.id.uuidString)","revision":"\(legacyRevision.uuidString)","username":"legacy"}
			"""
		let legacyAccount = try JSONDecoder().decode(WebsitePasswordAccount.self, from: Data(legacyJSON.utf8))
		keychain.seedItem(
			service: passwordService, account: legacyAccount.storageKey, generic: Data(legacyJSON.utf8),
			data: Data("legacy-pw".utf8))
		#expect(try store.credential(afterVerifying: legacyAccount, host: "legacy.example.com").password == "legacy-pw")
		#expect(try store.totpCode(afterVerifying: legacyAccount, host: "legacy.example.com", at: checkDate) == nil)
		try store.save(
			website: "legacy.example.com", username: "legacy", password: "",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: profile.face, replacing: legacyAccount)
		let upgradedLegacy = try #require(
			try store.candidates(matchingHost: "legacy.example.com", includeRelated: false).first?.account)
		#expect(upgradedLegacy.hasTOTP == true)
		#expect(
			try store.credential(afterVerifying: upgradedLegacy, host: "legacy.example.com").password == "legacy-pw")
		#expect(
			try store.totpCode(afterVerifying: upgradedLegacy, host: "legacy.example.com", at: checkDate)?.code
				== "287082")
	}

	@Test func localFillStorageSplitsFaceprintsOutOfIndexAndMigratesLegacyEmbeddedFaces() throws {
		let vault = InMemoryLocalFillVault()
		let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-lock-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: lockDir) }

		let legacyProfile = try makeFixtureProfile(name: "Legacy")
		let secondProfile = try makeFixtureProfile(name: "Second")
		let storage = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { face in
			face.id == legacyProfile.face.id ? legacyProfile : secondProfile
		}

		let account = WebsitePasswordAccount(
			id: UUID(),
			host: "app.example.com",
			username: "alex",
			faceID: legacyProfile.face.id,
			profileID: legacyProfile.id,
			revision: UUID()
		)
		let secretID = UUID()
		let profileData = try JSONEncoder().encode(legacyProfile)
		let profileJSON = try #require(String(bytes: profileData, encoding: .utf8))
		let accountData = try JSONEncoder().encode(account)
		let accountJSON = try #require(String(bytes: accountData, encoding: .utf8))
		let legacyIndexJSON = """
			{
			  "entries": [
			    {
			      "account": \(accountJSON),
			      "secretID": "\(secretID.uuidString)"
			    }
			  ],
			  "faces": [\(profileJSON)]
			}
			"""
		vault.seedRaw(Data(legacyIndexJSON.utf8), for: "fill-index-v1-website")
		try vault.store("s3cr3t", as: "fill-secret-v1-website-\(secretID.uuidString)")

		// Legacy index still lists, reads profile, and fills password seamlessly.
		#expect(try storage.list().map(\.account) == [account])
		#expect(try storage.profile(for: account, target: "app.example.com").id == legacyProfile.id)
		#expect(try storage.password(afterVerifying: account, target: "app.example.com") == "s3cr3t")

		// If index write fails while migrating legacy embedded faces, newly written face/secret blobs roll back.
		vault.setFailStoreKeyPrefix("fill-index-v1-website")
		#expect(throws: InMemoryLocalFillVault.SimulatedStoreError.self) {
			try storage.save(
				target: "other.example.org",
				username: "sam",
				password: "pw2",
				totp: .keep,
				face: secondProfile.face,
				replacing: nil
			)
		}
		vault.setFailStoreKeyPrefix(nil)
		#expect(!vault.allKeys().contains { $0.hasPrefix("fill-face-v1-") })
		#expect(vault.allKeys().filter { $0.hasPrefix("fill-secret-v1-") }.count == 1)

		// Saving a new entry migrates faceprints out of the index blob into per-profile `fill-face-v1-website-*` keys.
		try storage.save(
			target: "other.example.org",
			username: "sam",
			password: "pw2",
			totp: .keep,
			face: secondProfile.face,
			replacing: nil
		)

		let rawIndex = try #require(vault.rawBlob(for: "fill-index-v1-website"))
		let json = try #require(String(bytes: rawIndex, encoding: .utf8))
		#expect(!json.contains("\"prints\""))
		let expectedLegacyFaceKey = "fill-face-v1-website-\(legacyProfile.id.uuidString)"
		let expectedSecondFaceKey = "fill-face-v1-website-\(secondProfile.id.uuidString)"
		#expect(vault.allKeys().contains(expectedLegacyFaceKey))
		#expect(vault.allKeys().contains(expectedSecondFaceKey))

		// Metadata queries and secret fills never load `fill-face-v1-*` blobs.
		let loadedKeys = Mutex<[String]>([])
		vault.setOnLoad { key in
			loadedKeys.withLock { $0.append(key) }
		}
		let listings = try storage.list()
		#expect(listings.count == 2)
		#expect(listings.allSatisfy { $0.canFill })
		#expect(try storage.candidates(matchingHost: "app.example.com").map(\.account) == [account])
		#expect(try storage.password(afterVerifying: account, target: "app.example.com") == "s3cr3t")
		#expect(loadedKeys.withLock { $0 }.allSatisfy { !$0.hasPrefix("fill-face-v1-") })
		vault.setOnLoad(nil)

		// Profile loading fetches the per-profile face blob and preserves its prints.
		let fetchedProfile = try storage.profile(for: account, target: "app.example.com")
		#expect(fetchedProfile.id == legacyProfile.id)
		#expect(fetchedProfile.face.prints.count == 2)

		// Saving another account with the same active face reuses its profileID.
		try storage.save(
			target: "reuse.example.net",
			username: "alex",
			password: "pw3",
			totp: .keep,
			face: legacyProfile.face,
			replacing: nil
		)
		let reusedAccount = try #require(try storage.candidates(matchingHost: "reuse.example.net").first?.account)
		#expect(reusedAccount.profileID == legacyProfile.id)

		// If a face's `fill-face-v1-*` blob is missing on disk, saving re-enrolls a fresh profile cleanly.
		let replacementProfile = try makeFixtureProfile(id: UUID(), faceID: secondProfile.face.id, name: "Replaced")
		let reEnrollStorage = LocalFillStorage(scope: .website, vault: vault, lockDirectory: lockDir) { _ in
			replacementProfile
		}
		try vault.remove(expectedSecondFaceKey)
		try reEnrollStorage.save(
			target: "reenroll.example.org",
			username: "sam2",
			password: "pw4",
			totp: .keep,
			face: secondProfile.face,
			replacing: nil
		)
		let reEnrolled = try #require(
			try reEnrollStorage.candidates(matchingHost: "reenroll.example.org", includeRelated: false).first?.account)
		#expect(reEnrolled.profileID == replacementProfile.id)
		#expect(vault.allKeys().contains("fill-face-v1-website-\(replacementProfile.id.uuidString)"))

		// Revoking one face removes only that face's `fill-face-v1-*` blob after updating the index.
		try reEnrollStorage.revokeFaces([legacyProfile.face.id])
		#expect(!vault.allKeys().contains(expectedLegacyFaceKey))
		#expect(vault.allKeys().contains("fill-face-v1-website-\(replacementProfile.id.uuidString)"))
		#expect(throws: WebsitePasswordError.changed) {
			_ = try reEnrollStorage.profile(for: account, target: "app.example.com")
		}
		#expect(try reEnrollStorage.password(afterVerifying: reEnrolled, target: "reenroll.example.org") == "pw4")

		// Removing the remaining accounts deletes their `fill-face-v1-*` blobs too.
		try reEnrollStorage.remove(reEnrolled)
		#expect(!vault.allKeys().contains("fill-face-v1-website-\(replacementProfile.id.uuidString)"))
	}

	@Test func keychainSaveSkipsPasswordReadWhenTOTPUntouchedAndRollsBackWhenTOTPSet() throws {
		let keychain = InMemoryWebsiteKeychainClient()
		let profile = try makeFixtureProfile()
		let store = WebsitePasswordStore(keychainClient: keychain) { _ in profile }
		let passwordService = "com.pearleseed.Gaze.WebsitePasswords.account"

		try store.save(
			website: "login.example.com", username: "alice", password: "pw1", face: profile.face, replacing: nil)
		let initial = try #require(try store.list().first?.account)

		let readServices = Mutex<[String]>([])
		keychain.setOnRead { service, _ in
			readServices.withLock { $0.append(service) }
		}

		// Updating password with .keep on an account without TOTP skips reading previousPasswordData.
		try store.save(
			website: "login.example.com", username: "alice", password: "pw2", totp: .keep, face: profile.face,
			replacing: initial)
		#expect(!readServices.withLock { $0 }.contains(passwordService))
		let afterKeep = try #require(try store.list().first?.account)
		#expect(try store.credential(afterVerifying: afterKeep, host: "login.example.com").password == "pw2")

		// Updating password with .set(TOTP) reads previousPasswordData to preserve rollback capability.
		readServices.withLock { $0.removeAll() }
		try store.save(
			website: "login.example.com", username: "alice", password: "pw3",
			totp: .set("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), face: profile.face, replacing: afterKeep)
		#expect(readServices.withLock { $0 }.contains(passwordService))
	}
}
