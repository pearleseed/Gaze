import AppKit
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import IOKit
import IOKit.pwr_mgt
import Observation
import os

/// Watches for the screen locking and drives a face unlock attempt.
///
/// This is the trigger the keystroke backend needs. The authorization-plugin path gets
/// invoked by macOS itself, but password replay has no such hook — the app has to notice
/// the lock screen appear, look for a face, and type the password. Nothing else calls it.
///
/// Deliberately does nothing until the screen is actually locked. Running the camera
/// speculatively would burn battery and light the recording indicator for no reason.
@Observable
@MainActor
package final class LockWatcher {

	internal static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "LockWatcher")
	internal static let renderTimingLogger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "RenderTiming")

	internal let store: FaceEnrollmentStore
	internal let lockout: LockoutManager
	internal let attemptLog: UnlockAttemptLog

	internal var attempt: Task<Void, Never>?
	internal var attemptID: UUID?
	internal var diagnosticID: UUID?
	/// Whether this lock produced a recognised face and a submitted password.
	///
	/// The unlock animation must only play when *we* did it. The screen unlocking is not by
	/// itself evidence of that — Touch ID, a typed password and a paired Watch all raise the
	/// same notification, and playing "Gaze opened this" over someone else's unlock is a
	/// claim the app has no basis for.
	internal var didSubmitPassword = false
	internal var submissionID: UUID?
	internal static var submissionBudget = LockScreenSubmissionBudget()
	internal static var manualInputObserved = false
	/// When the last wake trigger was honoured, so `didWake` + `screensDidWake` count as one.
	internal var lastWakeTrigger: ContinuousClock.Instant?
	/// Block-observer tokens, so `stop()` can actually unregister them.
	internal var observers: [NSObjectProtocol] = []
	package private(set) var isWatching = false
	package internal(set) var isLocked = false
	/// Whether the screen saver is currently running. While it covers the screen,
	/// scanning would light the camera with no panel visible.
	internal var screenSaverRunning = false
	internal var screenSaverStartedAt: ContinuousClock.Instant?
	/// Whether the MacBook lid was closed when entering sleep, so only a true
	/// closed→open lid transition uses `lidOpenSettle`.
	internal var clamshellClosedAtSleep = false
	/// Timestamp of the last sleep/display-sleep notification, used by `wakeProbe` to
	/// wait briefly for `CGSSessionScreenIsLocked` or external displays to settle on wake.
	internal var lastSleepAt: ContinuousClock.Instant?
	/// When a look last had to turn the dark-room light on.
	internal static var lightNeededAt: Date?
	/// Listens for Space on the lock screen so it retries the scan. Started with the
	/// lock, stopped with the unlock; never runs otherwise.
	internal let spaceMonitor = SpaceKeyMonitor()

	package var onSpaceMonitorStopForTesting: (() -> Void)? {
		get { spaceMonitor.onStopForTesting }
		set { spaceMonitor.onStopForTesting = newValue }
	}
	/// Set once Gaze has explained why it isn't looking on this lock, so the reason
	/// shows once rather than on every wake and Space press.
	internal var explainedStandDown = false
	/// Every Space the monitor has reported. The scan forgives exactly this many key
	/// presses, so pressing Space repeatedly never reads as typing a password.
	internal var spacePresses = 0

	internal let capsule = NotchCapsuleController()
	/// Checks the window server while the Mac is locked, in case the unlock notification
	/// never arrives or arrives before the session stops reporting locked.
	internal var unlockWatchdog: Task<Void, Never>?
	/// After a scan ends with the Mac still locked, waits for the pointer to move and
	/// looks again, so trying once more does not mean closing the lid.
	internal var pointerRetry: Task<Void, Never>?
	/// Bounded re-check after a wake notification when displays or lock state are still
	/// transitioning (common when waking from Apple → Sleep or with external monitors).
	internal var wakeProbe: Task<Void, Never>?
	/// Cancellable retry for `screenUnlocked()` when `AutofillConsoleSession` lags behind
	/// `com.apple.screenIsUnlocked`.
	internal var unlockRetryTask: Task<Void, Never>?
	/// Cancellable grace check after password submission.
	internal var submissionCheckTask: Task<Void, Never>?
	/// Set by the attempt when the camera never started or stopped sending frames, the
	/// one failure worth an automatic second try.
	internal var cameraFailed = false
	/// The most recent matched print this lock, learned only after the Mac confirms
	/// the unlock was ours. A match alone is not a confirmed Gaze unlock, and learning
	/// from anything less would let a near-miss write itself into the vault.
	internal var pendingLearnedPrint: (print: Faceprint, faceID: UUID)?
	/// When the current attempt began, for unlock timing and durations.
	internal var attemptStartedAt: ContinuousClock.Instant?
	internal var cameraRunningAt: ContinuousClock.Instant?
	internal var firstFrameAt: ContinuousClock.Instant?
	internal var firstMatchAt: ContinuousClock.Instant?
	internal var passwordSubmittedAt: ContinuousClock.Instant?
	/// When the movement prompt was shown, for unlock timing bookkeeping.
	internal var movementPresentedAt: ContinuousClock.Instant?
	/// Seconds from the movement prompt appearing to it being completed.
	internal var movementDuration: TimeInterval?
	/// The prompt text shown for the movement challenge.
	internal var movementPrompt: String?
	/// The Follow-the-light per-pass scores at completion, for the attempts log.
	internal var movementLookPasses: [String]?
	/// The last face frame seen this lock, kept for the attempts log only.
	internal var lastFacePixelBuffer: CVPixelBuffer?
	/// Whether this lock already filed an ended-without-Gaze attempt. One
	/// per lock: retries must not each file one.
	internal var closedAttemptLogged = false

	/// How long the opened padlock stays before the panel goes home.
	///
	internal static let wakeSettle = LockWakePolicy.wakeSettle

	package init(
		store: FaceEnrollmentStore,
		lockout: LockoutManager,
		attemptLog: UnlockAttemptLog? = nil
	) {
		self.store = store
		self.lockout = lockout
		self.attemptLog = attemptLog ?? .shared
		// Main thread only: the monitor's callback runs on the main run loop.
		spaceMonitor.onSpaceKeyDown = { [weak self] in
			MainActor.assumeIsolated { self?.handleSpaceKey() }
		}
	}

	package func start() {
		guard !isWatching else { return }
		if AutofillConsoleSession.current() != nil {
			Self.submissionBudget.resetAfterVerifiedUnlock()
			Self.manualInputObserved = false
		}
		isWatching = true

		// Tokens are kept because these are block observers.
		//
		// `removeObserver(self)` was never removing them: the block API registers an
		// opaque token as the observer, not `self`, so `stop()` left both observers live
		// and a later `start()` added a second pair. Two observers means `screenLocked()`
		// runs twice, and the second run cancels the attempt the first one started.
		let centre = DistributedNotificationCenter.default()
		observers.append(
			centre.addObserver(
				forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.screenLocked() }
			})
		observers.append(
			centre.addObserver(
				forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.screenUnlocked() }
			})

		// Wake is a workspace notification, not a distributed one, so it needs its own
		// centre. Both are observed: `didWake` is the machine, `screensDidWake` is the
		// displays, and which arrives first depends on how the Mac was woken — a lid, a
		// key press, or a Bluetooth mouse are not the same sequence.
		let workspace = NSWorkspace.shared.notificationCenter
		observers.append(
			workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
				[weak self] _ in
				MainActor.assumeIsolated { self?.wokeUp(source: "didWake") }
			})
		observers.append(
			workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
				[weak self] _ in
				MainActor.assumeIsolated { self?.wokeUp(source: "screensDidWake") }
			})
		observers.append(
			workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) {
				[weak self] _ in
				MainActor.assumeIsolated { self?.wokeUp(source: "sessionActive") }
			})
		observers.append(
			workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
				[weak self] _ in
				MainActor.assumeIsolated { self?.systemWillSleep() }
			})
		observers.append(
			workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) {
				[weak self] _ in
				MainActor.assumeIsolated { self?.displaysSlept() }
			})
		// External monitors often finish waking and reconfiguring seconds after `didWake`
		// / `screensDidWake`. Re-check wake state when screen topology changes.
		observers.append(
			NotificationCenter.default.addObserver(
				forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.screenParametersChanged() }
			})

		// The screen saver covers everything, so a lock reported while it runs must
		// not start a scan. Dismissing it starts one only if a password is required.
		observers.append(
			centre.addObserver(
				forName: .init("com.apple.screensaver.didstart"), object: nil, queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.screenSaverStarted() }
			})
		observers.append(
			centre.addObserver(
				forName: .init("com.apple.screensaver.didstop"), object: nil, queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.screenSaverStopped() }
			})

		// If Gaze starts (or restarts its watcher) while already locked, synchronize state
		// so Space/pointer retry and the unlock watchdog are live.
		if Self.screenIsLocked() {
			isLocked = true
			spaceMonitor.start()
			if !Self.displaysAreAsleep() {
				startUnlockWatchdog()
				watchPointerForRetry()
			}
		}

		Self.logger.notice("Watching for screen lock and wake.")
	}

	package func stop() {
		if let diagnosticID { LockScanDiagnostics.shared.cancel(for: diagnosticID) }
		submissionID = nil
		didSubmitPassword = false
		resetAttemptTiming()
		lastFacePixelBuffer = nil
		closedAttemptLogged = false
		attempt?.cancel()
		attempt = nil
		attemptID = nil
		unlockWatchdog?.cancel()
		unlockWatchdog = nil
		pointerRetry?.cancel()
		pointerRetry = nil
		wakeProbe?.cancel()
		wakeProbe = nil
		unlockRetryTask?.cancel()
		unlockRetryTask = nil
		submissionCheckTask?.cancel()
		submissionCheckTask = nil
		capsule.hide()
		LockScreenLight.shared.hide()
		isWatching = false
		isLocked = false
		lastWakeTrigger = nil
		lastSleepAt = nil
		clamshellClosedAtSleep = false
		screenSaverRunning = false
		screenSaverStartedAt = nil
		spaceMonitor.stop()
		for token in observers {
			DistributedNotificationCenter.default().removeObserver(token)
			NSWorkspace.shared.notificationCenter.removeObserver(token)
			NotificationCenter.default.removeObserver(token)
		}
		observers.removeAll()
	}
}
