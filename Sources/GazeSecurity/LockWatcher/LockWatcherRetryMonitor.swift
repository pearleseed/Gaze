import AppKit
import AVFoundation
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

/// Adaptive polling schedule for `LockWatcher.startUnlockWatchdog()`.
package struct UnlockWatchdogSchedule: Sendable {
	package static func nextSleep(elapsedLocked: Duration, unlockedStreak: Int) -> (interval: Duration, tolerance: Duration) {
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
		// Reconcile screen-saver state in case didstart/didstop was missed across Sleep.
		reconcileScreenSaverState()
		guard !screenSaverRunning else {
			Self.logger.notice("\(trigger, privacy: .public) with the screen saver running; not scanning until it's dismissed.")
			return
		}
		guard UnlockExecutionPolicy.current.permitsScanning(passwordReplayEnabled: PasswordReplaySafety.isEnabled,
			keystrokeSelected: Preferences.shared.unlockBackend == .keystroke) else { return }
		guard submissionID == nil, Self.submissionBudget.maySubmit, !Self.manualInputObserved else {
			Self.logger.notice("\(trigger, privacy: .public) ignored: submitting=\(self.submissionID != nil) budget=\(Self.submissionBudget.maySubmit) typed=\(Self.manualInputObserved)")
			// Stood down only because of typing or a click: keep the notch live, so
			// moving the pointer into it can still ask for another look.
			if submissionID == nil, Self.submissionBudget.maySubmit, isLocked, attempt == nil {
				watchPointerForRetry()
			}
			return
		}
		guard attempt == nil else { return }
		guard store.isEnrolled else { return }
		guard Preferences.shared.unlockBackend != .keystroke || !PasswordVault.isStale else {
			Self.logger.notice("\(trigger, privacy: .public) with an out-of-date saved password; not looking.")
			explainStandDown("Your Mac password changed. Update it in Gaze.")
			return
		}
		// Paused means paused: no camera, no panel, no indicator light. Checked here
		// rather than inside the attempt so a pause costs nothing at all — the point of
		// the switch is that Gaze is not looking, and a green camera light that turns
		// itself off again would say otherwise.
		guard !Preferences.shared.isPaused else {
			Self.logger.notice("\(trigger, privacy: .public) while paused; not looking.")
			explainStandDown("Gaze is paused.")
			return
		}
		guard lockout.refreshAndMayAttempt() else {
			Self.logger.notice("\(trigger, privacy: .public) while locked out; not looking.")
			explainStandDown("Too many tries. Unlock with your password.")
			return
		}
		if UnlockExecutionPolicy.current == .scanOnly {
			Self.logger.notice("Scan-only diagnostic started. No credential will be read or typed.")
		}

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
			let startupDeadline = startedAt.advanced(by: LockWakePolicy.cameraStartupBudget)
			let startupWatchdog = Task { [weak self] in
				do { try await ContinuousClock().sleep(until: startupDeadline) }
				catch { return }
				guard let self, self.attemptID == identifier, self.firstFrameAt == nil, !Task.isCancelled else { return }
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
			defer {
				startupWatchdog.cancel()
				LockScanDiagnostics.shared.finishScanning(for: identifier)
				if self.attemptID == nil || self.attemptID == identifier { IrisLocator.forgetFrame() }
				if self.attemptID == identifier {
					self.attempt = nil
					self.attemptID = nil
					if self.isLocked, !self.screenSaverRunning, !Self.displaysAreAsleep(),
						!Task.isCancelled || self.cameraFailed {
						self.watchPointerForRetry()
					}
				}
			}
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
			if trigger == "Screen locked", idle > 5 {
				try? await Task.sleep(for: .milliseconds(300))
				if Self.screenSaverIsRunning() { self.screenSaverRunning = true }
				guard !Task.isCancelled, !self.screenSaverRunning else {
					if !Task.isCancelled { self.capsule.hide() }
					Self.logger.notice("Screen saver took over the lock; not scanning until it's dismissed.")
					return
				}
			}
			// If the last look needed the light a few minutes ago, the room is still dark:
			// light it straight away instead of waiting a second and a half to find out.
			if Preferences.shared.screenGlowInDark, let at = Self.lightNeededAt,
				Date().timeIntervalSince(at) < 15 * 60, !LockScreenLight.shared.isShowing {
				LockScreenLight.shared.show()
			}
			// The camera starts now, alongside the settle, instead of after it. Starting a
			// session takes about as long as the settle itself, so running them one after
			// the other cost every lid-open unlock roughly half a second. The frames that
			// arrive during the settle are the dark ones it exists to skip, and the scan
			// loop only begins after it, so nothing looks at them.
			var early: (camera: CameraController, started: Task<Void, Never>)?
			defer {
				early?.started.cancel()
				early?.camera.stop()
			}
			if settle > .zero {
				let allowExternal = Preferences.shared.allowExternalCamera
				let available = allowExternal ? CameraDevice.candidates(allowExternal: true).map(\.uniqueID) : []
				if let pinned = self.store.unlockCamera(allowExternal: allowExternal, available: available)?.cameraID,
					!pinned.isEmpty {
					let camera = CameraController(accessScope: .lockScreen)
					early = (camera, Task { await camera.start(pinnedDeviceID: pinned) })
				}
				do { try await Task.sleep(for: settle) }
				catch { return }
			}
			// A restart shares the original first-frame deadline and input baseline.
			var failures = 0
			while !Task.isCancelled {
				self.cameraFailed = false
				await self.attemptUnlock(inputBaseline: inputBaseline, identifier: identifier, prestarted: early)
				early = nil
				failures += 1
				guard self.cameraFailed, !Task.isCancelled, self.isLocked, !Self.manualInputObserved,
					!Self.displaysAreAsleep(),
					let delay = LockWakePolicy.cameraRetryDelay(after: failures,
						startupDeadline: self.firstFrameAt == nil ? startupDeadline : nil, now: .now)
				else { break }
				Self.logger.notice("Camera failed (try \(failures)); restarting after a short settle.")
				do { try await Task.sleep(for: delay) }
				catch { return }
				guard self.isLocked, !Self.manualInputObserved, !Self.displaysAreAsleep() else { return }
				self.capsule.update(phase: .preparingCamera)
			}
			if !Task.isCancelled, self.cameraFailed {
				self.presentCameraFallback()
			} else if !Task.isCancelled, self.firstFrameAt == nil {
				self.capsule.hide(after: 2.5)
			}
		}
	}

	private func presentCameraFallback() {
		guard isLocked, Self.screenIsLocked(), !Self.displaysAreAsleep(), !screenSaverRunning,
			!Self.manualInputObserved else { return }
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
			Self.logger.notice("Space ignored: locked=\(self.isLocked) asleep=\(Self.displaysAreAsleep()) saver=\(self.screenSaverRunning) scanning=\(self.attempt != nil)")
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
				do { try await Task.sleep(for: interval, tolerance: tolerance) }
				catch { return }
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
				self.beginAttempt(trigger: enteredNotch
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
				do { try await Task.sleep(for: next.interval, tolerance: next.tolerance) }
				catch { return }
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
			do { try await Task.sleep(for: .seconds(Self.unlockGracePeriod)) }
			catch { return }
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
				let stillMatches = (try? PasswordVault.password()).flatMap { $0 }.map { PasswordVault.verify($0) } ?? true
				await MainActor.run {
					if stillMatches {
						self.lockout.recordFailure()
					} else {
						PasswordVault.isStale = true
						StalePasswordNotice.post()
						Self.logger.error("The saved password no longer matches this account; Gaze stops typing it until a new one is saved.")
					}
				}
			}
		}
	}

	/// Validates attempt prerequisites, warms up models, and starts or adopts the pinned camera.
	internal func prepareAttemptSession(
		inputBaseline: LockAttemptInputMonitor.Baseline,
		identifier: UUID,
		telemetry: LockAttemptTelemetry,
		prestarted: (camera: CameraController, started: Task<Void, Never>)?
	) async -> (camera: CameraController, requestedAt: ContinuousClock.Instant, inputMonitor: LockAttemptInputMonitor, evaluator: UnlockFrameEvaluator, challenge: LivenessChallenge?, challengeGate: UnlockChallengeGate)? {
		// Any early return below must not leave the early-started camera running.
		var adoptedPrestarted = false
		defer {
			if !adoptedPrestarted, let prestarted {
				prestarted.started.cancel()
				prestarted.camera.stop()
			}
		}
		guard UnlockGuard.embedderBlocker() == nil, store.isEnrolled, !store.isCorrupted,
			let lockedSession = LockedConsoleSession.current() else { telemetry.report(.verificationUnavailable); return nil }
		// Only switched-on faces may unlock; a face turned off mid-attempt ends the attempt.
		let allowExternal = Preferences.shared.allowExternalCamera
		var available = allowExternal ? CameraDevice.candidates(allowExternal: true).map(\.uniqueID) : []
		var selected = store.unlockCamera(allowExternal: allowExternal, available: available)
		if allowExternal, selected == nil {
			let enrolled = Set(store.faces.lazy.filter { $0.isEnabled && !$0.cameraID.isEmpty }.map(\.cameraID))
			if enrolled.count == 1 {
				// The capture controller can wait for this exact trusted device to reconnect.
				available = Array(enrolled)
				selected = store.unlockCamera(allowExternal: true, available: available)
			} else if !enrolled.isEmpty {
				// Preserve camera preference order when several enrolled devices may return.
				let startedAt = firstFrameAt == nil ? attemptStartedAt ?? .now : .now
				let deadline = startedAt.advanced(by: LockWakePolicy.cameraStartupBudget)
				let outcome = await Self.waitForHotPluggedCamera(
					until: deadline,
					shouldContinue: { [weak self] in
						guard let self else { return false }
						return self.attemptID == identifier && self.isLocked
							&& !Self.manualInputObserved && Preferences.shared.allowExternalCamera
					},
					select: { [self] in
						let candidates = CameraDevice.candidates(allowExternal: true).map(\.uniqueID)
						guard let choice = self.store.unlockCamera(allowExternal: true, available: candidates) else {
							return nil as (available: [String], choice: (cameraID: String, faceIDs: [UUID]))?
						}
						return (candidates, choice)
					}
				)
				switch outcome {
				case .selected(let match):
					available = match.available
					selected = match.choice
				case .timedOut:
					selected = nil
				case .stopped:
					return nil
				}
			}
		}
		guard let choice = selected, !choice.cameraID.isEmpty else {
			telemetry.report(.cameraUnavailable)
			cameraFailed = true
			return nil
		}
		let movementCount = Preferences.shared.unlockMovementCount
		// First matching frame unlocks, when chosen for this movement count. Every frame
		// still passes the photo and screen check, and movements are still asked for.
		let instantUnlock = Preferences.shared.instantUnlock(for: movementCount)
		// Mask matching only runs alongside a movement challenge, so an upper-face
		// match is never the sole proof of presence. With the challenge off, the
		// setting does nothing at the lock screen rather than weakening anything.
		let maskUnlock = Preferences.shared.unlockWithMask && movementCount != .none
		let context = LockAttemptInputMonitor.Context(
			lockedSession: lockedSession, allowExternal: allowExternal, available: available,
			pinnedCamera: choice.cameraID, enrolledFaces: choice.faceIDs, movementCount: movementCount,
			maskUnlock: maskUnlock, instantUnlock: instantUnlock, entryEmbedder: Embedders.best().identifier)
		let inputMonitor = LockAttemptInputMonitor(watcher: self, identifier: identifier, baseline: inputBaseline, context: context)
		guard inputMonitor.requestIsCurrent() else { capsule.hide(); return nil }
		// Load the models off the main actor while capture starts. A failed or cancelled
		// camera start can stand down without waiting for model loading to finish.
		let embedder = store.embedder
		let warmUp = Task.detached(priority: .userInitiated) { () -> SpoofDetector? in
			guard !Task.isCancelled else { return nil }
			let spoof = SpoofDetector.shared
			guard !Task.isCancelled, let spoof else { return nil }
			embedder.warmUp()
			guard !Task.isCancelled else { return nil }
			spoof.warmUp()
			if movementCount != .none, !Task.isCancelled { IrisLocator.warmUp() }
			return spoof
		}
		defer { warmUp.cancel() }

		let camera = prestarted?.camera ?? CameraController(accessScope: .lockScreen)
		adoptedPrestarted = true
		let cameraRequestedAt = ContinuousClock.now
		let showFirstFrame: @MainActor (ContinuousClock.Instant) -> Void = { [weak camera] capturedAt in
			let now = ContinuousClock.now
			guard let camera, camera.state == .running, camera.boundDeviceID == context.pinnedCamera,
				camera.lastFrameCapturedAt == capturedAt, capturedAt <= now,
				capturedAt.duration(to: now) <= CameraFrameLease.maximumAge,
				inputMonitor.requestIsCurrent() else { return }
			camera.onFrameAnalyzed = nil
			if self.cameraRunningAt == nil { self.cameraRunningAt = now }
			telemetry.recordFirstFrameIfNeeded(cameraRequestedAt: cameraRequestedAt, camera: camera)
		}
		camera.onFrameAnalyzed = { _, _, capturedAt in showFirstFrame(capturedAt) }
		defer { camera.onFrameAnalyzed = nil }
		if let capturedAt = camera.lastFrameCapturedAt { showFirstFrame(capturedAt) }

		let started = prestarted?.started ?? Task { await camera.start(pinnedDeviceID: context.pinnedCamera) }
		let inputCheck = Task {
			while !Task.isCancelled {
				do { try await Task.sleep(for: .milliseconds(100)) }
				catch { return }
				if !inputMonitor.manualInputIsClear() {
					started.cancel()
					warmUp.cancel()
					camera.stop()
					return
				}
			}
		}
		defer { inputCheck.cancel() }
		let spoof = await withTaskCancellationHandler {
			await started.value
			guard !Task.isCancelled, camera.state == .running,
				camera.boundDeviceID == context.pinnedCamera else { return nil as SpoofDetector? }
			if cameraRunningAt == nil { cameraRunningAt = .now }
			return await warmUp.value
		} onCancel: {
			started.cancel()
			warmUp.cancel()
			inputCheck.cancel()
			Task { @MainActor in camera.stop() }
		}

		guard inputMonitor.requestIsCurrent() else {
			camera.stop()
			return nil
		}
		guard camera.state == .running, camera.boundDeviceID == context.pinnedCamera else {
			Self.logger.error("Camera unavailable before scanning: \(String(describing: camera.state), privacy: .private)")
			camera.stop()
			telemetry.report(.cameraUnavailable)
			cameraFailed = true
			return nil
		}
		let antiSpoof = AntiSpoofGate(spoof: spoof)
		guard antiSpoof.isActive else {
			telemetry.recordAntiSpoofUnavailable()
			camera.stop()
			return nil
		}
		let evaluator = UnlockFrameEvaluator(embedder: embedder,
			faces: store.faces.filter { $0.isEnabled && context.enrolledFaces.contains($0.id) },
			antiSpoof: antiSpoof, allowsMaskUnlock: context.maskUnlock)
		// Under Reduce Motion there is no moving light: Follow the light is left out and
		// the other offered movements are asked for instead.
		let challenge: LivenessChallenge? = LivenessChallenge(
			allowsLook: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
		let challengeGate = UnlockChallengeGate(requiredActions: context.movementCount.rawValue)
		return (camera, cameraRequestedAt, inputMonitor, evaluator, challenge, challengeGate)
	}

	package enum HotPlugWaitOutcome<T: Sendable>: Sendable {
		case selected(T)
		case timedOut
		case stopped
	}

	/// Waits for `AVCaptureDevice.wasConnectedNotification` up to `deadline`, re-checking on connect
	/// and once at timeout. Subscribes before the first check to avoid lost-notification races.
	package static func waitForHotPluggedCamera<T: Sendable>(
		until deadline: ContinuousClock.Instant,
		notificationCenter: NotificationCenter = .default,
		shouldContinue: @MainActor () -> Bool,
		select: @MainActor () -> T?
	) async -> HotPlugWaitOutcome<T> {
		let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		let observer = notificationCenter.addObserver(
			forName: AVCaptureDevice.wasConnectedNotification,
			object: nil,
			queue: nil
		) { _ in
			signal.yield()
		}
		let timeoutTask = Task {
			do { try await ContinuousClock().sleep(until: deadline) }
			catch { return }
			signal.finish()
		}
		defer {
			notificationCenter.removeObserver(observer)
			timeoutTask.cancel()
			signal.finish()
		}

		var iterator = events.makeAsyncIterator()
		while true {
			guard shouldContinue(), !Task.isCancelled else { return .stopped }
			if let selected = select() {
				return .selected(selected)
			}
			guard ContinuousClock.now < deadline else {
				return shouldContinue() && !Task.isCancelled ? .timedOut : .stopped
			}
			if await iterator.next() == nil {
				guard shouldContinue(), !Task.isCancelled else { return .stopped }
				if let selected = select() {
					return .selected(selected)
				}
				return shouldContinue() && !Task.isCancelled ? .timedOut : .stopped
			}
		}
	}
}

