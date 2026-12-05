import CoreVideo
import Foundation
import GazeRecognition
import GazeSecurity
import Testing

@Suite("Lock Wake Policy — Sleep/Wake Settlement, Multi-Display & Screen Saver")
struct LockWakePolicyTests {
	@Test func displaysAreAsleepOnlyWhenEveryOnlineDisplayIsAsleep() {
		#expect(LockWakePolicy.allDisplaysAsleep(displaySleepStates: []))
		#expect(LockWakePolicy.allDisplaysAsleep(displaySleepStates: [true]))
		#expect(LockWakePolicy.allDisplaysAsleep(displaySleepStates: [true, true]))
		// External main display still negotiating while built-in display is awake.
		#expect(!LockWakePolicy.allDisplaysAsleep(displaySleepStates: [true, false]))
		#expect(!LockWakePolicy.allDisplaysAsleep(displaySleepStates: [false, true]))
		#expect(!LockWakePolicy.allDisplaysAsleep(displaySleepStates: [false, false]))
	}

	@Test func settleDurationUsesLidOpenOnlyForGenuineQuietClamshellOpen() {
		let lidOpen = LockWakePolicy.settleDuration(
			clamshellWasClosed: true,
			clamshellIsClosed: false,
			secondsSinceKeyDown: 10,
			secondsSinceLeftClick: 10,
			secondsSinceRightClick: 10,
			secondsSinceMouseMove: 10
		)
		#expect(lidOpen.duration == LockWakePolicy.lidOpenSettle && lidOpen.isLidOpen)

		// Apple -> Sleep with lid open must keep full wakeSettle even when HID is quiet.
		let openLidSleep = LockWakePolicy.settleDuration(
			clamshellWasClosed: false,
			clamshellIsClosed: false,
			secondsSinceKeyDown: 60,
			secondsSinceLeftClick: 60,
			secondsSinceRightClick: 60,
			secondsSinceMouseMove: 60
		)
		#expect(openLidSleep.duration == LockWakePolicy.wakeSettle && !openLidSleep.isLidOpen)

		// Clamshell mode with external display (still closed) keeps full wakeSettle.
		let closedClamshell = LockWakePolicy.settleDuration(
			clamshellWasClosed: true,
			clamshellIsClosed: true,
			secondsSinceKeyDown: 60,
			secondsSinceLeftClick: 60,
			secondsSinceRightClick: 60,
			secondsSinceMouseMove: 60
		)
		#expect(closedClamshell.duration == LockWakePolicy.wakeSettle && !closedClamshell.isLidOpen)

		// Any recent HID event (key, click, right-click, mouse move) keeps full wakeSettle.
		for (key, left, right, move) in [
			(0.2, 10.0, 10.0, 10.0),
			(10.0, 0.2, 10.0, 10.0),
			(10.0, 10.0, 0.2, 10.0),
			(10.0, 10.0, 10.0, 0.2),
			(1.5, 10.0, 10.0, 10.0),
		] {
			let result = LockWakePolicy.settleDuration(
				clamshellWasClosed: true,
				clamshellIsClosed: false,
				secondsSinceKeyDown: key,
				secondsSinceLeftClick: left,
				secondsSinceRightClick: right,
				secondsSinceMouseMove: move
			)
			#expect(result.duration == LockWakePolicy.wakeSettle && !result.isLidOpen)
		}
	}

	@Test func wakeDebounceSuppressesDuplicatesButAllowsRecoveryAfterCameraFailure() {
		let start = ContinuousClock.now

		// Active attempt always suppresses duplicate wake events.
		#expect(
			LockWakePolicy.shouldDebounceWake(
				lastWakeAt: nil, now: start, attemptActive: true, lastAttemptFailedCamera: true
			))

