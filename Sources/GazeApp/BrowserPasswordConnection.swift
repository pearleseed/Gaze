import AppKit
import Darwin
import Foundation
import GazeCore
import GazePasskeys
import GazeRecognition
import GazeSecurity

struct BrowserConnectionHealth: Equatable, Sendable {
	let extensionPresent: Bool
	let installedBrowsers: [AppFillTargets.Browser]
	let registeredBrowsers: [AppFillTargets.Browser]
	let hasBuiltInFace: Bool
	let cameraAuthorized: Bool
	let isPaused: Bool
	let isLockedOut: Bool

	var isReady: Bool {
		extensionPresent && !registeredBrowsers.isEmpty && hasBuiltInFace && cameraAuthorized && !isPaused && !isLockedOut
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
		let allowed_origins: [String]
	}

	static func register(_ browser: AppFillTargets.Browser) throws {
		guard let executable = Bundle.main.executableURL, extensionFolder != nil,
			FileManager.default.isExecutableFile(atPath: executable.path) else { throw Error.missingBundle }
		let destination = manifestURL(for: browser)
		let manifest = Manifest(name: hostName, description: "Gaze Password Fill", path: executable.path,
			type: "stdio", allowed_origins: [extensionOrigin])
		try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
		try JSONEncoder().encode(manifest).write(to: destination, options: .atomic)
	}

	static func unregister(_ browser: AppFillTargets.Browser) throws {
		guard isRegistered(browser) else { return }
		try FileManager.default.removeItem(at: manifestURL(for: browser))
	}

	static func isRegistered(_ browser: AppFillTargets.Browser) -> Bool {
		guard let bytes = try? Data(contentsOf: manifestURL(for: browser)),
			let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes) else { return false }
		return manifest.name == hostName && manifest.type == "stdio"
			&& manifest.path == Bundle.main.executableURL?.path && manifest.allowed_origins == [extensionOrigin]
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
			.appendingPathComponent("Library/Application Support/\(browser.settingsFolder)/NativeMessagingHosts", isDirectory: true)
			.appendingPathComponent(hostName + ".json")
	}

	private enum Error: LocalizedError {
		case missingBundle
		var errorDescription: String? { "Open a built copy of Gaze to connect a browser." }
	}
}

struct BrowserPasswordRequest: Decodable {
	enum Command: String, Decodable { case list, fill }
	let command: Command
	let origin: String
	let accountID: UUID?

	var exactHost: String? {
		guard let host = WebsitePasswordSite.httpsHost(origin), origin == "https://\(host)" else { return nil }
		return host
	}
}

// Chrome Native Messaging uses a 32-bit native-endian length followed by UTF-8 JSON.
enum BrowserPasswordMessage {
	static let maximumRequestBytes = 8192

	static func length(_ header: Data) -> Int? {
		guard header.count == 4 else { return nil }
		let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
		return (1...maximumRequestBytes).contains(size) ? size : nil
	}

	static func decode(_ bytes: Data, length: Int) -> BrowserPasswordRequest? {
		guard bytes.count == length else { return nil }
		return try? JSONDecoder().decode(BrowserPasswordRequest.self, from: bytes)
	}

	static func frame<Body: Encodable>(_ body: Body) throws -> Data {
		let bytes = try JSONEncoder().encode(body)
		guard bytes.count <= 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
		var count = UInt32(bytes.count)
		return Data(bytes: &count, count: 4) + bytes
	}
}

@MainActor
public enum BrowserPasswordNativeHost {
	public static func startIfRequested() -> Bool {
		guard let argument = CommandLine.arguments.dropFirst().first, argument.hasPrefix("chrome-extension:") else { return false }
		guard argument == BrowserPasswordConnection.extensionOrigin,
			let browser = AppFillTargets.Browser.allCases.first(where: {
				AppFillTargets.isSigned(pid: getppid(), identifiers: $0.identifiers, team: $0.team)
			}), BrowserPasswordConnection.isRegistered(browser) else { return true }

		let input = FileHandle.standardInput
		guard let length = BrowserPasswordMessage.length(input.readData(ofLength: 4)),
			let request = BrowserPasswordMessage.decode(input.readData(ofLength: length), length: length) else {
			try? reply(Failure(error: "Invalid browser request."))
			return true
		}
		let app = NSApplication.shared
		app.setActivationPolicy(.accessory)
		let job = Task { @MainActor in
			await respond(to: request, browser: browser)
			Darwin.exit(0)
		}
		// Chrome closes the pipe when the extension popup closes. Never keep scanning
		// or send a password for a request that the browser has already abandoned.
		input.readabilityHandler = { _ in job.cancel() }
		app.run()
		return true
	}

	private struct Failure: Encodable { let error: String }
	private struct Account: Encodable { let id: UUID; let username: String }
	private struct Accounts: Encodable { let accounts: [Account] }
	private struct Filled: Encodable { let origin: String; let username: String; let password: String }

	private static func respond(to request: BrowserPasswordRequest, browser: AppFillTargets.Browser) async {
		do {
			guard let host = request.exactHost, AutofillConsoleSession.current() != nil else {
				throw WebsitePasswordError.unavailableWebsite
			}
			let vault = WebsitePasswordStore(keychain: try? PasskeyStore())
			let candidates = try vault.candidates(host: host)
			if request.command == .list {
				try reply(Accounts(accounts: candidates.prefix(100).map { .init(id: $0.id, username: $0.username) }))
				return
			}
			guard let account = candidates.first(where: { $0.id == request.accountID }) else {
				throw WebsitePasswordError.noAccounts
			}
			let profile = try vault.verifiedProfile(for: account, host: host)
			let lockPath = FileManager.default.temporaryDirectory.appendingPathComponent("com.pearleseed.Gaze.browser-fill.lock").path
			let fd = open(lockPath, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, S_IRUSR | S_IWUSR)
			guard fd >= 0 else { throw PasskeyError.temporarilyUnavailable }
			defer { close(fd) }
			guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PasskeyError.temporarilyUnavailable }
			let browserPID = getppid()
			let enrollment = FaceEnrollmentStore()
			let budget = LockoutManager()
			let check = FaceApprovalCheck(store: enrollment, lockout: budget)
			let details = FaceApprovalCheck.Details(name: host, action: "Fill website password", rows: [("Account", account.username)])
			func current() -> Bool {
				!Task.isCancelled && getppid() == browserPID && BrowserPasswordConnection.isRegistered(browser)
			}
			let outcome = await check.run(subject: host, details: details, verificationFace: profile.face,
				isStillWanted: { current() }) {
				guard current(), let credential = try? vault.credential(afterVerifying: account, host: host) else { return false }
				return (try? reply(Filled(origin: request.origin, username: credential.user, password: credential.password))) != nil
			}
			if outcome != .approved { try reply(Failure(error: "Gaze could not confirm the request. Try again.")) }
		} catch { try? reply(Failure(error: "Gaze could not provide a password for this site.")) }
	}

	private static func reply(_ body: some Encodable) throws {
		try FileHandle.standardOutput.write(contentsOf: BrowserPasswordMessage.frame(body))
	}
}
