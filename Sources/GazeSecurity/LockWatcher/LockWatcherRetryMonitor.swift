import AVFoundation
import AppKit
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

/// Adaptive polling schedule for `LockWatcher.startUnlockWatchdog()`.
package struct UnlockWatchdogSchedule: Sendable {
	package static func nextSleep(elapsedLocked: Duration, unlockedStreak: Int) -> (
		interval: Duration, tolerance: Duration
	) {
		if unlockedStreak > 0 {
			return (.seconds(1), .milliseconds(100))
		}
		if elapsedLocked <= .seconds(10) {
			return (.seconds(1), .milliseconds(200))
		}
		return (.seconds(3), .seconds(1))
	}
}

extension LockWatcher {

	/// How long to wait for the Mac to actually unlock before giving up on it.
	private static let unlockGracePeriod: TimeInterval = 3.0

	/// Everything both triggers do. Shared so the two cannot drift apart.
	///
	/// - Parameter settle: how long to wait before opening the camera. Zero when the
	///   screen locks in front of us, because the hardware is already awake; a beat after
	///   a wake, because it is not — asking too early returns a camera that reports
	///   running and delivers black frames for the first second.
	internal func beginAttempt(trigger: String, settle: Duration = .zero) {
		guard preflightAttemptSetup(trigger: trigger) else { return }
		Self.logger.notice("\(trigger, privacy: .public) — looking for a face.")
		pointerRetry?.cancel()
		pointerRetry = nil

		// The wake event has already been accepted. Keep both input counters from
		// before settling, so neither a wake delay nor a retry absorbs password input.
		let inputBaseline = LockAttemptInputMonitor.Baseline(
			snapshot: .current(), spacePresses: spacePresses, otherKeyDowns: spaceMonitor.otherKeyDowns)
		didSubmitPassword = false
		pendingLearnedPrint = nil
		capsule.show(phase: .preparingCamera)
		startUnlockWatchdog()

		let identifier = UUID()
		attemptID = identifier
		diagnosticID = identifier
		resetAttemptTiming()
		let startedAt = ContinuousClock.now
		attemptStartedAt = startedAt
		cameraFailed = false
		LockScanDiagnostics.shared.begin(identifier)
		attempt = Task { [self] in
			await runAttemptLifecycle(
				trigger: trigger,
				settle: settle,
				identifier: identifier,
				inputBaseline: inputBaseline,
				startedAt: startedAt
			)
		}
	}

	private func preflightAttemptSetup(trigger: String) -> Bool {
		// Reconcile screen-saver state in case didstart/didstop was missed across Sleep.
		reconcileScreenSaverState()
		guard !screenSaverRunning else {
			Self.logger.notice(
				"\(trigger, privacy: .public) with the screen saver running; not scanning until it's dismissed.")
			return false
		}
		guard
			UnlockExecutionPolicy.current.permitsScanning(
				passwordReplayEnabled: PasswordReplaySafety.isEnabled,
				keystrokeSelected: Preferences.shared.unlockBackend == .keystroke)
		else { return false }
		guard submissionID == nil, Self.submissionBudget.maySubmit, !Self.manualInputObserved else {
			Self.logger.notice(
				"\(trigger, privacy: .public) ignored: submitting=\(self.submissionID != nil) budget=\(Self.submissionBudget.maySubmit) typed=\(Self.manualInputObserved)"
			)
			// Stood down only because of typing or a click: keep the notch live, so
			// moving the pointer into it can still ask for another look.
			if submissionID == nil, Self.submissionBudget.maySubmit, isLocked, attempt == nil {
				watchPointerForRetry()
			}
			return false
		}
		guard attempt == nil, store.isEnrolled else { return false }
		guard Preferences.shared.unlockBackend != .keystroke || !PasswordVault.isStale else {
			Self.logger.notice("\(trigger, privacy: .public) with an out-of-date saved password; not looking.")
			explainStandDown("Your Mac password changed. Update it in Gaze.")
			return false
		}
		// Paused means paused: no camera, no panel, no indicator light. Checked here
		// rather than inside the attempt so a pause costs nothing at all — the point of
		// the switch is that Gaze is not looking, and a green camera light that turns
		// itself off again would say otherwise.
		guard !Preferences.shared.isPaused else {
			Self.logger.notice("\(trigger, privacy: .public) while paused; not looking.")
			explainStandDown("Gaze is paused.")
			return false
		}
		guard lockout.refreshAndMayAttempt() else {
			Self.logger.notice("\(trigger, privacy: .public) while locked out; not looking.")
			explainStandDown("Too many tries. Unlock with your password.")
			return false
		}
		if UnlockExecutionPolicy.current == .scanOnly {
			Self.logger.notice("Scan-only diagnostic started. No credential will be read or typed.")
		}
		return true
	}

