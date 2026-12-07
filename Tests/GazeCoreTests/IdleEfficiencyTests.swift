import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import GazeCore
import GazeSecurity
import Testing

@testable import GazeApp

@Suite("Idle Efficiency & UI Readiness")
@MainActor
struct IdleEfficiencyTests {
	private func makeIsolatedPreferences() -> Preferences {
		let suiteName = "com.pearleseed.gaze.tests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suiteName)!
		defaults.removePersistentDomain(forName: suiteName)
		return Preferences(defaults: defaults)
	}

	// MARK: - MenuBarStatusModel

	@Test func menuBarStatusEvaluatesBackendReadinessOnceAcrossBackendStates() {
		let cases: [(BackendReadiness, String, Bool)] = [
			(.ready, "Gaze is ready", false),
			(.needsSetup("Missing permission"), "Unlock needs attention — open Settings", true),
			(.unavailable("No model"), "Unlock needs attention — open Settings", true),
		]

		for (readinessResult, expectedTitle, expectedOpensSettings) in cases {
			var readinessCalls = 0
			let snapshot = MenuBarStatusModel.evaluate(
				executionPolicy: .normal,
				isLockedOut: false,
				isEnrolled: true,
				isPaused: false,
				pausedUntil: nil,
				cameraAuthorized: true,
				passwordReplayEnabled: true,
				unlockBackend: .keystroke,
				readiness: {
					readinessCalls += 1
					return readinessResult
				}
			)
			#expect(readinessCalls == 1)
			#expect(snapshot == MenuBarStatusSnapshot(title: expectedTitle, opensSettings: expectedOpensSettings))
		}
	}

