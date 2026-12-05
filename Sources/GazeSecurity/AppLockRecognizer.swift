import AppKit
import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import os

/// Face recognition for the App Lock shield.
///
/// Reuses the camera and `UnlockFrameEvaluator` with anti-spoof and a 1 s
/// match hold, and no movement challenge, to keep it quick like iOS. A passing
/// face unlocks through the shield's existing `unlockSucceeded()` path.
///
/// After `AppLockStateMachine.maxFaceMisses` misses the face is disabled and
/// only Use Password works, until a successful unlock clears the counter in
/// the state machine. Scans that saw nobody do not count as misses.
@MainActor
package final class AppLockRecognizer {

	/// How long a face must match before it unlocks. Shorter than the main
	/// lock screen's hold because there is no movement challenge here.
	package static let matchHold: Duration = .seconds(1)
	/// How long a scan runs before giving up. Matches the lock screen's
	/// search window.
	package static let searchTimeout: Duration = .seconds(12)

	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "AppLockFace")

	/// Reports scan state to the shield for the caption under the face mark.
	package var onScanState: ((AppLockScanState) -> Void)?

	private let store: FaceEnrollmentStore
	private let machine: AppLockStateMachine
	private var scanTask: Task<Void, Never>?

	package init(store: FaceEnrollmentStore, machine: AppLockStateMachine) {
		self.store = store
		self.machine = machine
	}

	/// Wires shield show to scan start and scan success to the shield's
	/// success path, chaining any previous `faceUnlockAttempt` handler.
	package func attach(to shield: AppLockShield) {
		let previous = shield.faceUnlockAttempt
		shield.faceUnlockAttempt = { [weak self, weak shield] bundleID in
			previous?(bundleID)
			guard let shield else { return }
			self?.startScan(bundleID: bundleID, shield: shield)
		}
		shield.stopFaceScan = { [weak self] in self?.stop() }
		onScanState = { [weak shield] state in shield?.reportScanState(state) }
	}

	/// Starts a scan for the shown shield. No-op when the face is disabled
	/// for the app after too many misses.
	package func startScan(bundleID: String, shield: AppLockShield) {
		stop()
		guard !machine.isFaceDisabled(bundleID) else {
			Self.logger.info("App Lock scan skipped: face disabled for \(bundleID, privacy: .public)")
			onScanState?(.faceDisabled)
			return
		}
		onScanState?(.scanning)
		// Wait for the previous scan's camera to close first. Two sessions at once
		// starved the new one of frames, which read as "camera stalled".
		let previous = finishingTask
		scanGeneration &+= 1
		let myGeneration = scanGeneration
		scanTask = Task { [weak self, weak shield] in
			defer {
				if let self, self.scanGeneration == myGeneration {
					self.finishingTask = nil
				}
			}
			await previous?.value
			guard let self, let shield, !Task.isCancelled else { return }
			await self.runScan(bundleID: bundleID, shield: shield)
		}
		finishingTask = scanTask
	}

	package func stop() {
		scanTask?.cancel()
		scanTask = nil
	}

	isolated deinit {
		stop()
	}

	/// The last scan, kept after `stop()` so the next one can wait for its camera.
	private var finishingTask: Task<Void, Never>?
	private var scanGeneration: UInt64 = 0

	/// How long to start new search windows while the shield is up.
	/// Clicking the face starts looking again.
	package static let lookingLimit: Duration = .seconds(60)
	/// Camera hiccups tolerated in a row before saying the camera is unavailable.
	package static let cameraRetries = 3

	private func runScan(bundleID: String, shield: AppLockShield) async {
		guard !store.isCorrupted, store.isEnrolled else {
			Self.logger.error("App Lock scan unavailable: face not enrolled")
			onScanState?(.unavailable(reason: "Face not set up. Use your password."))
			return
		}
		guard let pinnedCamera = store.pinnedCameraID, !pinnedCamera.isEmpty else {
			Self.logger.error("App Lock scan unavailable: no pinned camera")
			onScanState?(.unavailable(reason: "No camera selected. Use your password."))
			return
		}
		// Fail closed like the lock screen: without anti-spoof there is no
		// face unlock, only Use Password.
		let detector = AntiSpoofGate(spoof: SpoofDetector.shared)
		guard detector.isActive else {
			Self.logger.error("App Lock scan unavailable: anti-spoof inactive")
			onScanState?(.unavailable(reason: "Face check unavailable. Use your password."))
			return
		}
		// Load both models while the camera starts, as the lock screen does. Loading
		// them on the first frame stalls the loop for over a second, which the frame
		// gate reads as a dead camera ("Camera stalled").
		let embedder = store.embedder
		let warmUp = Task.detached(priority: .userInitiated) {
			embedder.warmUp()
			SpoofDetector.shared?.warmUp()
		}
		defer { warmUp.cancel() }
		let lookingDeadline = ContinuousClock.now.advanced(by: Self.lookingLimit)
		let camera = CameraController(accessScope: .lockScreen, allowsBystanders: false)
		var frames = RecognitionFrameGate()
		var hasClaim = false
		func stopCapture() {
			guard hasClaim else { return }
			hasClaim = false
			ForegroundCameraClaim.shared.endAppLockScan()
			camera.stop()
			LockScreenLight.shared.hide()
		}
		defer { stopCapture() }
		var failures = 0
		while !Task.isCancelled, ContinuousClock.now < lookingDeadline {
			if !hasClaim {
				SceneBrightness.reset()
				let alreadyHeld = ForegroundCameraClaim.shared.appLockIsScanning
				ForegroundCameraClaim.shared.beginAppLockScan()
				hasClaim = true
				if !alreadyHeld {
					// Let the test window release the camera before starting.
					try? await Task.sleep(for: .milliseconds(250))
					guard !Task.isCancelled else { return }
				}
				await camera.start(pinnedDeviceID: pinnedCamera)
				await warmUp.value
				guard !Task.isCancelled else { return }
				frames = RecognitionFrameGate()
			}
			let outcome: ScanOutcome
			if camera.state == .running, camera.boundDeviceID == pinnedCamera {
				outcome = await scanWindow(
					bundleID: bundleID, shield: shield, camera: camera, pinnedCamera: pinnedCamera,
					detector: detector, frames: &frames)
			} else {
				Self.logger.error("App Lock camera failed to start; retrying")
				outcome = .cameraProblem
			}
			switch outcome {
			case .unlocked, .cancelled:
				return
			case .noMatch:
				failures = 0
			case .cameraProblem:
				stopCapture()
				failures += 1
				if failures >= Self.cameraRetries {
					onScanState?(.unavailable(reason: "Camera unavailable. Use your password."))
					return
				}
				// A camera that hiccups usually comes back after a beat; keep the
				// caption on "Looking for you" rather than flashing an error.
				try? await Task.sleep(for: .milliseconds(400))
			case .cameraUntrusted:
				Self.logger.notice("App Lock pinned camera is no longer eligible")
				onScanState?(.unavailable(reason: "Camera unavailable. Use your password."))
				return
			}
			if machine.isFaceDisabled(bundleID) {
				Self.logger.info("App Lock face disabled for \(bundleID, privacy: .public) after too many misses")
				onScanState?(.faceDisabled)
				return
			}
		}
		guard !Task.isCancelled else { return }
		onScanState?(.resting)
	}

	private enum ScanOutcome { case unlocked, cancelled, noMatch, cameraProblem, cameraUntrusted }

	/// Reuse the capture only while its original pin still passes live camera policy.
	package func cameraRemainsEligible(
		pinnedCamera: String,
		boundDeviceID: String?,
		state: CameraController.State,
		preferences: Preferences = .shared,
		isTrusted: (String, Bool) -> Bool = { pin, allowExternal in
			(try? CameraDevice.trusted(pinnedID: pin, allowExternal: allowExternal).isConnected) == true
		}
	) -> Bool {
		guard state == .running, boundDeviceID == pinnedCamera, store.pinnedCameraID == pinnedCamera else {
			return false
		}
		let allowExternal = preferences.allowExternalCamera
		return isTrusted(pinnedCamera, allowExternal) && store.pinnedCameraID == pinnedCamera
			&& preferences.allowExternalCamera == allowExternal
	}

	private enum ScanHealth {
		case ok
		case cancelled
		case cameraProblem
		case deadlineReached
	}

	private func checkScanHealth(
		camera: CameraController, pinnedCamera: String, deadline: ContinuousClock.Instant, now: ContinuousClock.Instant
	) -> ScanHealth {
		if Task.isCancelled { return .cancelled }
		if camera.state != .running || camera.boundDeviceID != pinnedCamera { return .cameraProblem }
		if now >= deadline { return .deadlineReached }
		return .ok
	}

	/// A fresh face snapshot, hold, and spoof state for each search window on the same camera.
	private func scanWindow(
		bundleID: String, shield: AppLockShield, camera: CameraController, pinnedCamera: String,
		detector: AntiSpoofGate, frames: inout RecognitionFrameGate
	) async -> ScanOutcome {
		func cameraIsEligible() -> Bool {
			cameraRemainsEligible(pinnedCamera: pinnedCamera, boundDeviceID: camera.boundDeviceID, state: camera.state)
		}
		let cameraEligibleAtStart = cameraIsEligible()
		guard !Task.isCancelled else { return .cancelled }
		guard cameraEligibleAtStart else { return .cameraUntrusted }
		onScanState?(.scanning)
		let evaluator = UnlockFrameEvaluator(
			embedder: store.embedder,
			faces: store.faces.filter(\.isEnabled),
			antiSpoof: detector)
		var hold = RecognitionMatchHold()
		var lastContinuity: UInt64?
		var sawFace = false
		let deadline = ContinuousClock.now.advanced(by: Self.searchTimeout)
		while ContinuousClock.now < deadline {
			_ = await camera.waitForNextFrame(
				after: frames.lastExaminedFrameID,
				timeout: min(ContinuousClock.now.duration(to: deadline), .milliseconds(150)))
			switch checkScanHealth(camera: camera, pinnedCamera: pinnedCamera, deadline: deadline, now: .now) {
			case .ok: break
			case .cancelled: return .cancelled
			case .cameraProblem: return .cameraProblem
			case .deadlineReached:
				if sawFace { machine.recordFaceMiss(bundleID) }
				return .noMatch
			}
			warmDarkRoomLightIfNeeded()
			switch frames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: .now) {
			case .stalled:
				Self.logger.error("App Lock frame stream stalled; restarting the camera")
				return .cameraProblem
			case .waiting:
				continue
			case .fresh(let continuous):
				if !continuous { hold.reset() }
			}
			guard let sample = camera.sample, FrameQuality.rejection(sample) == nil,
				let capturedAt = camera.lastFrameCapturedAt
			else {
				hold.reset()
				continue
			}
			let continuity = camera.evidenceContinuity.revision
			if lastContinuity != continuity { hold.reset() }
			lastContinuity = continuity
			let result = await evaluator.evaluate(sample)
			switch checkScanHealth(camera: camera, pinnedCamera: pinnedCamera, deadline: deadline, now: .now) {
			case .ok: break
			case .cancelled: return .cancelled
			case .cameraProblem: return .cameraProblem
			case .deadlineReached:
				if sawFace { machine.recordFaceMiss(bundleID) }
				return .noMatch
			}
			guard isEvidenceFresh(camera: camera, continuity: continuity, capturedAt: capturedAt, now: .now) else {
				hold.reset()
				continue
			}
			sawFace = true
			guard result.permitsMatchHold(requiresAntiSpoof: true), let face = result.face else {
				hold.reset()
				continue
			}
			guard hold.consume(faceID: face.id, now: capturedAt, required: Self.matchHold) else { continue }
			let cameraEligibleAtMatch = cameraIsEligible()
			guard !Task.isCancelled else { return .cancelled }
			guard cameraEligibleAtMatch else { return .cameraUntrusted }
			let now = ContinuousClock.now
			switch checkScanHealth(camera: camera, pinnedCamera: pinnedCamera, deadline: deadline, now: now) {
			case .ok: break
			case .cancelled: return .cancelled
			case .cameraProblem: return .cameraProblem
			case .deadlineReached:
				if sawFace { machine.recordFaceMiss(bundleID) }
				return .noMatch
			}
			guard isEvidenceFresh(camera: camera, continuity: continuity, capturedAt: capturedAt, now: now) else {
				hold.reset()
				continue
			}
			shield.unlockSucceeded()
			return .unlocked
		}
		if sawFace { machine.recordFaceMiss(bundleID) }
		return .noMatch
	}

	private func warmDarkRoomLightIfNeeded() {
		// Same as the lock screen: in a dark room, light the screen edges and turn
		// the brightness up so the camera can see a face.
		guard Preferences.shared.screenGlowInDark, !LockScreenLight.shared.isShowing, SceneBrightness.isDark() else {
			return
		}
		LockScreenLight.shared.show()
	}

	private func isEvidenceFresh(
		camera: CameraController, continuity: UInt64, capturedAt: ContinuousClock.Instant, now: ContinuousClock.Instant
	) -> Bool {
		camera.evidenceContinuity.permits(continuity, at: now)
			&& capturedAt <= now && capturedAt.duration(to: now) <= CameraFrameLease.maximumAge
	}
}