	private func runAttemptLifecycle(
		trigger: String,
		settle: Duration,
		identifier: UUID,
		inputBaseline: LockAttemptInputMonitor.Baseline,
		startedAt: ContinuousClock.Instant
	) async {
		let startupDeadline = startedAt.advanced(by: LockWakePolicy.cameraStartupBudget)
		let startupWatchdog = scheduleStartupWatchdog(identifier: identifier, deadline: startupDeadline)
		defer {
			startupWatchdog.cancel()
			LockScanDiagnostics.shared.finishScanning(for: identifier)
			if attemptID == nil || attemptID == identifier { IrisLocator.forgetFrame() }
			if attemptID == identifier {
				attempt = nil
				attemptID = nil
				if isLocked, !screenSaverRunning, !Self.displaysAreAsleep(),
					!Task.isCancelled || cameraFailed
				{
					watchPointerForRetry()
				}
			}
		}
		guard await waitForLockIdleSettleIfNeeded(trigger: trigger) else { return }
		prewarmDarkRoomLightIfNeeded()

		// The camera starts now, alongside the settle, instead of after it. Starting a
		// session takes about as long as the settle itself, so running them one after
		// the other cost every lid-open unlock roughly half a second. The frames that
		// arrive during the settle are the dark ones it exists to skip, and the scan
		// loop only begins after it, so nothing looks at them.
		var early = startPrestartedCameraIfNeeded(settle: settle)
		defer {
			early?.started.cancel()
			early?.camera.stop()
		}
		if settle > .zero {
			do { try await Task.sleep(for: settle) } catch { return }
		}
		await runAttemptWithCameraRetries(
			inputBaseline: inputBaseline,
			identifier: identifier,
			startupDeadline: startupDeadline,
			early: &early
		)
	}

	private func scheduleStartupWatchdog(
		identifier: UUID,
		deadline startupDeadline: ContinuousClock.Instant
	) -> Task<Void, Never> {
		Task { [weak self] in
			do { try await ContinuousClock().sleep(until: startupDeadline) } catch { return }
			guard let self, self.attemptID == identifier, self.firstFrameAt == nil, !Task.isCancelled else {
				return
			}
			self.cameraFailed = true
			LockScanDiagnostics.shared.record(.firstFrameTimeout, for: identifier)
			Self.logger.error("Lock-screen camera exceeded the first-frame budget.")
			let expiredAttempt = self.attempt
			self.attempt = nil
			self.attemptID = nil
			expiredAttempt?.cancel()
			IrisLocator.forgetFrame()
			self.presentCameraFallback()
			if self.isLocked, !self.screenSaverRunning, !Self.displaysAreAsleep() {
				self.watchPointerForRetry()
			}
		}
	}