	@Test func menuBarStatusShortCircuitsBeforeReadinessForEarlyStates() {
		let futurePause = Date().addingTimeInterval(600)

		var pausedCalls = 0
		let paused = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: true,
			pausedUntil: futurePause,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				pausedCalls += 1
				return .ready
			}
		)
		#expect(pausedCalls == 0)
		#expect(paused.opensSettings == false)
		#expect(paused.title.hasPrefix("Paused until "))

		var lockedOutCalls = 0
		let lockedOut = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: true,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				lockedOutCalls += 1
				return .ready
			}
		)
		#expect(lockedOutCalls == 0)
		#expect(lockedOut == MenuBarStatusSnapshot(title: "Locked out — password required", opensSettings: true))

		var unenrolledCalls = 0
		let unenrolled = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: false,
			isEnrolled: false,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				unenrolledCalls += 1
				return .ready
			}
		)
		#expect(unenrolledCalls == 0)
		#expect(unenrolled == MenuBarStatusSnapshot(title: "No face enrolled", opensSettings: true))

		var policyCalls = 0
		let uiReview = MenuBarStatusModel.evaluate(
			executionPolicy: .uiReview,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				policyCalls += 1
				return .ready
			}
		)
		#expect(policyCalls == 0)
		#expect(uiReview == MenuBarStatusSnapshot(title: "UI review — unlocking is off", opensSettings: false))

		let scanOnly = MenuBarStatusModel.evaluate(
			executionPolicy: .scanOnly,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				policyCalls += 1
				return .ready
			}
		)
		#expect(policyCalls == 0)
		#expect(scanOnly == MenuBarStatusSnapshot(title: "Scan-only mode — unlocking is off", opensSettings: false))

		let noCamera = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: false,
			passwordReplayEnabled: true,
			unlockBackend: .keystroke,
			readiness: {
				policyCalls += 1
				return .ready
			}
		)
		#expect(policyCalls == 0)
		#expect(noCamera == MenuBarStatusSnapshot(title: "Camera access needed", opensSettings: true))

		let replayOff = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: false,
			unlockBackend: .keystroke,
			readiness: {
				policyCalls += 1
				return .ready
			}
		)
		#expect(policyCalls == 0)
		#expect(replayOff == MenuBarStatusSnapshot(title: "Mac unlocking is off", opensSettings: true))

		let recognitionOnly = MenuBarStatusModel.evaluate(
			executionPolicy: .normal,
			isLockedOut: false,
			isEnrolled: true,
			isPaused: false,
			pausedUntil: nil,
			cameraAuthorized: true,
			passwordReplayEnabled: true,
			unlockBackend: .none,
			readiness: {
				policyCalls += 1
				return .ready
			}
		)
		#expect(policyCalls == 0)
		#expect(recognitionOnly == MenuBarStatusSnapshot(title: "Recognition only", opensSettings: false))
	}

	// MARK: - DesktopWallpaper Polling Tokens

	@Test func desktopWallpaperTokenCounterControlsFallbackPollingLifecycle() async {
		var refreshCount = 0
		let wallpaper = DesktopWallpaper(
			observeSystemEvents: false,
			pollInterval: .milliseconds(25),
			onRefresh: { refreshCount += 1 }
		)

		#expect(wallpaper.isFallbackPollingActive == false)
		#expect(refreshCount == 0)

		let token1 = wallpaper.acquirePollingToken()
		#expect(wallpaper.isFallbackPollingActive == true)
		#expect(refreshCount == 1)

		let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
		while refreshCount < 2 && ContinuousClock.now < deadline {
			try? await Task.sleep(for: .milliseconds(15))
		}
		#expect(refreshCount >= 2)

		let token2 = wallpaper.acquirePollingToken()
		#expect(wallpaper.isFallbackPollingActive == true)

		token1.invalidate()
		#expect(wallpaper.isFallbackPollingActive == true)

		token2.invalidate()
		#expect(wallpaper.isFallbackPollingActive == false)

		// Double invalidation must be a safe no-op.
		token2.invalidate()
		#expect(wallpaper.isFallbackPollingActive == false)

		let countAfterStop = refreshCount
		try? await Task.sleep(for: .milliseconds(90))
		#expect(refreshCount == countAfterStop)
	}

	@Test func desktopWallpaperTokenReleasesAutomaticallyOnDeinit() {
		var refreshCount = 0
		let wallpaper = DesktopWallpaper(
			observeSystemEvents: false,
			pollInterval: .seconds(2),
			onRefresh: { refreshCount += 1 }
		)

		#expect(wallpaper.isFallbackPollingActive == false)
		var token: DesktopWallpaper.WallpaperVisibilityToken? = wallpaper.acquirePollingToken()
		#expect(token != nil)
		#expect(wallpaper.isFallbackPollingActive == true)
		#expect(refreshCount == 1)

		token = nil
		#expect(wallpaper.isFallbackPollingActive == false)
	}

	@Test func desktopWallpaperTiesSystemObserversAndBitmapLifetimeToPollingTokens() async throws {
		let tempURL = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-wallpaper-\(UUID().uuidString).png")
		defer { try? FileManager.default.removeItem(at: tempURL) }

		let colorSpace = CGColorSpaceCreateDeviceRGB()
		let ctx = try #require(
			CGContext(
				data: nil,
				width: 32,
				height: 32,
				bitsPerComponent: 8,
				bytesPerRow: 32 * 4,
				space: colorSpace,
				bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
			))
		ctx.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.85, alpha: 1.0))
		ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
		let cgImage = try #require(ctx.makeImage())
		let pngData = try #require(NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]))
		try pngData.write(to: tempURL)

		let wallpaper = DesktopWallpaper(
			observeSystemEvents: true,
			pollInterval: .seconds(2),
			wallpaperURLProvider: { tempURL }
		)

		// Zero observers/FSEvents or cached bitmap before any Settings -> Notch preview opens.
		#expect(wallpaper.isObservingSystemEventsForTesting == false)
		#expect(wallpaper.isFallbackPollingActive == false)
		#expect(wallpaper.image == nil)

		let token = wallpaper.acquirePollingToken()
		#expect(wallpaper.isObservingSystemEventsForTesting == true)
		#expect(wallpaper.isFallbackPollingActive == true)

		let deadline = ContinuousClock.now.advanced(by: .seconds(5))
		while wallpaper.image == nil && ContinuousClock.now < deadline {
			try? await Task.sleep(for: .milliseconds(10))
		}
		let loaded = try #require(wallpaper.image)
		#expect(loaded.size.width > 0 && loaded.size.height > 0)

		token.invalidate()
		#expect(wallpaper.isObservingSystemEventsForTesting == false)
		#expect(wallpaper.isFallbackPollingActive == false)
		#expect(wallpaper.image == nil)

		try? await Task.sleep(for: .milliseconds(40))
		#expect(wallpaper.image == nil)
	}

	// MARK: - AdminPromptApproval Zero Idle Wakeups

	@Test func adminPromptApprovalMonitorsWithoutIdlePollingWhenSecurityAgentIsAbsent() {
		@MainActor final class ProbeState {
			var agentPIDs: [pid_t] = []
		}
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = false
		let state = ProbeState()
		let workspace = NotificationCenter()
		let distributed = NotificationCenter()

		let service = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { state.agentPIDs },
			isScreenLockedProvider: { false },
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { service.stop() }

		service.start()
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)

		// Enabling arms event-driven monitoring with ZERO polling timer while SecurityAgent is absent.
		preferences.approveAdminPrompts = true
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)

		// When SecurityAgent is running, safety polling timer arms.
		state.agentPIDs = [4242]
		service.syncTimerState()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == true)

		// When SecurityAgent terminates, safety polling timer disarms immediately while monitoring stays active.
		state.agentPIDs = []
		service.syncTimerState()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)

		// Pausing disarms monitoring; resuming re-arms monitoring with zero idle polling.
		preferences.pause(for: 3600)
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)
		preferences.resume()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)

		// Enabling while paused keeps monitoring inactive until resumed.
		preferences.pause(for: 3600)
		preferences.approveAdminPrompts = true
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)
		preferences.resume()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)

		// Disabling disarms monitoring immediately.
		preferences.approveAdminPrompts = false
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)
	}

	@Test func adminPromptApprovalRearmsAutomaticallyWhenTimedPauseExpires() {
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = true

		let service = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { false },
			workspaceCenter: NotificationCenter(),
			distributedCenter: NotificationCenter()
		)
		defer { service.stop() }

		service.start()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)

		preferences.pause(for: 0.08)
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)

		let deadline = Date().addingTimeInterval(0.6)
		while !service.isMonitoringActive && Date() < deadline {
			RunLoop.main.run(until: Date().addingTimeInterval(0.01))
		}
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)
	}

	@Test func adminPromptApprovalRespectsStopAndSecurityPolicies() {
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = true

		// Password replay off -> never monitors or polls.
		let replayDisabled = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { false },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { false },
			workspaceCenter: NotificationCenter(),
			distributedCenter: NotificationCenter()
		)
		defer { replayDisabled.stop() }
		replayDisabled.start()
		#expect(replayDisabled.isMonitoringActive == false)
		#expect(replayDisabled.isPollingActive == false)

		// UI review policy -> never monitors or polls.
		let uiReview = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .uiReview,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { false },
			workspaceCenter: NotificationCenter(),
			distributedCenter: NotificationCenter()
		)
		defer { uiReview.stop() }
		uiReview.start()
		#expect(uiReview.isMonitoringActive == false)
		#expect(uiReview.isPollingActive == false)

		// Scan-only policy permits admin prompt approval when enabled and unpaused.
		let scanOnly = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .scanOnly,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { false },
			workspaceCenter: NotificationCenter(),
			distributedCenter: NotificationCenter()
		)
		defer { scanOnly.stop() }
		scanOnly.start()
		#expect(scanOnly.isMonitoringActive == true)
		#expect(scanOnly.isPollingActive == false)

		// Stopped service stays off even when preference flips.
		let stoppable = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { false },
			workspaceCenter: NotificationCenter(),
			distributedCenter: NotificationCenter()
		)
		stoppable.start()
		#expect(stoppable.isMonitoringActive == true)
		#expect(stoppable.isPollingActive == false)
		stoppable.stop()
		#expect(stoppable.isMonitoringActive == false)
		#expect(stoppable.isPollingActive == false)

		preferences.pause(for: 0.05)
		RunLoop.main.run(until: Date().addingTimeInterval(0.1))
		#expect(stoppable.isMonitoringActive == false)
		#expect(stoppable.isPollingActive == false)
	}

	@Test func adminPromptApprovalSuspendsOnLockAndSleepAndIgnoresNonAgentWorkspaceEvents() {
		@MainActor final class ProbeState {
			var agentPIDs: [pid_t] = [4242]
			var isLocked = false
		}
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = true
		let state = ProbeState()
		let workspace = NotificationCenter()
		let distributed = NotificationCenter()

		let service = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { state.agentPIDs },
			isScreenLockedProvider: { state.isLocked },
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { service.stop() }

		service.start()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == true)

		// Screen lock notification disarms monitoring and safety polling immediately.
		state.isLocked = true
		distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)

		// Unlocking restores monitoring and safety polling if SecurityAgent is running.
		state.isLocked = false
		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == true)

		// System sleep suspends monitoring & polling; wake restores them.
		workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)
		workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == true)

		// Non-SecurityAgent launch/termination does not spuriously arm polling when agentPIDs is empty.
		state.agentPIDs = []
		service.syncTimerState()
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == false)
		workspace.post(
			name: NSWorkspace.didLaunchApplicationNotification,
			object: nil,
			userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current]
		)
		#expect(service.isPollingActive == false)

		// Starting while locked keeps monitoring & polling off until unlocked.
		state.isLocked = true
		let lockedAtStart = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [5151] },
			isScreenLockedProvider: { state.isLocked },
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { lockedAtStart.stop() }
		lockedAtStart.start()
		#expect(lockedAtStart.isMonitoringActive == false)
		#expect(lockedAtStart.isPollingActive == false)

		state.isLocked = false
		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(lockedAtStart.isMonitoringActive == true)
		#expect(lockedAtStart.isPollingActive == true)
	}

	@Test func adminPromptApprovalRetriesUnlockLagAndCancelsRetryOnLockSleepOrStop() async {
		@MainActor final class ProbeState {
			var agentPIDs: [pid_t] = [4242]
			var isLocked = true
		}
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = true
		let state = ProbeState()
		let workspace = NotificationCenter()
		let distributed = NotificationCenter()

		let service = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { state.agentPIDs },
			isScreenLockedProvider: { state.isLocked },
			unlockRetryInterval: .milliseconds(20),
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { service.stop() }

		service.start()
		#expect(service.isMonitoringActive == false)

		// 1. Lock, then post screenIsUnlocked while CGSSessionScreenIsLocked still lags as true.
		distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
		#expect(service.isUnlockRetryActiveForTesting == false)

		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(service.isMonitoringActive == false)
		#expect(service.isPollingActive == false)
		#expect(service.isUnlockRetryActiveForTesting == true)

		// Flip session lock to false shortly after; bounded retry must automatically arm monitoring & polling.
		try? await Task.sleep(for: .milliseconds(35))
		state.isLocked = false
		let armDeadline = ContinuousClock.now.advanced(by: .seconds(2))
		while (!service.isPollingActive || service.isUnlockRetryActiveForTesting)
			&& ContinuousClock.now < armDeadline
		{
			try? await Task.sleep(for: .milliseconds(10))
		}
		#expect(service.isMonitoringActive == true)
		#expect(service.isPollingActive == true)
		#expect(service.isUnlockRetryActiveForTesting == false)

		// 2. Retry task cancels cleanly on screen lock, system sleep, and stop().
		state.isLocked = true
		distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(service.isUnlockRetryActiveForTesting == true)
		distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
		#expect(service.isUnlockRetryActiveForTesting == false)

		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(service.isUnlockRetryActiveForTesting == true)
		workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
		#expect(service.isUnlockRetryActiveForTesting == false)

		workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
		#expect(service.isUnlockRetryActiveForTesting == true)
		service.stop()
		#expect(service.isUnlockRetryActiveForTesting == false)

		// 3. Bounded retry exhausts cleanly if session lock never clears.
		let bounded = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { true },
			unlockRetryInterval: .milliseconds(5),
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { bounded.stop() }
		bounded.start()
		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		#expect(bounded.isUnlockRetryActiveForTesting == true)
		let exhaustDeadline = ContinuousClock.now.advanced(by: .seconds(2))
		while bounded.isUnlockRetryActiveForTesting && ContinuousClock.now < exhaustDeadline {
			try? await Task.sleep(for: .milliseconds(10))
		}
		#expect(bounded.isUnlockRetryActiveForTesting == false)
		#expect(bounded.isMonitoringActive == false)
	}

	@Test func adminPromptApprovalClearsFrontmostAttributionOnTeardown() {
		@MainActor final class ProbeState {
			var isLocked = false
		}
		let preferences = makeIsolatedPreferences()
		preferences.approveAdminPrompts = true
		let state = ProbeState()
		let workspace = NotificationCenter()
		let distributed = NotificationCenter()
		let currentApp = NSRunningApplication.current

		let service = AdminPromptApproval(
			preferences: preferences,
			isPasswordReplayEnabled: { true },
			executionPolicy: .normal,
			runningSecurityAgentsProvider: { [] },
			isScreenLockedProvider: { state.isLocked },
			workspaceCenter: workspace,
			distributedCenter: distributed
		)
		defer { service.stop() }

		service.start()
		#expect(service.isMonitoringActive == true)

		func recordCurrentAppAsFrontmost() {
			workspace.post(
				name: NSWorkspace.didActivateApplicationNotification,
				object: nil,
				userInfo: [NSWorkspace.applicationUserInfoKey: currentApp]
			)
			#expect(AdminPromptApproval.frontmostAttributionForTesting.pid == currentApp.processIdentifier)
			#expect(AdminPromptApproval.frontmostAttributionForTesting.bundleID == currentApp.bundleIdentifier)
		}

		// Screen lock clears attribution.
		recordCurrentAppAsFrontmost()
		state.isLocked = true
		distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
		#expect(AdminPromptApproval.frontmostAttributionForTesting.bundleID == nil)
		#expect(AdminPromptApproval.frontmostAttributionForTesting.pid == nil)

		// Unlock -> record -> timed pause clears attribution.
		state.isLocked = false
		distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
		recordCurrentAppAsFrontmost()
		preferences.pause(for: 60)
		#expect(AdminPromptApproval.frontmostAttributionForTesting.bundleID == nil)
		#expect(AdminPromptApproval.frontmostAttributionForTesting.pid == nil)

		// Resume -> record -> stop clears attribution.
		preferences.resume()
		recordCurrentAppAsFrontmost()
		service.stop()
		#expect(AdminPromptApproval.frontmostAttributionForTesting.bundleID == nil)
		#expect(AdminPromptApproval.frontmostAttributionForTesting.pid == nil)
	}

	// MARK: - SettingsView External Refresh Coalescing

	@Test func externalRefreshCoalescerSuppressesBurstsWithinWindowAndAllowsForcedOrExpiredRefreshes() {
		var coalescer = ExternalRefreshCoalescer(minimumInterval: .milliseconds(150))
		let t0 = ContinuousClock.now

		#expect(coalescer.shouldRefresh(now: t0) == true)
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(10))) == false)
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(149))) == false)
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(150))) == true)

		// Explicit post-action refresh overrides the coalesce window.
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(160)), force: true) == true)
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(200))) == false)

		// Disappear/reset clears the window.
		coalescer.reset()
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(205))) == true)
	}

	@Test func externalRefreshCoalescerSupportsPrimedInitialStateWithoutImmediateDuplicateRefresh() {
		let t0 = ContinuousClock.now
		var coalescer = ExternalRefreshCoalescer(minimumInterval: .milliseconds(150), primedAt: t0)
		// Immediate .onAppear right after init is coalesced.
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(20))) == false)
		// Explicit forced refresh after a user action still runs.
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(30)), force: true) == true)
		// Window expiry runs normally.
		#expect(coalescer.shouldRefresh(now: t0.advanced(by: .milliseconds(200))) == true)
	}

	// MARK: - LockWatcher Watchdog Schedule & Camera Hot-Plug Waiter

	@Test func unlockWatchdogScheduleBacksOffWhenLockedIdleAndStaysFastOnFirstUnlockReading() {
		// First 10 s after lock: 1 s polling
		let early = UnlockWatchdogSchedule.nextSleep(elapsedLocked: .seconds(2), unlockedStreak: 0)
		#expect(early.interval == .seconds(1))
		#expect(early.tolerance == .milliseconds(200))

		let boundary = UnlockWatchdogSchedule.nextSleep(elapsedLocked: .seconds(10), unlockedStreak: 0)
		#expect(boundary.interval == .seconds(1))
		#expect(boundary.tolerance == .milliseconds(200))

		// Idle locked (> 10 s) with 0 unlocked readings: 3 s polling with 1 s tolerance
		let idle = UnlockWatchdogSchedule.nextSleep(elapsedLocked: .seconds(30), unlockedStreak: 0)
		#expect(idle.interval == .seconds(3))
		#expect(idle.tolerance == .seconds(1))

		// As soon as 1 unlocked reading is seen, drop back to 1 s verification for the 2nd consecutive check
		let confirming = UnlockWatchdogSchedule.nextSleep(elapsedLocked: .seconds(120), unlockedStreak: 1)
		#expect(confirming.interval == .seconds(1))
		#expect(confirming.tolerance == .milliseconds(100))

		let earlyConfirming = UnlockWatchdogSchedule.nextSleep(elapsedLocked: .seconds(2), unlockedStreak: 1)
		#expect(earlyConfirming.interval == .seconds(1))
		#expect(earlyConfirming.tolerance == .milliseconds(100))
	}

	@Test func hotPlugCameraWaiterWakesOnConnectNotificationRechecksOnTimeoutAndStopsOnCancel() async {
		// 1. Wakes deterministically on AVCaptureDevice.wasConnectedNotification without waiting for deadline.
		let center = NotificationCenter()
		var checks = 0
		var connectedCamera: String?
		let start = ContinuousClock.now
		let connectOutcome = await LockWatcher.waitForHotPluggedCamera(
			until: start.advanced(by: .seconds(5)),
			notificationCenter: center,
			shouldContinue: { true },
			select: { () -> String? in
				checks += 1
				if checks == 1 {
					connectedCamera = "usb-cam-1"
					center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
					return nil
				}
				return connectedCamera
			}
		)
		#expect(connectOutcome == .selected("usb-cam-1"))
		#expect(checks == 2)
		#expect(start.duration(to: .now) < .seconds(2))

		// 2. On timeout without notification, re-checks once at deadline and returns .selected or .timedOut.
		var timeoutChecks = 0
		let timeoutSelected = await LockWatcher.waitForHotPluggedCamera(
			until: ContinuousClock.now.advanced(by: .milliseconds(30)),
			notificationCenter: center,
			shouldContinue: { true },
			select: {
				timeoutChecks += 1
				return timeoutChecks >= 2 ? "late-cam" : nil
			}
		)
		#expect(timeoutSelected == .selected("late-cam"))
		#expect(timeoutChecks == 2)

		var expiredChecks = 0
		let timedOutOutcome = await LockWatcher.waitForHotPluggedCamera(
			until: ContinuousClock.now.advanced(by: .milliseconds(30)),
			notificationCenter: center,
			shouldContinue: { true },
			select: {
				expiredChecks += 1
				return nil as String?
			}
		)
		#expect(timedOutOutcome == .timedOut)
		#expect(expiredChecks == 2)

		// 3. shouldContinue() == false and Task cancellation exit promptly as .stopped.
		let stoppedByPolicy = await LockWatcher.waitForHotPluggedCamera(
			until: ContinuousClock.now.advanced(by: .seconds(5)),
			notificationCenter: center,
			shouldContinue: { false },
			select: { "unused" }
		)
		#expect(stoppedByPolicy == .stopped)

		let cancelStart = ContinuousClock.now
		let waiting = Task {
			await LockWatcher.waitForHotPluggedCamera(
				until: ContinuousClock.now.advanced(by: .seconds(10)),
				notificationCenter: center,
				shouldContinue: { !Task.isCancelled },
				select: { nil as String? }
			)
		}
		try? await Task.sleep(for: .milliseconds(20))
		waiting.cancel()
		let cancelOutcome = await waiting.value
		#expect(cancelOutcome == .stopped)
		#expect(cancelStart.duration(to: .now) < .seconds(2))
	}

	// MARK: - LaunchWarmUpPolicy

	@Test func launchWarmUpPolicyGatesCoreMLWarmUpOnEnrollmentPauseAndActiveFeatures() {
		// Unenrolled or paused -> never warms models at launch
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: false, isPaused: false, executionPolicy: .normal,
				unlockBackend: .keystroke, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == false)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: true, executionPolicy: .normal,
				unlockBackend: .keystroke, walkAwayLock: true, appLockEnabled: true,
				approveAdminPrompts: true, sudoInstalled: true, hasConnectedBrowser: true,
				vaultPasswordFillEnabled: true
			) == false)
		// UI review mode -> never warms models at launch
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .uiReview,
				unlockBackend: .keystroke, walkAwayLock: true, appLockEnabled: true,
				approveAdminPrompts: true, sudoInstalled: true, hasConnectedBrowser: true,
				vaultPasswordFillEnabled: true
			) == false)
		// Enrolled, unpaused, all biometric features off -> skip launch warm-up
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == false)
		// Enrolled, unpaused, at least one biometric feature active -> warm up
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .keystroke, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: true, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: true,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: true, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: true, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: true,
				vaultPasswordFillEnabled: false
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .normal,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: true
			) == true)
		// Scan-only mode still scans on lock/wake when enrolled and unpaused
		#expect(
			LaunchWarmUpPolicy.shouldWarmModelsOnLaunch(
				isEnrolled: true, isPaused: false, executionPolicy: .scanOnly,
				unlockBackend: .none, walkAwayLock: false, appLockEnabled: false,
				approveAdminPrompts: false, sudoInstalled: false, hasConnectedBrowser: false,
				vaultPasswordFillEnabled: false
			) == true)
		// LockScreenSpace pre-creation only when scanning / keystroke unlock can run
		#expect(
			LaunchWarmUpPolicy.shouldPrecreateLockScreenSpace(
				executionPolicy: .normal, passwordReplayEnabled: true, unlockBackend: .keystroke
			) == true)
		#expect(
			LaunchWarmUpPolicy.shouldPrecreateLockScreenSpace(
				executionPolicy: .normal, passwordReplayEnabled: false, unlockBackend: .keystroke
			) == false)
		#expect(
			LaunchWarmUpPolicy.shouldPrecreateLockScreenSpace(
				executionPolicy: .normal, passwordReplayEnabled: true, unlockBackend: .none
			) == false)
		#expect(
			LaunchWarmUpPolicy.shouldPrecreateLockScreenSpace(
				executionPolicy: .uiReview, passwordReplayEnabled: true, unlockBackend: .keystroke
			) == false)
	}
}

