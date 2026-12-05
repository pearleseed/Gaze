import Darwin
import Foundation
import GazeSecurity
import Testing
import os

@Suite("Sudo PAM Install & Uninstall Scripts")
struct SudoInstallScriptTests {
	private func runShell(_ shellScript: String) throws -> Int {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: "/bin/sh")
		process.arguments = ["-c", shellScript]
		process.standardInput = FileHandle.nullDevice
		process.standardOutput = Pipe()
		process.standardError = Pipe()
		try process.run()
		process.waitUntilExit()
		return Int(process.terminationStatus)
	}

	@Test func installUninstallRollbackAndRoutesThroughGaze() throws {
		let fm = FileManager.default
		let root = fm.temporaryDirectory.appendingPathComponent("Gaze sudo 'test' \(UUID().uuidString)").path
		defer { try? fm.removeItem(atPath: root) }

		let pamDir = root + "/etc/pam.d"
		try fm.createDirectory(atPath: pamDir, withIntermediateDirectories: true)
		let source = root + "/Gaze copy.app/Contents/Resources/pam_gaze.so"
		try fm.createDirectory(
			atPath: (source as NSString).deletingLastPathComponent,
			withIntermediateDirectories: true
		)
		try Data("module".utf8).write(to: URL(fileURLWithPath: source))

		var paths = SudoInstallScript.Paths()
		paths.moduleFolder = root + "/Library/Security/Gaze"
		paths.sudoLocalPath = pamDir + "/sudo_local"
		paths.sudoLocalTemplate = pamDir + "/sudo_local.template"
		paths.setRootOwner = false

		let otherRules = "auth       sufficient     pam_tid.so\n# Keep this comment about pam_gaze.so\n"
		let existing =
			"# Added by Gaze. Remove this line.\nauth       sufficient     /usr/local/lib/pam/pam_gaze.so\n"
			+ otherRules
		try existing.write(toFile: paths.sudoLocalPath, atomically: true, encoding: .utf8)
		try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: paths.sudoLocalPath)

		let requirement =
			#"identifier "com.pearleseed.Gaze" and anchor apple generic and certificate leaf[subject.CN] = "Apple Development: a@b.c (Y6LG3Q6HV4)" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */"#

		// Model macOS denying temporary PAM policy creation.
		try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: pamDir)
		defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pamDir) }
		#expect(
			try runShell(
				SudoInstallScript.install(source: source, requirement: requirement, paths: paths)
			) == SudoInstallScript.pamWriteDenied
		)
		#expect(!fm.fileExists(atPath: paths.moduleFolder))
		#expect(try String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8) == existing)
		try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pamDir)

		// Install over legacy rule while preserving unrelated rules & comments.
		#expect(
			try runShell(
				SudoInstallScript.install(source: source, requirement: requirement, paths: paths)
			) == 0
		)
		let local = try String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8)
		#expect(SudoInstallScript.routesThroughGaze(local))
		#expect(local.hasPrefix(SudoInstallScript.authLine + "\n"))
		#expect(local == SudoInstallScript.authLine + "\n" + otherRules)
		#expect(try String(contentsOfFile: paths.requirementPath, encoding: .utf8) == requirement + "\n")
		#expect(fm.contentsEqual(atPath: source, andPath: paths.modulePath))

		// Terminal fallback command runs the same script cleanly.
		let sudoPrefix = "/usr/bin/sudo -k "
		let terminal = SudoInstallScript.terminalCommand(
			SudoInstallScript.install(source: source, requirement: requirement, paths: paths)
		)
		#expect(terminal.hasPrefix(sudoPrefix))
		#expect(try runShell(String(terminal.dropFirst(sudoPrefix.count))) == 0)
		#expect(try String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8) == local)

		// Deny final policy replacement via UF_IMMUTABLE and verify module & requirement rollback.
		#expect(chflags(paths.sudoLocalPath, UInt32(UF_IMMUTABLE)) == 0)
		defer { _ = chflags(paths.sudoLocalPath, 0) }
		#expect(
			try runShell(
				SudoInstallScript.install(source: source, requirement: "replacement", paths: paths)
			) == SudoInstallScript.pamWriteDenied
		)
		#expect(try String(contentsOfFile: paths.requirementPath, encoding: .utf8) == requirement + "\n")
		#expect(chflags(paths.sudoLocalPath, 0) == 0)

		// Uninstall preserves unrelated rules and removes module and requirement.
		#expect(try runShell(SudoInstallScript.uninstall(paths: paths)) == 0)
		let after = try String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8)
		#expect(after == otherRules)
		#expect(!fm.fileExists(atPath: paths.modulePath) && !fm.fileExists(atPath: paths.requirementPath))

		// First install from sudo_local.template keeps template rules.
		try fm.removeItem(atPath: paths.sudoLocalPath)
		try otherRules.write(toFile: paths.sudoLocalTemplate, atomically: true, encoding: .utf8)
		#expect(
			try runShell(
				SudoInstallScript.install(source: source, requirement: requirement, paths: paths)
			) == 0
		)
		#expect(
			try String(contentsOfFile: paths.sudoLocalPath, encoding: .utf8)
				== SudoInstallScript.authLine + "\n" + otherRules
		)

		#expect(SudoInstallScript.routesThroughGaze("auth\tsufficient   /Library/Security/Gaze/pam_gaze.so\n"))
		#expect(SudoInstallScript.routesThroughGaze(existing, modulePath: SudoInstallScript.legacyModulePath))
		#expect(!SudoInstallScript.routesThroughGaze("#auth sufficient /Library/Security/Gaze/pam_gaze.so\n"))
	}

	@Test @MainActor func privilegedRunnerAskpassRetryCancelAndErrorMapping() async throws {
		let fm = FileManager.default
		let dir = fm.temporaryDirectory.appendingPathComponent("Gaze-askpass-test-\(UUID().uuidString)")
		try fm.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? fm.removeItem(at: dir) }

		let captured = dir.appendingPathComponent("captured.txt").path
		let trickyPassword = #"  p@$$w\rd "'$HOME`id`*?; "# + "\t✓  "

		// 1. Askpass retries once on wrong password and transfers special characters verbatim.
		var attempts: [Int] = []
		let retryScript = """
			first=$("$SUDO_ASKPASS") || exit 1
			[ "$first" = "wrong" ] || exit 2
			second=$("$SUDO_ASKPASS") || exit 1
			printf '%s' "$second" > '\(captured)'
			"""
		try await SudoApproval.runPrivileged(
			"echo ok",
			executableURL: URL(fileURLWithPath: "/bin/sh"),
			arguments: ["-c", retryScript],
			promptPassword: { attempt in
				attempts.append(attempt)
				return attempt == 1 ? "wrong" : trickyPassword
			}
		)
		#expect(attempts == [1, 2])
		#expect(try String(contentsOfFile: captured, encoding: .utf8) == trickyPassword)

		// 2. Auth succeeding without calling SUDO_ASKPASS (models pam_tid.so Touch ID) never prompts or deadlocks.
		var touchIDPrompts = 0
		try await SudoApproval.runPrivileged(
			"echo ok",
			executableURL: URL(fileURLWithPath: "/bin/sh"),
			arguments: ["-c", "exit 0"],
			promptPassword: { _ in
				touchIDPrompts += 1
				return "unused"
			}
		)
		#expect(touchIDPrompts == 0)

		// 3. Cancelling the password prompt maps to SudoApprovalError.cancelled.
		do {
			try await SudoApproval.runPrivileged(
				"echo ok",
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: [
					"-c", #""$SUDO_ASKPASS" >/dev/null || { echo "sudo: no password was provided" >&2; exit 1; }"#,
				],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.cancelled")
		} catch SudoApprovalError.cancelled {
			// expected
		}

		// 4. Exit code 77 maps to pamWriteDenied with a copyable Terminal fallback command.
		let sampleScript = "echo install"
		do {
			try await SudoApproval.runPrivileged(
				sampleScript,
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", "exit \(SudoInstallScript.pamWriteDenied)"],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.pamWriteDenied")
		} catch SudoApprovalError.pamWriteDenied(let command) {
			#expect(command == SudoInstallScript.terminalCommand(sampleScript))
		}

		// 5. Sudo auth failure and missing sudoers privileges map to clear user errors.
		do {
			try await SudoApproval.runPrivileged(
				sampleScript,
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", "echo 'sudo: 3 incorrect password attempts' >&2; exit 1"],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.authenticationFailed")
		} catch SudoApprovalError.authenticationFailed {
			// expected
		}

		do {
			try await SudoApproval.runPrivileged(
				sampleScript,
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", "echo 'alice is not in the sudoers file.' >&2; exit 1"],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.notInSudoers")
		} catch SudoApprovalError.notInSudoers {
			// expected
		}
	}

	@Test func privilegedRunnerDoesNotStarveCooperativeThreadPoolUnderConcurrency() async throws {
		let fm = FileManager.default
		let dir = fm.temporaryDirectory.appendingPathComponent("Gaze-askpass-concurrent-test-\(UUID().uuidString)")
		try fm.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? fm.removeItem(at: dir) }

		let timeoutError = SudoApprovalError.scriptFailed("Timed out waiting for concurrent askpass runs.")
		try await withThrowingTaskGroup(of: Void.self) { outer in
			outer.addTask {
				try await withThrowingTaskGroup(of: Void.self) { group in
					for idx in 0..<6 {
						group.addTask {
							let captured = dir.appendingPathComponent("captured-\(idx).txt").path
							let script = """
								pw=$("$SUDO_ASKPASS") || exit 1
								[ "$pw" = "ok-pass-\(idx)" ] || exit 2
								printf 'stdout-%d\\n' \(idx)
								printf '%s' "$pw" > '\(captured)'
								"""
							try await SudoApproval.runPrivileged(
								"echo ok",
								executableURL: URL(fileURLWithPath: "/bin/sh"),
								arguments: ["-c", script],
								promptPassword: { _ in
									try? await Task.sleep(for: .milliseconds(10))
									return "ok-pass-\(idx)"
								}
							)
							#expect(try String(contentsOfFile: captured, encoding: .utf8) == "ok-pass-\(idx)")
						}
					}
					try await group.waitForAll()
				}
			}
			outer.addTask {
				try await Task.sleep(for: .seconds(5))
				throw timeoutError
			}
			try await outer.next()
			outer.cancelAll()
		}
	}

	@Test func privilegedRunnerDrainsLargePipesAndCleansUpOnLaunchErrorOrCancellation() async throws {
		// 1. Over-64KB stdout does not stall while stderr tail bytes are preserved on exit.
		let pipeScript = """
			python3 -c 'import sys; sys.stdout.write("x" * 131072); sys.stdout.flush()'
			printf 'stderr-prefix-and-tail-marker' >&2
			exit 3
			"""
		do {
			try await SudoApproval.runPrivileged(
				"echo ok",
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", pipeScript],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.scriptFailed")
		} catch SudoApprovalError.scriptFailed(let message) {
			#expect(message.contains("stderr-prefix-and-tail-marker"))
		}

		// 2. Failing process.run() cleans up pipes, FIFO, and continuations cleanly.
		let missingExecutable = URL(fileURLWithPath: "/nonexistent/gaze-sudo-missing-\(UUID().uuidString)")
		do {
			try await SudoApproval.runPrivileged(
				"echo ok",
				executableURL: missingExecutable,
				arguments: ["-A"],
				promptPassword: { _ in nil }
			)
			Issue.record("Expected SudoApprovalError.scriptFailed")
		} catch SudoApprovalError.scriptFailed {
			// expected
		}

		// 3. Cancelling a runPrivileged Task mid-askpass terminates promptly without hanging.
		let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
		let task = Task {
			try await SudoApproval.runPrivileged(
				"echo ok",
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", #""$SUDO_ASKPASS" >/dev/null || exit 1"#],
				promptPassword: { _ in
					startedContinuation.yield()
					startedContinuation.finish()
					try? await Task.sleep(for: .seconds(10))
					return nil
				}
			)
		}
		for await _ in startedStream { break }
		task.cancel()
		do {
			try await task.value
			Issue.record("Expected CancellationError")
		} catch is CancellationError {
			// expected
		}
	}

	nonisolated private static func awaitDispatchGroup(_ group: DispatchGroup, on queue: DispatchQueue) async {
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			group.notify(queue: queue) {
				continuation.resume()
			}
		}
	}

	nonisolated private static func makeFinishedCounter(
		_ counter: OSAllocatedUnfairLock<Int>,
		group: DispatchGroup
	) -> @Sendable (Bool) -> Void {
		{ _ in
			counter.withLock { $0 += 1 }
			group.leave()
		}
	}

	@Test @MainActor func privilegedRunnerSkipsZombieAskpassPromptWhenChildExits() async throws {
		// 1. If the child is no longer running when "ask\n" is read on the FIFO queue,
		// promptPassword never runs and completionGroup still leaves exactly once.
		do {
			var pipeFDs: [Int32] = [-1, -1]
			#expect(Darwin.pipe(&pipeFDs) == 0)
			let readFD = pipeFDs[0]
			let writeFD = pipeFDs[1]
			defer {
				Darwin.close(readFD)
				Darwin.close(writeFD)
			}

			let queue = DispatchQueue(label: "com.pearleseed.gaze.askpass-stopped-before-read", qos: .userInitiated)
			let isRunning = OSAllocatedUnfairLock(initialState: false)
			let promptCount = OSAllocatedUnfairLock(initialState: 0)
			let finishedCount = OSAllocatedUnfairLock(initialState: 0)
			let group = DispatchGroup()
			group.enter()

			let bytes = Array("ask\n".utf8)
			bytes.withUnsafeBytes { buf in
				_ = Darwin.write(writeFD, buf.baseAddress, buf.count)
			}
			SudoApproval.runAskpassFifoStepForTesting(
				reqFD: readFD,
				resPath: "/nonexistent/res.fifo",
				queue: queue,
				isRunning: isRunning,
				promptPassword: { _ in
					promptCount.withLock { $0 += 1 }
					return "unused"
				},
				onFinished: Self.makeFinishedCounter(finishedCount, group: group)
			)
			await Self.awaitDispatchGroup(group, on: queue)
			#expect(promptCount.withLock { $0 } == 0)
			#expect(finishedCount.withLock { $0 } == 1)
		}

		// 2. If "ask\n" arrives while running, then the child exits before the @MainActor
		// prompt task executes, promptPassword is skipped and completionGroup leaves once on queue.
		do {
			var pipeFDs: [Int32] = [-1, -1]
			#expect(Darwin.pipe(&pipeFDs) == 0)
			let readFD = pipeFDs[0]
			let writeFD = pipeFDs[1]
			defer {
				Darwin.close(readFD)
				Darwin.close(writeFD)
			}

			let queue = DispatchQueue(label: "com.pearleseed.gaze.askpass-exits-before-mainactor", qos: .userInitiated)
			let isRunning = OSAllocatedUnfairLock(initialState: true)
			let promptCount = OSAllocatedUnfairLock(initialState: 0)
			let finishedCount = OSAllocatedUnfairLock(initialState: 0)
			let group = DispatchGroup()
			group.enter()

			let bytes = Array("ask\n".utf8)
			bytes.withUnsafeBytes { buf in
				_ = Darwin.write(writeFD, buf.baseAddress, buf.count)
			}
			SudoApproval.runAskpassFifoStepForTesting(
				reqFD: readFD,
				resPath: "/nonexistent/res.fifo",
				queue: queue,
				isRunning: isRunning,
				promptPassword: { _ in
					promptCount.withLock { $0 += 1 }
					return "unused"
				},
				onFinished: Self.makeFinishedCounter(finishedCount, group: group)
			)
			// Barrier ensures runFifoStep read "ask\n" and enqueued the @MainActor Task while
			// MainActor is still executing this frame; flipping isRunning = false simulates
			// process exit occurring before the @MainActor Task runs.
			queue.sync {}
			isRunning.withLock { $0 = false }

			await Self.awaitDispatchGroup(group, on: queue)
			#expect(promptCount.withLock { $0 } == 0)
			#expect(finishedCount.withLock { $0 } == 1)
		}

		// 3. Repeated real child exits right after writing "ask\n" to req.fifo never hang or fail cleanup.
		let exitRaceScript = #"""
			req=$(sed -n "s/.*> '\([^']*\)'.*/\1/p" "$SUDO_ASKPASS" | head -n1)
			[ -n "$req" ] && printf 'ask\n' > "$req"
			exit 0
			"""#
		for _ in 0..<10 {
			try await SudoApproval.runPrivileged(
				"echo ok",
				executableURL: URL(fileURLWithPath: "/bin/sh"),
				arguments: ["-c", exitRaceScript],
				promptPassword: { _ in nil }
			)
		}
	}
}
