import Foundation
import GazeCore
import Testing

@Suite("WebsiteLockStore")
struct WebsiteLockStoreTests {
	private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
		let suite = "com.pearleseed.Gaze.tests.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		return (defaults, suite)
	}

	@Test func storePersistsNormalizedRulesBumpsRevisionsAndDetectsWeakening() throws {
		let (defaults, suite) = try makeIsolatedDefaults()
		defer { defaults.removePersistentDomain(forName: suite) }

		let store = WebsiteLockStore(defaults: defaults)
		let initialEpoch = store.lockEpoch
		let initialRev = store.rulesRevision

		let rule = try #require(
			store.add(
				host: "HTTPS://Mail.Google.com/mail",
				allowedFaceIDs: [UUID()],
				relockPolicy: .everyTime
			)
		)
		#expect(rule.host == "mail.google.com")
		#expect(store.rulesRevision != initialRev)
		#expect(
			store.add(
				host: "http://insecure.example.com",
				allowedFaceIDs: nil,
				relockPolicy: .afterFiveMinutes
			) == nil
		)

		// Loosening policy or widening allowed faces counts as weakening
		let looserPolicy = WebsiteLockRule(
			id: rule.id,
			host: rule.host,
			allowedFaceIDs: rule.allowedFaceIDs,
			relockPolicy: .afterFifteenMinutes
		)
		#expect(WebsiteLockStore.isWeakening(from: rule, to: looserPolicy))
		let widerFaces = WebsiteLockRule(
			id: rule.id,
			host: rule.host,
			allowedFaceIDs: nil,
			relockPolicy: .everyTime
		)
		#expect(WebsiteLockStore.isWeakening(from: rule, to: widerFaces))

		let nextEpoch = store.bumpLockEpoch()
		#expect(nextEpoch != initialEpoch && store.lockEpoch == nextEpoch)
	}

	@Test func relockPolicyMetadataAndDefaultsMatchSpec() throws {
		let (defaults, suite) = try makeIsolatedDefaults()
		defer { defaults.removePersistentDomain(forName: suite) }

		let store = WebsiteLockStore(defaults: defaults)
		#expect(store.isEnabled == false)
		#expect(store.defaultRelockPolicy == .afterFiveMinutes)
		#expect(store.rules.isEmpty)

		#expect(WebsiteLockRelockPolicy.everyTime.title == "Every time you switch to it")
		#expect(WebsiteLockRelockPolicy.afterFiveMinutes.title == "After 5 minutes")
		#expect(WebsiteLockRelockPolicy.afterFifteenMinutes.title == "After 15 minutes")
		#expect(WebsiteLockRelockPolicy.onTabClose.title == "When you close the tab")

		#expect(WebsiteLockRelockPolicy.everyTime.ttlSeconds == nil)
		#expect(WebsiteLockRelockPolicy.afterFiveMinutes.ttlSeconds == 300)
		#expect(WebsiteLockRelockPolicy.afterFifteenMinutes.ttlSeconds == 900)
		#expect(WebsiteLockRelockPolicy.onTabClose.ttlSeconds == nil)

		#expect(WebsiteLockRelockPolicy.everyTime.strictnessRank == 3)
		#expect(WebsiteLockRelockPolicy.afterFiveMinutes.strictnessRank == 2)
		#expect(WebsiteLockRelockPolicy.afterFifteenMinutes.strictnessRank == 1)
		#expect(WebsiteLockRelockPolicy.onTabClose.strictnessRank == 0)
	}

	@Test func normalizeHostMatchesWebsitePasswordSiteRules() {
		#expect(WebsiteLockStore.normalizeHost("Mail.Google.com") == "mail.google.com")
		#expect(WebsiteLockStore.normalizeHost("  https://WWW.Notion.SO/workspace  ") == "www.notion.so")
		#expect(WebsiteLockStore.normalizeHost("https://chatgpt.com:443/chat") == "chatgpt.com")

		let invalidInputs = [
			"",
			"   ",
			"localhost",
			"127.0.0.1",
			"http://example.com",
			"ftp://example.com",
			"https://user:pass@example.com",
			"https://user@example.com",
			"https://example.com:8443",
			"https://example.com.",
			"https://-bad.example.com",
			"https://bad-.example.com",
			"https://ex%61mple.com",
			"https://example.com\\path",
			"https://example.com/\npath",
		]
		for input in invalidInputs {
			#expect(WebsiteLockStore.normalizeHost(input) == nil, "Expected nil for \(input)")
		}
	}

	@Test func persistenceUpdateRemoveAndLookupWorkAcrossStoreInstances() throws {
		let (defaults, suite) = try makeIsolatedDefaults()
		defer { defaults.removePersistentDomain(forName: suite) }

		let faceA = UUID()
		let faceB = UUID()
		let writer = WebsiteLockStore(defaults: defaults)
		let rev0 = writer.rulesRevision

		writer.isEnabled = true
		let rev1 = writer.rulesRevision
		#expect(rev1 != rev0)

		writer.defaultRelockPolicy = .everyTime
		let added = try #require(
			writer.add(host: "web.whatsapp.com", allowedFaceIDs: [], relockPolicy: .afterFiveMinutes))
		#expect(added.allowedFaceIDs == nil)
		let rev2 = writer.rulesRevision
		#expect(rev2 != rev1)

		let updated = WebsiteLockRule(
			id: added.id,
			host: added.host,
			allowedFaceIDs: [faceA, faceB],
			relockPolicy: .everyTime
		)
		writer.update(updated)
		let rev3 = writer.rulesRevision
		#expect(rev3 != rev2)

		let reader = WebsiteLockStore(defaults: defaults)
		#expect(reader.isEnabled == true)
		#expect(reader.defaultRelockPolicy == .everyTime)
		#expect(reader.rules == [updated])
		#expect(reader.rule(forHost: "HTTPS://Web.WhatsApp.com/chat") == updated)
		#expect(reader.rule(forHost: "http://web.whatsapp.com") == nil)

		reader.remove(host: "https://web.whatsapp.com/")
		#expect(reader.rules.isEmpty)
		#expect(reader.rulesRevision != rev3)
		#expect(writer.rules.isEmpty)
	}

	@Test func isWeakeningCoversPolicyAndFaceSetEdgeCases() {
		let faceA = UUID()
		let faceB = UUID()
		let id = UUID()

		let restrictedA = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .afterFiveMinutes)
		let restrictedAB = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [faceA, faceB], relockPolicy: .afterFiveMinutes)
		let restrictedB = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [faceB], relockPolicy: .afterFiveMinutes)
		let anyFaceNil = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: nil, relockPolicy: .afterFiveMinutes)
		let anyFaceEmpty = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [], relockPolicy: .afterFiveMinutes)
		let stricterPolicy = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .everyTime)
		let looserPolicy = WebsiteLockRule(
			id: id, host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .onTabClose)

		// Empty array normalizes to nil (unrestricted)
		#expect(anyFaceEmpty.allowedFaceIDs == nil)

		// Widening faces is weakening
		#expect(WebsiteLockStore.isWeakening(from: restrictedA, to: anyFaceNil))
		#expect(WebsiteLockStore.isWeakening(from: restrictedA, to: anyFaceEmpty))
		#expect(WebsiteLockStore.isWeakening(from: restrictedA, to: restrictedAB))
		#expect(WebsiteLockStore.isWeakening(from: restrictedA, to: restrictedB))

		// Loosening policy is weakening
		#expect(WebsiteLockStore.isWeakening(from: restrictedA, to: looserPolicy))

		// Tightening or equivalent is not weakening
		#expect(!WebsiteLockStore.isWeakening(from: restrictedA, to: restrictedA))
		#expect(!WebsiteLockStore.isWeakening(from: restrictedA, to: stricterPolicy))
		#expect(!WebsiteLockStore.isWeakening(from: restrictedAB, to: restrictedA))
		#expect(!WebsiteLockStore.isWeakening(from: anyFaceNil, to: restrictedA))
		#expect(!WebsiteLockStore.isWeakening(from: anyFaceEmpty, to: restrictedA))
		#expect(!WebsiteLockStore.isWeakening(from: anyFaceNil, to: anyFaceEmpty))
		#expect(!WebsiteLockStore.isWeakening(from: anyFaceEmpty, to: anyFaceNil))
	}

	@Test func websiteLockStoreCachesDecodedRulesPerRevisionAndInvalidatesAcrossInstances() throws {
		let (defaults, suite) = try makeIsolatedDefaults()
		defer { defaults.removePersistentDomain(forName: suite) }

		let reader = WebsiteLockStore(defaults: defaults)
		let writer = WebsiteLockStore(defaults: defaults)
		writer.add(host: "bank.example.com", allowedFaceIDs: nil, relockPolicy: .everyTime)

		_ = reader.rule(forHost: "bank.example.com")
		_ = reader.rules
		_ = reader.rule(forHost: "bank.example.com")
		#expect(reader.decodeCountForTesting == 1)

		// External mutation bumps rulesRevision -> reader immediately invalidates and re-decodes once.
		writer.add(host: "mail.example.com", allowedFaceIDs: nil, relockPolicy: .afterFiveMinutes)
		#expect(reader.rule(forHost: "mail.example.com") != nil)
		#expect(reader.decodeCountForTesting == 2)
	}
}
