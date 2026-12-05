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

	static func isSigned(pid: pid_t, identifiers: [String], team: String) -> Bool {
		let bundleMatches = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
		let expression = "anchor apple generic and (\(bundleMatches)) and certificate leaf[subject.OU] = \"\(team)\""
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
