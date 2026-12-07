import Foundation
import Synchronization
import Testing

@testable import GazePasskeys

struct PasskeySelectionTests {
	private struct TestPasskeyRecord: Encodable {
		let credential: GazePasskey
		let wrappedKey: Data
	}

	@Test func selectionRequiresExactRPProfileAndAllowedID() {
		let profileID = UUID()
		let id = Data(repeating: 0x42, count: 32)
		let credential = GazePasskey(
			id: id, relyingParty: "example.com", username: "Pilot", userHandle: Data([1]),
			profileID: profileID)
		#expect(credential.matches(relyingParty: "example.com", profileID: profileID))
		#expect(credential.matches(relyingParty: "example.com", profileID: profileID, allowedIDs: [id]))
		#expect(!credential.matches(relyingParty: "example.com", profileID: UUID()))
		#expect(!credential.matches(relyingParty: "other.example.com", profileID: profileID))
		#expect(!credential.matches(relyingParty: "example.com", profileID: profileID, allowedIDs: [Data([2])]))
		#expect(!credential.matches(relyingParty: "example.com", profileID: profileID, userHandle: Data([2])))
	}

	@Test func passkeyStoreCheckExclusionsUsesPointLookupsDeduplicatesAndFiltersByRP() throws {
		let profileID = UUID()
		let idOtherRP = Data(repeating: 0x01, count: 32)
		let idTargetRP = Data(repeating: 0x02, count: 32)
		let idMissing = Data(repeating: 0x03, count: 32)
		let otherPasskey = GazePasskey(
			id: idOtherRP, relyingParty: "other.example.com", username: "bob",
			userHandle: Data([1]), profileID: profileID)
		let targetPasskey = GazePasskey(
			id: idTargetRP, relyingParty: "example.com", username: "alice",
			userHandle: Data([2]), profileID: profileID)

		let encoder = JSONEncoder()
		let records: [String: Data] = try [
			otherPasskey.keychainAccount: encoder.encode(
				TestPasskeyRecord(credential: otherPasskey, wrappedKey: Data([0xAA]))),
			targetPasskey.keychainAccount: encoder.encode(
				TestPasskeyRecord(credential: targetPasskey, wrappedKey: Data([0xBB]))),
		]

		let lookedUpAccounts = Mutex<[String]>([])
		let read: (String) throws -> Data? = { account in
			lookedUpAccounts.withLock { $0.append(account) }
			return records[account]
		}

		// Empty exclusions perform zero reads.
		try PasskeyStore.checkExclusions([], relyingParty: "example.com", read: read)
		#expect(lookedUpAccounts.withLock { $0 }.isEmpty)

		// Matching another RP and missing IDs do not throw, and duplicate IDs only read once.
		try PasskeyStore.checkExclusions(
			[idOtherRP, idMissing, idOtherRP, idMissing],
			relyingParty: "example.com",
			read: read
		)
		#expect(
			lookedUpAccounts.withLock { $0 } == [
				idOtherRP.base64EncodedString(),
				idMissing.base64EncodedString(),
			])

		// Matching RP throws PasskeyError.excluded.
		let error = #expect(throws: PasskeyError.self) {
			try PasskeyStore.checkExclusions([idMissing, idTargetRP], relyingParty: "example.com", read: read)
		}
		if case .excluded = error {
		} else {
			Issue.record("Expected PasskeyError.excluded, got \(String(describing: error))")
		}
	}

	@Test func passkeyStoreCredentialsForIDsUsesPointLookupsDeduplicatesAndSorts() throws {
		let profileID = UUID()
		let idA = Data(repeating: 0x10, count: 32)
		let idB = Data(repeating: 0x20, count: 32)
		let idC = Data(repeating: 0x30, count: 32)
		let idMissing = Data(repeating: 0x40, count: 32)

		let passkeyZeta = GazePasskey(
			id: idA, relyingParty: "zeta.example.com", username: "zeta",
			userHandle: Data([1]), profileID: profileID)
		let passkeyAlphaBob = GazePasskey(
			id: idB, relyingParty: "alpha.example.com", username: "bob",
			userHandle: Data([2]), profileID: profileID)
		let passkeyAlphaAlice = GazePasskey(
			id: idC, relyingParty: "alpha.example.com", username: "alice",
			userHandle: Data([3]), profileID: profileID)

		let encoder = JSONEncoder()
		let records: [String: Data] = try [
			passkeyZeta.keychainAccount: encoder.encode(
				TestPasskeyRecord(credential: passkeyZeta, wrappedKey: Data([0xAA]))),
			passkeyAlphaBob.keychainAccount: encoder.encode(
				TestPasskeyRecord(credential: passkeyAlphaBob, wrappedKey: Data([0xBB]))),
			passkeyAlphaAlice.keychainAccount: encoder.encode(
				TestPasskeyRecord(credential: passkeyAlphaAlice, wrappedKey: Data([0xCC]))),
		]

		let lookedUpAccounts = Mutex<[String]>([])
		let read: (String) throws -> Data? = { account in
			lookedUpAccounts.withLock { $0.append(account) }
			return records[account]
		}

		let empty = try PasskeyStore.credentials(forIDs: [], read: read)
		#expect(empty.isEmpty)
		#expect(lookedUpAccounts.withLock { $0 }.isEmpty)

		let fetched = try PasskeyStore.credentials(
			forIDs: [idA, idMissing, idB, idA, idC, idB],
			read: read
		)
		#expect(
			lookedUpAccounts.withLock { $0 } == [
				idA.base64EncodedString(),
				idMissing.base64EncodedString(),
				idB.base64EncodedString(),
				idC.base64EncodedString(),
			])
		#expect(fetched == [passkeyAlphaAlice, passkeyAlphaBob, passkeyZeta])
	}
}
