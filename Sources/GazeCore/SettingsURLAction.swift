import Foundation

public struct SettingsDestinationTarget: Codable, Equatable, Sendable {
	public let pane: String
	public let section: String

	public init(pane: String, section: String) {
		self.pane = pane
		self.section = section
	}
}

/// Validates and builds `gaze://settings?pane=<pane>&section=<section>` deep links.
///
/// Only the allowlisted destinations are accepted so external URLs cannot jump to
/// arbitrary panes or mutate settings.
package enum SettingsURLAction {

	package static let allowedDestinations: [SettingsDestinationTarget] = [
		SettingsDestinationTarget(pane: "security", section: "websitePasswordsSection"),
		SettingsDestinationTarget(pane: "security", section: "browserConnectionSection"),
		SettingsDestinationTarget(pane: "security", section: "permissionsSection"),
		SettingsDestinationTarget(pane: "apps", section: "websiteLockSection"),
		SettingsDestinationTarget(pane: "face", section: "hero"),
	]

	package static func url(pane: String, section: String) -> URL? {
		let target = SettingsDestinationTarget(pane: pane, section: section)
		guard allowedDestinations.contains(target) else { return nil }
		var components = URLComponents()
		components.scheme = AppIdentity.urlScheme
		components.host = "settings"
		components.queryItems = [
			URLQueryItem(name: "pane", value: pane),
			URLQueryItem(name: "section", value: section),
		]
		return components.url
	}

	package static func destination(from url: URL) -> SettingsDestinationTarget? {
		guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
			parts.scheme?.lowercased() == AppIdentity.urlScheme,
			parts.host?.lowercased() == "settings",
			parts.path.isEmpty,
			parts.user == nil,
			parts.password == nil,
			parts.port == nil,
			let queryItems = parts.queryItems,
			let pane = queryItems.first(where: { $0.name == "pane" })?.value,
			let section = queryItems.first(where: { $0.name == "section" })?.value
		else { return nil }
		let target = SettingsDestinationTarget(pane: pane, section: section)
		return allowedDestinations.contains(target) ? target : nil
	}
}
