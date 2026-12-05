import Foundation
import GazeSecurity
import Testing

@Suite("Admin Prompt Parsing, Refusal & Path Policy")
struct AdminPromptTests {
	private func allowed(_ texts: [String], _ others: [String] = []) -> AdminPromptRules.Title? {
		if case .allowed(let title) = AdminPromptRules.evaluate(staticTexts: texts, otherStrings: others) {
			return title
		}
		return nil
	}

	@Test func titleParsingAndSpoofRejection() {
		#expect(
			AdminPromptRules.parseTitle("Installer wants to make changes.")
				== .init(name: "Installer", action: "wants to make changes")
		)
		#expect(AdminPromptRules.parseTitle("“System Settings” wants to make changes.")?.name == "System Settings")
		#expect(AdminPromptRules.parseTitle("\"Foo App\" wants to make changes.")?.name == "Foo App")
		#expect(
			AdminPromptRules.parseTitle("Installer is trying to install new software.")
				== .init(name: "Installer", action: "is trying to install new software")
		)
		#expect(AdminPromptRules.parseTitle("Installer wants to make changes") == nil)
		#expect(AdminPromptRules.parseTitle("Installer would like to make changes.") == nil)
		#expect(AdminPromptRules.parseTitle(" wants to make changes.") == nil)
		#expect(AdminPromptRules.parseTitle("“Installer” needs to finish setup. Evil wants to make changes.") == nil)
		#expect(AdminPromptRules.parseTitle("Evil is trying to “Installer” setup.") == nil)
	}

	@Test func promptEvaluationAllowsApplePromptsAndRefusesInjections() {
		let password = "Enter your password to allow this."
		#expect(
			allowed(["Installer wants to make changes.", password, "User Name:", "Password:"])?.name == "Installer")
		#expect(
			allowed(["Foo is trying to modify settings.", "Touch ID or enter your password to allow this."])?.name
				== "Foo")
		#expect(allowed(["Evil wants to make changes.", "“Installer” needs to finish setup", password]) == nil)
		#expect(allowed(["Evil wants to make changes.", "Please approve this update.", password]) == nil)
		#expect(allowed(["“Installer” needs to finish setup", "Evil wants to make changes."]) == nil)
		#expect(allowed(["Evil wants to make changes.", password], ["“Installer”"]) == nil)
		#expect(allowed(["“Foo” wants to make changes.", password], ["“Foo”"])?.name == "Foo")
		#expect(allowed(["Script Runner wants to make changes.", password]) == nil)
		#expect(allowed([]) == nil)
	}

	@Test func pathPolicyPermitsInstalledApplicationsAndRefusesUntrustedLocations() {
		let home = "/Users/owen"
		#expect(AdminPromptRules.pathRefusal("/Applications/Foo.app", home: home) == nil)
		#expect(AdminPromptRules.pathRefusal("/Applications/Utilities/Foo.app", home: home) == nil)
		#expect(AdminPromptRules.pathRefusal("/Users/owen/Applications/Foo.app", home: home) == nil)
		#expect(AdminPromptRules.pathRefusal("/Users/owen/Downloads/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/tmp/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/private/var/folders/x/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/Volumes/Foo/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/Applications/Foo.dmg/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/Applications/../tmp/Foo.app", home: home) != nil)
		#expect(
			AdminPromptRules.pathRefusal("/private/var/folders/x/AppTranslocation/ABC/d/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/Users/other/Applications/Foo.app", home: home) != nil)
		#expect(AdminPromptRules.pathRefusal("/Users/owen/ApplicationsX/Foo.app", home: home) != nil)
		#expect(
			AdminPromptRules.abbreviated("/Users/owen/Applications/Foo.app", home: home) == "~/Applications/Foo.app")
		#expect(AdminPromptRules.abbreviated("/Applications/Foo.app", home: home) == "/Applications/Foo.app")
	}

	@Test func bundleSignatureVerificationValidatesAppleAndRejectsUnsignedOrAdHocOffMain() async throws {
		let appleAppURL = URL(fileURLWithPath: "/System/Applications/Calculator.app")
		#expect(FileManager.default.fileExists(atPath: appleAppURL.path))

		let appleResult = await Task.detached(priority: .userInitiated) {
			AdminPromptApproval.verifyBundleSignature(url: appleAppURL, requiresAppleOnly: true)
		}.value
		#expect(appleResult == .valid(signer: "Apple"))

		let appleAsGeneralResult = await Task.detached(priority: .userInitiated) {
			AdminPromptApproval.verifyBundleSignature(url: appleAppURL, requiresAppleOnly: false)
		}.value
		#expect(appleAsGeneralResult == .valid(signer: "Apple"))

		let missingURL = FileManager.default.temporaryDirectory
			.appendingPathComponent("Missing-\(UUID().uuidString).app")
		#expect(
			AdminPromptApproval.verifyBundleSignature(url: missingURL, requiresAppleOnly: true)
				== .refused("the requesting app is not Apple-signed")
		)
		#expect(
			AdminPromptApproval.verifyBundleSignature(url: missingURL, requiresAppleOnly: false)
				== .refused("the requesting app is not signed and notarized")
		)

		// Ad-hoc signed temporary bundle must be rejected for both Apple-only and notarized paths.
		let tempRoot = FileManager.default.temporaryDirectory
			.appendingPathComponent("AdHocTest-\(UUID().uuidString)", isDirectory: true)
		let appURL = tempRoot.appendingPathComponent("Dummy.app", isDirectory: true)
		let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
		try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempRoot) }

		let plist = """
			<?xml version="1.0" encoding="UTF-8"?>
			<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
			<plist version="1.0"><dict>
				<key>CFBundleExecutable</key><string>Dummy</string>
				<key>CFBundleIdentifier</key><string>com.example.dummy</string>
				<key>CFBundlePackageType</key><string>APPL</string>
			</dict></plist>
			"""
		try plist.write(
			to: appURL.appendingPathComponent("Contents/Info.plist"),
			atomically: true,
			encoding: .utf8
		)
		let execURL = macOSDir.appendingPathComponent("Dummy")
		try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: execURL)

		let sign = Process()
		sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
		sign.arguments = ["--force", "--sign", "-", appURL.path]
		try sign.run()
		sign.waitUntilExit()
		#expect(sign.terminationStatus == 0)

		#expect(
			AdminPromptApproval.verifyBundleSignature(url: appURL, requiresAppleOnly: true)
				== .refused("the requesting app is not Apple-signed")
		)
		#expect(
			AdminPromptApproval.verifyBundleSignature(url: appURL, requiresAppleOnly: false)
				== .refused("the requesting app is not signed and notarized")
		)
	}
}
