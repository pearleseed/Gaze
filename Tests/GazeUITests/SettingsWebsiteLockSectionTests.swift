import Foundation
import GazeCore
import Testing

@testable import GazeApp

@Suite("Settings Website Lock Save Policy")
@MainActor
struct SettingsWebsiteLockSectionTests {
	@Test func requiresOwnerAuthDetectsExternalTighteningByIDAndHost() {
		let faceA = UUID()
		let faceB = UUID()
		let originalID = UUID()
		let replacedID = UUID()

		// 1. User opens Edit on an "After 5 minutes" rule; popup tightens same ID to "Every time".
		let draft = WebsiteLockRule(
			id: originalID,
			host: "mail.google.com",
			allowedFaceIDs: nil,
			relockPolicy: .afterFiveMinutes
		)
		let tightenedSameID = WebsiteLockRule(
			id: originalID,
			host: "mail.google.com",
			allowedFaceIDs: nil,
			relockPolicy: .everyTime
		)
		let proposedSameAsDraft = WebsiteLockRule(
			id: originalID,
			host: "mail.google.com",
			allowedFaceIDs: nil,
			relockPolicy: .afterFiveMinutes
		)
		#expect(
			SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: draft,
				proposed: proposedSameAsDraft,
				in: [tightenedSameID]
			)
		)

		// 2. Popup narrows allowed faces on the same ID while Edit sheet is open.
		let narrowedFacesSameID = WebsiteLockRule(
			id: originalID,
			host: "mail.google.com",
			allowedFaceIDs: [faceA],
			relockPolicy: .afterFiveMinutes
		)
		#expect(
			SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: draft,
				proposed: proposedSameAsDraft,
				in: [narrowedFacesSameID]
			)
		)

		// 3. Rule was removed and re-added externally with a new ID and stricter policy for the same host.
		let replacedHostRule = WebsiteLockRule(
			id: replacedID,
			host: "mail.google.com",
			allowedFaceIDs: [faceA],
			relockPolicy: .everyTime
		)
		#expect(
			SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: draft,
				proposed: proposedSameAsDraft,
				in: [replacedHostRule]
			)
		)

		// 4. Add flow (no draftExisting) detects an existing stricter live rule for the same host.
		let looserForExistingHost = WebsiteLockRule(
			host: "mail.google.com",
			allowedFaceIDs: [faceA, faceB],
			relockPolicy: .afterFiveMinutes
		)
		#expect(
			SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: nil,
				proposed: looserForExistingHost,
				in: [replacedHostRule]
			)
		)

		// 5. Add flow tightening an existing live rule does not require owner auth.
		let stricterForExistingHost = WebsiteLockRule(
			host: "mail.google.com",
			allowedFaceIDs: [faceA],
			relockPolicy: .everyTime
		)
		#expect(
			!SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: nil,
				proposed: stricterForExistingHost,
				in: [replacedHostRule]
			)
		)

		// 6. Changing host in Edit removes protection from the original host and requires owner auth.
		let renamedHost = WebsiteLockRule(
			id: originalID,
			host: "chatgpt.com",
			allowedFaceIDs: nil,
			relockPolicy: .everyTime
		)
		#expect(
			SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: draft,
				proposed: renamedHost,
				in: [draft]
			)
		)

		// 7. Tightening an unchanged rule or adding a brand-new host does not require owner auth.
		let tightenedDraft = WebsiteLockRule(
			id: originalID,
			host: "mail.google.com",
			allowedFaceIDs: [faceA],
			relockPolicy: .everyTime
		)
		#expect(
			!SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: draft,
				proposed: tightenedDraft,
				in: [draft]
			)
		)
		#expect(
			!SettingsWebsiteLockSection.requiresOwnerAuth(
				draftExisting: nil,
				proposed: WebsiteLockRule(host: "www.notion.so", allowedFaceIDs: nil, relockPolicy: .afterFiveMinutes),
				in: [draft]
			)
		)
	}
}