	private func waitForLockIdleSettleIfNeeded(trigger: String) async -> Bool {
		// A screen saver that asks for a password locks the session a moment before
		// it reports starting, so the lock alone raced it and the camera light came
		// on under the saver. Wait that moment out, with the camera still off.
		// Only an idle lock can be the screen saver's. A lock right after a key press or
		// click (Control-Command-Q, the menu, closing the lid) skips the wait, which was
		// adding 0.6 s before the panel opened on every manual lock.
		let idle = min(
			CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
			CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
			CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved))
		guard trigger == "Screen locked", idle > 5 else { return true }
		try? await Task.sleep(for: .milliseconds(300))
		if Self.screenSaverIsRunning() { screenSaverRunning = true }
		guard !Task.isCancelled, !screenSaverRunning else {
			if !Task.isCancelled { capsule.hide() }
			Self.logger.notice("Screen saver took over the lock; not scanning until it's dismissed.")
			return false
		}
		return true
	}

	private func prewarmDarkRoomLightIfNeeded() {
		// If the last look needed the light a few minutes ago, the room is still dark:
		// light it straight away instead of waiting a second and a half to find out.
		if Preferences.shared.screenGlowInDark, let neededAt = Self.lightNeededAt,
			Date().timeIntervalSince(neededAt) < 15 * 60, !LockScreenLight.shared.isShowing
		{
			LockScreenLight.shared.show()
		}
	}

	private func startPrestartedCameraIfNeeded(
		settle: Duration
	) -> (camera: CameraController, started: Task<Void, Never>)? {
		guard settle > .zero else { return nil }
		let allowExternal = Preferences.shared.allowExternalCamera
		let available = allowExternal ? CameraDevice.candidates(allowExternal: true).map(\.uniqueID) : []
		guard let pinned = store.unlockCamera(allowExternal: allowExternal, available: available)?.cameraID,
			!pinned.isEmpty
		else { return nil }
		let camera = CameraController(accessScope: .lockScreen)
		return (camera, Task { await camera.start(pinnedDeviceID: pinned) })
	}

	private func runAttemptWithCameraRetries(
		inputBaseline: LockAttemptInputMonitor.Baseline,
		identifier: UUID,
		startupDeadline: ContinuousClock.Instant,
		early: inout (camera: CameraController, started: Task<Void, Never>)?
	) async {
		// A restart shares the original first-frame deadline and input baseline.
		var failures = 0
		while !Task.isCancelled {
			cameraFailed = false
			await attemptUnlock(inputBaseline: inputBaseline, identifier: identifier, prestarted: early)
			early = nil
			failures += 1
			guard cameraFailed, !Task.isCancelled, isLocked, !Self.manualInputObserved,
				!Self.displaysAreAsleep(),
				let delay = LockWakePolicy.cameraRetryDelay(
					after: failures,
					startupDeadline: firstFrameAt == nil ? startupDeadline : nil, now: .now)
			else { break }
			Self.logger.notice("Camera failed (try \(failures)); restarting after a short settle.")
			do { try await Task.sleep(for: delay) } catch { return }
			guard isLocked, !Self.manualInputObserved, !Self.displaysAreAsleep() else { return }
			capsule.update(phase: .preparingCamera)
		}
		if !Task.isCancelled, cameraFailed {
			presentCameraFallback()
		} else if !Task.isCancelled, firstFrameAt == nil {
			capsule.hide(after: 2.5)
		}
	}

	private func presentCameraFallback() {
		guard isLocked, Self.screenIsLocked(), !Self.displaysAreAsleep(), !screenSaverRunning,
			!Self.manualInputObserved
		else { return }
		LockScreenLight.shared.hide()
		let message = spaceMonitor.isListening ? "Use password or press Space" : "Use your password"
		capsule.show(phase: .unavailable(message))
		capsule.hide(after: 4)
	}

	/// Shows why Gaze isn't scanning, briefly and once per lock.
	private func explainStandDown(_ message: String) {
		guard isLocked, !explainedStandDown, !Self.displaysAreAsleep() else { return }
		explainedStandDown = true
		capsule.show(phase: .unavailable(message))
		capsule.hide(after: 2.5)
	}

	/// Counts Space before checking for a retry so a running scan can recognise the key.
	internal func handleSpaceKey() {
		spacePresses += 1
		reconcileScreenSaverState()
		// Space is an explicit "look again", so it lifts the stand-down that earlier
		// typing or a click caused for this lock. A password with a space in it is
		// unaffected: Gaze clears the field before it types.
		if Self.manualInputObserved, attempt == nil {
			Self.manualInputObserved = false
			Self.logger.notice("Space pressed after manual input; looking again.")
		}
		guard isLocked, !Self.displaysAreAsleep(), !screenSaverRunning, attempt == nil else {
			Self.logger.notice(
				"Space ignored: locked=\(self.isLocked) asleep=\(Self.displaysAreAsleep()) saver=\(self.screenSaverRunning) scanning=\(self.attempt != nil)"
			)
			return
		}
		beginAttempt(trigger: "Space pressed on a locked screen")
	}

	/// Moving the mouse or trackpad after a scan has ended starts a new one.
	///
	/// Clicks and key presses still stop Gaze for this lock (see `LockScreenInputGuard`),
	/// and after them plain movement no longer counts. Moving the pointer *into* the notch
	/// does: like Space, it is a deliberate "look again", so it lifts that stand-down. That
	/// is the way back when the panel went away before you were in front of the camera.
	/// Only an entry counts, so a pointer left parked at the notch does not loop scans.
	internal func watchPointerForRetry() {
		pointerRetry?.cancel()
		let initialMoves = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
		let startedInNotch = NotchMetrics.pointerIsInHoverZone()
		pointerRetry = Task { [weak self] in
			var lastMoves = initialMoves
			var wasInNotch = startedInNotch
			var isMoving = false
			while !Task.isCancelled {
				let interval: Duration = isMoving ? .milliseconds(250) : .milliseconds(500)
				let tolerance: Duration = isMoving ? .milliseconds(50) : .milliseconds(100)
				do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
				guard let self, !Task.isCancelled, self.isLocked else { return }
				guard !Self.displaysAreAsleep() else {
					isMoving = false
					continue
				}
				let nowMoves = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
				let stationary = nowMoves == lastMoves
				lastMoves = nowMoves
				isMoving = !stationary
				let enteredNotch: Bool
				if stationary && !startedInNotch {
					enteredNotch = false
				} else {
					let inNotch = NotchMetrics.pointerIsInHoverZone()
					enteredNotch = inNotch && !wasInNotch
					wasInNotch = inNotch
				}
				let needsNotchEntry = Self.manualInputObserved || self.cameraFailed
				guard enteredNotch || (!needsNotchEntry && nowMoves != initialMoves) else { continue }
				guard !self.screenSaverRunning, self.attempt == nil else { continue }
				if needsNotchEntry {
					Self.manualInputObserved = false
					Self.logger.notice("Pointer entered the notch; looking again.")
				}
				self.pointerRetry = nil
				self.beginAttempt(
					trigger: enteredNotch
						? "Pointer entered the notch on a locked screen" : "Pointer moved on a locked screen")
				return
			}
		}
	}

	/// Two consecutive unlocked readings end the attempt as if the notification had come.
	internal func startUnlockWatchdog() {
		unlockWatchdog?.cancel()
		let startedAt = ContinuousClock.now
		unlockWatchdog = Task { [weak self] in
			var unlockedReadings = 0
			while !Task.isCancelled {
				let next = UnlockWatchdogSchedule.nextSleep(
					elapsedLocked: startedAt.duration(to: .now),
					unlockedStreak: unlockedReadings)
				do { try await Task.sleep(for: next.interval, tolerance: next.tolerance) } catch { return }
				guard let self, !Task.isCancelled, self.isLocked else { return }
				unlockedReadings = Self.screenIsLocked() ? 0 : unlockedReadings + 1
				if unlockedReadings >= 2 {
					Self.logger.notice("Screen is unlocked but no unlock notification was handled; tidying up.")
					self.screenUnlocked()
					return
				}
			}
		}
	}

	/// Unless nothing happens. A password can be refused, and a panel left showing a
	/// waiting state over a lock screen that never opened would insist something is
	/// still in flight. Withdraw it instead.
	internal func scheduleSubmissionConfirmationCheck(receiptID: UUID, identifier: UUID) {
		submissionCheckTask?.cancel()
		submissionCheckTask = Task { [weak self] in
			do { try await Task.sleep(for: .seconds(Self.unlockGracePeriod)) } catch { return }
			guard let self, !Task.isCancelled, self.isLocked, self.submissionID == receiptID else { return }
			self.submissionCheckTask = nil
			LockScanDiagnostics.shared.record(.submissionUnconfirmed, for: identifier)
			Self.logger.notice("Screen did not unlock after submitting; withdrawing.")
			self.submissionID = nil
			self.didSubmitPassword = false
			self.capsule.hide()
			// The face already passed, so the usual reason is a saved password that no
			// longer matches the account. Check once, off the main thread; if so, stop
			// typing it and don't count the face against the lockout.
			Task.detached(priority: .userInitiated) {
				let stillMatches =
					(try? PasswordVault.password()).flatMap { $0 }.map { PasswordVault.verify($0) } ?? true
				await MainActor.run {
					if stillMatches {
						self.lockout.recordFailure()
					} else {
						PasswordVault.isStale = true
						StalePasswordNotice.post()
						Self.logger.error(
							"The saved password no longer matches this account; Gaze stops typing it until a new one is saved."
						)
					}
				}
			}
		}
	}
}
