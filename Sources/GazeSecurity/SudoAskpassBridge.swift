import Darwin
import Foundation
import os

/// Bridges `sudo -A`'s `SUDO_ASKPASS` helper back to Gaze over two private
/// `0600` FIFOs in a `0700` temporary directory so passwords never touch disk,
/// `argv`, or environment variables, and Touch ID (`pam_tid.so`) succeeds
/// without ever raising a password prompt.
internal final class SudoAskpassBridge: Sendable {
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

		let process = makeProcess(executableURL: executableURL, arguments: arguments)
		let configuredPipes = attachPipes(to: process)
		let isRunning = OSAllocatedUnfairLock(initialState: true)
		let controlLock = OSAllocatedUnfairLock(initialState: ControlState())
		let terminationState = OSAllocatedUnfairLock(initialState: TerminationState())
		installTerminationHandler(
			on: process, isRunning: isRunning, controlLock: controlLock, terminationState: terminationState)

		do {
			try process.run()
		} catch {
			isRunning.withLock { $0 = false }
			await cleanUpFailedLaunch(reqFD: reqFD, pipes: configuredPipes)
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

		let exitCode = await awaitTermination(
			process: process, isRunning: isRunning, controlLock: controlLock, terminationState: terminationState)
		isRunning.withLock { $0 = false }

		let stderr = await finishIO(
			reqFD: reqFD, pipes: configuredPipes, completionGroup: completionGroup)
		Darwin.close(reqFD)

		try Task.checkCancellation()

		let cancelled = userCancelledLock.withLock { $0 }
		return Outcome(exitCode: exitCode, stderr: stderr, cancelled: cancelled)
	}

	private func makeProcess(executableURL: URL, arguments: [String]) -> Process {
		let process = Process()
		process.executableURL = executableURL
		process.arguments = arguments
		var env = ProcessInfo.processInfo.environment
		env["SUDO_ASKPASS"] = askpassPath
		env["LC_ALL"] = "C"
		process.environment = env
		process.standardInput = FileHandle.nullDevice
		return process
	}

	private func attachPipes(to process: Process) -> ProcessPipes {
		let stdout = Pipe()
		let stderr = Pipe()
		process.standardOutput = stdout
		process.standardError = stderr
		return ProcessPipes(
			stdoutPipe: stdout,
			stderrPipe: stderr,
			stdoutCollector: PipeCollector(handle: stdout.fileHandleForReading),
			stderrCollector: PipeCollector(handle: stderr.fileHandleForReading)
		)
	}

	private func installTerminationHandler(
		on process: Process,
		isRunning: OSAllocatedUnfairLock<Bool>,
		controlLock: OSAllocatedUnfairLock<ControlState>,
		terminationState: OSAllocatedUnfairLock<TerminationState>
	) {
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
	}

	private func cleanUpFailedLaunch(reqFD: Int32, pipes: ProcessPipes) async {
		try? pipes.stdoutPipe.fileHandleForWriting.close()
		try? pipes.stderrPipe.fileHandleForWriting.close()
		let cleanupGroup = DispatchGroup()
		Self.enqueuePipeDrain(
			stdoutCollector: pipes.stdoutCollector,
			stderrCollector: pipes.stderrCollector,
			group: cleanupGroup,
			queue: DispatchQueue.global(qos: .utility)
		)
		await Self.wait(group: cleanupGroup, on: DispatchQueue.global(qos: .userInitiated))
		Darwin.close(reqFD)
	}

	private func awaitTermination(
		process: Process,
		isRunning: OSAllocatedUnfairLock<Bool>,
		controlLock: OSAllocatedUnfairLock<ControlState>,
		terminationState: OSAllocatedUnfairLock<TerminationState>
	) async -> Int32 {
		await withTaskCancellationHandler {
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
	}

	private func finishIO(reqFD: Int32, pipes: ProcessPipes, completionGroup: DispatchGroup) async -> String {
		let drainQueue = DispatchQueue.global(qos: .utility)
		let ioQueue = DispatchQueue.global(qos: .userInitiated)
		let stderrResult = OSAllocatedUnfairLock(initialState: "")

		completionGroup.enter()
		ioQueue.async {
			_ = Self.writeAll(fd: reqFD, bytes: Array("DONE\n".utf8))
			completionGroup.leave()
		}
		Self.enqueuePipeDrain(
			stdoutCollector: pipes.stdoutCollector,
			stderrCollector: pipes.stderrCollector,
			group: completionGroup,
			queue: drainQueue,
			stderrResult: stderrResult
		)
		await Self.wait(group: completionGroup, on: ioQueue)
		return stderrResult.withLock { $0 }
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
			// Lossy on purpose: stderr is only shown to the user, so never drop it over a stray byte.
			// swiftlint:disable:next optional_data_string_conversion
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

	internal static func runFifoStep(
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
						!controlLock.withLock({ $0.cancelled })
					else {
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
							stillRunning: { isRunning.withLock { $0 } },
							completion: {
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
							})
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
}
