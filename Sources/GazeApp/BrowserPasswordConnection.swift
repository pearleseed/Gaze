import Foundation
import GazeCore

struct BrowserConnectionHealth: Equatable, Sendable {
	let extensionPresent: Bool
	let installedBrowsers: [AppFillTargets.Browser]
	let registeredBrowsers: [AppFillTargets.Browser]
	let hasBuiltInFace: Bool
	let cameraAuthorized: Bool
	let isPaused: Bool
	let isLockedOut: Bool

	var isReady: Bool {
		extensionPresent && !registeredBrowsers.isEmpty && hasBuiltInFace && cameraAuthorized && !isPaused
			&& !isLockedOut
	}
}

struct BrowserPasswordConnection {
	static let extensionID = "hoheimnlobcbodibboojfkingiloblmf"
	static let extensionOrigin = "chrome-extension://\(extensionID)/"
	static let hostName = "com.pearleseed.gaze"
	static var extensionFolder: URL? { Bundle.main.url(forResource: "BrowserExtension", withExtension: nil) }

	private struct Manifest: Codable {
		let name: String
		let description: String
		let path: String
		let type: String
		let allowedOrigins: [String]

		enum CodingKeys: String, CodingKey {
			case name, description, path, type
			case allowedOrigins = "allowed_origins"
		}
	}

	static func register(_ browser: AppFillTargets.Browser) throws {
		guard let executable = Bundle.main.executableURL, extensionFolder != nil,
			FileManager.default.isExecutableFile(atPath: executable.path)
		else { throw Error.missingBundle }
		let destination = manifestURL(for: browser)
		let manifest = Manifest(
			name: hostName, description: "Gaze Password Fill", path: executable.path,
			type: "stdio", allowedOrigins: [extensionOrigin])
		try FileManager.default.createDirectory(
			at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
		try JSONEncoder().encode(manifest).write(to: destination, options: .atomic)
	}

	static func unregister(_ browser: AppFillTargets.Browser) throws {
		guard isRegistered(browser) else { return }
		try FileManager.default.removeItem(at: manifestURL(for: browser))
	}

	static func isRegistered(_ browser: AppFillTargets.Browser) -> Bool {
		guard let bytes = try? Data(contentsOf: manifestURL(for: browser)),
			let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes)
		else { return false }
		return manifest.name == hostName && manifest.type == "stdio"
			&& manifest.path == Bundle.main.executableURL?.path && manifest.allowedOrigins == [extensionOrigin]
	}

	static func checkHealth(
		hasBuiltInFace: Bool,
		cameraAuthorized: Bool,
		isPaused: Bool,
		isLockedOut: Bool
	) -> BrowserConnectionHealth {
		BrowserConnectionHealth(
			extensionPresent: extensionFolder != nil,
			installedBrowsers: AppFillTargets.Browser.allCases.filter(\.isInstalled),
			registeredBrowsers: AppFillTargets.Browser.allCases.filter(isRegistered),
			hasBuiltInFace: hasBuiltInFace,
			cameraAuthorized: cameraAuthorized,
			isPaused: isPaused,
			isLockedOut: isLockedOut
		)
	}

	static func manifestURL(
		for browser: AppFillTargets.Browser,
		homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
	) -> URL {
		homeDirectory
			.appendingPathComponent(
				"Library/Application Support/\(browser.settingsFolder)/NativeMessagingHosts", isDirectory: true
			)
			.appendingPathComponent(hostName + ".json")
	}

	private enum Error: LocalizedError {
		case missingBundle
		var errorDescription: String? { "Open a built copy of Gaze to connect a browser." }
	}
}
