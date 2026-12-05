import AppKit
import Foundation
import GazeCore
import Security
import os

extension SudoApproval {

	// MARK: - Installer

	/// Whether /etc/pam.d/sudo_local currently routes sudo through Gaze.
	package static var isInstalled: Bool {
		// Spacing-insensitive: an earlier Gaze wrote the same line with tab-like padding,
		// and an exact match left the switch off while sudo was already routed to Gaze.
		let paths = SudoInstallScript.Paths()
		guard let text = try? String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8) else { return false }
		let fileManager = FileManager.default
		return [
			(paths.modulePath, paths.requirementPath),
			(SudoInstallScript.legacyModulePath, SudoInstallScript.legacyRequirementPath),
		].contains { module, requirement in
			SudoInstallScript.routesThroughGaze(text, modulePath: module)
				&& fileManager.fileExists(atPath: module) && fileManager.fileExists(atPath: requirement)
		}
	}

	/// Reads this app's own designated requirement, which the installer writes
	/// out for the PAM module so it can recognize Gaze's listener.
	private static func designatedRequirement() throws -> String {
		let flags = SecCSFlags()
		var selfCode: SecCode?
		guard SecCodeCopySelf(flags, &selfCode) == errSecSuccess, let running = selfCode else {
			throw SudoApprovalError.requirementUnavailable
		}
		var staticCode: SecStaticCode?
		guard SecCodeCopyStaticCode(running, flags, &staticCode) == errSecSuccess, let code = staticCode else {
			throw SudoApprovalError.requirementUnavailable
		}
		var requirement: SecRequirement?
		guard SecCodeCopyDesignatedRequirement(code, flags, &requirement) == errSecSuccess,
			let value = requirement
		else {
			throw SudoApprovalError.requirementUnavailable
		}
		var text: CFString?
		guard SecRequirementCopyString(value, flags, &text) == errSecSuccess,
			let string = text as String?, !string.isEmpty
		else {
			throw SudoApprovalError.requirementUnavailable
		}
		return string
	}

	package enum SetupAction: Sendable {
		case install
		case uninstall
	}

	/// Copies pam_gaze.so into place, writes the listener requirement Gaze's
	/// module checks, and adds the sudo_local line, all inside one privileged
	/// shell script so the user authenticates only once. Throws when anything
	/// fails, including a script that ran but left sudo not routed to Gaze.
	package static func install(moduleIn bundle: Bundle = .main) async throws {
		guard let source = bundle.resourceURL?.appendingPathComponent("pam_gaze.so").path,
			FileManager.default.fileExists(atPath: source)
		else {
			throw SudoApprovalError.moduleMissing
		}
		let requirement = try designatedRequirement()
		try await runPrivileged(SudoInstallScript.install(source: source, requirement: requirement), action: .install)
		guard isInstalled else { throw SudoApprovalError.notInstalledAfterScript }
	}

	/// Removes the sudo_local line, the module, and the listener requirement,
	/// again as one privileged script. Other sudo_local lines are kept.
	package static func uninstall() async throws {
		try await runPrivileged(SudoInstallScript.uninstall(), action: .uninstall)
	}

	/// Runs the setup script via `/usr/bin/sudo -k -A` directly as a child of
	/// Gaze instead of `NSAppleScript` (`do shell script ... with administrator
	/// privileges`). On macOS 26+, AppleScript routes privileged scripts through
	/// the persistent root daemon `com.apple.authtrampoline` (`auid=0`), which
	/// severs TCC attribution and breaks `kTCCServiceSystemPolicySysAdminFiles`
	/// forwarding to the logged-in user's `tccd`, causing macOS System Policy to
	/// deny every write to `/etc/pam.d/sudo_local`. Running `/usr/bin/sudo`
	/// directly keeps Gaze as the responsible process in the user's audit session
	/// so macOS can prompt for system administration access or honour Gaze's
	/// Full Disk Access grant.
	package static func runPrivileged(
		_ shellScript: String,
		action: SetupAction = .install,
		executableURL: URL = URL(fileURLWithPath: "/usr/bin/sudo"),
		arguments: [String]? = nil,
		promptPassword: (@MainActor @Sendable (Int) async -> String?)? = nil
	) async throws {
		let prompt: @MainActor @Sendable (Int) async -> String? =
			promptPassword ?? { attempt in
				Self.promptAdminPassword(for: action, attempt: attempt)
			}
		let bridge = try SudoAskpassBridge()
		let resolvedArguments = arguments ?? ["-k", "-A", "/bin/sh", "-c", shellScript]
		let outcome = try await bridge.run(
			executableURL: executableURL,
			arguments: resolvedArguments,
			promptPassword: prompt
		)
		guard outcome.exitCode != 0 else { return }
		if outcome.cancelled {
			throw SudoApprovalError.cancelled
		}
		let stderr = outcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
		let message = stderr.isEmpty ? "the privileged script exited with code \(outcome.exitCode)" : stderr
		logger.error("The sudo setup script failed (exit \(outcome.exitCode)): \(message, privacy: .public)")
		if outcome.exitCode == Int32(SudoInstallScript.pamWriteDenied) {
			throw SudoApprovalError.pamWriteDenied(SudoInstallScript.terminalCommand(shellScript))
		}
		let lower = stderr.lowercased()
		if lower.contains("is not in the sudoers file") {
			throw SudoApprovalError.notInSudoers
		}
		if lower.contains("incorrect password attempt") || lower.contains("no password was provided") {
			throw SudoApprovalError.authenticationFailed
		}
		if (lower.contains("pam.d") || lower.contains("sudo_local"))
			&& (lower.contains("operation not permitted") || lower.contains("permission denied"))
		{
			throw SudoApprovalError.pamWriteDenied(SudoInstallScript.terminalCommand(shellScript))
		}
		throw SudoApprovalError.scriptFailed(message)
	}

	private static func promptAdminPassword(for action: SetupAction, attempt: Int) -> String? {
		AppActivation.bringToFront(userInitiated: true)
		let alert = NSAlert()
		alert.alertStyle = .informational
		alert.messageText = action == .install ? "Turn on sudo approval" : "Turn off sudo approval"
		let user = NSUserName()
		if attempt > 1 {
			alert.informativeText =
				"Incorrect password. Enter the administrator password for \(user) to update /etc/pam.d/sudo_local."
		} else {
			alert.informativeText = "Enter the administrator password for \(user) to update /etc/pam.d/sudo_local."
		}
		let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
		field.placeholderString = "Password"
		alert.accessoryView = field
		alert.addButton(withTitle: "Continue")
		alert.addButton(withTitle: "Cancel")
		alert.layout()
		alert.window.initialFirstResponder = field
		let response = alert.runModal()
		let value = field.stringValue
		field.stringValue = ""
		return response == .alertFirstButtonReturn ? value : nil
	}

	package static func runAskpassFifoStepForTesting(
		reqFD: Int32,
		resPath: String,
		queue: DispatchQueue,
		isRunning: OSAllocatedUnfairLock<Bool>,
		cancelled: Bool = false,
		promptPassword: @escaping @MainActor @Sendable (Int) async -> String?,
		onFinished: @escaping @Sendable (Bool) -> Void
	) {
		let controlLock = OSAllocatedUnfairLock(
			initialState: SudoAskpassBridge.ControlState(cancelled: cancelled)
		)
		SudoAskpassBridge.runFifoStep(
			reqFD: reqFD,
			resPath: resPath,
			queue: queue,
			attempt: 0,
			userCancelled: false,
			isRunning: isRunning,
			controlLock: controlLock,
			promptPassword: promptPassword,
			onFinished: onFinished
		)
	}
}

