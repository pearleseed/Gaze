import CryptoKit
import Darwin
import Foundation
import GazeCamera
import GazeCore
import GazeSecurity
import Testing

@testable import GazeApp

struct BrowserPasswordConnectionTests {
	@Test func hostReceivesOnlyAnExactHTTPSOrigin() throws {
		func request(_ origin: String) throws -> BrowserPasswordRequest {
			let bytes = try JSONEncoder().encode(["command": "list", "origin": origin])
			return try #require(BrowserPasswordMessage.decode(bytes, length: bytes.count))
		}
		#expect(try request("https://login.example.com").exactHost == "login.example.com")
		for origin in [
			"https://login.example.com/path", "https://login.example.com:443", "http://login.example.com",
			"https://LOGIN.example.com", "https://account@login.example.com", "https://example.com:8443",
		] {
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
		#expect(
			AppFillTargets.Browser.arc.identifiers == [
				"company.thebrowser.Browser", "company.thebrowser.Browser.helper",
			])
		#expect(AppFillTargets.Browser.arc.settingsFolder == "Arc/User Data")
		#expect(AppFillTargets.Browser.vivaldi.title == "Vivaldi")
		#expect(AppFillTargets.Browser.vivaldi.team == "4XF3XNRN6Y")
		#expect(AppFillTargets.Browser.vivaldi.identifiers == ["com.vivaldi.Vivaldi", "com.vivaldi.Vivaldi.helper"])
		#expect(AppFillTargets.Browser.vivaldi.settingsFolder == "Vivaldi")
		#expect(AppFillTargets.Browser.opera.title == "Opera")
		#expect(AppFillTargets.Browser.opera.team == "A2P9LX4JPN")
		#expect(
			AppFillTargets.Browser.opera.identifiers == ["com.operasoftware.Opera", "com.operasoftware.Opera.helper"])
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
		#expect(
			url.path
				== "/tmp/gaze-home/Library/Application Support/Arc/User Data/NativeMessagingHosts/com.pearleseed.gaze.json"
		)
	}

	@Test func healthCheckRequiresExtensionRegisteredBrowserCameraAndActiveBuiltInFace() {
		let ready = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false,
			isLockedOut: false)
		#expect(ready.isReady)
		let paused = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: true,
			isLockedOut: false)
		#expect(!paused.isReady)
		let unregistered = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false, isLockedOut: false)
		#expect(!unregistered.isReady)
		let missingExtension = BrowserConnectionHealth(
			extensionPresent: false, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false,
			isLockedOut: false)
		#expect(!missingExtension.isReady)
		let noFace = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: false, cameraAuthorized: true, isPaused: false,
			isLockedOut: false)
		#expect(!noFace.isReady)
		let noCamera = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: false, isPaused: false,
			isLockedOut: false)
		#expect(!noCamera.isReady)
		let lockedOut = BrowserConnectionHealth(
			extensionPresent: true, installedBrowsers: [.chrome],
			registeredBrowsers: [.chrome], hasBuiltInFace: true, cameraAuthorized: true, isPaused: false,
			isLockedOut: true)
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
		#expect(
			liveHealth.registeredBrowsers
				== AppFillTargets.Browser.allCases.filter(BrowserPasswordConnection.isRegistered))
	}

	@Test func protocolV2DecodesLegacyV1AndNewCommands() throws {
		#expect(BrowserPasswordMessage.maximumRequestBytes == 32768)

		let v1 = try JSONEncoder().encode(["command": "list", "origin": "https://login.example.com"])
		let decodedV1 = try #require(BrowserPasswordMessage.decode(v1, length: v1.count))
		#expect(decodedV1.command == .list && decodedV1.includeRelated == false)

		let statusReq = try #require(
			BrowserPasswordMessage.decode(
				Data(#"{"protocolVersion":2,"command":"status"}"#.utf8),
				length: #"{"protocolVersion":2,"command":"status"}"#.utf8.count
			))
		#expect(statusReq.command == .status && statusReq.origin == nil)

		let listRelatedJSON =
			#"{"protocolVersion":2,"command":"list","origin":"https://login.example.com","includeRelated":true}"#
		let listRelatedReq = try #require(
			BrowserPasswordMessage.decode(Data(listRelatedJSON.utf8), length: listRelatedJSON.utf8.count))
		#expect(listRelatedReq.command == .list && listRelatedReq.includeRelated == true)

		let accountID = UUID()
		let fillJSON = """
			{"protocolVersion":2,"command":"fill","origin":"https://login.example.com","accountID":"\(accountID.uuidString)","targetHost":"example.com"}
			"""
		let fillReq = try #require(BrowserPasswordMessage.decode(Data(fillJSON.utf8), length: fillJSON.utf8.count))
		#expect(fillReq.command == .fill && fillReq.accountID == accountID && fillReq.targetHost == "example.com")

		let totpJSON = """
			{"protocolVersion":2,"command":"totp","origin":"https://login.example.com","accountID":"\(accountID.uuidString)","targetHost":"example.com"}
			"""
		let totpReq = try #require(BrowserPasswordMessage.decode(Data(totpJSON.utf8), length: totpJSON.utf8.count))
		#expect(totpReq.command == .totp && totpReq.accountID == accountID && totpReq.targetHost == "example.com")

		let faceID = UUID()
		let replaceID = UUID()
		let saveJSON = """
			{"protocolVersion":2,"command":"save","origin":"https://login.example.com","username":"alice",\
			"password":"secret","totpSecret":"JBSWY3DPEHPK3PXP","faceID":"\(faceID.uuidString)",\
			"replaceAccountID":"\(replaceID.uuidString)"}
			"""
		let saveReq = try #require(BrowserPasswordMessage.decode(Data(saveJSON.utf8), length: saveJSON.utf8.count))
		#expect(saveReq.command == .save && saveReq.username == "alice" && saveReq.password == "secret")
		#expect(saveReq.totpSecret == "JBSWY3DPEHPK3PXP" && saveReq.clearTOTP == false)
		#expect(saveReq.faceID == faceID && saveReq.replaceAccountID == replaceID)

		let openSettingsJSON =
			#"{"protocolVersion":2,"command":"openSettings","pane":"security","section":"browserConnectionSection"}"#
		let openSettingsReq = try #require(
			BrowserPasswordMessage.decode(Data(openSettingsJSON.utf8), length: openSettingsJSON.utf8.count))
		#expect(
			openSettingsReq.command == .openSettings && openSettingsReq.pane == "security"
				&& openSettingsReq.section == "browserConnectionSection")

		let hostIndexJSON = #"{"protocolVersion":2,"command":"hostIndex"}"#
		let hostIndexReq = try #require(
			BrowserPasswordMessage.decode(Data(hostIndexJSON.utf8), length: hostIndexJSON.utf8.count))
		#expect(hostIndexReq.command == .hostIndex && hostIndexReq.origin == nil)

		let badVersionJSON = #"{"protocolVersion":99,"command":"status"}"#
		#expect(BrowserPasswordMessage.decode(Data(badVersionJSON.utf8), length: badVersionJSON.utf8.count) == nil)
	}

	@Test func hostIndexHashesHostsWithSessionSaltWithoutExposingPlaintext() throws {
		let response = BrowserHostIndexBuilder.build(
			hosts: ["login.example.com", "login.example.com", "bank.co.uk"], salt: "0011223344556677")
		#expect(response.salt == "0011223344556677")
		#expect(UUID(uuidString: response.revision) != nil)
		#expect(response.counts.values.sorted() == [1, 2])
		let expectedLoginKey = SHA256.hash(data: Data("0011223344556677:login.example.com".utf8))
			.map { String(format: "%02x", $0) }
			.joined()
		#expect(response.counts[expectedLoginKey] == 2)
		for key in response.counts.keys {
			#expect(key.count == 64)
			#expect(!key.contains("example"))
			#expect(!key.contains("bank"))
		}

		let randomResponse = BrowserHostIndexBuilder.build(hosts: ["login.example.com"])
		#expect(randomResponse.salt.count == 32)
		#expect(randomResponse.salt.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
	}

	@Test func relatedTargetHostValidationRejectsCrossDomainAndSharedHosting() {
		#expect(
			BrowserPasswordRequest.validateTargetHost(nil, forRequestHost: "login.example.com") == "login.example.com")
		#expect(
			BrowserPasswordRequest.validateTargetHost("example.com", forRequestHost: "login.example.com")
				== "example.com")
		#expect(
			BrowserPasswordRequest.validateTargetHost("Example.COM", forRequestHost: "login.example.com")
				== "example.com")
		#expect(BrowserPasswordRequest.validateTargetHost("evil.com", forRequestHost: "login.example.com") == nil)
		#expect(BrowserPasswordRequest.validateTargetHost("bob.github.io", forRequestHost: "alice.github.io") == nil)
		#expect(
			BrowserPasswordRequest.validateTargetHost("example.com/path", forRequestHost: "login.example.com") == nil)
		#expect(
			BrowserPasswordRequest.validateTargetHost("https://example.com", forRequestHost: "login.example.com") == nil
		)
		#expect(BrowserPasswordRequest.validateTargetHost("co.uk", forRequestHost: "bank.co.uk") == nil)
	}

	@Test func browserHostFailureEncodesAllErrorCodesAndActionableSettingsTargets() throws {
		let allCodes: [BrowserHostErrorCode] = [
			.gazePaused, .lockedOut, .noEnrolledFace, .cameraUnauthorized, .builtInCameraRequired,
			.faceRevoked, .hostUnregistered, .invalidOrigin, .noMatchingAccount, .cancelled,
			.temporarilyUnavailable, .ownerAuthCancelled, .validationFailed, .internalError,
		]
		#expect(Set(allCodes).count == 14)
		#expect(Set(BrowserHostErrorCode.allCases) == Set(allCodes))

		let failure = BrowserHostFailure(
			error: "Gaze is paused. Resume Gaze in Settings to verify your face.",
			errorCode: .gazePaused,
			settingsTarget: SettingsDestinationTarget(pane: "face", section: "hero")
		)
		let data = try JSONEncoder().encode(failure)
		let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
		#expect(json["error"] as? String == failure.error)
		#expect(json["errorCode"] as? String == "gazePaused")
		let target = try #require(json["settingsTarget"] as? [String: Any])
		#expect(target["pane"] as? String == "face")
		#expect(target["section"] as? String == "hero")
	}

	@Test func mapFailureMapsErrorsToStructuredCodesAndAllowedSettingsTargets() {
		let trustMapped = BrowserPasswordNativeHost.mapFailure(CameraDevice.TrustFailure.noBuiltInCamera)
		#expect(trustMapped.errorCode == .builtInCameraRequired)
		#expect(trustMapped.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		let cancelMapped = BrowserPasswordNativeHost.mapFailure(CancellationError())
		#expect(cancelMapped.errorCode == .cancelled)
		#expect(cancelMapped.settingsTarget == nil)

		struct UnknownError: Error {}
		let unknownMapped = BrowserPasswordNativeHost.mapFailure(UnknownError())
		#expect(unknownMapped.errorCode == .internalError)
		#expect(unknownMapped.settingsTarget == nil)

		let passthrough = BrowserHostFailure(
			error: "Camera off",
			errorCode: .cameraUnauthorized,
			settingsTarget: SettingsDestinationTarget(pane: "security", section: "permissionsSection")
		)
		#expect(BrowserPasswordNativeHost.mapFailure(passthrough) == passthrough)

		for target in [trustMapped.settingsTarget, passthrough.settingsTarget].compactMap({ $0 }) {
			#expect(SettingsURLAction.allowedDestinations.contains(target))
		}
	}

	@Test func protocolV2ResponsesEncodeExpectedJSONKeys() throws {
		let faceID = UUID()
		let accountID = UUID()

		let status = BrowserStatusResponse(
			protocolVersion: 2,
			ready: false,
			readinessIssue: "Camera access is required. Allow Camera in Gaze Settings.",
			readinessTarget: SettingsDestinationTarget(pane: "security", section: "permissionsSection"),
			appVersion: "0.21.0",
			browserTitle: "Google Chrome",
			isPaused: false,
			isLockedOut: false,
			cameraAuthorized: false,
			enrolledFaces: [BrowserEnrolledFaceSummary(id: faceID, name: "Owner", builtInCamera: true)],
			websiteLockEnabled: false,
			lockedSiteCount: 0,
			lockEpoch: nil
		)
		let statusData = try JSONEncoder().encode(status)
		let statusJSON = try #require(JSONSerialization.jsonObject(with: statusData) as? [String: Any])
		#expect(statusJSON["protocolVersion"] as? Int == 2)
		#expect(statusJSON["ready"] as? Bool == false)
		let readinessTargetJSON = try #require(statusJSON["readinessTarget"] as? [String: Any])
		#expect(readinessTargetJSON["pane"] as? String == "security")
		#expect(readinessTargetJSON["section"] as? String == "permissionsSection")
		#expect(statusJSON["appVersion"] as? String == "0.21.0")
		#expect(statusJSON["browserTitle"] as? String == "Google Chrome")
		#expect(statusJSON["websiteLockEnabled"] as? Bool == false)
		#expect(statusJSON["lockedSiteCount"] as? Int == 0)

		// Legacy status payload without readinessTarget decodes cleanly as nil.
		var legacyStatusDict = statusJSON
		legacyStatusDict.removeValue(forKey: "readinessTarget")
		let legacyStatusData = try JSONSerialization.data(withJSONObject: legacyStatusDict)
		let decodedLegacyStatus = try JSONDecoder().decode(BrowserStatusResponse.self, from: legacyStatusData)
		#expect(decodedLegacyStatus.readinessTarget == nil)

		let summary = BrowserAccountSummary(
			id: accountID,
			host: "example.com",
			username: "alice",
			faceID: faceID,
			faceName: "Owner",
			matchKind: .related,
			hasTOTP: true
		)
		let list = BrowserListResponse(origin: "https://login.example.com", accounts: [summary], siteLock: nil)
		let listJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(list)) as? [String: Any])
		#expect(listJSON["origin"] as? String == "https://login.example.com")
		let accounts = try #require(listJSON["accounts"] as? [[String: Any]])
		#expect(accounts.first?["matchKind"] as? String == "related")
		#expect(accounts.first?["hasTOTP"] as? Bool == true)
		#expect(accounts.first?["faceName"] as? String == "Owner")

		let filled = BrowserFilledResponse(
			origin: "https://login.example.com",
			username: "alice",
			password: "secret",
			totp: BrowserTOTPCodePayload(code: "123456", secondsRemaining: 17, period: 30)
		)
		let filledJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(filled)) as? [String: Any])
		#expect(filledJSON["password"] as? String == "secret")
		let filledTOTP = try #require(filledJSON["totp"] as? [String: Any])
		#expect(filledTOTP["code"] as? String == "123456")
		#expect(filledTOTP["secondsRemaining"] as? Int == 17)
		#expect(filledTOTP["period"] as? Int == 30)

		let totpResponse = BrowserTOTPResponse(
			origin: "https://login.example.com", code: "654321", secondsRemaining: 12, period: 30)
		let totpJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(totpResponse)) as? [String: Any])
		#expect(totpJSON["password"] == nil)
		#expect(totpJSON["code"] as? String == "654321")

		let saveResponse = BrowserSaveResponse(saved: true, account: summary)
		let saveJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(saveResponse)) as? [String: Any])
		#expect(saveJSON["saved"] as? Bool == true)

		let openSettingsResponse = BrowserOpenSettingsResponse(opened: true)
		let openSettingsJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(openSettingsResponse)) as? [String: Any])
		#expect(openSettingsJSON["opened"] as? Bool == true)
	}

	@Test func readinessFailureMapsBlockedStatesToStructuredErrors() {
		func makeSnapshot(
			hasConsoleSession: Bool = true,
			enrollmentCorrupted: Bool = false,
			isPaused: Bool = false,
			isLockedOut: Bool = false,
			cameraAuthorized: Bool = true,
			hasBuiltInCamera: Bool = true,
			hasEnabledFaces: Bool = true,
			hasBuiltInFace: Bool = true,
			hasConsistentPinnedCamera: Bool = true,
			modelsAvailable: Bool = true
		) -> BrowserPasswordNativeHost.ReadinessSnapshot {
			BrowserPasswordNativeHost.ReadinessSnapshot(
				hasConsoleSession: hasConsoleSession,
				enrollmentCorrupted: enrollmentCorrupted,
				isPaused: isPaused,
				isLockedOut: isLockedOut,
				cameraAuthorized: cameraAuthorized,
				hasBuiltInCamera: hasBuiltInCamera,
				hasEnabledFaces: hasEnabledFaces,
				hasBuiltInFace: hasBuiltInFace,
				hasConsistentPinnedCamera: hasConsistentPinnedCamera,
				modelsAvailable: modelsAvailable
			)
		}

		#expect(BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot()) == nil)
		#expect(
			BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(hasConsoleSession: false))?.errorCode
				== .temporarilyUnavailable)
		#expect(
			BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(enrollmentCorrupted: true))?.errorCode
				== .internalError)

		let paused = BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(isPaused: true))
		#expect(paused?.errorCode == .gazePaused)
		#expect(paused?.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		let lockedOut = BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(isLockedOut: true))
		#expect(lockedOut?.errorCode == .lockedOut)
		#expect(lockedOut?.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		let camera = BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(cameraAuthorized: false))
		#expect(camera?.errorCode == .cameraUnauthorized)
		#expect(camera?.settingsTarget == SettingsDestinationTarget(pane: "security", section: "permissionsSection"))

		let noFace = BrowserPasswordNativeHost.readinessFailure(
			from: makeSnapshot(hasEnabledFaces: false, hasBuiltInFace: false, hasConsistentPinnedCamera: false)
		)
		#expect(noFace?.errorCode == .noEnrolledFace)
		#expect(noFace?.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		let noBuiltInCamera = BrowserPasswordNativeHost.readinessFailure(
			from: makeSnapshot(hasBuiltInCamera: false, hasBuiltInFace: false))
		#expect(noBuiltInCamera?.errorCode == .builtInCameraRequired)

		let noBuiltInFace = BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(hasBuiltInFace: false))
		#expect(noBuiltInFace?.errorCode == .builtInCameraRequired)

		let inconsistentCamera = BrowserPasswordNativeHost.readinessFailure(
			from: makeSnapshot(hasConsistentPinnedCamera: false))
		#expect(inconsistentCamera?.errorCode == .builtInCameraRequired)
		#expect(inconsistentCamera?.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		let noModels = BrowserPasswordNativeHost.readinessFailure(from: makeSnapshot(modelsAvailable: false))
		#expect(noModels?.errorCode == .temporarilyUnavailable)

		let cameraDeniedAndNoFaceStatus = BrowserPasswordNativeHost.makeStatusResponse(
			browserTitle: "Google Chrome",
			appVersion: "0.21.0",
			snapshot: makeSnapshot(
				cameraAuthorized: false, hasEnabledFaces: false, hasBuiltInFace: false, hasConsistentPinnedCamera: false
			),
			enrolledFaces: [],
			websiteLockEnabled: false,
			lockedSiteCount: 0,
			lockEpoch: nil
		)
		#expect(!cameraDeniedAndNoFaceStatus.ready)
		#expect(
			cameraDeniedAndNoFaceStatus.readinessTarget
				== SettingsDestinationTarget(pane: "security", section: "permissionsSection"))

		let mixedCameraStatus = BrowserPasswordNativeHost.makeStatusResponse(
			browserTitle: "Google Chrome",
			appVersion: "0.21.0",
			snapshot: makeSnapshot(hasConsistentPinnedCamera: false),
			enrolledFaces: [
				BrowserEnrolledFaceSummary(id: UUID(), name: "Built-In", builtInCamera: true),
				BrowserEnrolledFaceSummary(id: UUID(), name: "External", builtInCamera: false),
			],
			websiteLockEnabled: false,
			lockedSiteCount: 0,
			lockEpoch: nil
		)
		#expect(!mixedCameraStatus.ready)
		#expect(mixedCameraStatus.readinessTarget == SettingsDestinationTarget(pane: "face", section: "hero"))
	}

	@Test func validateOwnerApprovalPrioritizesCancellationOverOwnerAuthCancelled() throws {
		try BrowserPasswordNativeHost.validateOwnerApproval(approved: true, isCancelled: false)

		#expect(throws: CancellationError.self) {
			try BrowserPasswordNativeHost.validateOwnerApproval(approved: false, isCancelled: true)
		}
		#expect(throws: CancellationError.self) {
			try BrowserPasswordNativeHost.validateOwnerApproval(approved: true, isCancelled: true)
		}

		do {
			try BrowserPasswordNativeHost.validateOwnerApproval(approved: false, isCancelled: false)
			Issue.record("Expected ownerAuthCancelled failure")
		} catch let failure as BrowserHostFailure {
			#expect(failure.errorCode == .ownerAuthCancelled)
		}
	}

	@Test func resolveVerificationOutcomePreservesPostVerificationReleaseErrors() throws {
		try BrowserPasswordNativeHost.resolveVerificationOutcome(
			.approved,
			releaseError: nil,
			isStillCurrent: true,
			isRegistered: true,
			isLockedOut: false,
			browserTitle: "Google Chrome",
			readinessFailure: nil
		)

		let releaseError = BrowserHostFailure(
			error: "Credential changed during verification.",
			errorCode: .temporarilyUnavailable,
			settingsTarget: nil
		)
		do {
			try BrowserPasswordNativeHost.resolveVerificationOutcome(
				.cancelled,
				releaseError: releaseError,
				isStillCurrent: true,
				isRegistered: true,
				isLockedOut: false,
				browserTitle: "Google Chrome",
				readinessFailure: nil
			)
			Issue.record("Expected releaseError to be rethrown")
		} catch let failure as BrowserHostFailure {
			#expect(failure == releaseError)
		}

		do {
			try BrowserPasswordNativeHost.resolveVerificationOutcome(
				.cancelled,
				releaseError: releaseError,
				isStillCurrent: false,
				isRegistered: true,
				isLockedOut: false,
				browserTitle: "Google Chrome",
				readinessFailure: nil
			)
			Issue.record("Expected cancelled when no longer current")
		} catch let failure as BrowserHostFailure {
			#expect(failure.errorCode == .cancelled)
		}

		do {
			try BrowserPasswordNativeHost.resolveVerificationOutcome(
				.cancelled,
				releaseError: nil,
				isStillCurrent: false,
				isRegistered: false,
				isLockedOut: false,
				browserTitle: "Google Chrome",
				readinessFailure: nil
			)
			Issue.record("Expected hostUnregistered")
		} catch let failure as BrowserHostFailure {
			#expect(failure.errorCode == .hostUnregistered)
			#expect(
				failure.settingsTarget
					== SettingsDestinationTarget(pane: "security", section: "browserConnectionSection"))
		}

		do {
			try BrowserPasswordNativeHost.resolveVerificationOutcome(
				.failed,
				releaseError: nil,
				isStillCurrent: true,
				isRegistered: true,
				isLockedOut: true,
				browserTitle: "Google Chrome",
				readinessFailure: nil
			)
			Issue.record("Expected lockedOut")
		} catch let failure as BrowserHostFailure {
			#expect(failure.errorCode == .lockedOut)
		}

		let pinnedFailure = BrowserHostFailure(
			error: "All enrolled faces must use your Mac’s built-in camera to verify website credentials.",
			errorCode: .builtInCameraRequired,
			settingsTarget: SettingsDestinationTarget(pane: "face", section: "hero")
		)
		do {
			try BrowserPasswordNativeHost.resolveVerificationOutcome(
				.unavailable,
				releaseError: nil,
				isStillCurrent: true,
				isRegistered: true,
				isLockedOut: false,
				browserTitle: "Google Chrome",
				readinessFailure: pinnedFailure
			)
			Issue.record("Expected readinessFailure on unavailable")
		} catch let failure as BrowserHostFailure {
			#expect(failure == pinnedFailure)
		}
	}

	@Test func websiteLockProtocolCommandsDecodeAndValidateFields() throws {
		let lockEpochJSON = #"{"protocolVersion":2,"command":"lockEpoch"}"#
		let lockEpochReq = try #require(
			BrowserPasswordMessage.decode(Data(lockEpochJSON.utf8), length: lockEpochJSON.utf8.count))
		#expect(lockEpochReq.command == .lockEpoch && lockEpochReq.origin == nil)

		let lockRulesJSON = #"{"protocolVersion":2,"command":"lockRules"}"#
		let lockRulesReq = try #require(
			BrowserPasswordMessage.decode(Data(lockRulesJSON.utf8), length: lockRulesJSON.utf8.count))
		#expect(lockRulesReq.command == .lockRules)

		let faceA = UUID()
		let faceB = UUID()
		let addJSON = """
			{"protocolVersion":2,"command":"mutateLockRule","action":"add","origin":"https://mail.google.com",\
			"allowedFaceIDs":["\(faceA.uuidString)","\(faceB.uuidString)"],"relockPolicy":"everyTime"}
			"""
		let addReq = try #require(BrowserPasswordMessage.decode(Data(addJSON.utf8), length: addJSON.utf8.count))
		#expect(addReq.command == .mutateLockRule)
		#expect(addReq.action == .add)
		#expect(addReq.exactHost == "mail.google.com")
		#expect(addReq.allowedFaceIDs == [faceA, faceB])
		#expect(addReq.hasAllowedFaceIDs == true)
		#expect(addReq.relockPolicy == .everyTime)

		let removeJSON =
			#"{"protocolVersion":2,"command":"mutateLockRule","action":"remove","origin":"https://mail.google.com"}"#
		let removeReq = try #require(
			BrowserPasswordMessage.decode(Data(removeJSON.utf8), length: removeJSON.utf8.count))
		#expect(removeReq.command == .mutateLockRule && removeReq.action == .remove)
		#expect(removeReq.hasAllowedFaceIDs == false && removeReq.allowedFaceIDs == nil)

		let updateClearFacesJSON =
			#"{"protocolVersion":2,"command":"mutateLockRule","action":"update","origin":"https://mail.google.com","allowedFaceIDs":null,"relockPolicy":"afterFifteenMinutes"}"#
		let updateClearFacesReq = try #require(
			BrowserPasswordMessage.decode(Data(updateClearFacesJSON.utf8), length: updateClearFacesJSON.utf8.count))
		#expect(updateClearFacesReq.command == .mutateLockRule && updateClearFacesReq.action == .update)
		#expect(updateClearFacesReq.hasAllowedFaceIDs == true && updateClearFacesReq.allowedFaceIDs == nil)
		#expect(updateClearFacesReq.relockPolicy == .afterFifteenMinutes)

		let updateKeepFacesJSON =
			#"{"protocolVersion":2,"command":"mutateLockRule","action":"update","origin":"https://mail.google.com","relockPolicy":"onTabClose"}"#
		let updateKeepFacesReq = try #require(
			BrowserPasswordMessage.decode(Data(updateKeepFacesJSON.utf8), length: updateKeepFacesJSON.utf8.count))
		#expect(updateKeepFacesReq.hasAllowedFaceIDs == false && updateKeepFacesReq.relockPolicy == .onTabClose)

		let unlockDefaultJSON = #"{"protocolVersion":2,"command":"unlockSite","origin":"https://mail.google.com"}"#
		let unlockDefaultReq = try #require(
			BrowserPasswordMessage.decode(Data(unlockDefaultJSON.utf8), length: unlockDefaultJSON.utf8.count))
		#expect(
			unlockDefaultReq.command == .unlockSite && unlockDefaultReq.mode == nil
				&& unlockDefaultReq.exactHost == "mail.google.com")

		let unlockFaceJSON =
			#"{"protocolVersion":2,"command":"unlockSite","origin":"https://mail.google.com","mode":"face"}"#
		let unlockFaceReq = try #require(
			BrowserPasswordMessage.decode(Data(unlockFaceJSON.utf8), length: unlockFaceJSON.utf8.count))
		#expect(unlockFaceReq.command == .unlockSite && unlockFaceReq.mode == .face)

		let unlockOwnerJSON =
			#"{"protocolVersion":2,"command":"unlockSite","origin":"https://mail.google.com","mode":"ownerAuth"}"#
		let unlockOwnerReq = try #require(
			BrowserPasswordMessage.decode(Data(unlockOwnerJSON.utf8), length: unlockOwnerJSON.utf8.count))
		#expect(unlockOwnerReq.command == .unlockSite && unlockOwnerReq.mode == .ownerAuth)

		let badModeJSON =
			#"{"protocolVersion":2,"command":"unlockSite","origin":"https://mail.google.com","mode":"bypass"}"#
		#expect(BrowserPasswordMessage.decode(Data(badModeJSON.utf8), length: badModeJSON.utf8.count) == nil)

		let badActionJSON =
			#"{"protocolVersion":2,"command":"mutateLockRule","action":"clear","origin":"https://mail.google.com"}"#
		#expect(BrowserPasswordMessage.decode(Data(badActionJSON.utf8), length: badActionJSON.utf8.count) == nil)

		let badPolicyJSON =
			#"{"protocolVersion":2,"command":"mutateLockRule","action":"add","origin":"https://mail.google.com","relockPolicy":"never"}"#
		#expect(BrowserPasswordMessage.decode(Data(badPolicyJSON.utf8), length: badPolicyJSON.utf8.count) == nil)
	}

	@Test func websiteLockProtocolResponsesAndStoreWiringEncodeExpectedPayloads() throws {
		let suite = "com.pearleseed.gaze.browserLockTests.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		defaults.removePersistentDomain(forName: suite)
		defer { defaults.removePersistentDomain(forName: suite) }

		let lockStore = WebsiteLockStore(defaults: defaults)
		let faceA = UUID()
		let faceNames = [faceA: "Alex"]
		let added = try #require(
			lockStore.add(host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .afterFiveMinutes))
		lockStore.isEnabled = true

		let epochResp = BrowserPasswordNativeHost.lockEpochResponse(from: lockStore)
		let epochJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(epochResp)) as? [String: Any])
		#expect(epochJSON["enabled"] as? Bool == true)
		#expect(epochJSON["lockEpoch"] as? String == lockStore.lockEpoch)
		#expect(epochJSON["rulesRevision"] as? String == lockStore.rulesRevision)

		let rulesResp = BrowserPasswordNativeHost.lockRulesResponse(from: lockStore, faceNames: faceNames)
		let rulesJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(rulesResp)) as? [String: Any])
		#expect(rulesJSON["enabled"] as? Bool == true)
		#expect(rulesJSON["defaultRelockPolicy"] as? String == "afterFiveMinutes")
		let rulesArray = try #require(rulesJSON["rules"] as? [[String: Any]])
		#expect(rulesArray.count == 1)
		#expect(rulesArray[0]["id"] as? String == added.id.uuidString)
		#expect(rulesArray[0]["host"] as? String == "mail.google.com")
		#expect(rulesArray[0]["allowedFaceIDs"] as? [String] == [faceA.uuidString])
		#expect(rulesArray[0]["allowedFaceNames"] as? [String] == ["Alex"])
		#expect(rulesArray[0]["relockPolicy"] as? String == "afterFiveMinutes")

		let listSiteLock = BrowserPasswordNativeHost.listSiteLockSummary(
			forHost: "mail.google.com",
			store: lockStore,
			faceNames: faceNames
		)
		let listWithLock = BrowserListResponse(origin: "https://mail.google.com", accounts: [], siteLock: listSiteLock)
		let listJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(listWithLock)) as? [String: Any])
		let siteLockJSON = try #require(listJSON["siteLock"] as? [String: Any])
		#expect(siteLockJSON["enabled"] as? Bool == true)
		#expect(siteLockJSON["locked"] as? Bool == true)
		#expect(siteLockJSON["lockEpoch"] as? String == lockStore.lockEpoch)
		let siteLockRuleJSON = try #require(siteLockJSON["rule"] as? [String: Any])
		#expect(siteLockRuleJSON["host"] as? String == "mail.google.com")

		let unlockedHostSummary = BrowserPasswordNativeHost.listSiteLockSummary(
			forHost: "example.com",
			store: lockStore,
			faceNames: faceNames
		)
		#expect(
			unlockedHostSummary.enabled == true && unlockedHostSummary.locked == false
				&& unlockedHostSummary.rule == nil)

		lockStore.isEnabled = false
		let disabledStoreSummary = BrowserPasswordNativeHost.listSiteLockSummary(
			forHost: "mail.google.com",
			store: lockStore,
			faceNames: [:]
		)
		#expect(disabledStoreSummary.enabled == false)
		#expect(disabledStoreSummary.locked == false)
		#expect(disabledStoreSummary.rule?.allowedFaceNames == ["Removed Face"])

		#expect(BrowserPasswordNativeHost.normalizeFaceIDs(nil) == nil)
		#expect(BrowserPasswordNativeHost.normalizeFaceIDs([]) == nil)
		let faceB = UUID()
		#expect(BrowserPasswordNativeHost.normalizeFaceIDs([faceA, faceB, faceA]) == [faceA, faceB])

		let mutateResp = BrowserMutateLockRuleResponse(
			ok: true,
			action: .add,
			origin: "https://mail.google.com",
			enabled: true,
			lockEpoch: lockStore.lockEpoch,
			rulesRevision: lockStore.rulesRevision,
			rule: BrowserLockRuleSummary(rule: added, faceNames: faceNames)
		)
		let mutateJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(mutateResp)) as? [String: Any])
		#expect(mutateJSON["ok"] as? Bool == true)
		#expect(mutateJSON["action"] as? String == "add")
		#expect(mutateJSON["origin"] as? String == "https://mail.google.com")

		let faceUnlock = BrowserUnlockSiteResponse(
			unlocked: true,
			origin: "https://mail.google.com",
			lockEpoch: lockStore.lockEpoch,
			verifiedFaceName: "Alex",
			relockPolicy: .afterFiveMinutes,
			ttlSeconds: 300
		)
		let faceUnlockJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(faceUnlock)) as? [String: Any])
		#expect(faceUnlockJSON["unlocked"] as? Bool == true)
		#expect(faceUnlockJSON["verifiedFaceName"] as? String == "Alex")
		#expect(faceUnlockJSON["ttlSeconds"] as? Int == 300)
		#expect(faceUnlockJSON["relockPolicy"] as? String == "afterFiveMinutes")

		let ownerUnlock = BrowserUnlockSiteResponse(
			unlocked: true,
			origin: "https://mail.google.com",
			lockEpoch: lockStore.lockEpoch,
			verifiedFaceName: "Mac Owner",
			relockPolicy: .everyTime,
			ttlSeconds: nil
		)
		let ownerUnlockJSON = try #require(
			JSONSerialization.jsonObject(with: JSONEncoder().encode(ownerUnlock)) as? [String: Any])
		#expect(ownerUnlockJSON["verifiedFaceName"] as? String == "Mac Owner")
		#expect(ownerUnlockJSON["ttlSeconds"] == nil)
		#expect(ownerUnlockJSON["relockPolicy"] as? String == "everyTime")
	}

	@Test func mutateLockRuleOwnerAuthAndWebsiteLockReadinessEnforceSecurityBoundaries() {
		let faceA = UUID()
		let faceB = UUID()
		let ruleA = WebsiteLockRule(host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .afterFiveMinutes)
		let tighter = WebsiteLockRule(
			id: ruleA.id, host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .everyTime)
		let looserPolicy = WebsiteLockRule(
			id: ruleA.id, host: "mail.google.com", allowedFaceIDs: [faceA], relockPolicy: .afterFifteenMinutes)
		let widerFaces = WebsiteLockRule(
			id: ruleA.id, host: "mail.google.com", allowedFaceIDs: [faceA, faceB], relockPolicy: .afterFiveMinutes)

		#expect(
			!BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .add, existingRule: nil, proposedRule: ruleA))
		#expect(
			!BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .add, existingRule: ruleA, proposedRule: tighter))
		#expect(
			BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .add, existingRule: ruleA, proposedRule: looserPolicy))
		#expect(
			BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .add, existingRule: ruleA, proposedRule: widerFaces))
		#expect(
			BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .remove, existingRule: ruleA, proposedRule: nil))
		#expect(
			!BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .update, existingRule: ruleA, proposedRule: tighter))
		#expect(
			BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .update, existingRule: ruleA, proposedRule: looserPolicy))
		#expect(
			BrowserPasswordNativeHost.mutateLockRuleRequiresOwnerAuth(
				action: .update, existingRule: ruleA, proposedRule: widerFaces))

		func makeLockReadiness(
			hasConsoleSession: Bool = true,
			enrollmentCorrupted: Bool = false,
			cameraAuthorized: Bool = true,
			hasEnabledFaces: Bool = true,
			hasAllowedActiveFace: Bool = true,
			hasTrustedCamera: Bool = true,
			modelsAvailable: Bool = true
		) -> BrowserPasswordNativeHost.WebsiteLockReadinessSnapshot {
			BrowserPasswordNativeHost.WebsiteLockReadinessSnapshot(
				hasConsoleSession: hasConsoleSession,
				enrollmentCorrupted: enrollmentCorrupted,
				cameraAuthorized: cameraAuthorized,
				hasEnabledFaces: hasEnabledFaces,
				hasAllowedActiveFace: hasAllowedActiveFace,
				hasTrustedCamera: hasTrustedCamera,
				modelsAvailable: modelsAvailable
			)
		}

		// Paused / global lockout / multi-camera are intentionally absent from WebsiteLockReadinessSnapshot.
		#expect(BrowserPasswordNativeHost.websiteLockReadinessFailure(from: makeLockReadiness()) == nil)
		#expect(
			BrowserPasswordNativeHost.websiteLockReadinessFailure(from: makeLockReadiness(hasConsoleSession: false))?
				.errorCode == .temporarilyUnavailable)
		#expect(
			BrowserPasswordNativeHost.websiteLockReadinessFailure(from: makeLockReadiness(enrollmentCorrupted: true))?
				.errorCode == .internalError)
		#expect(
			BrowserPasswordNativeHost.websiteLockReadinessFailure(from: makeLockReadiness(cameraAuthorized: false))?
				.errorCode == .cameraUnauthorized)
		#expect(
			BrowserPasswordNativeHost.websiteLockReadinessFailure(
				from: makeLockReadiness(hasEnabledFaces: false, hasAllowedActiveFace: false))?.errorCode
				== .noEnrolledFace)

		let revoked = BrowserPasswordNativeHost.websiteLockReadinessFailure(
			from: makeLockReadiness(hasAllowedActiveFace: false))
		#expect(revoked?.errorCode == .faceRevoked)
		#expect(revoked?.settingsTarget == SettingsDestinationTarget(pane: "apps", section: "websiteLockSection"))

		let badCamera = BrowserPasswordNativeHost.websiteLockReadinessFailure(
			from: makeLockReadiness(hasTrustedCamera: false))
		#expect(badCamera?.errorCode == .builtInCameraRequired)
		#expect(badCamera?.settingsTarget == SettingsDestinationTarget(pane: "face", section: "hero"))

		#expect(
			BrowserPasswordNativeHost.websiteLockReadinessFailure(from: makeLockReadiness(modelsAvailable: false))?
				.errorCode == .temporarilyUnavailable)
	}
}

