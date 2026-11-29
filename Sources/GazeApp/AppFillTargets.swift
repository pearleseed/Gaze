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

	enum Browser: String, CaseIterable, Identifiable {
		case chrome, edge

		var id: String { rawValue }
		var title: String { self == .chrome ? "Google Chrome" : "Microsoft Edge" }
		var team: String { self == .chrome ? "EQHXZ8M8AV" : "UBF8T346G9" }
		var identifiers: [String] {
			self == .chrome ? ["com.google.Chrome", "com.google.Chrome.helper"]
				: ["com.microsoft.edgemac", "com.microsoft.edgemac.helper"]
		}
		var settingsFolder: String { self == .chrome ? "Google/Chrome" : "Microsoft Edge" }
	}

	static func isSigned(pid: pid_t, identifiers: [String], team: String) -> Bool {
		let bundleMatches = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
		let expression = "anchor apple generic and (\(bundleMatches)) and certificate leaf[subject.OU] = \"\(team)\""
		var requirement: SecRequirement?
		var guest: SecCode?
		let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
		guard pid > 1, SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
			let requirement, SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
			let guest else { return false }
		return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
	}
}
