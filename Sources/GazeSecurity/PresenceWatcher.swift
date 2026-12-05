import AVFoundation
import AppKit
import CoreGraphics
import GazeCamera
import GazeCore
import GazeRecognition
import IOKit.pwr_mgt
import Observation
import os

/// Uses input inactivity to trigger a bounded camera check. Only sustained,
/// fresh no-face evidence may request a lock. Any face cancels the check;
/// this feature detects presence, not identity.
@Observable
@MainActor
package final class PresenceWatcher {

	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Presence")

	private static let armIdle = PresenceCheckSchedule.idleRequired
	private static let tick: Duration = .seconds(15)
	private static let absenceRequired: Duration = .seconds(4)
	private static let startupAllowance: Duration = .seconds(6)
	private static let sampleInterval: Duration = .milliseconds(800)

	private let store: FaceEnrollmentStore
	private let idleSecondsProvider: @MainActor () -> TimeInterval
	private let isScreenLockedProvider: @MainActor () -> Bool
	private let displaySleepPreventedProvider: @MainActor () -> Bool
	private let isEnabledProvider: @MainActor () -> Bool
	private let permissionsGrantedProvider: @MainActor () -> Bool
	private let onLeaseCreatedForTesting: (@MainActor () -> Void)?
	private let workspaceCenter: NotificationCenter
	private let distributedCenter: NotificationCenter
	private var loop: Task<Void, Never>?
	private var confirmationGeneration: UInt64?
	private var generation: UInt64 = 0
	private var activeCamera: CameraController?
	private var schedule = PresenceCheckSchedule()
	private var isStarted = false
	private var isSuspended = false
	private var workspaceObservers: [NSObjectProtocol] = []
	private var distributedObservers: [NSObjectProtocol] = []

	package var isSuspendedForTesting: Bool { isSuspended }

	package init(
		store: FaceEnrollmentStore,
		idleSecondsProvider: @escaping @MainActor () -> TimeInterval = PresenceWatcher.defaultIdleSeconds,
		isScreenLockedProvider: @escaping @MainActor () -> Bool = PresenceWatcher.defaultIsScreenLocked,
		displaySleepPreventedProvider: @escaping @MainActor () -> Bool = PresenceWatcher.defaultDisplaySleepIsPrevented,
		isEnabledProvider: @escaping @MainActor () -> Bool = {
			Preferences.shared.walkAwayLock && !Preferences.shared.isPaused
		},
		permissionsGrantedProvider: @escaping @MainActor () -> Bool = {
			AXIsProcessTrusted() && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
		},
		onLeaseCreatedForTesting: (@MainActor () -> Void)? = nil,
		workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
		distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
	) {
		self.store = store
		self.idleSecondsProvider = idleSecondsProvider
		self.isScreenLockedProvider = isScreenLockedProvider
		self.displaySleepPreventedProvider = displaySleepPreventedProvider
		self.isEnabledProvider = isEnabledProvider
		self.permissionsGrantedProvider = permissionsGrantedProvider
		self.onLeaseCreatedForTesting = onLeaseCreatedForTesting
		self.workspaceCenter = workspaceCenter
		self.distributedCenter = distributedCenter
	}

	isolated deinit {
		stop()
	}

	package func start() {
		guard !isStarted else { return }
		isStarted = true
		isSuspended = isScreenLockedProvider()
		installObservers()
		if !isSuspended {
			spawnLoop()
		}
		Self.logger.notice("Walk-away locking enabled; camera checks require idle input and permissions.")
	}

	package func stop() {
		isStarted = false
		isSuspended = false
		removeObservers()
		cancelLoopAndCamera()
		schedule = PresenceCheckSchedule()
	}

	private func suspend() {
		guard isStarted, !isSuspended else { return }
		isSuspended = true
		cancelLoopAndCamera()
	}

	private func resume() {
		guard isStarted, isSuspended else { return }
		isSuspended = false
		spawnLoop()
	}

	private func cancelLoopAndCamera() {
		generation &+= 1
		loop?.cancel()
		loop = nil
		activeCamera?.stop()
		activeCamera = nil
		confirmationGeneration = nil
	}

	private func spawnLoop() {
		guard isStarted, !isSuspended, loop == nil else { return }
		generation &+= 1
		let runningGeneration = generation
		loop = Task { [weak self] in
			while !Task.isCancelled {
				guard let self, self.generation == runningGeneration else { return }
				let nextSleep = self.schedule.nextSleepDuration(
					idleSeconds: self.idleSecondsProvider(),
					at: .now
				)
				if nextSleep > .zero {
					try? await Task.sleep(for: nextSleep, tolerance: min(.seconds(5), nextSleep / 4))
					guard !Task.isCancelled, self.generation == runningGeneration else { return }
					continue
				}
				let didRunCheck = await self.tickOnce()
				guard !Task.isCancelled, self.generation == runningGeneration else { return }
				if !didRunCheck {
					try? await Task.sleep(for: Self.tick, tolerance: min(.seconds(5), Self.tick / 4))
				}
			}
		}
	}

	private func installObservers() {
		guard workspaceObservers.isEmpty, distributedObservers.isEmpty else { return }
		distributedObservers.append(
			distributedCenter.addObserver(
				forName: Notification.Name("com.apple.screenIsLocked"),
				object: nil,
				queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.suspend() }
			}
		)
		distributedObservers.append(
			distributedCenter.addObserver(
				forName: Notification.Name("com.apple.screenIsUnlocked"),
				object: nil,
				queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated { self?.resume() }
			}
		)
		for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
			workspaceObservers.append(
				workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
					MainActor.assumeIsolated { self?.suspend() }
				}
			)
		}
		for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
			workspaceObservers.append(
				workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
					MainActor.assumeIsolated { self?.resume() }
				}
			)
		}
	}

	private func removeObservers() {
		for observer in workspaceObservers { workspaceCenter.removeObserver(observer) }
		workspaceObservers.removeAll()
		for observer in distributedObservers { distributedCenter.removeObserver(observer) }
		distributedObservers.removeAll()
	}

	// MARK: - The check

	@discardableResult
	private func tickOnce() async -> Bool {
		let idleSeconds = idleSecondsProvider()
		guard schedule.permits(idleSeconds: idleSeconds, at: .now),
			confirmationGeneration == nil,
			UnlockExecutionPolicy.current.permitsAutomaticLocking,
			isEnabledProvider(),
			!isScreenLockedProvider(),
			idleSeconds >= Self.armIdle,
			permissionsGrantedProvider()
		else { return false }

		let session = AutofillSessionLease()
		onLeaseCreatedForTesting?()
		defer { session.invalidate() }
		let myGeneration = generation
		guard decision(generation: myGeneration, session: session, absenceProven: true).allowsLock else { return false }

		confirmationGeneration = myGeneration
		defer {
			// A stopped task must not clear a newer check's state or retry deadline.
			if confirmationGeneration == myGeneration {
				confirmationGeneration = nil
				schedule.finished(at: .now)
			}
		}
		guard let capturedAt = await confirmedAbsence(generation: myGeneration, session: session) else { return true }
		let now = ContinuousClock.now
		guard
			decision(
				generation: myGeneration, session: session,
				absenceProven: capturedAt <= now && capturedAt.duration(to: now) <= CameraFrameLease.maximumAge
			).allowsLock
		else { return true }
		Self.logger.notice("Sustained absence detected; requesting screen lock.")
		ScreenLock.now()
		return true
	}

	private func decision(
		generation expected: UInt64, session: AutofillSessionLease,
		absenceProven: Bool
	) -> PresenceLockDecision {
		let enabled = isEnabledProvider()
		return PresenceLockDecision(
			executionPermitsLocking: UnlockExecutionPolicy.current.permitsAutomaticLocking,
			permissionsGranted: permissionsGrantedProvider(),
			walkAwayEnabled: enabled,
			paused: !enabled,
			cancelled: Task.isCancelled,
			generationCurrent: expected == generation,
			sessionUnlockedAndActive: session.isValid && !isScreenLockedProvider(),
			inputIdle: idleSecondsProvider() >= Self.armIdle,
			displayAssertionHeld: displaySleepPreventedProvider(),
			absenceProven: absenceProven)
	}

	private func confirmedAbsence(generation expected: UInt64, session: AutofillSessionLease) async -> ContinuousClock
		.Instant?
	{
		let camera = CameraController(accessScope: .foreground, allowsBystanders: true, analysisMode: .presenceOnly)
		activeCamera = camera
		let startedAt = ContinuousClock.now
		let evidenceDeadline = startedAt.advanced(by: Self.startupAllowance)
		let deadline = evidenceDeadline.advanced(by: Self.absenceRequired)
		var gate = PresenceAbsenceGate(requiredAbsence: Self.seconds(Self.absenceRequired))
		var verdict = PresenceAbsenceGate.Verdict.needMore
		var receivedFrame = false
		var pendingSleep: Task<Void, Never>?
		func wake() {
			pendingSleep?.cancel()
		}
		// Observe each presence-only frame: a face or proven absence immediately wakes
		// the sleep interval so the camera shuts down without waiting out 800 ms.
		camera.onPresenceObserved = { observation in
			guard verdict != .present else { return }
			receivedFrame = true
			verdict = gate.update(
				.init(
					sample: Self.sampleKind(observation.verdict), frameID: observation.frameID,
					capturedAt: Self.seconds(startedAt.duration(to: observation.capturedAt)),
					observedAt: Self.seconds(startedAt.duration(to: .now))))
			if verdict == .present || verdict == .absent {
				wake()
			}
		}
		session.onInvalidation = { [weak camera] in
			camera?.stop()
			wake()
		}
		var startupFinished = false
		let pinnedCamera = Preferences.shared.requireBuiltInCamera ? store.pinnedCameraID : nil
		let startup = Task {
			await camera.start(pinnedDeviceID: pinnedCamera)
			startupFinished = true
			if camera.state != .running { wake() }
		}
		defer {
			pendingSleep?.cancel()
			startup.cancel()
			session.onInvalidation = nil
			camera.onPresenceObserved = nil
			camera.stop()
			if activeCamera === camera { activeCamera = nil }
		}

		while ContinuousClock.now < deadline {
			guard !Task.isCancelled,
				decision(generation: expected, session: session, absenceProven: true).allowsLock
			else { return nil }
			if startupFinished && camera.state != .running { return nil }
			if verdict == .present { return nil }
			if verdict == .absent {
				guard camera.state == .running, camera.absence == .noFace,
					let capturedAt = camera.lastFrameCapturedAt
				else { return nil }
				let now = ContinuousClock.now
				return capturedAt <= now && capturedAt.duration(to: now) <= CameraFrameLease.maximumAge
					? capturedAt : nil
			}
			if !receivedFrame && ContinuousClock.now >= evidenceDeadline { return nil }
			let nextCheckpoint = receivedFrame ? deadline : min(evidenceDeadline, deadline)
			let remaining = ContinuousClock.now.duration(to: nextCheckpoint)
			guard remaining > .zero else { continue }
			let sleepTask = Task { @MainActor in
				_ = try? await Task.sleep(for: min(Self.sampleInterval, remaining))
			}
			pendingSleep = sleepTask
			await withTaskCancellationHandler {
				await sleepTask.value
			} onCancel: {
				sleepTask.cancel()
			}
			pendingSleep = nil
		}
		return nil
	}

	private static func sampleKind(_ verdict: PresenceObservation.Verdict) -> PresenceAbsenceGate.Sample {
		switch verdict {
		case .facePresent:
			return .facePresent
		case .noFace:
			return .noFace
		case .indeterminate:
			return .indeterminate
		}
	}

	// MARK: - System state

	/// Seconds since the last keyboard or pointer event anywhere in the session.
	package static func defaultIdleSeconds() -> TimeInterval {
		// `~0` is the documented "any event type" wildcard; there is no named constant for
		// it, and asking per-type would miss whichever type the user is actually using.
		guard let any = CGEventType(rawValue: ~0) else { return 0 }
		return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
	}

	/// Queries the window server for whether the current session screen is locked.
	package static func defaultIsScreenLocked() -> Bool {
		guard
			let session = CGSessionCopyCurrentDictionary() as? [String: Any],
			let locked = session["CGSSessionScreenIsLocked"] as? Bool
		else {
			return false
		}
		return locked
	}

	private static func seconds(_ duration: Duration) -> TimeInterval {
		let parts = duration.components
		return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1_000_000_000_000_000_000
	}

	/// Display-awake assertions suppress checks; they are not proof of media playback.
	package static func defaultDisplaySleepIsPrevented() -> Bool {
		var byProcess: Unmanaged<CFDictionary>?
		guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
			let processes = byProcess?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
		else {
			// Could not tell. Say yes: failing to lock is a nuisance, locking the Mac of
			// somebody halfway through a film is what gets the feature switched off.
			return true
		}

		let watching: Set<String> = [
			kIOPMAssertionTypePreventUserIdleDisplaySleep as String,
			kIOPMAssertionTypeNoDisplaySleep as String,
		]

		for (_, assertions) in processes {
			for assertion in assertions {
				let type =
					(assertion["AssertionTrueType"] as? String)
					?? (assertion["AssertionType"] as? String)
				if let type, watching.contains(type) {
					let level = assertion[kIOPMAssertionLevelKey as String] as? NSNumber
					if (level?.uint32Value ?? UInt32(kIOPMAssertionLevelOn)) != UInt32(kIOPMAssertionLevelOff) {
						return true
					}
				}
			}
		}
		return false
	}
}