extension BrowserPasswordConnectionTests {
	@Test func headlessCommandsBypassAppKitRunLoopWhileInteractiveCommandsRequireIt() {
		let headless: [BrowserPasswordRequest.Command] = [
			.lockEpoch, .status, .list, .hostIndex, .lockRules, .openSettings,
		]
		let interactive: [BrowserPasswordRequest.Command] = [
			.fill, .totp, .save, .mutateLockRule, .unlockSite,
		]
		for command in headless {
			#expect(BrowserPasswordNativeHost.requiresAppKitRunLoop(command) == false)
		}
		for command in interactive {
			#expect(BrowserPasswordNativeHost.requiresAppKitRunLoop(command) == true)
		}
	}

	@Test func browserTargetIdentifierLookupMapsAllTwelveIdentifiersAndRejectsUnknownPID() {
		for browser in AppFillTargets.Browser.allCases {
			for identifier in browser.identifiers {
				#expect(AppFillTargets.browser(forSigningIdentifier: identifier) == browser)
			}
		}
		#expect(AppFillTargets.browser(forSigningIdentifier: "com.unknown.browser") == nil)
		#expect(AppFillTargets.signedBrowser(pid: 0) == nil)
		#expect(AppFillTargets.signedBrowser(pid: -1) == nil)
		#expect(AppFillTargets.signedBrowser(pid: 1) == nil)
		#expect(AppFillTargets.signedBrowser(pid: getpid()) == nil)
	}

