import Foundation
import GazeCore
import Testing

@Suite("Settings URL Action & Navigator")
struct SettingsURLActionTests {
	@Test func settingsURLActionAllowsOnlyAllowlistedDestinations() throws {
		let url = try #require(SettingsURLAction.url(pane: "security", section: "browserConnectionSection"))
		#expect(url.absoluteString == "gaze://settings?pane=security&section=browserConnectionSection")
		let parsed = SettingsURLAction.destination(from: url)
		#expect(parsed == SettingsDestinationTarget(pane: "security", section: "browserConnectionSection"))
		#expect(SettingsURLAction.url(pane: "security", section: "unknownSection") == nil)
		#expect(SettingsURLAction.destination(from: URL(string: "https://example.com")!) == nil)
		#expect(
			SettingsURLAction.destination(from: URL(string: "gaze://settings?pane=general&section=updatesSection")!)
				== nil)
	}

	@Test func settingsURLActionSupportsAllFiveAllowlistedDestinationsAndRejectsMalformedURLs() throws {
		let expected: [SettingsDestinationTarget] = [
			SettingsDestinationTarget(pane: "security", section: "websitePasswordsSection"),
			SettingsDestinationTarget(pane: "security", section: "browserConnectionSection"),
			SettingsDestinationTarget(pane: "security", section: "permissionsSection"),
			SettingsDestinationTarget(pane: "apps", section: "websiteLockSection"),
			SettingsDestinationTarget(pane: "face", section: "hero"),
		]
		#expect(SettingsURLAction.allowedDestinations == expected)

		for target in expected {
			let url = try #require(SettingsURLAction.url(pane: target.pane, section: target.section))
			#expect(SettingsURLAction.destination(from: url) == target)
		}

		let rejected = [
			"gaze://settings/extra?pane=face&section=hero",
			"gaze://other?pane=face&section=hero",
			"gaze://settings?pane=face",
			"gaze://settings?section=hero",
			"gaze://app-lock/toggle?bundle=com.apple.Safari",
			"http://settings?pane=face&section=hero",
		]
		for raw in rejected {
			let url = try #require(URL(string: raw))
			#expect(SettingsURLAction.destination(from: url) == nil)
		}
	}

	@MainActor
	@Test func settingsNavigatorRecordsRequestedPaneAndSection() {
		let nav = SettingsNavigator()
		var presented = 0
		nav.presentSettings = { presented += 1 }
		nav.open(pane: "apps", section: "websiteLockSection")
		#expect(nav.pending?.pane == "apps")
		#expect(nav.pending?.section == "websiteLockSection")
		#expect(presented == 1)

		let firstToken = nav.pending?.token
		nav.open(pane: "apps", section: "websiteLockSection")
		#expect(nav.pending?.token != firstToken)
		#expect(presented == 2)

		nav.openUpdates()
		#expect(nav.pending?.pane == "general")
		#expect(nav.pending?.section == "updatesSection")
		#expect(presented == 3)
	}

	@Test func biometricGateIncludesWebsiteLockReasons() {
		#expect(BiometricGate.Reason.changeWebsiteLock.rawValue == "change Website Lock")
		#expect(BiometricGate.Reason.unlockWebsite.rawValue == "unlock a protected website")
	}
}
