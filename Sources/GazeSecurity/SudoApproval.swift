import AppKit
import Darwin
import Foundation
import GazeCore
import Security
import os

/// Answers Gaze's PAM module when `sudo` asks whether a face check may replace
/// the password, over ~/Library/Application Support/Gaze/sudo.sock.
///
/// The safety rules, matching the PAM module: only interactive sudo in a real
/// terminal gets asked about (the module refuses anything else before ever
/// connecting), the command sudo is about to run is shown in the notch panel
/// so a nod means "I read this" (shortened with a middle ellipsis when long),
/// one request runs at a time, and anything doubtful — a peer that isn't
/// root's /usr/bin/sudo, a malformed message, a truncated command, a vanished
/// or changed sudo process, a failed or cancelled check — answers NO, which
/// drops sudo back to its normal password prompt. The module treats every
/// answer other than OK as "ask for the password", so NO is always safe.
///
/// The peer checks matter because any process of the user could otherwise
/// connect and fish for approvals: the socket accepts only a peer whose uid is
/// 0 (sudo runs setuid root) and whose executable is /usr/bin/sudo, the same
/// peer is re-verified after approval and before answering OK so a reused pid
/// can't inherit a nod, and the panel's isStillWanted polls that the same pid
/// still exists, so approval can't outlive the sudo that asked for it.
@MainActor
package final class SudoApproval {
	private let check: FaceApprovalCheck
	private var source: DispatchSourceRead?
	private var listenerFD: Int32 = -1
	private var socketPath: String = ""
	nonisolated private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Sudo")
	private static let socketName = "sudo.sock"
	private static let folderName = "Library/Application Support/Gaze"
	nonisolated private static let expectedPeerPath = "/usr/bin/sudo"
	private static let truncatedMarker = " [+more]"

	package init(check: FaceApprovalCheck) {
		self.check = check
	}

	isolated deinit {
		stop()
	}

	/// Binds the socket and starts answering requests. Safe to call twice.
	package func start() {
		guard source == nil else { return }
		let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
			.appendingPathComponent(Self.folderName, isDirectory: true)
		do {
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
				attributes: [.posixPermissions: 0o700])
		} catch {
			Self.logger.error("Could not create the sudo socket folder: \(error.localizedDescription, privacy: .public)")
			return
		}
		let path = folder.appendingPathComponent(Self.socketName).path
		var existing = stat()
		if lstat(path, &existing) == 0 {
			// A live server keeps its socket: only clear a stale one so two Gaze copies never fight.
			guard existing.st_uid == geteuid(), (existing.st_mode & S_IFMT) == S_IFSOCK else {
				Self.logger.error("The sudo socket path is not Gaze's own socket; not listening.")
				return
			}
			let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
			defer { if probe >= 0 { Darwin.close(probe) } }
			let active: Bool
			do {
				var address = try Self.address(path)
				active = withUnsafePointer(to: &address) { pointer in
					pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
						Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
					}
				}
			} catch {
				Self.logger.error("Could not check the existing sudo socket; not listening.")
				return
			}
			guard !active, errno == ECONNREFUSED else { return }
			guard unlink(path) == 0 else {
				Self.logger.error("Could not remove the stale sudo socket; not listening.")
				return
			}
		}
		let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
		guard fd >= 0 else { return }
		var initialized = false
		defer { if !initialized { Darwin.close(fd) } }
		let address: sockaddr_un
		do {
			address = try Self.address(path)
		} catch {
			Self.logger.error("The sudo socket path is too long; not listening.")
			return
		}
		var mutable = address
		let bound = withUnsafePointer(to: &mutable) { pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
			}
		}
		guard bound else {
			Self.logger.error("Could not bind the sudo socket; not listening.")
			return
		}
		guard chmod(path, 0o600) == 0, Darwin.listen(fd, 4) == 0,
			fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
			Self.logger.error("Could not prepare the sudo socket; not listening.")
			unlink(path)
			return
		}
		let queue = DispatchQueue.global(qos: .userInitiated)
		let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
		reader.setEventHandler { [weak self] in
			while true {
				let incoming = Darwin.accept(fd, nil, nil)
				if incoming < 0 {
					if errno == EINTR { continue }
					return
				}
				// Dispatch peer verification and request reading off the accept loop
				// so one slow peer never stalls accepting another connection.
				queue.async { [weak self] in
					guard self != nil else {
						Darwin.close(incoming)
						return
					}
					guard let request = Self.readRequest(from: incoming) else {
						Darwin.close(incoming)
						return
					}
					Task { [weak self] in
						guard let self else {
							Darwin.close(request.fd)
							return
						}
						await self.decide(request)
					}
				}
			}
		}
		reader.setCancelHandler { Darwin.close(fd); unlink(path) }
		listenerFD = fd
		socketPath = path
		source = reader
		initialized = true
		reader.resume()
		Self.logger.notice("Listening for sudo approval requests.")
	}

	/// Stops answering; in-flight requests keep their connections but a closed
	/// sudo reads them as NO and falls back to the password prompt.
	package func stop() {
		source?.cancel()
		source = nil
		listenerFD = -1
		socketPath = ""
	}

	// MARK: - Requests

	private struct Request: Sendable {
		let fd: Int32
		let pid: pid_t
		let command: String
	}

	/// Verifies the peer and reads its one request line. Returns nil for
	/// anything untrusted or malformed; the caller just hangs up, which the
	/// PAM module reads as "ask for the password".
	private nonisolated static func readRequest(from fd: Int32) -> Request? {
		var peerPid: pid_t = 0
		var pidLength = socklen_t(MemoryLayout<pid_t>.size)
		guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &pidLength) == 0, peerPid > 1 else {
			logger.notice("Rejected a sudo request from an unknown peer.")
			return nil
		}
		var credentials = xucred()
		var credentialsLength = socklen_t(MemoryLayout<xucred>.size)
		guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credentials, &credentialsLength) == 0 else {
			logger.notice("Rejected a sudo request whose credentials could not be read.")
			return nil
		}
		// sudo runs setuid root, so a uid-0 peer is the first proof this really
		// is sudo and not the user's own malware connecting directly.
		guard credentials.cr_uid == 0 else {
			logger.notice("Rejected a sudo request from pid \(peerPid, privacy: .public): not running as root.")
			return nil
		}
		// The second proof: the executable behind that pid is sudo itself.
		var executable = [UInt8](repeating: 0, count: Int((4 * Int(MAXPATHLEN))))
		let length = executable.withUnsafeMutableBytes { buffer in
			proc_pidpath(peerPid, buffer.baseAddress, UInt32(buffer.count))
		}
		guard length > 0,
			String(decoding: executable.prefix(Int(length)).prefix(while: { $0 != 0 }), as: UTF8.self) == expectedPeerPath
		else {
			logger.notice("Rejected a sudo request from pid \(peerPid, privacy: .public): not /usr/bin/sudo.")
			return nil
		}
		let flags = fcntl(fd, F_GETFL)
		if flags >= 0, (flags & O_NONBLOCK) != 0 {
			_ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
		}
		var noSigPipe: Int32 = 1
		setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
		var timeout = timeval(tv_sec: 2, tv_usec: 0)
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
		var bytes: [UInt8] = []
		bytes.reserveCapacity(128)
		let completed = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buffer -> Bool in
			guard let base = buffer.baseAddress else { return false }
			while bytes.count < 512 {
				let remaining = 512 - bytes.count
				let received = Darwin.read(fd, base, remaining)
				if received < 0 {
					if errno == EINTR { continue }
					return false
				}
				if received == 0 { return false }
				let chunk = UnsafeBufferPointer(start: base, count: received)
				if let newlineIndex = chunk.firstIndex(of: 10) {
					bytes.append(contentsOf: chunk[..<newlineIndex])
					return true
				}
				bytes.append(contentsOf: chunk)
			}
			return true
		}
		guard completed, !bytes.isEmpty, let line = String(bytes: bytes, encoding: .utf8),
			line.hasPrefix("SUDO ") else { return nil }
		let rest = line.dropFirst("SUDO ".count)
		guard let tab = rest.firstIndex(of: "\t") else { return nil }
		let tty = String(rest[..<tab])
		let command = String(rest[rest.index(after: tab)...])
		// An empty tty or command means the module's guards were bypassed, so
		// this did not come from the real module.
		guard !tty.isEmpty, !command.isEmpty else { return nil }
		return Request(fd: fd, pid: peerPid, command: command)
	}

	/// Re-checks, after approval and before answering OK, that the peer is
	/// still root's /usr/bin/sudo for the same pid, so a nod can't leak onto
	/// a reused pid. Anything doubtful returns false.
	private nonisolated static func peerStillValid(fd: Int32, pid: pid_t) -> Bool {
		var credentials = xucred()
		var credentialsLength = socklen_t(MemoryLayout<xucred>.size)
		guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credentials, &credentialsLength) == 0,
			credentials.cr_uid == 0 else { return false }
		var executable = [UInt8](repeating: 0, count: Int((4 * Int(MAXPATHLEN))))
		let length = executable.withUnsafeMutableBytes { buffer in
			proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
		}
		guard length > 0,
			String(decoding: executable.prefix(Int(length)).prefix(while: { $0 != 0 }), as: UTF8.self) == expectedPeerPath
		else { return false }
		return true
	}

	private nonisolated static func write(fd: Int32, text: String) {
		_ = fcntl(fd, F_SETNOSIGPIPE, 1)
		text.withCString { pointer in
			var sent = 0
			let count = Int(strlen(pointer))
			while sent < count {
				let written = Darwin.write(fd, pointer.advanced(by: sent), count - sent)
				if written < 0 {
					if errno == EINTR { continue }
					return
				}
				if written <= 0 { return }
				sent += written
			}
		}
	}

	private func decide(_ request: Request) async {
		let fd = request.fd
		var handedOffFD = false
		defer {
			if !handedOffFD {
				DispatchQueue.global(qos: .userInitiated).async {
					Darwin.close(fd)
				}
			}
		}
		func reply(_ text: String) {
			guard !handedOffFD else { return }
			handedOffFD = true
			DispatchQueue.global(qos: .userInitiated).async {
				Self.write(fd: fd, text: text)
				Darwin.close(fd)
			}
		}
		// One request at a time: a second sudo while the panel is busy waits
		// for the password instead of queueing a nod behind the first.
		guard !check.isBusy else {
			Self.logger.notice("Denied a sudo request: another approval is already running.")
			reply("NO\n")
			return
		}
		// A truncated command hides what sudo would run, so it is never
		// approved: the user cannot consent to what they cannot see.
		guard !request.command.hasSuffix(Self.truncatedMarker) else {
			Self.logger.notice("Denied a sudo request: the command was truncated.")
			reply("NO\n")
			return
		}
		// The panel shows the exact command, middle-shortened to fit: reading
		// it is the consent, so it must be there and must be sudo's own words.
		let shown = request.command.count > 44
			? String(request.command.prefix(22)) + "…" + String(request.command.suffix(21))
			: request.command
		let pid = request.pid
		let outcome = await check.run(subject: "sudo \(shown)",
			// kill with signal 0 only tests existence; EPERM still means the
			// root-owned sudo is alive, so only a missing process ends this.
			isStillWanted: { kill(pid, 0) == 0 || errno == EPERM },
			onApproved: { true })
		switch outcome {
		case .approved:
			// The pid may have been reused while the panel was up, so the
			// peer is verified again before the OK leaves.
			guard Self.peerStillValid(fd: request.fd, pid: pid) else {
				Self.logger.notice("Denied a sudo request: the sudo process changed during approval.")
				reply("NO\n")
				return
			}
			// The command text is the user's own shell input; still logged
			// private so shell contents never reach the public log.
			Self.logger.notice("Approved a sudo request for: \(request.command, privacy: .private)")
			reply("OK\n")
		default:
			Self.logger.notice("Denied a sudo request: \(String(describing: outcome), privacy: .public)")
			reply("NO\n")
		}
	}

	private nonisolated static func address(_ path: String) throws -> sockaddr_un {
		var address = sockaddr_un()
		let bytes = Array(path.utf8) + [0]
		guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
			throw SudoApprovalError.socketPathTooLong
		}
		address.sun_family = sa_family_t(AF_UNIX)
		address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
		withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
		return address
	}

	// MARK: - Installer

	/// Whether /etc/pam.d/sudo_local currently routes sudo through Gaze.
	package static var isInstalled: Bool {
		// Spacing-insensitive: an earlier Gaze wrote the same line with tab-like padding,
		// and an exact match left the switch off while sudo was already routed to Gaze.
		let paths = SudoInstallScript.Paths()
		guard let text = try? String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8) else { return false }
		let fm = FileManager.default
		return [(paths.modulePath, paths.requirementPath),
			(SudoInstallScript.legacyModulePath, SudoInstallScript.legacyRequirementPath)].contains { module, requirement in
			SudoInstallScript.routesThroughGaze(text, modulePath: module)
				&& fm.fileExists(atPath: module) && fm.fileExists(atPath: requirement)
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
			let value = requirement else {
			throw SudoApprovalError.requirementUnavailable
		}
		var text: CFString?
		guard SecRequirementCopyString(value, flags, &text) == errSecSuccess,
			let string = text as String?, !string.isEmpty else {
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
			FileManager.default.fileExists(atPath: source) else {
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
		let prompt: @MainActor @Sendable (Int) async -> String? = promptPassword ?? { attempt in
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
			&& (lower.contains("operation not permitted") || lower.contains("permission denied")) {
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
			alert.informativeText = "Incorrect password. Enter the administrator password for \(user) to update /etc/pam.d/sudo_local."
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

/// Bridges `sudo -A`'s `SUDO_ASKPASS` helper back to Gaze over two private
/// `0600` FIFOs in a `0700` temporary directory so passwords never touch disk,
/// `argv`, or environment variables, and Touch ID (`pam_tid.so`) succeeds
/// without ever raising a password prompt.
fileprivate final class SudoAskpassBridge: Sendable {
	struct Outcome: Sendable {
		let exitCode: Int32
		let stderr: String
		let cancelled: Bool
	}

	private let tempDir: String
	private let reqPath: String
	private let resPath: String
	private let askpassPath: String

	init() throws {
		let pathTemplate = (NSTemporaryDirectory() as NSString).appendingPathComponent("gaze-sudo.XXXXXX")
		var template = Array(pathTemplate.utf8CString)
		let created = template.withUnsafeMutableBufferPointer { buffer -> String? in
			guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
			return String(cString: base)
		}
		guard let dir = created else {
			throw SudoApprovalError.scriptFailed("Could not create temporary askpass directory.")
		}
		let cleanupOnFailure = { try? FileManager.default.removeItem(atPath: dir) }
		guard chmod(dir, 0o700) == 0 else {
			cleanupOnFailure()
			throw SudoApprovalError.scriptFailed("Could not secure temporary askpass directory.")
		}
		let req = dir + "/req.fifo"
		let res = dir + "/res.fifo"
		let askpass = dir + "/askpass"
		guard mkfifo(req, 0o600) == 0, mkfifo(res, 0o600) == 0 else {
			cleanupOnFailure()
			throw SudoApprovalError.scriptFailed("Could not create askpass pipes.")
		}
		func shQuote(_ value: String) -> String {
			"'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
		}
		let script = """
		#!/bin/sh
		printf 'ask\\n' > \(shQuote(req)) || exit 1
		{
		  IFS= read -r status || exit 1
		  [ "$status" = "OK" ] || exit 1
		  IFS= read -r password || exit 1
		} < \(shQuote(res))
		printf '%s\\n' "$password"
		"""
		let fd = open(askpass, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
		guard fd >= 0 else {
			cleanupOnFailure()
			throw SudoApprovalError.scriptFailed("Could not create askpass helper.")
		}
		let bytes = Array(script.utf8)
		let written = Self.writeAll(fd: fd, bytes: bytes)
		Darwin.close(fd)
		guard written else {
			cleanupOnFailure()
			throw SudoApprovalError.scriptFailed("Could not write askpass helper.")
		}
		self.tempDir = dir
		self.reqPath = req
		self.resPath = res
		self.askpassPath = askpass
	}

	private struct TerminationState: Sendable {
		var status: Int32?
		var continuation: CheckedContinuation<Int32, Never>?
	}

	fileprivate struct ControlState: Sendable {
		var started = false
		var terminated = false
		var cancelled = false
		var activePromptTask: Task<Void, Never>?
	}

	private final class PipeCollector: Sendable {
		private let handle: FileHandle
		private let readLock = NSLock()
		private let state = OSAllocatedUnfairLock(initialState: State())

		private struct State: Sendable {
			var data = Data()
			var isDrained = false
		}

		init(handle: FileHandle) {
			self.handle = handle
			handle.readabilityHandler = { [weak self] fileHandle in
				guard let self else {
					fileHandle.readabilityHandler = nil
					return
				}
				self.consumeAvailable(from: fileHandle)
			}
		}

		private func consumeAvailable(from fileHandle: FileHandle) {
			var shouldClearHandler = false
			readLock.withLock {
				let alreadyDrained = state.withLock { $0.isDrained }
				guard !alreadyDrained else { return }
				let chunk = fileHandle.availableData
				if chunk.isEmpty {
					state.withLock { $0.isDrained = true }
					shouldClearHandler = true
				} else {
					state.withLock { $0.data.append(chunk) }
				}
			}
			if shouldClearHandler {
				fileHandle.readabilityHandler = nil
			}
		}

		func drainRemaining() -> Data {
			handle.readabilityHandler = nil
			return readLock.withLock {
				let alreadyDrained = state.withLock { $0.isDrained }
				if !alreadyDrained {
					let remaining = (try? handle.readToEnd()) ?? Data()
					return state.withLock { state in
						state.isDrained = true
						if !remaining.isEmpty {
							state.data.append(remaining)
						}
						return state.data
					}
				}
				return state.withLock { $0.data }
			}
		}
	}

	func run(
		executableURL: URL,
		arguments: [String],
		promptPassword: @escaping @MainActor @Sendable (Int) async -> String?
	) async throws -> Outcome {
		defer { try? FileManager.default.removeItem(atPath: tempDir) }
		try Task.checkCancellation()

		// Open req.fifo O_RDWR before spawning the child so reads block cleanly
		// across multiple retries and shutdown can always wake the reader with "DONE\n".
		let reqFD = open(reqPath, O_RDWR | O_NOFOLLOW)
		guard reqFD >= 0 else {
			throw SudoApprovalError.scriptFailed("Could not open askpass request pipe.")
		}
		_ = fcntl(reqFD, F_SETNOSIGPIPE, 1)

		let process = Process()
		process.executableURL = executableURL
		process.arguments = arguments
		var env = ProcessInfo.processInfo.environment
		env["SUDO_ASKPASS"] = askpassPath
		env["LC_ALL"] = "C"
		process.environment = env
		process.standardInput = FileHandle.nullDevice
		let stdoutPipe = Pipe()
		let stderrPipe = Pipe()
		process.standardOutput = stdoutPipe
		process.standardError = stderrPipe

		let stdoutCollector = PipeCollector(handle: stdoutPipe.fileHandleForReading)
		let stderrCollector = PipeCollector(handle: stderrPipe.fileHandleForReading)

		let isRunning = OSAllocatedUnfairLock(initialState: true)
		let controlLock = OSAllocatedUnfairLock(initialState: ControlState())
		let terminationState = OSAllocatedUnfairLock(initialState: TerminationState())

		process.terminationHandler = { terminatedProcess in
			isRunning.withLock { $0 = false }
			controlLock.withLock { $0.terminated = true }
			let status = terminatedProcess.terminationStatus
			let continuation = terminationState.withLock { state -> CheckedContinuation<Int32, Never>? in
				guard state.status == nil else { return nil }
				state.status = status
				let pending = state.continuation
				state.continuation = nil
				return pending
			}
			continuation?.resume(returning: status)
		}

		do {
			try process.run()
		} catch {
			isRunning.withLock { $0 = false }
			try? stdoutPipe.fileHandleForWriting.close()
			try? stderrPipe.fileHandleForWriting.close()
			let cleanupGroup = DispatchGroup()
			Self.enqueuePipeDrain(
				stdoutCollector: stdoutCollector,
				stderrCollector: stderrCollector,
				group: cleanupGroup,
				queue: DispatchQueue.global(qos: .utility)
			)
			await Self.wait(group: cleanupGroup, on: DispatchQueue.global(qos: .userInitiated))
			Darwin.close(reqFD)
			throw SudoApprovalError.scriptFailed(error.localizedDescription)
		}

		let cancelledDuringLaunch = controlLock.withLock { state -> Bool in
			state.started = true
			if Task.isCancelled { state.cancelled = true }
			return state.cancelled && !state.terminated
		}
		if cancelledDuringLaunch {
			isRunning.withLock { $0 = false }
			process.terminate()
		}

		let fifoQueue = DispatchQueue(label: "com.pearleseed.gaze.sudo-askpass.fifo", qos: .userInitiated)
		let completionGroup = DispatchGroup()
		let userCancelledLock = OSAllocatedUnfairLock(initialState: false)

		completionGroup.enter()
		Self.runFifoStep(
			reqFD: reqFD,
			resPath: self.resPath,
			queue: fifoQueue,
			attempt: 0,
			userCancelled: false,
			isRunning: isRunning,
			controlLock: controlLock,
			promptPassword: promptPassword
		) { userCancelled in
			userCancelledLock.withLock { $0 = userCancelled }
			completionGroup.leave()
		}

		let exitCode: Int32 = await withTaskCancellationHandler {
			await withCheckedContinuation { continuation in
				let alreadyExited = terminationState.withLock { state -> Int32? in
					if let status = state.status { return status }
					state.continuation = continuation
					return nil
				}
				if let alreadyExited {
					continuation.resume(returning: alreadyExited)
				}
			}
		} onCancel: {
			let (shouldTerminate, promptTask) = controlLock.withLock { state in
				state.cancelled = true
				let task = state.activePromptTask
				state.activePromptTask = nil
				return (state.started && !state.terminated, task)
			}
			isRunning.withLock { $0 = false }
			promptTask?.cancel()
			if shouldTerminate {
				process.terminate()
			}
		}

		isRunning.withLock { $0 = false }

		let drainQueue = DispatchQueue.global(qos: .utility)
		let ioQueue = DispatchQueue.global(qos: .userInitiated)
		let stderrResult = OSAllocatedUnfairLock(initialState: "")

		completionGroup.enter()
		ioQueue.async {
			_ = Self.writeAll(fd: reqFD, bytes: Array("DONE\n".utf8))
			completionGroup.leave()
		}
		Self.enqueuePipeDrain(
			stdoutCollector: stdoutCollector,
			stderrCollector: stderrCollector,
			group: completionGroup,
			queue: drainQueue,
			stderrResult: stderrResult
		)

		await Self.wait(group: completionGroup, on: ioQueue)
		Darwin.close(reqFD)

		try Task.checkCancellation()

		let cancelled = userCancelledLock.withLock { $0 }
		let stderr = stderrResult.withLock { $0 }
		return Outcome(exitCode: exitCode, stderr: stderr, cancelled: cancelled)
	}

	private static func enqueuePipeDrain(
		stdoutCollector: PipeCollector,
		stderrCollector: PipeCollector,
		group: DispatchGroup,
		queue: DispatchQueue,
		stderrResult: OSAllocatedUnfairLock<String>? = nil
	) {
		group.enter()
		queue.async {
			_ = stdoutCollector.drainRemaining()
			group.leave()
		}
		group.enter()
		queue.async {
			let data = stderrCollector.drainRemaining()
			stderrResult?.withLock { $0 = String(decoding: data, as: UTF8.self) }
			group.leave()
		}
	}

	private static func wait(group: DispatchGroup, on queue: DispatchQueue) async {
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			group.notify(queue: queue) {
				continuation.resume()
			}
		}
	}

	fileprivate static func runFifoStep(
		reqFD: Int32,
		resPath: String,
		queue: DispatchQueue,
		attempt: Int,
		userCancelled: Bool,
		isRunning: OSAllocatedUnfairLock<Bool>,
		controlLock: OSAllocatedUnfairLock<ControlState>,
		promptPassword: @escaping @MainActor @Sendable (Int) async -> String?,
		onFinished: @escaping @Sendable (Bool) -> Void
	) {
		queue.async {
			while let line = readLine(fd: reqFD) {
				if line == "DONE" {
					onFinished(userCancelled)
					return
				}
				guard line == "ask" else { continue }
				guard isRunning.withLock({ $0 }) else {
					onFinished(userCancelled)
					return
				}
				let nextAttempt = attempt + 1
				let task = Task { @MainActor in
					guard !Task.isCancelled,
						isRunning.withLock({ $0 }),
						!controlLock.withLock({ $0.cancelled }) else {
						controlLock.withLock { $0.activePromptTask = nil }
						queue.async {
							onFinished(userCancelled)
						}
						return
					}
					let password = await promptPassword(nextAttempt)
					controlLock.withLock { $0.activePromptTask = nil }
					let nextCancelled = userCancelled || (password == nil)
					let payload: [UInt8]
					if let password {
						let singleLine = password.components(separatedBy: .newlines).first ?? ""
						payload = Array("OK\n\(singleLine)\n".utf8)
					} else {
						payload = Array("CANCEL\n".utf8)
					}
					queue.async {
						sendResponse(
							payload,
							to: resPath,
							on: queue,
							stillRunning: { isRunning.withLock { $0 } }
						) {
							runFifoStep(
								reqFD: reqFD,
								resPath: resPath,
								queue: queue,
								attempt: nextAttempt,
								userCancelled: nextCancelled,
								isRunning: isRunning,
								controlLock: controlLock,
								promptPassword: promptPassword,
								onFinished: onFinished
							)
						}
					}
				}
				let alreadyCancelled = controlLock.withLock { state -> Bool in
					if state.cancelled { return true }
					state.activePromptTask = task
					return false
				}
				if alreadyCancelled {
					task.cancel()
				}
				return
			}
			onFinished(userCancelled)
		}
	}

	private static func readLine(fd: Int32) -> String? {
		var bytes: [UInt8] = []
		while bytes.count < 64 {
			var byte: UInt8 = 0
			let count = Darwin.read(fd, &byte, 1)
			if count < 0 {
				if errno == EINTR { continue }
				return nil
			}
			if count == 0 { return nil }
			if byte == 10 { break }
			bytes.append(byte)
		}
		return String(bytes: bytes, encoding: .utf8)
	}

	private static func sendResponse(
		_ bytes: [UInt8],
		to path: String,
		on queue: DispatchQueue,
		stillRunning: @escaping @Sendable () -> Bool,
		attempt: Int = 0,
		completion: @escaping @Sendable () -> Void
	) {
		let fd = open(path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW)
		if fd >= 0 {
			let flags = fcntl(fd, F_GETFL)
			if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
			_ = fcntl(fd, F_SETNOSIGPIPE, 1)
			_ = writeAll(fd: fd, bytes: bytes)
			Darwin.close(fd)
			completion()
			return
		}
		if (errno != ENXIO && errno != EINTR) || !stillRunning() || attempt + 1 >= 200 {
			completion()
			return
		}
		queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
			sendResponse(
				bytes,
				to: path,
				on: queue,
				stillRunning: stillRunning,
				attempt: attempt + 1,
				completion: completion
			)
		}
	}

	private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
		bytes.withUnsafeBytes { buffer in
			guard let base = buffer.baseAddress else { return true }
			var sent = 0
			while sent < buffer.count {
				let n = Darwin.write(fd, base.advanced(by: sent), buffer.count - sent)
				if n < 0 {
					if errno == EINTR { continue }
					return false
				}
				if n == 0 { return false }
				sent += n
			}
			return true
		}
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
			return "macOS blocked Gaze from updating /etc/pam.d/sudo_local. Allow Gaze in Privacy & Security → Full Disk Access (or allow the system administration prompt) and try again, or copy and run the command in Terminal."
		case .scriptFailed(let message):
			return "macOS reported: \(message)"
		}
	}
}
