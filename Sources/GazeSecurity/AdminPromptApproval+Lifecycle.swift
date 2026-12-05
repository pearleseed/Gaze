import AppKit
import ApplicationServices
import GazeCore
import os

extension AdminPromptApproval {
	internal func attachPowerAndLockObserversIfNeeded() {
		if powerObservers.isEmpty {
			for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
				powerObservers.append(
					workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
						MainActor.assumeIsolated {
							guard let self else { return }
							self.isSleeping = true
							self.syncTimerState()
						}
					}
				)
			}
			for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
				powerObservers.append(
					workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
						MainActor.assumeIsolated {
							guard let self else { return }
							self.isSleeping = false
							self.syncTimerState()
						}
					}
				)
			}
		}
		if lockObservers.isEmpty {
			lockObservers.append(
				distributedCenter.addObserver(
					forName: Notification.Name("com.apple.screenIsLocked"),
					object: nil,
					queue: .main
				) { [weak self] _ in
					MainActor.assumeIsolated {
						guard let self else { return }
						self.isLockedByNotification = true
						self.syncTimerState()
					}
				}
			)
			lockObservers.append(
				distributedCenter.addObserver(
					forName: Notification.Name("com.apple.screenIsUnlocked"),
					object: nil,
					queue: .main
				) { [weak self] _ in
					MainActor.assumeIsolated {
						guard let self else { return }
						self.isLockedByNotification = false
						self.cancelUnlockRetry()
						self.syncTimerState()
					}
				}
			)
		}
	}

	internal func attachMonitoringObserversIfNeeded() {
		if activationObserver == nil {
			activationObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didActivateApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				let bundleID = app?.bundleIdentifier
				let pid = app?.processIdentifier
				MainActor.assumeIsolated {
					guard let self, self.isMonitoringActive else { return }
					if let pid, bundleID != Self.agentIdentifier {
						Self.frontmostBundleID = bundleID
						Self.frontmostPID = pid
					} else if bundleID == Self.agentIdentifier {
						self.syncTimerState()
					}
				}
			}
		}
		if launchObserver == nil {
			launchObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didLaunchApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				guard app?.bundleIdentifier == Self.agentIdentifier else { return }
				MainActor.assumeIsolated {
					self?.syncTimerState()
				}
			}
		}
		if terminateObserver == nil {
			terminateObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didTerminateApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				guard app?.bundleIdentifier == Self.agentIdentifier else { return }
				let pid = app?.processIdentifier
				MainActor.assumeIsolated {
					guard let self else { return }
					if let pid, let observer = self.axObservers.removeValue(forKey: pid) {
						observer.invalidate()
					}
					self.handled.removeAll { !Self.isOpen($0) }
					self.syncTimerState()
				}
			}
		}
	}

	internal func tearDownActiveMonitoring() {
		wasMonitoringActive = false
		Self.frontmostBundleID = nil
		Self.frontmostPID = nil
		timer?.invalidate()
		timer = nil
		approveGeneration &+= 1
		approveTask?.cancel()
		approveTask = nil
		busy = false
		for observer in axObservers.values {
			observer.invalidate()
		}
		axObservers.removeAll()
		handled.removeAll()
		if let activationObserver {
			workspaceCenter.removeObserver(activationObserver)
			self.activationObserver = nil
		}
		if let launchObserver {
			workspaceCenter.removeObserver(launchObserver)
			self.launchObserver = nil
		}
		if let terminateObserver {
			workspaceCenter.removeObserver(terminateObserver)
			self.terminateObserver = nil
		}
	}

	internal func tearDownPowerAndLockObservers() {
		cancelUnlockRetry()
		isSleeping = false
		isLockedByNotification = false
		for observer in powerObservers {
			workspaceCenter.removeObserver(observer)
		}
		powerObservers.removeAll()
		for observer in lockObservers {
			distributedCenter.removeObserver(observer)
		}
		lockObservers.removeAll()
	}

	internal func tearDownTimersAndObservers() {
		resumeTimer?.invalidate()
		resumeTimer = nil
		cancelUnlockRetry()
		tearDownActiveMonitoring()
		tearDownPowerAndLockObservers()
		if let preferenceObserver {
			NotificationCenter.default.removeObserver(preferenceObserver)
			self.preferenceObserver = nil
		}
		if let passwordReplayObserver {
			NotificationCenter.default.removeObserver(passwordReplayObserver)
			self.passwordReplayObserver = nil
		}
	}

	internal func cancelUnlockRetry() {
		unlockRetryGeneration &+= 1
		unlockRetryTask?.cancel()
		unlockRetryTask = nil
	}

	internal func scheduleUnlockRetryIfNeeded() {
		guard unlockRetryTask == nil else { return }
		unlockRetryGeneration &+= 1
		let generation = unlockRetryGeneration
		let interval = unlockRetryInterval
		unlockRetryTask = Task { [weak self] in
			for _ in 0..<Self.maxUnlockLagRetries {
				try? await Task.sleep(for: interval)
				guard !Task.isCancelled, let self, self.unlockRetryGeneration == generation else { return }
				self.syncTimerState()
				if self.shouldStopUnlockRetry() {
					break
				}
			}
			guard let self, self.unlockRetryGeneration == generation else { return }
			self.unlockRetryTask = nil
		}
	}

	private func shouldStopUnlockRetry() -> Bool {
		isMonitoringActive
			|| !isStarted
			|| !basePolicyEnabled
			|| isPausedNow
			|| isSleeping
			|| isLockedByNotification
	}

	private func computeResumeDelay() -> TimeInterval? {
		var resumeDelay: TimeInterval?
		if let prefPausedUntil = preferences.pausedUntil {
			let remaining = prefPausedUntil.timeIntervalSinceNow
			if remaining > 0 {
				resumeDelay = max(resumeDelay ?? 0, remaining)
			}
		}
		if let internalPausedUntil = pausedUntil {
			let remainingDuration = ContinuousClock.now.duration(to: internalPausedUntil)
			let seconds =
				Double(remainingDuration.components.seconds)
				+ Double(remainingDuration.components.attoseconds) / 1e18
			if seconds > 0 {
				resumeDelay = max(resumeDelay ?? 0, seconds)
			}
		}
		return resumeDelay
	}

	private func scheduleResumeTimer(after resumeDelay: TimeInterval) {
		tearDownPowerAndLockObservers()
		tearDownActiveMonitoring()
		// Fire slightly past the deadline so `preferences.isPaused` (`pausedUntil > Date()`) reads false.
		let oneShot = Timer(timeInterval: resumeDelay + 0.005, repeats: false) { [weak self] _ in
			MainActor.assumeIsolated { self?.syncTimerState() }
		}
		oneShot.tolerance = resumeDelay > 10 ? min(5.0, resumeDelay * 0.05) : 0
		RunLoop.main.add(oneShot, forMode: .common)
		resumeTimer = oneShot
	}

	package func syncTimerState() {
		resumeTimer?.invalidate()
		resumeTimer = nil

		if let internalPausedUntil = pausedUntil, ContinuousClock.now >= internalPausedUntil {
			pausedUntil = nil
		}

		guard isStarted, basePolicyEnabled else {
			tearDownPowerAndLockObservers()
			tearDownActiveMonitoring()
			return
		}

		if let resumeDelay = computeResumeDelay() {
			scheduleResumeTimer(after: resumeDelay)
			return
		}

		attachPowerAndLockObserversIfNeeded()

		guard isMonitoringActive else {
			tearDownActiveMonitoring()
			if isStarted, basePolicyEnabled, !isPausedNow, !isSleeping, !isLockedByNotification,
				isScreenLockedProvider()
			{
				scheduleUnlockRetryIfNeeded()
			} else {
				cancelUnlockRetry()
			}
			return
		}
		cancelUnlockRetry()

		let becomingActive = !wasMonitoringActive
		wasMonitoringActive = true

		if becomingActive,
			let front = NSWorkspace.shared.frontmostApplication,
			front.bundleIdentifier != Self.agentIdentifier
		{
			Self.frontmostBundleID = front.bundleIdentifier
			Self.frontmostPID = front.processIdentifier
		}

		attachMonitoringObserversIfNeeded()

		let agentPIDs = runningSecurityAgentsProvider()
		syncAXObservers(for: agentPIDs)
		syncSafetyTimer(hasAgents: !agentPIDs.isEmpty)

		if becomingActive || !agentPIDs.isEmpty {
			poll()
		}
	}

	private func syncAXObservers(for agentPIDs: [pid_t]) {
		let activeSet = Set(agentPIDs)
		for (pid, observer) in axObservers where !activeSet.contains(pid) {
			observer.invalidate()
			axObservers.removeValue(forKey: pid)
		}
		guard AXIsProcessTrusted() else { return }
		for pid in agentPIDs where axObservers[pid] == nil {
			if let observer = ManagedAXObserver.create(
				pid: pid,
				notifications: [
					kAXWindowCreatedNotification,
					kAXFocusedWindowChangedNotification,
					kAXUIElementDestroyedNotification,
				],
				onEvent: { [weak self] notification in
					guard let self else { return }
					if notification == kAXUIElementDestroyedNotification {
						self.handled.removeAll { !Self.isOpen($0) }
					}
					self.poll()
				}
			) {
				axObservers[pid] = observer
			}
		}
	}

	private func syncSafetyTimer(hasAgents: Bool) {
		if hasAgents {
			guard timer == nil else { return }
			let safetyTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
				MainActor.assumeIsolated { self?.safetyPollTick() }
			}
			safetyTimer.tolerance = 0.25
			RunLoop.main.add(safetyTimer, forMode: .common)
			self.timer = safetyTimer
		} else {
			timer?.invalidate()
			timer = nil
			handled.removeAll()
		}
	}

	private func safetyPollTick() {
		let agentPIDs = runningSecurityAgentsProvider()
		guard isMonitoringActive, !agentPIDs.isEmpty else {
			syncTimerState()
			return
		}
		syncAXObservers(for: agentPIDs)
		poll()
	}
}