package enum SudoApprovalError: LocalizedError, Sendable {
	case moduleMissing
	case requirementUnavailable
	case socketPathTooLong
	case cancelled
	case authenticationFailed
	case notInSudoers
	case notInstalledAfterScript
	case pamWriteDenied(String)
	case scriptFailed(String)

	package var errorDescription: String? {
		switch self {
		case .moduleMissing:
			return "Gaze's sudo module (pam_gaze.so) is missing from the app bundle; reinstall Gaze to restore it."
		case .requirementUnavailable:
			return "Gaze could not read its own code signature; reinstall Gaze to restore it."
		case .socketPathTooLong:
			return "The sudo socket path is too long to bind."
		case .cancelled:
			return "The administrator prompt was cancelled."
		case .authenticationFailed:
			return "Incorrect administrator password."
		case .notInSudoers:
			return "Your macOS account does not have sudo administrator privileges."
		case .notInstalledAfterScript:
			return "The setup ran, but sudo still isn't set up to use Gaze."
		case .pamWriteDenied:
			return
				"macOS blocked Gaze from updating /etc/pam.d/sudo_local. Allow Gaze in Privacy & Security → Full Disk Access (or allow the system administration prompt) and try again, or copy and run the command in Terminal."
		case .scriptFailed(let message):
			return "macOS reported: \(message)"
		}
	}
}