extension LockWatcher.HotPlugWaitOutcome: Equatable where T: Equatable {}

/// Tracks attempt environment, Space-retry forgiveness, and manual-input interruption
/// during a single unlock attempt.
@MainActor
internal final class LockAttemptInputMonitor {

	struct Baseline {
		let snapshot: LockScreenInputSnapshot
		let spacePresses: Int
		let otherKeyDowns: Int
	}

	struct Context {
		let lockedSession: LockedConsoleSession
		let allowExternal: Bool
		let available: [String]
		let pinnedCamera: String
		let enrolledFaces: [UUID]
		let movementCount: Preferences.UnlockMovementCount
		let maskUnlock: Bool
		let instantUnlock: Bool
		let entryEmbedder: String
	}

	private let watcher: LockWatcher
	private let identifier: UUID
	let context: Context
	private var inputGuard: LockScreenInputGuard
	// Baseline for the Space forgiveness below. Tracks the re-baseline, so a second
	// Space mid-scan is forgiven against the first one rather than the attempt start.
	private var spaceBaseline: LockScreenInputSnapshot
	private var spaceBaselinePresses: Int
	private let otherKeysBaseline: Int
	// When a single unexplained keyDown was first seen. The key counter moves the
	// instant a key goes down; the Space monitor's report arrives a run-loop turn
	// later, so the guard briefly waits for it instead of calling it typing.
	private var unexplainedKeySince: ContinuousClock.Instant?
	private var lastLiveCheck: ContinuousClock.Instant?