	@Test @MainActor func registrationMonitorThrottlesPollingButAllowsForcedChecks() async {
		let start = ContinuousClock.now
		var clock = start
		var checkCount = 0
		var registered = true

		let monitor = BrowserPasswordNativeHost.RegistrationMonitor(
			browserPID: getppid(),
			minimumCheckInterval: .seconds(1),
			now: { clock },
			checkRegistration: {
				checkCount += 1
				return registered
			}
		)

		// Entry check runs live once.
		#expect(monitor.isCurrent())
		#expect(checkCount == 1)

		// Subsequent polls under 1.0s use cached result without re-reading the manifest.
		clock = start.advanced(by: .milliseconds(500))
		registered = false
		#expect(monitor.isCurrent())
		#expect(checkCount == 1)

		// Forced check runs live immediately (e.g. onApproved / resolveVerificationOutcome).
		#expect(!monitor.isCurrent(forceRegistrationCheck: true))
		#expect(checkCount == 2)

		// Forced check updated lastCheckInstant to t=500ms, so t=1000ms is still throttled.
		registered = true
		clock = start.advanced(by: .seconds(1))
		#expect(!monitor.isCurrent())
		#expect(checkCount == 2)

		// After >= 1.0s from t=500ms (t=1500ms), unforced polling checks live again.
		clock = start.advanced(by: .milliseconds(1500))
		#expect(monitor.isCurrent())
		#expect(checkCount == 3)

		// Cancelled task or mismatched parent PID fails immediately without checking registration.
		let cancelledTask = Task { @MainActor in
			try? await Task.sleep(for: .milliseconds(10))
			return monitor.isCurrent(forceRegistrationCheck: true)
		}
		cancelledTask.cancel()
		#expect(await cancelledTask.value == false)
		#expect(checkCount == 3)

		let mismatchedPIDMonitor = BrowserPasswordNativeHost.RegistrationMonitor(
			browserPID: -1,
			now: { clock },
			checkRegistration: {
				checkCount += 1
				return true
			}
		)
		#expect(!mismatchedPIDMonitor.isCurrent(forceRegistrationCheck: true))
		#expect(checkCount == 3)
	}
}
