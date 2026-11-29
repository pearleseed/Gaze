import AuthenticationServices
import Foundation
import Testing
@testable import GazePasskeys

struct WebsitePasswordTests {
	@Test func settingsNormalizesHTTPSAndPreservesSubdomains() {
		#expect(WebsitePasswordSite.host(fromInput: " HTTPS://Login.Example.com:443/path ") == "login.example.com")
		#expect(WebsitePasswordSite.host(fromInput: "www.example.com") == "www.example.com")
		for invalid in ["http://example.com", "https://example.com:444", "https://example.com@other.com", "https://example.com./", "https://127.0.0.1", "local", "https://example.com\\other.com"] {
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
		let id = UUID(), face = UUID(), generation = UUID(), revision = UUID()
		let saved = WebsitePasswordAccount(id: id, host: "example.com", username: "person", faceID: face,
			profileID: generation, revision: revision)
		#expect(saved.matches(host: "example.com", profileID: generation))
		#expect(!saved.matches(host: "auth.example.com", profileID: generation))
		#expect(!saved.matches(host: "example.com", profileID: UUID()))
		let anotherAssignment = WebsitePasswordAccount(id: id, host: saved.host, username: saved.username, faceID: UUID(),
			profileID: UUID(), revision: UUID())
		let anotherWebsite = WebsitePasswordAccount(id: id, host: "other.example.com", username: saved.username, faceID: face,
			profileID: generation, revision: revision)
		#expect(anotherAssignment != saved)
		#expect(anotherAssignment.storageKey == saved.storageKey)
		#expect(anotherWebsite.storageKey != saved.storageKey)
	}
}
