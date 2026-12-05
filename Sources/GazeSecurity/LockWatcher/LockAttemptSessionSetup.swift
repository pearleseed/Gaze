import AVFoundation
import AppKit
import Foundation
import GazeCamera
import GazeCore
import GazeRecognition
import os

extension LockWatcher {
	/// Everything one unlock attempt needs once its camera and models are ready.
	internal struct LockAttemptSession {
		let camera: CameraController
		let requestedAt: ContinuousClock.Instant
		let inputMonitor: LockAttemptInputMonitor
		let evaluator: UnlockFrameEvaluator
		let challenge: LivenessChallenge?
		let challengeGate: UnlockChallengeGate
	}

	private enum CameraSelectionOutcome {
		case selected(allowExternal: Bool, available: [String], choice: (cameraID: String, faceIDs: [UUID]))
		case unavailable
		case stopped
	}

	/// Validates attempt prerequisites, warms up models, and starts or adopts the pinned camera.
	internal func prepareAttemptSession(
		inputBaseline: LockAttemptInputMonitor.Baseline,
		identifier: UUID,
		telemetry: LockAttemptTelemetry,
		prestarted: (camera: CameraController, started: Task<Void, Never>)?
	) async -> LockAttemptSession? {
		// Any early return below must not leave the early-started camera running.
		var adoptedPrestarted = false
		defer {
			if !adoptedPrestarted, let prestarted {
				prestarted.started.cancel()
				prestarted.camera.stop()
			}
		}
		guard UnlockGuard.embedderBlocker() == nil, store.isEnrolled, !store.isCorrupted,
			let lockedSession = LockedConsoleSession.current()
		else {
			telemetry.report(.verificationUnavailable)
			return nil
		}

		let selection = await selectCameraForAttempt(identifier: identifier)
		let allowExternal: Bool
		let available: [String]
		let choice: (cameraID: String, faceIDs: [UUID])
		switch selection {
		case .selected(let ext, let avail, let picked):
			allowExternal = ext
			available = avail
			choice = picked
		case .unavailable:
			telemetry.report(.cameraUnavailable)
			cameraFailed = true
			return nil
		case .stopped:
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
		let inputMonitor = LockAttemptInputMonitor(
			watcher: self, identifier: identifier, baseline: inputBaseline, context: context)
		guard inputMonitor.requestIsCurrent() else {
			capsule.hide()
			return nil
		}

		// Load the models off the main actor while capture starts. A failed or cancelled
		// camera start can stand down without waiting for model loading to finish.
		let embedder = store.embedder
		let warmUp = Self.startModelWarmUp(embedder: embedder, movementCount: movementCount)
		defer { warmUp.cancel() }

		let camera = prestarted?.camera ?? CameraController(accessScope: .lockScreen)
		adoptedPrestarted = true
		let cameraRequestedAt = ContinuousClock.now
		let spoof = await startCameraAndAwaitWarmUp(
			camera: camera,
			pinnedCamera: context.pinnedCamera,
			requestedAt: cameraRequestedAt,
			inputMonitor: inputMonitor,
			telemetry: telemetry,
			prestartedStart: prestarted?.started,
			warmUp: warmUp
		)

		guard inputMonitor.requestIsCurrent() else {
			camera.stop()
			return nil
		}
		guard camera.state == .running, camera.boundDeviceID == context.pinnedCamera else {
			Self.logger.error(
				"Camera unavailable before scanning: \(String(describing: camera.state), privacy: .private)")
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
		let evaluator = UnlockFrameEvaluator(
			embedder: embedder,
			faces: store.faces.filter { $0.isEnabled && context.enrolledFaces.contains($0.id) },
			antiSpoof: antiSpoof, allowsMaskUnlock: context.maskUnlock)
		// Under Reduce Motion there is no moving light: Follow the light is left out and
		// the other offered movements are asked for instead.
		let challenge: LivenessChallenge? = LivenessChallenge(
			allowsLook: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
		let challengeGate = UnlockChallengeGate(requiredActions: context.movementCount.rawValue)
		return LockAttemptSession(
			camera: camera, requestedAt: cameraRequestedAt, inputMonitor: inputMonitor,
			evaluator: evaluator, challenge: challenge, challengeGate: challengeGate)
	}

	private func selectCameraForAttempt(identifier: UUID) async -> CameraSelectionOutcome {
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
					return .stopped
				}
			}
		}
		guard let choice = selected, !choice.cameraID.isEmpty else {
			return .unavailable
		}
		return .selected(allowExternal: allowExternal, available: available, choice: choice)
	}

	private static func startModelWarmUp(
		embedder: any FaceEmbedder,
		movementCount: Preferences.UnlockMovementCount
	) -> Task<SpoofDetector?, Never> {
		Task.detached(priority: .userInitiated) { () -> SpoofDetector? in
			guard !Task.isCancelled else { return nil }
			let spoof = SpoofDetector.shared
			guard !Task.isCancelled, let spoof else { return nil }
			embedder.warmUp()
			guard !Task.isCancelled else { return nil }
			spoof.warmUp()
			if movementCount != .none, !Task.isCancelled { IrisLocator.warmUp() }
			return spoof
		}
	}

