import Foundation
import Testing

@testable import GazePasskeys

struct PasskeySelectionTests {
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
}