// MARK: - BiometricGate Availability Cache

extension IdleEfficiencyTests {
	@Test func biometricGateCachesAvailabilityWithinTTLAndInvalidatesOnReset() {
		defer { BiometricGate.invalidateAvailabilityCacheForTesting() }
		BiometricGate.invalidateAvailabilityCacheForTesting()
		var probes = 0
		let t0 = ContinuousClock.now
		let result1 = BiometricGate.cachedAvailabilityForTesting(ttl: .seconds(5), now: t0) {
			probes += 1
			return true
		}
		let result2 = BiometricGate.cachedAvailabilityForTesting(
			ttl: .seconds(5),
			now: t0.advanced(by: .seconds(4))
		) {
			probes += 1
			return false
		}
		#expect(result1 == true && result2 == true)
		#expect(probes == 1)

		// TTL expiration re-probes.
		let expired = BiometricGate.cachedAvailabilityForTesting(
			ttl: .seconds(5),
			now: t0.advanced(by: .seconds(5))
		) {
			probes += 1
			return false
		}
		#expect(expired == false && probes == 2)

		// Explicit reset invalidates the cache.
		BiometricGate.invalidateAvailabilityCacheForTesting()
		let result3 = BiometricGate.cachedAvailabilityForTesting(
			ttl: .seconds(5),
			now: t0.advanced(by: .seconds(5))
		) {
			probes += 1
			return true
		}
		#expect(result3 == true && probes == 3)

		// NSApplication.didBecomeActiveNotification invalidates the cache.
		NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
		let afterBecomeActive = BiometricGate.cachedAvailabilityForTesting(
			ttl: .seconds(5),
			now: t0.advanced(by: .seconds(5))
		) {
			probes += 1
			return false
		}
		#expect(afterBecomeActive == false && probes == 4)
	}
}