	private func startCameraAndAwaitWarmUp(
		camera: CameraController,
		pinnedCamera: String,
		requestedAt cameraRequestedAt: ContinuousClock.Instant,
		inputMonitor: LockAttemptInputMonitor,
		telemetry: LockAttemptTelemetry,
		prestartedStart: Task<Void, Never>?,
		warmUp: Task<SpoofDetector?, Never>
	) async -> SpoofDetector? {
		let showFirstFrame: @MainActor (ContinuousClock.Instant) -> Void = { [weak camera] capturedAt in
			let now = ContinuousClock.now
			guard let camera, camera.state == .running, camera.boundDeviceID == pinnedCamera,
				camera.lastFrameCapturedAt == capturedAt, capturedAt <= now,
				capturedAt.duration(to: now) <= CameraFrameLease.maximumAge,
				inputMonitor.requestIsCurrent()
			else { return }
			camera.onFrameAnalyzed = nil
			if self.cameraRunningAt == nil { self.cameraRunningAt = now }
			telemetry.recordFirstFrameIfNeeded(cameraRequestedAt: cameraRequestedAt, camera: camera)
		}
		camera.onFrameAnalyzed = { _, _, capturedAt in showFirstFrame(capturedAt) }
		defer { camera.onFrameAnalyzed = nil }
		if let capturedAt = camera.lastFrameCapturedAt { showFirstFrame(capturedAt) }

		let started = prestartedStart ?? Task { await camera.start(pinnedDeviceID: pinnedCamera) }
		let inputCheck = Task {
			while !Task.isCancelled {
				do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
				if !inputMonitor.manualInputIsClear() {
					started.cancel()
					warmUp.cancel()
					camera.stop()
					return
				}
			}
		}
		defer { inputCheck.cancel() }
		return await withTaskCancellationHandler {
			await started.value
			guard !Task.isCancelled, camera.state == .running,
				camera.boundDeviceID == pinnedCamera
			else { return nil as SpoofDetector? }
			if cameraRunningAt == nil { cameraRunningAt = .now }
			return await warmUp.value
		} onCancel: {
			started.cancel()
			warmUp.cancel()
			inputCheck.cancel()
			Task { @MainActor in camera.stop() }
		}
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
			do { try await ContinuousClock().sleep(until: deadline) } catch { return }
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
			UnlockExecutionPolicy.current.permitsScanning(
				passwordReplayEnabled: PasswordReplaySafety.isEnabled,
				keystrokeSelected: Preferences.shared.unlockBackend == .keystroke),
			Preferences.shared.unlockMovementCount == context.movementCount,
			(Preferences.shared.unlockWithMask && Preferences.shared.unlockMovementCount != .none)
				== context.maskUnlock,
			Embedders.best().identifier == context.entryEmbedder,
			!watcher.store.isCorrupted, Preferences.shared.allowExternalCamera == context.allowExternal
		else { return false }
		return true
	}

	private func liveContextIsCurrent(now: ContinuousClock.Instant = .now) -> Bool {
		guard LockedConsoleSession.current() == context.lockedSession,
			let current = watcher.store.unlockCamera(
				allowExternal: context.allowExternal, available: context.available),
			current.cameraID == context.pinnedCamera, current.faceIDs == context.enrolledFaces
		else { return false }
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
				current.rightClicks == spaceBaseline.rightClicks
			{
				unexplainedKeySince = nil
				spaceBaseline = current
				spaceBaselinePresses = watcher.spacePresses
				inputGuard = LockScreenInputGuard(initial: current)
				return true
			}
			if watcher.spaceMonitor.isListening,
				current.keys == spaceBaseline.keys &+ 1,
				current.leftClicks == spaceBaseline.leftClicks,
				current.rightClicks == spaceBaseline.rightClicks
			{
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
		LockWatcher.logger.notice(
			"Manual input observed (keys +\(current.keys &- self.spaceBaseline.keys), spaces +\(self.watcher.spacePresses - self.spaceBaselinePresses), other keys +\(self.watcher.spaceMonitor.otherKeyDowns - self.otherKeysBaseline), clicks +\(current.leftClicks &- self.spaceBaseline.leftClicks)/\(current.rightClicks &- self.spaceBaseline.rightClicks)); yielding to macOS authentication."
		)
		LockWatcher.manualInputObserved = true
		LockScanDiagnostics.shared.record(.manualInput, for: identifier)
		watcher.capsule.hide()
	}

	func evidenceIsCurrent(
		camera: CameraController, sampleContinuity: UInt64, sampleCapturedAt: ContinuousClock.Instant,
		challengeGate: UnlockChallengeGate
	) -> Bool {
		guard contextIsCurrent() else { return false }
		let now = ContinuousClock.now
		return challengeGate.isVerified && camera.state == .running
			&& camera.evidenceContinuity.permits(sampleContinuity, at: now)
			&& camera.boundDeviceID == context.pinnedCamera && watcher.capsule.canPresentGuidance
			&& sampleCapturedAt <= now && sampleCapturedAt.duration(to: now) <= CameraFrameLease.maximumAge
	}

	func proofStillCurrent(
		camera: CameraController, sampleContinuity: UInt64, sampleCapturedAt: ContinuousClock.Instant,
		challengeGate: UnlockChallengeGate
	) -> Bool {
		manualInputIsClear() && unexplainedKeySince == nil
			&& evidenceIsCurrent(
				camera: camera, sampleContinuity: sampleContinuity,
				sampleCapturedAt: sampleCapturedAt, challengeGate: challengeGate)
	}
}
