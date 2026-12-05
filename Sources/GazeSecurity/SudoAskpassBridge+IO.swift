import Darwin
import Foundation
import os

extension SudoAskpassBridge {
	internal struct TerminationState: Sendable {
		var status: Int32?
		var continuation: CheckedContinuation<Int32, Never>?
	}

	internal struct ControlState: Sendable {
		var started = false
		var terminated = false
		var cancelled = false
		var activePromptTask: Task<Void, Never>?
	}

	internal final class PipeCollector: Sendable {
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

	internal struct ProcessPipes {
		let stdoutPipe: Pipe
		let stderrPipe: Pipe
		let stdoutCollector: PipeCollector
		let stderrCollector: PipeCollector
	}

	internal static func readLine(fd: Int32) -> String? {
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

	internal static func sendResponse(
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

	internal static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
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