// MARK: - Notch Slider Draft Commits

extension IdleEfficiencyTests {
	@Test func notchSliderDraftCommitSkipsUnchangedPreferencesAndWritesChangedFields() {
		let suiteName = "com.pearleseed.gaze.tests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suiteName)!
		defaults.removePersistentDomain(forName: suiteName)
		defer { defaults.removePersistentDomain(forName: suiteName) }

		let preferences = Preferences(defaults: defaults)
		let initialTransparency = preferences.notchTransparency
		let initialHeight = preferences.notchHeightAdjust
		let initialWidth = preferences.notchWidthAdjust

		var defaultsWriteNotifications = 0
		let token = NotificationCenter.default.addObserver(
			forName: UserDefaults.didChangeNotification,
			object: defaults,
			queue: nil
		) { _ in
			MainActor.assumeIsolated {
				defaultsWriteNotifications += 1
			}
		}
		defer { NotificationCenter.default.removeObserver(token) }

		// Flushing unchanged drafts performs zero UserDefaults writes.
		NotchSettingsSection.commitDraftsIfChanged(
			transparency: initialTransparency,
			heightAdjust: initialHeight,
			widthAdjust: initialWidth,
			to: preferences
		)
		#expect(defaultsWriteNotifications == 0)

		// Updating only one draft writes only that single preference key.
		NotchSettingsSection.commitDraftsIfChanged(
			transparency: 0.72,
			heightAdjust: initialHeight,
			widthAdjust: initialWidth,
			to: preferences
		)
		#expect(preferences.notchTransparency == 0.72)
		#expect(defaultsWriteNotifications == 1)

		// Subsequent flush with the same drafts performs zero writes.
		NotchSettingsSection.commitDraftsIfChanged(
			transparency: 0.72,
			heightAdjust: initialHeight,
			widthAdjust: initialWidth,
			to: preferences
		)
		#expect(defaultsWriteNotifications == 1)

		// Updating size adjustments writes each changed field once.
		NotchSettingsSection.commitDraftsIfChanged(
			transparency: 0.72,
			heightAdjust: 6,
			widthAdjust: -12,
			to: preferences
		)
		#expect(preferences.notchHeightAdjust == 6)
		#expect(preferences.notchWidthAdjust == -12)
		#expect(defaultsWriteNotifications == 3)
	}
}

// MARK: - LockoutManager Clean Unlock Fast Path

extension IdleEfficiencyTests {
	@Test func lockoutManagerRecordSuccessSkipsVaultWriteWhenAlreadyClean() {
		var state = LockoutManager.State()
		var loadCalls = 0
		var saveCalls = 0
		let lockout = LockoutManager(
			load: {
				loadCalls += 1
				return state
			},
			save: { newState in
				saveCalls += 1
				state = newState
			}
		)
		let loadsAfterInit = loadCalls
		lockout.recordSuccess()
		#expect(loadCalls == loadsAfterInit)
		#expect(saveCalls == 0)

		lockout.recordFailure()
		let loadsAfterFailure = loadCalls
		let savesAfterFailure = saveCalls
		lockout.recordSuccess()
		#expect(loadCalls > loadsAfterFailure)
		#expect(saveCalls == savesAfterFailure + 1)

		// Calling recordSuccess again when already cleared does not load or write again.
		let loadsAfterClear = loadCalls
		lockout.recordSuccess()
		#expect(loadCalls == loadsAfterClear)
		#expect(saveCalls == savesAfterFailure + 1)
	}
}