	init(watcher: LockWatcher, identifier: UUID, baseline: Baseline, context: Context) {
		self.watcher = watcher
		self.identifier = identifier
		self.context = context
		self.inputGuard = LockScreenInputGuard(initial: baseline.snapshot)
		self.spaceBaseline = baseline.snapshot
		self.spaceBaselinePresses = baseline.spacePresses
		self.otherKeysBaseline = baseline.otherKeyDowns
	}

	private func localContextIsCurrent() -> Bool {
		guard !Task.isCancelled, watcher.attemptID == identifier, watcher.isLocked, !LockWatcher.manualInputObserved,
			watcher.lockout.mayAttempt(), !Preferences.shared.isPaused,
			UnlockExecutionPolicy.current.permitsScanning(passwordReplayEnabled: PasswordReplaySafety.isEnabled,
				keystrokeSelected: Preferences.shared.unlockBackend == .keystroke),
			Preferences.shared.unlockMovementCount == context.movementCount,
			(Preferences.shared.unlockWithMask && Preferences.shared.unlockMovementCount != .none) == context.maskUnlock,
			Embedders.best().identifier == context.entryEmbedder,
			!watcher.store.isCorrupted, Preferences.shared.allowExternalCamera == context.allowExternal else { return false }
		return true
	}

	private func liveContextIsCurrent(now: ContinuousClock.Instant = .now) -> Bool {
		guard LockedConsoleSession.current() == context.lockedSession,
			let current = watcher.store.unlockCamera(allowExternal: context.allowExternal, available: context.available),
			current.cameraID == context.pinnedCamera, current.faceIDs == context.enrolledFaces else { return false }
		lastLiveCheck = now
		return true
	}

