import AppKit
import Darwin
import Foundation
import Security

// Bundle identifiers and signing teams are part of the release boundary, not
// supplied by a website, the foreground window, or a saved password record.
enum AppFillTargets {
	enum Vault: String, CaseIterable, Identifiable {
		case onePassword = "com.1password.1password"
		case bitwarden = "com.bitwarden.desktop"

		var id: String { rawValue }
		var title: String { self == .onePassword ? "1Password" : "Bitwarden" }
		var team: String { self == .onePassword ? "2BUA8C4S2C" : "LTZ2PFU5D6" }
	}

	enum Browser: String, CaseIterable, Identifiable, Sendable {
		case chrome, edge, brave, arc, vivaldi, opera

		var id: String { rawValue }

		var title: String {
			switch self {
			case .chrome: "Google Chrome"
			case .edge: "Microsoft Edge"
			case .brave: "Brave"
			case .arc: "Arc"
			case .vivaldi: "Vivaldi"
			case .opera: "Opera"
			}
		}

		var bundleIdentifier: String {
			switch self {
			case .chrome: "com.google.Chrome"
			case .edge: "com.microsoft.edgemac"
			case .brave: "com.brave.Browser"
			case .arc: "company.thebrowser.Browser"
			case .vivaldi: "com.vivaldi.Vivaldi"
			case .opera: "com.operasoftware.Opera"
			}
		}

		var team: String {
			switch self {
			case .chrome: "EQHXZ8M8AV"
			case .edge: "UBF8T346G9"
			case .brave: "KL8N8XSYF4"
			case .arc: "S6N382Y83G"
			case .vivaldi: "4XF3XNRN6Y"
			case .opera: "A2P9LX4JPN"
			}
		}

		var identifiers: [String] { [bundleIdentifier, "\(bundleIdentifier).helper"] }

		var settingsFolder: String {
			switch self {
			case .chrome: "Google/Chrome"
			case .edge: "Microsoft Edge"
			case .brave: "BraveSoftware/Brave-Browser"
			case .arc: "Arc/User Data"
			case .vivaldi: "Vivaldi"
			case .opera: "com.operasoftware.Opera"
			}
		}

		var extensionsPageURL: String { "\(rawValue)://extensions" }

		var isInstalled: Bool {
			NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
		}
	}

	/// `SecRequirement` is an immutable compiled Security framework expression;
	/// instances are created once in static initializers and read concurrently without mutation.
	private struct CompiledRequirement: @unchecked Sendable {
		let value: SecRequirement?

		init(_ expression: String) {
			var requirement: SecRequirement?
			if SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess {
				self.value = requirement
			} else {
				self.value = nil
			}
		}
	}

	private static let browserBySigningIdentifier: [String: Browser] = {
		var map: [String: Browser] = [:]
		map.reserveCapacity(Browser.allCases.count * 2)
		for browser in Browser.allCases {
			for identifier in browser.identifiers {
				map[identifier] = browser
			}
		}
		return map
	}()

	private static let browserRequirements: [Browser: CompiledRequirement] = Dictionary(
		uniqueKeysWithValues: Browser.allCases.map { browser in
			(browser, CompiledRequirement(requirementExpression(identifiers: browser.identifiers, team: browser.team)))
		}
	)

	private static func requirementExpression(identifiers: [String], team: String) -> String {
		let bundleMatches = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
		return "anchor apple generic and (\(bundleMatches)) and certificate leaf[subject.OU] = \"\(team)\""
	}

	static func browser(forSigningIdentifier identifier: String) -> Browser? {
		browserBySigningIdentifier[identifier]
	}

	static func signedBrowser(pid: pid_t) -> Browser? {
		guard pid > 1 else { return nil }
		let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
		var guest: SecCode?
		guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else {
			return nil
		}
		var staticCode: SecStaticCode?
		guard SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess, let staticCode else {
			return nil
		}
		var info: CFDictionary?
		guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
			let signingInfo = info as? [String: Any],
			let identifier = signingInfo[kSecCodeInfoIdentifier as String] as? String,
			let browser = browser(forSigningIdentifier: identifier),
			let requirement = browserRequirements[browser]?.value
		else {
			return nil
		}
		return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess ? browser : nil
	}

	static func isSigned(pid: pid_t, identifiers: [String], team: String) -> Bool {
		let expression = requirementExpression(identifiers: identifiers, team: team)
		var requirement: SecRequirement?
		var guest: SecCode?
		let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
		guard pid > 1, SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
			let requirement, SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
			let guest
		else { return false }
		return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
	}
}