		// First wake is allowed.
		#expect(
			!LockWakePolicy.shouldDebounceWake(
				lastWakeAt: nil, now: start, attemptActive: false, lastAttemptFailedCamera: false
			))

		// Duplicate wake within 3s when previous attempt did not fail camera is suppressed.
		#expect(
			LockWakePolicy.shouldDebounceWake(
				lastWakeAt: start,
				now: start.advanced(by: .milliseconds(650)),
				attemptActive: false,
				lastAttemptFailedCamera: false
			))

		// Once debounce window elapses, a new wake is allowed.
		#expect(
			!LockWakePolicy.shouldDebounceWake(
				lastWakeAt: start,
				now: start.advanced(by: .seconds(3)),
				attemptActive: false,
				lastAttemptFailedCamera: false
			))

		// Follow-up didWake right after a screensDidWake camera failure MUST NOT be dropped.
		#expect(
			!LockWakePolicy.shouldDebounceWake(
				lastWakeAt: start,
				now: start.advanced(by: .milliseconds(650)),
				attemptActive: false,
				lastAttemptFailedCamera: true
			))

		// Clock reversal fails open rather than wedging debounce.
		#expect(
			!LockWakePolicy.shouldDebounceWake(
				lastWakeAt: start.advanced(by: .seconds(5)),
				now: start,
				attemptActive: false,
				lastAttemptFailedCamera: false
			))
	}

	@Test func screenSaverReconciliationClearsStaleFlagAfterMissedDidStop() {
		let start = ContinuousClock.now

		// Live ScreenSaverEngine process always counts as running.
		#expect(
			LockWakePolicy.reconciledScreenSaverRunning(
				cachedRunning: false, processRunning: true, startedAt: nil, now: start
			))

		// Idle state stays false.
		#expect(
			!LockWakePolicy.reconciledScreenSaverRunning(
				cachedRunning: false, processRunning: false, startedAt: nil, now: start
			))

		// Freshly-started screen saver gets a brief launch grace before process appears.
		#expect(
			LockWakePolicy.reconciledScreenSaverRunning(
				cachedRunning: true,
				processRunning: false,
				startedAt: start,
				now: start.advanced(by: .milliseconds(500))
			))

		// Stale cached flag after missed didstop across Sleep is cleared once grace expires.
		#expect(
			!LockWakePolicy.reconciledScreenSaverRunning(
				cachedRunning: true,
				processRunning: false,
				startedAt: start,
				now: start.advanced(by: .milliseconds(1500))
			))
		#expect(
			!LockWakePolicy.reconciledScreenSaverRunning(
				cachedRunning: true,
				processRunning: false,
				startedAt: nil,
				now: start
			))
	}

	@Test func cameraRetryFitsWithinTheOriginalStartupWindow() {
		let start = ContinuousClock.now
		let deadline = start.advanced(by: .milliseconds(3500))
		#expect(
			LockWakePolicy.cameraRetryDelay(
				after: 1, startupDeadline: deadline,
				now: start.advanced(by: .milliseconds(500))) == .milliseconds(500))
		#expect(
			LockWakePolicy.cameraRetryDelay(
				after: 1, startupDeadline: deadline,
				now: start.advanced(by: .milliseconds(3000))) == nil)
		#expect(
			LockWakePolicy.cameraRetryDelay(
				after: 2, startupDeadline: deadline,
				now: start.advanced(by: .milliseconds(2700))) == nil)
	}

	@Test func aStreamThatAlreadyDeliveredFramesStillGetsBoundedRecovery() {
		let now = ContinuousClock.now
		#expect(LockWakePolicy.cameraRetryDelay(after: 1, startupDeadline: nil, now: now) == .milliseconds(500))
		#expect(LockWakePolicy.cameraRetryDelay(after: 2, startupDeadline: nil, now: now) == .seconds(1))
		#expect(LockWakePolicy.cameraRetryDelay(after: 3, startupDeadline: nil, now: now) == nil)
	}

	@Test func wakeProbeScheduleIsBounded() {
		#expect(!LockWakePolicy.wakeProbeIntervals.isEmpty)
		var total = Duration.zero
		for interval in LockWakePolicy.wakeProbeIntervals {
			#expect(interval > .zero)
			total += interval
		}
		#expect(total >= .seconds(2) && total <= .seconds(5))
	}

	@MainActor @Test func spaceKeyMonitorDeinitInvokesStopCleanup() {
		var stops = 0
		do {
			let monitor = SpaceKeyMonitor()
			monitor.onStopForTesting = { stops += 1 }
		}
		#expect(stops == 1)
	}

	@MainActor @Test func lockWatcherSleepTearDownStopsSpaceMonitor() {
		let enrollment = FaceEnrollmentStore(
			loadVault: { _ in nil },
			storeVault: { _, _ in },
			removeVault: { _ in }
		)
		let lockout = LockoutManager(load: { nil }, save: { _ in })
		let watcher = LockWatcher(store: enrollment, lockout: lockout)
		var stops = 0
		watcher.onSpaceMonitorStopForTesting = { stops += 1 }
		watcher.tearDownForSleepForTesting()
		#expect(stops == 1)
	}

	@MainActor @Test func lockWatcherGatesLastFacePixelBufferOnPhotoPolicyAndClearsOnSleep() async throws {
		var pixelBuffer: CVPixelBuffer?
		#expect(
			CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
				== kCVReturnSuccess)
		let buffer = try #require(pixelBuffer)

		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-lockwatcher-sleep-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let suiteName = "com.pearleseed.gaze.tests.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suiteName))
		defaults.removePersistentDomain(forName: suiteName)
		defer {
			try? FileManager.default.removeItem(at: dir)
			defaults.removePersistentDomain(forName: suiteName)
		}

		let log = UnlockAttemptLog(
			directoryURL: dir,
			defaults: defaults,
			encodeJPEG: { _ in Data([0xFF, 0xD8, 0xFF, 0xD9]) }
		)
		log.photoPolicy = .whenNotGaze

		let enrollment = FaceEnrollmentStore(loadVault: { _ in nil }, storeVault: { _, _ in }, removeVault: { _ in })
		let lockout = LockoutManager(load: { nil }, save: { _ in })
		let watcher = LockWatcher(store: enrollment, lockout: lockout, attemptLog: log)

		watcher.updateLastFacePixelBuffer(buffer, photoPolicy: .off)
		#expect(!watcher.hasLastFacePixelBufferForTesting)

		// Sleep with no active attempt clears the buffered frame via defer.
		watcher.updateLastFacePixelBuffer(buffer, photoPolicy: .whenNotGaze)
		#expect(watcher.hasLastFacePixelBufferForTesting)
		watcher.tearDownForSleepForTesting(withActiveAttempt: false)
		#expect(!watcher.hasLastFacePixelBufferForTesting)
		#expect(log.attempts.isEmpty)

		// Sleep during an active attempt logs the captured photo before defer clears it.
		watcher.updateLastFacePixelBuffer(buffer, photoPolicy: .whenNotGaze)
		#expect(watcher.hasLastFacePixelBufferForTesting)
		watcher.tearDownForSleepForTesting(withActiveAttempt: true)
		#expect(!watcher.hasLastFacePixelBufferForTesting)
		#expect(log.attempts.count == 1)
		#expect(log.attempts.first?.result == .leftLocked)
		#expect(log.attempts.first?.photoFile != nil)

		// Screen saver start clears the buffered frame even when no attempt is active,
		// and preserves it for logging when an attempt is active before defer clears it.
		watcher.updateLastFacePixelBuffer(buffer, photoPolicy: .whenNotGaze)
		#expect(watcher.hasLastFacePixelBufferForTesting)
		watcher.screenSaverStartedForTesting(withActiveAttempt: false)
		#expect(!watcher.hasLastFacePixelBufferForTesting)
		#expect(log.attempts.count == 1)

		let saverWatcher = LockWatcher(store: enrollment, lockout: lockout, attemptLog: log)
		saverWatcher.updateLastFacePixelBuffer(buffer, photoPolicy: .whenNotGaze)
		#expect(saverWatcher.hasLastFacePixelBufferForTesting)
		saverWatcher.screenSaverStartedForTesting(withActiveAttempt: true)
		#expect(!saverWatcher.hasLastFacePixelBufferForTesting)
		#expect(log.attempts.count == 2)
		#expect(log.attempts.first?.result == .leftLocked)
		#expect(log.attempts.first?.photoFile != nil)

		await log.flushForTesting()
	}
}