	private func contextIsCurrent() -> Bool {
		localContextIsCurrent() && liveContextIsCurrent()
	}

	func requestIsCurrent() -> Bool {
		manualInputIsClear() && contextIsCurrent()
	}

	func requestIsCurrentWhileScanning() -> Bool {
		guard manualInputIsClear(), localContextIsCurrent() else { return false }
		let now = ContinuousClock.now
		if let lastLiveCheck, lastLiveCheck.duration(to: now) < .milliseconds(150) { return true }
		return liveContextIsCurrent(now: now)
	}

	func manualInputIsClear() -> Bool {
		guard watcher.attemptID == identifier, !LockWatcher.manualInputObserved else { return false }
		let current = LockScreenInputSnapshot.current()
		if watcher.spaceMonitor.otherKeyDowns != otherKeysBaseline {
			yieldToManualInput(current)
			return false
		}
		guard inputGuard.permits(current) else {
			// Only reported Space presses can advance the baseline. A raw key can
			// arrive before its monitor callback, so the grace below postpones a
			// stand-down while keeping password submission blocked.
			let newKeys = Int(current.keys &- spaceBaseline.keys)
			let newSpaces = watcher.spacePresses - spaceBaselinePresses
			if newSpaces > 0, newKeys <= newSpaces,
				current.leftClicks == spaceBaseline.leftClicks,
				current.rightClicks == spaceBaseline.rightClicks {
				unexplainedKeySince = nil
				spaceBaseline = current
				spaceBaselinePresses = watcher.spacePresses
				inputGuard = LockScreenInputGuard(initial: current)
				return true
			}
			if watcher.spaceMonitor.isListening,
				current.keys == spaceBaseline.keys &+ 1,
				current.leftClicks == spaceBaseline.leftClicks,
				current.rightClicks == spaceBaseline.rightClicks {
				let now = ContinuousClock.now
				let since = unexplainedKeySince ?? now
				unexplainedKeySince = since
				if since.duration(to: now) < .milliseconds(250) { return true }
			}
			yieldToManualInput(current)
			return false
		}
		return true
	}

