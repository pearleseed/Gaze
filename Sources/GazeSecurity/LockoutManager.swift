import Darwin
import Foundation
import GazeCore
import Observation
import os

/// Disables face unlock after too many consecutive failures.
///
/// Face matching is a similarity threshold, not a secret, so an attacker who can keep
/// presenting faces gets unlimited attempts at finding one that scores above the line.
/// Capping attempts is what turns "close enough eventually works" into "you get six
/// tries, then type your password" — the same reason iOS locks Gaze out.
///
/// State lives in the Secure Enclave-backed vault rather than a preference file, so it
/// cannot be reset by deleting a plist, and a tampered record fails closed.
@Observable
@MainActor
package final class LockoutManager {

	/// Matches iOS: five retries after the first failure, then it stops asking.
	package static let maxAttempts = 6

	private static let account = "lockout-state"
	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Lockout")

	package struct State: Codable, Equatable, Sendable {
		package var consecutiveFailures: Int = 0
		/// Set when the vault record could not be read; only a password clears it.
		package var forcedLockout: Bool = false

		package init(consecutiveFailures: Int = 0, forcedLockout: Bool = false) {
			self.consecutiveFailures = consecutiveFailures
			self.forcedLockout = forcedLockout
		}
	}

	private var state = State()
	private var storageFailed = false
	private let usesSharedStore: Bool
	private let loadState: () throws -> State?
	private let saveState: (State) throws -> Void

	/// True when face unlock is refused until the user types their password.
	package var isLockedOut: Bool {
		state.forcedLockout || state.consecutiveFailures >= Self.maxAttempts
	}

	package var attemptsRemaining: Int {
		isLockedOut ? 0 : max(0, Self.maxAttempts - state.consecutiveFailures)
	}

	/// Failures so far toward lockout. Diagnostics only.
	package var consecutiveFailures: Int { state.consecutiveFailures }

	package init(load: (() throws -> State?)? = nil, save: ((State) throws -> Void)? = nil) {
		usesSharedStore = load == nil && save == nil
		loadState = load ?? { try SecureVault.load(State.self, from: Self.account) }
		saveState = save ?? { try SecureVault.store($0, as: Self.account) }
		self.load()
	}

	private func load() {
		guard !storageFailed else { return }
		do {
			let snapshot = try loadState() ?? State()
			guard (0...Self.maxAttempts).contains(snapshot.consecutiveFailures) else {
				storageFailed = true
				state = State(consecutiveFailures: Self.maxAttempts, forcedLockout: true)
				return
			}
			if state != snapshot { state = snapshot }
		} catch {
			// A record exists but will not authenticate. Something edited it, so assume
			// the worst and require a password.
			Self.logger.error("Lockout record failed to open; failing closed. \(error)")
			storageFailed = true
			state = State(consecutiveFailures: Self.maxAttempts, forcedLockout: true)
		}
	}

	private func persist() {
		do {
			try saveState(state)
			guard try loadState() == state else {
				storageFailed = true
				state.forcedLockout = true
				return
			}
		} catch {
			// If we cannot record a failure we must not keep granting attempts.
			Self.logger.error("Could not persist lockout state; failing closed. \(error)")
			storageFailed = true
			state.forcedLockout = true
		}
	}

	// Serialize the short Keychain read/modify/write across the app and native hosts.
	private func withWriteLock(_ transaction: () -> Void) {
		guard usesSharedStore else {
			transaction()
			return
		}
		let path = FileManager.default.temporaryDirectory.appendingPathComponent(
			"com.pearleseed.Gaze.lockout-state.lock"
		).path
		let descriptor = open(path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, S_IRUSR | S_IWUSR)
		if descriptor >= 0 {
			defer { close(descriptor) }
			if flock(descriptor, LOCK_EX) == 0 {
				transaction()
				return
			}
		}
		storageFailed = true
		state.forcedLockout = true
	}

	/// The camera frame loop must stay in memory.
	package func mayAttempt() -> Bool { !isLockedOut }

	/// Reload shared state only at attempt boundaries.
	package func refreshAndMayAttempt() -> Bool {
		load()
		return mayAttempt()
	}

	/// Records a rejected face. Persists before returning, so yanking power mid-attack
	/// does not roll the counter back.
	package func recordFailure() {
		withWriteLock {
			guard refreshAndMayAttempt() else { return }
			state.consecutiveFailures += 1
			persist()
		}
		Self.logger.notice(
			"Face rejected. consecutiveFailures=\(self.state.consecutiveFailures) \(self.attemptsRemaining) attempt(s) before lockout."
		)
	}

	/// Records a match. Only ever called after a successful unlock.
	package func recordSuccess() {
		guard state.consecutiveFailures > 0, !isLockedOut else { return }
		withWriteLock {
			guard refreshAndMayAttempt(), state.consecutiveFailures > 0 else { return }
			state = State()
			persist()
		}
	}

	/// Clears the lockout. The caller must have verified the account password first —
	/// this is the only path out, and it is what makes the cap meaningful.
	package func clearAfterPasswordAuth() {
		withWriteLock {
			storageFailed = false
			state = State()
			persist()
		}
		if !isLockedOut { Self.logger.notice("Lockout cleared after password authentication.") }
	}
}
