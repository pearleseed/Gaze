import Foundation
import Testing
@testable import GazeApp

struct BrowserPasswordConnectionTests {
	@Test func hostReceivesOnlyAnExactHTTPSOrigin() throws {
		func request(_ origin: String) throws -> BrowserPasswordRequest {
			let bytes = try JSONEncoder().encode(["command": "list", "origin": origin])
			return try #require(BrowserPasswordMessage.decode(bytes, length: bytes.count))
		}
		#expect(try request("https://login.example.com").exactHost == "login.example.com")
		for origin in ["https://login.example.com/path", "https://login.example.com:443", "http://login.example.com",
			"https://LOGIN.example.com", "https://account@login.example.com", "https://example.com:8443"] {
			#expect(try request(origin).exactHost == nil)
		}
	}

	@Test func nativeFramesRequireValidSizeAndCompleteJSON() throws {
		let command = ["command": "list", "origin": "https://login.example.com"]
		let framed = try BrowserPasswordMessage.frame(command)
		let header = Data(framed.prefix(4))
		let bytes = Data(framed.dropFirst(4))
		#expect(BrowserPasswordMessage.length(header) == bytes.count)
		#expect(BrowserPasswordMessage.decode(bytes, length: bytes.count)?.command == .list)
		#expect(BrowserPasswordMessage.decode(bytes, length: bytes.count + 1) == nil)
		#expect(BrowserPasswordMessage.length(Data(repeating: 0, count: 4)) == nil)
		#expect(BrowserPasswordMessage.length(Data(repeating: 0xff, count: 4)) == nil)
		#expect(BrowserPasswordMessage.length(Data()) == nil)
	}

	@Test func browserTargetsExposeSixVerifiedChromiumBrowsers() {
		let browsers = AppFillTargets.Browser.allCases
		#expect(browsers.map(\.rawValue) == ["chrome", "edge", "brave", "arc", "vivaldi", "opera"])
		#expect(AppFillTargets.Browser.chrome.title == "Google Chrome")
		#expect(AppFillTargets.Browser.edge.title == "Microsoft Edge")
		#expect(AppFillTargets.Browser.brave.title == "Brave")
		#expect(AppFillTargets.Browser.brave.team == "KL8N8XSYF4")
		#expect(AppFillTargets.Browser.brave.identifiers == ["com.brave.Browser", "com.brave.Browser.helper"])
		#expect(AppFillTargets.Browser.brave.settingsFolder == "BraveSoftware/Brave-Browser")
		#expect(AppFillTargets.Browser.arc.title == "Arc")
		#expect(AppFillTargets.Browser.arc.team == "S6N382Y83G")
		#expect(AppFillTargets.Browser.arc.identifiers == ["company.thebrowser.Browser", "company.thebrowser.Browser.helper"])
		#expect(AppFillTargets.Browser.arc.settingsFolder == "Arc/User Data")
		#expect(AppFillTargets.Browser.vivaldi.title == "Vivaldi")
		#expect(AppFillTargets.Browser.vivaldi.team == "4XF3XNRN6Y")
		#expect(AppFillTargets.Browser.vivaldi.identifiers == ["com.vivaldi.Vivaldi", "com.vivaldi.Vivaldi.helper"])
		#expect(AppFillTargets.Browser.vivaldi.settingsFolder == "Vivaldi")
		#expect(AppFillTargets.Browser.opera.title == "Opera")
		#expect(AppFillTargets.Browser.opera.team == "A2P9LX4JPN")
		#expect(AppFillTargets.Browser.opera.identifiers == ["com.operasoftware.Opera", "com.operasoftware.Opera.helper"])
		#expect(AppFillTargets.Browser.opera.settingsFolder == "com.operasoftware.Opera")
		for browser in browsers {
			#expect(browser.bundleIdentifier == browser.identifiers.first)
			#expect(browser.extensionsPageURL == "\(browser.rawValue)://extensions")
			#expect(browser.extensionsPageURL.hasSuffix("://extensions"))
		}
	}

	@Test func manifestPathUsesBrowserNativeMessagingDirectory() {
		let home = URL(fileURLWithPath: "/tmp/gaze-home", isDirectory: true)
		let url = BrowserPasswordConnection.manifestURL(for: .arc, homeDirectory: home)
		#expect(url.path == "/tmp/gaze-home/Library/Application Support/Arc/User Data/NativeMessagingHosts/com.pearleseed.gaze.json")
	}

	@Test func healthCheckRequiresExtensionRegisteredBrowserCameraAndActiveBuiltInFace() {
		let ready = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false, isLockedOut: false)
		#expect(ready.isReady)
		let paused = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: true, isLockedOut: false)
		#expect(!paused.isReady)
		let unregistered = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false, isLockedOut: false)
		#expect(!unregistered.isReady)
		let missingExtension = BrowserConnectionHealth(extensionPresent: false, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false, isLockedOut: false)
		#expect(!missingExtension.isReady)
		let noFace = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: false, cameraAuthorized: true, isPaused: false, isLockedOut: false)
		#expect(!noFace.isReady)
		let noCamera = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: false, isPaused: false, isLockedOut: false)
		#expect(!noCamera.isReady)
		let lockedOut = BrowserConnectionHealth(extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false, isLockedOut: true)
		#expect(!lockedOut.isReady)

		let liveHealth = BrowserPasswordConnection.checkHealth(
			hasBuiltInFace: true,
			cameraAuthorized: true,
			isPaused: false,
			isLockedOut: false
		)
		#expect(liveHealth.hasBuiltInFace)
		#expect(liveHealth.cameraAuthorized)
		#expect(!liveHealth.isPaused)
		#expect(!liveHealth.isLockedOut)
		#expect(liveHealth.extensionPresent == (BrowserPasswordConnection.extensionFolder != nil))
		#expect(liveHealth.installedBrowsers == AppFillTargets.Browser.allCases.filter(\.isInstalled))
		#expect(liveHealth.registeredBrowsers == AppFillTargets.Browser.allCases.filter(BrowserPasswordConnection.isRegistered))
	}
}