	private func yieldToManualInput(_ current: LockScreenInputSnapshot) {
		LockWatcher.logger.notice("Manual input observed (keys +\(current.keys &- self.spaceBaseline.keys), spaces +\(self.watcher.spacePresses - self.spaceBaselinePresses), other keys +\(self.watcher.spaceMonitor.otherKeyDowns - self.otherKeysBaseline), clicks +\(current.leftClicks &- self.spaceBaseline.leftClicks)/\(current.rightClicks &- self.spaceBaseline.rightClicks)); yielding to macOS authentication.")
		LockWatcher.manualInputObserved = true
		LockScanDiagnostics.shared.record(.manualInput, for: identifier)
		watcher.capsule.hide()
	}

	func evidenceIsCurrent(camera: CameraController, sampleContinuity: UInt64, sampleCapturedAt: ContinuousClock.Instant, challengeGate: UnlockChallengeGate) -> Bool {
		guard contextIsCurrent() else { return false }
		let now = ContinuousClock.now
		return challengeGate.isVerified && camera.state == .running
			&& camera.evidenceContinuity.permits(sampleContinuity, at: now)
			&& camera.boundDeviceID == context.pinnedCamera && watcher.capsule.canPresentGuidance
			&& sampleCapturedAt <= now && sampleCapturedAt.duration(to: now) <= CameraFrameLease.maximumAge
	}

	func proofStillCurrent(camera: CameraController, sampleContinuity: UInt64, sampleCapturedAt: ContinuousClock.Instant, challengeGate: UnlockChallengeGate) -> Bool {
		manualInputIsClear() && unexplainedKeySince == nil && evidenceIsCurrent(camera: camera, sampleContinuity: sampleContinuity,
			sampleCapturedAt: sampleCapturedAt, challengeGate: challengeGate)
	}
}
