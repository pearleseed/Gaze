@preconcurrency import AVFoundation
import AppKit
import CoreImage
import GazeCore
import Observation
import Synchronization
import Vision
import os

/// Why there is no usable face in the frame.
///
/// A reason rather than a boolean, because the two common cases need opposite responses
/// from the user and the app used to word them identically. `nil` means there *is* a face.
package enum FaceAbsence: Equatable, Sendable {
	/// Nobody in frame.
	case noFace
	/// More than one face, so the app declines to guess which is the user. Also the
	/// shoulder-surfing case, which is why refusing is the safe default rather than
	/// picking the largest.
	case multipleFaces(Int)
	/// Vision could not run the detector on the frame at all.
	case detectionFailed
	/// A face was found but the landmark or quality pass failed on it.
	case analysisFailed

	/// One short line, for the test window.
	package var summary: String {
		switch self {
		case .noFace: return "No face"
		case .multipleFaces(let count): return "\(count) faces in frame"
		case .detectionFailed: return "Couldn't read the frame"
		case .analysisFailed: return "Face found, couldn't measure it"
		}
	}
}

/// Face geometry and measurements from a single captured frame.
/// `@unchecked Sendable` for immutable Vision `VNFaceLandmarks2D` and read-only `CVPixelBuffer` handles.
package struct FaceSample: @unchecked Sendable {
	/// Absent for rectangle-only distance diagnostics.
	package let landmarks: VNFaceLandmarks2D?
	package let boundingBox: CGRect
	package let pose: FacePose
	/// Vision's own view of whether this frame is good enough to identify from.
	package let quality: Float
	/// A reported zero means unusable; missing quality is a separate state.
	package var hasQualityMeasurement: Bool
	package let pixelBuffer: CVPixelBuffer
	/// Monotonic per-sample token for deduplication without retaining `pixelBuffer`; `0` means synthetic.
	package var frameToken: UInt64
	/// Other faces in the same frame, largest first, when bystanders are allowed. Each is
	/// matched on its own; the one that matches an enrolled face is the one used.
	package var bystanders: [FaceSample]

	package init(
		landmarks: VNFaceLandmarks2D?,
		boundingBox: CGRect,
		pose: FacePose,
		quality: Float,
		hasQualityMeasurement: Bool = true,
		pixelBuffer: CVPixelBuffer,
		frameToken: UInt64 = 0,
		bystanders: [FaceSample] = []
	) {
		self.landmarks = landmarks
		self.boundingBox = boundingBox
		self.pose = pose
		self.quality = quality
		self.hasQualityMeasurement = hasQualityMeasurement
		self.pixelBuffer = pixelBuffer
		self.frameToken = frameToken
		self.bystanders = bystanders
	}
}

/// Controls how much per-frame Vision work `CameraController` runs.
package enum CameraAnalysisMode: Sendable, Equatable {
	/// Runs face rectangles, landmarks, and capture quality for recognition and liveness.
	case full
	/// Runs only face rectangle detection for lightweight presence checks.
	case presenceOnly
}

/// Lightweight presence-only analysis result emitted when `CameraAnalysisMode.presenceOnly` is active.
package struct PresenceObservation: Sendable, Equatable {
	package enum Verdict: Sendable, Equatable {
		case facePresent
		case noFace
		case indeterminate
	}

	package let verdict: Verdict
	package let frameID: UInt64
	package let capturedAt: ContinuousClock.Instant

	package init(verdict: Verdict, frameID: UInt64, capturedAt: ContinuousClock.Instant) {
		self.verdict = verdict
		self.frameID = frameID
		self.capturedAt = capturedAt
	}
}

/// Bounded 1-slot handoff between the capture queue and `MainActor`.
///
/// Overwrites any unconsumed element when the producer outruns `MainActor` so at
/// most one pending buffer is retained in memory, while counting overwrites so
/// continuity checks never treat non-contiguous frames as unbroken proof.
package struct LatestFrameMailbox<Element: Sendable>: Sendable {
	private struct State: Sendable {
		var pending: Element?
		var dropped = 0
		var drainScheduled = false
	}

	private final class Storage: Sendable {
		let state = Mutex(State())
	}

	private let storage = Storage()

	package init() {}

	/// Stores `element` as the sole pending item, overwriting any unconsumed item.
	/// Returns `true` only when transitioning from idle to a scheduled drain so at
	/// most one `MainActor` drain task is scheduled at a time.
	package func enqueue(_ element: Element) -> Bool {
		storage.state.withLock { state in
			if state.pending != nil {
				state.dropped &+= 1
			}
			state.pending = element
			guard !state.drainScheduled else { return false }
			state.drainScheduled = true
			return true
		}
	}

	/// Atomically extracts the latest pending element and the number of items
	/// overwritten before it since the previous drain.
	package func take() -> (element: Element, droppedBefore: Int)? {
		storage.state.withLock { state in
			guard let element = state.pending else { return nil }
			let droppedBefore = state.dropped
			state.pending = nil
			state.dropped = 0
			state.drainScheduled = false
			return (element, droppedBefore)
		}
	}

	/// Discards any pending element and resets the scheduled flag.
	package func clear() {
		storage.state.withLock { state in
			state.pending = nil
			state.dropped = 0
			state.drainScheduled = false
		}
	}
}

/// Tracks the currently scheduled `MainActor` drain task for a single capture
/// session so `stop()` can cancel it and block late `frameQueue` scheduling.
private final class DrainCoordinator: Sendable {
	private struct State: Sendable {
		var stopped = false
		var task: Task<Void, Never>?
	}

	private let state = Mutex(State())

	func schedule(_ operation: @escaping @MainActor () -> Void) {
		state.withLock { state in
			guard !state.stopped else { return }
			state.task = Task { @MainActor in
				operation()
			}
		}
	}

	func cancel() {
		let pending = state.withLock { state -> Task<Void, Never>? in
			state.stopped = true
			let task = state.task
			state.task = nil
			return task
		}
		pending?.cancel()
	}
}

/// Owns the capture session and turns frames into `FaceSample`s.
///
/// The session only ever binds to the built-in camera — see `CameraDevice` for why
/// that is a security control and not just a convenience.
@Observable
@MainActor
package final class CameraController {

	/// Whether the lock screen may ask for Follow the light: movements on, it not
	/// switched off, and Reduce Motion off (Reduce Motion swaps the light for another
	/// movement). Read from defaults so the camera needs no Preferences.
	package static var followLightOffered: Bool {
		guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
		let defaults = UserDefaults.standard
		guard
			defaults.integer(forKey: "unlockMovementCount") > 0 || defaults.object(forKey: "unlockMovementCount") == nil
		else { return false }
		return !(defaults.stringArray(forKey: "disabledMovements") ?? []).contains("followLight")
	}

	package enum State: Equatable, Sendable {
		case idle
		case denied
		case failed(String)
		case running
	}

	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Camera")
	/// Maximum time to wait for a camera device that is still suspended (`isSuspended == true`)
	/// or re-enumerating right after macOS wakes from Sleep. Zero delay when already awake.
	private static let lockScreenWakeReadinessTimeout: Duration = .seconds(3)
	private static let foregroundWakeReadinessTimeout: Duration = .milliseconds(1000)

	package let analysisMode: CameraAnalysisMode
	package private(set) var state: State = .idle
	package private(set) var evidenceContinuity = CameraEvidenceContinuity()
	/// The primary face in the most recent accepted frame, including quality diagnostics.
	package private(set) var sample: FaceSample?
	/// True when a face was expected but the frame had none, or had several.
	package private(set) var faceMissing = true
	/// Why, when `faceMissing` is true. Nil while a face is present.
	package private(set) var absence: FaceAbsence? = .noFace

	/// Increments on every accepted frame.
	///
	/// Observers must drive off this rather than off `sample`, because two consecutive
	/// frames can carry an identical pose — a perfectly still head, or a Vision revision
	/// that doesn't populate yaw/pitch at all — and an observer watching the pose alone
	/// would then simply stop being called.
	package private(set) var frameID: UInt64 = 0
	package private(set) var analyzedFrames: UInt64 = 0
	package private(set) var expiredFrames: UInt64 = 0

	/// `uniqueID` of the camera this session is bound to, recorded at enrolment.
	package private(set) var boundDeviceID: String?
	package private(set) var lastFrameCapturedAt: ContinuousClock.Instant?
	/// Observes every analysis result on the main actor, including rejected frames
	/// as indeterminate results. Polling only the latest frame can miss a brief face.
	package var onFrameAnalyzed: (@MainActor (FaceAbsence?, UInt64, ContinuousClock.Instant) -> Void)?
	/// Observes lightweight presence results when configured with `CameraAnalysisMode.presenceOnly`.
	package var onPresenceObserved: (@MainActor (PresenceObservation) -> Void)?
	package var usesFastFramesForTesting: Bool { capture.fastFrames }
	private struct FrameWaiter {
		let continuation: CheckedContinuation<Bool, Never>
		let timeout: Task<Void, Never>
		let deadline: ContinuousClock.Instant
	}
	@ObservationIgnored private var frameWaiters: [UUID: FrameWaiter] = [:]
	private let capture = CameraCaptureDriver()
	private var lease: CameraFrameLease
	private var starting = false
	private var clearPendingDelivery: (() -> Void)?
	private var observers: [NSObjectProtocol] = []
	private let allowExternalDevices: Bool?
	private let accessScope: CameraSessionGate.Scope
	private let sessionGate: CameraSessionGate

	/// `allowsBystanders`: when several faces are in view, analyse up to three of them and
	/// let recognition pick the enrolled one, instead of refusing the frame. On by default at the lock screen only; setup
	/// keeps the strict one-face rule so a bystander can never be enrolled.
	package init(
		accessScope: CameraSessionGate.Scope = .foreground,
		allowsBystanders: Bool? = nil,
		allowExternalDevices: Bool? = nil,
		analysisMode: CameraAnalysisMode = .full,
		fastFrames: Bool? = nil,
		lease: CameraFrameLease = CameraFrameLease()
	) {
		self.analysisMode = analysisMode
		self.lease = lease
		self.allowExternalDevices = allowExternalDevices
		self.accessScope = accessScope
		sessionGate = CameraSessionGate(scope: accessScope)
		capture.analysisMode = analysisMode
		capture.allowsBystanders = allowsBystanders ?? (accessScope == .lockScreen)
		// 720p is quicker to scan, but it leaves the eyes too few pixels for the iris
		// model: Follow the light only worked leaning in. Keep full size while it can be asked for.
		// Presence-only mode runs only face rectangles, so 720p/30fps is always sufficient.
		capture.fastFrames =
			fastFrames ?? (analysisMode == .presenceOnly || (accessScope == .lockScreen && !Self.followLightOffered))
		for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
			observers.append(
				NotificationCenter.default.addObserver(forName: name, object: capture.session, queue: .main) {
					[weak self] note in
					let reason =
						(note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
						?? name.rawValue
					MainActor.assumeIsolated {
						guard let self, self.lease.generation != nil else { return }
						Self.logger.error("Capture session stopped unexpectedly: \(reason, privacy: .public)")
						self.stop()
						self.state = .failed("Camera capture was interrupted. Try again.")
					}
				})
		}
	}

	// MARK: - Lifecycle

	/// Resolves the trusted camera and waits briefly if the hardware is still suspended
	/// (`device.isSuspended == true`) or re-enumerating immediately after macOS Sleep/Wake.
	private func resolveReadyDevice(pinnedDeviceID: String?, generation: UUID) async throws -> AVCaptureDevice? {
		let allowExternal = allowExternalDevices ?? Preferences.shared.allowExternalCamera
		let timeout =
			accessScope == .lockScreen ? Self.lockScreenWakeReadinessTimeout : Self.foregroundWakeReadinessTimeout
		let waitStarted = ContinuousClock.now
		let deadline = waitStarted.advanced(by: timeout)
		var loggedSuspended = false
		var loggedMissing = false

		while !Task.isCancelled, lease.generation == generation, sessionGate.isValid {
			let device: AVCaptureDevice
			do {
				device = try CameraDevice.trusted(pinnedID: pinnedDeviceID, allowExternal: allowExternal)
				guard device.isConnected else {
					throw CameraDevice.TrustFailure.deviceChanged(expected: device.uniqueID, found: "none")
				}
			} catch {
				// Rediscover only while the camera is missing (e.g. a USB device reconnecting).
				guard accessScope == .lockScreen, .now < deadline else { throw error }
				if !loggedMissing {
					loggedMissing = true
					Self.logger.notice("Camera device temporarily unavailable after wake; retrying briefly.")
				}
				do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
				continue
			}
			if device.isSuspended {
				if !loggedSuspended {
					loggedSuspended = true
					Self.logger.notice("Camera device is suspended after sleep; waiting for hardware wake.")
				}
				await Self.waitForDeviceChange(device, until: deadline)
				guard !Task.isCancelled, lease.generation == generation, sessionGate.isValid else { return nil }
				if !device.isConnected, accessScope == .lockScreen, .now < deadline { continue }
				guard device.isConnected else {
					throw CameraDevice.TrustFailure.deviceChanged(expected: device.uniqueID, found: "none")
				}
				if device.isSuspended {
					if .now < deadline { continue }
					Self.logger.error("Camera device remained suspended past wake readiness timeout.")
					throw NSError(
						domain: AppIdentity.bundleIdentifier, code: 3,
						userInfo: [NSLocalizedDescriptionKey: "The camera is still waking from sleep."])
				}
			}
			if loggedSuspended || loggedMissing {
				let elapsed = waitStarted.duration(to: .now).components
				let ms = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
				Self.logger.notice("Camera device became ready after \(ms)ms.")
			}
			return device
		}
		return nil
	}

	private static func waitForDeviceChange(_ device: AVCaptureDevice, until deadline: ContinuousClock.Instant) async {
		let (events, signal) = AsyncStream<Void>.makeStream()
		let resume = device.observe(\.isSuspended, options: [.initial, .new]) { @Sendable _, change in
			if change.newValue == false { signal.finish() }
		}
		let disconnect = device.observe(\.isConnected, options: [.initial, .new]) { @Sendable _, change in
			if change.newValue == false { signal.finish() }
		}
		let timeout = Task {
			do { try await ContinuousClock().sleep(until: deadline) } catch { return }
			signal.finish()
		}
		defer {
			resume.invalidate()
			disconnect.invalidate()
			timeout.cancel()
		}
		var event = events.makeAsyncIterator()
		_ = await event.next()
	}

	package func start(pinnedDeviceID: String? = nil) async {
		guard state != .running, !starting, !Task.isCancelled else { return }
		let generation = lease.begin()
		analyzedFrames = 0
		expiredFrames = 0
		starting = true
		defer { if lease.generation == generation { starting = false } }
		guard
			sessionGate.begin(onInvalidation: { [weak self] in
				guard let self, self.lease.generation == generation else { return }
				self.stop()
				self.state = .failed(
					"Camera paused when the Mac locked, slept or changed users. Reopen this window after unlocking to restart it."
				)
			})
		else {
			// The lease generation was already minted above; release it so nothing
			// reads an open lease as an active capture.
			lease.stop()
			return
		}

		let authorized = await requestAccess()
		guard lease.generation == generation else { return }
		guard sessionGate.isValid, !Task.isCancelled else {
			stop()
			return
		}
		guard authorized else {
			stop()
			state = .denied
			return
		}

		let device: AVCaptureDevice
		do {
			guard let resolved = try await resolveReadyDevice(pinnedDeviceID: pinnedDeviceID, generation: generation)
			else {
				if lease.generation == generation { stop() }
				return
			}
			device = resolved
		} catch {
			guard lease.generation == generation else { return }
			stop()
			state = .failed(String(describing: error))
			return
		}

		let mailbox = LatestFrameMailbox<SampleProxy.Output>()
		let drain = DrainCoordinator()
		clearPendingDelivery = {
			drain.cancel()
			mailbox.clear()
		}

		do {
			let running = try await capture.start(with: device) { [weak self] output in
				let sanitized = CameraController.sanitizeForQueue(output, now: .now)
				guard mailbox.enqueue(sanitized) else { return }
				drain.schedule { [weak self] in
					// Always drain the mailbox slot first so an early pre-running frame
					// cannot leave `drainScheduled` stuck true and strand later frames.
					guard let delivery = mailbox.take() else { return }
					guard let self, !Task.isCancelled, self.state == .running,
						self.lease.generation == generation, self.sessionGate.isValid
					else { return }
					self.deliver(delivery.element, droppedBefore: delivery.droppedBefore, generation: generation)
				}
			}
			guard lease.generation == generation else { return }
			guard sessionGate.isValid, !Task.isCancelled else {
				stop()
				return
			}
			guard running else {
				stop()
				state = .failed("The camera did not start delivering video.")
				return
			}
		} catch {
			guard lease.generation == generation else { return }
			stop()
			state = .failed(error.localizedDescription)
			return
		}

		boundDeviceID = device.uniqueID
		state = .running
	}

	/// Strips any stale or future `CVPixelBuffer`-backed payload before crossing `frameQueue`
	/// into `mailbox`, preserving `capturedAt` as `.detectionFailed` / `.indeterminate` so
	/// `deliver(...)` still tracks `expiredFrames` and resets `PresenceAbsenceGate`.
	package nonisolated static func sanitizeForQueue(
		_ output: SampleProxy.Output,
		now: ContinuousClock.Instant = .now
	) -> SampleProxy.Output {
		let capturedAt = output.capturedAt
		guard capturedAt <= now, capturedAt.duration(to: now) <= CameraFrameLease.maximumAge else {
			switch output {
			case .full:
				return .full(sample: nil, absence: .detectionFailed, capturedAt: capturedAt)
			case .presence:
				return .presence(verdict: .indeterminate, capturedAt: capturedAt)
			}
		}
		return output
	}

	/// Waits for an analysis result after the last examined frame. Rejected deliveries
	/// wake current waiters too, while the accepted frame ID and capture time remain unchanged.
	package func waitForNextFrame(after lastFrameID: UInt64, timeout: Duration) async -> Bool {
		guard !Task.isCancelled, let generation = lease.generation else { return false }
		let deadline = ContinuousClock.now.advanced(by: timeout)
		let id = UUID()
		let received = await withTaskCancellationHandler {
			await withCheckedContinuation { continuation in
				guard !Task.isCancelled, lease.generation == generation else {
					continuation.resume(returning: false)
					return
				}
				if frameID != lastFrameID, lastFrameCapturedAt != nil {
					continuation.resume(returning: true)
					return
				}
				guard ContinuousClock.now < deadline else {
					continuation.resume(returning: false)
					return
				}
				let timeout = Task { [weak self] in
					do { try await ContinuousClock().sleep(until: deadline) } catch { return }
					self?.finishFrameWait(id)
				}
				frameWaiters[id] = FrameWaiter(continuation: continuation, timeout: timeout, deadline: deadline)
			}
		} onCancel: {
			Task { @MainActor in self.finishFrameWait(id) }
		}
		return received && !Task.isCancelled && lease.generation == generation
	}

	private func finishFrameWait(_ id: UUID) {
		guard let waiter = frameWaiters.removeValue(forKey: id) else { return }
		waiter.timeout.cancel()
		waiter.continuation.resume(returning: false)
	}

	private func finishFrameWaits(received: Bool) {
		guard !frameWaiters.isEmpty else { return }
		let now = ContinuousClock.now
		let waiters = frameWaiters.values
		frameWaiters.removeAll()
		for waiter in waiters {
			waiter.timeout.cancel()
			waiter.continuation.resume(returning: received && now < waiter.deadline)
		}
	}

	/// Applies a dequeued analysis output on `MainActor`, enforcing lease freshness and continuity.
	package func deliver(
		_ output: SampleProxy.Output,
		droppedBefore: Int = 0,
		generation: UUID,
		now: ContinuousClock.Instant = .now
	) {
		// Waiters resume on MainActor after this synchronous delivery updates the frame.
		finishFrameWaits(received: true)
		if droppedBefore > 0 {
			analyzedFrames &+= UInt64(droppedBefore)
		}
		analyzedFrames &+= 1
		let capturedAt = output.capturedAt

		switch output {
		case .full(let sample, let absence, _):
			guard lease.accepts(generation, capturedAt: capturedAt, now: now) else {
				evidenceContinuity.invalidate()
				if self.sample != nil { self.sample = nil }
				expiredFrames &+= 1
				onFrameAnalyzed?(.detectionFailed, analyzedFrames, capturedAt)
				return
			}
			let usable = absence == nil && sample.map { FrameQuality.isUsable($0) } == true
			guard evidenceContinuity.record(usable: usable, capturedAt: capturedAt, droppedBefore: droppedBefore) else {
				if self.sample != nil { self.sample = nil }
				onFrameAnalyzed?(.detectionFailed, analyzedFrames, capturedAt)
				return
			}
			self.sample = sample
			if self.absence != absence { self.absence = absence }
			let faceMissing = absence != nil
			if self.faceMissing != faceMissing { self.faceMissing = faceMissing }
			self.lastFrameCapturedAt = capturedAt
			self.frameID &+= 1
			onFrameAnalyzed?(absence, analyzedFrames, capturedAt)

		case .presence(let verdict, _):
			guard lease.accepts(generation, capturedAt: capturedAt, now: now) else {
				evidenceContinuity.invalidate()
				if self.sample != nil { self.sample = nil }
				expiredFrames &+= 1
				onPresenceObserved?(
					PresenceObservation(verdict: .indeterminate, frameID: analyzedFrames, capturedAt: capturedAt))
				onFrameAnalyzed?(.detectionFailed, analyzedFrames, capturedAt)
				return
			}
			guard evidenceContinuity.record(usable: false, capturedAt: capturedAt, droppedBefore: droppedBefore) else {
				if self.sample != nil { self.sample = nil }
				onPresenceObserved?(
					PresenceObservation(verdict: .indeterminate, frameID: analyzedFrames, capturedAt: capturedAt))
				onFrameAnalyzed?(.detectionFailed, analyzedFrames, capturedAt)
				return
			}
			if droppedBefore > 0 && verdict == .noFace {
				// Overwritten frames may have held a brief face; emit an indeterminate
				// break first so `PresenceAbsenceGate` restarts instead of bridging across drops.
				onPresenceObserved?(
					PresenceObservation(verdict: .indeterminate, frameID: analyzedFrames &- 1, capturedAt: capturedAt))
			}
			let mappedAbsence: FaceAbsence? =
				switch verdict {
				case .facePresent: nil
				case .noFace: .noFace
				case .indeterminate: .detectionFailed
				}
			if self.sample != nil { self.sample = nil }
			if self.absence != mappedAbsence { self.absence = mappedAbsence }
			let faceMissing = verdict != .facePresent
			if self.faceMissing != faceMissing { self.faceMissing = faceMissing }
			self.lastFrameCapturedAt = capturedAt
			self.frameID &+= 1
			onPresenceObserved?(PresenceObservation(verdict: verdict, frameID: analyzedFrames, capturedAt: capturedAt))
			onFrameAnalyzed?(mappedAbsence, analyzedFrames, capturedAt)
		}
	}

	package func stop() {
		finishFrameWaits(received: false)
		clearPendingDelivery?()
		clearPendingDelivery = nil
		sessionGate.end()
		evidenceContinuity.invalidate()
		lease.stop()
		starting = false
		capture.stop()
		state = .idle
		sample = nil
		faceMissing = true
		absence = .noFace
		boundDeviceID = nil
		lastFrameCapturedAt = nil
	}

	private func requestAccess() async -> Bool {
		switch AVCaptureDevice.authorizationStatus(for: .video) {
		case .authorized: return true
		case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
		default: return false
		}
	}

	package func previewLayer() -> AVCaptureVideoPreviewLayer {
		let layer = AVCaptureVideoPreviewLayer(session: capture.session)
		layer.videoGravity = .resizeAspectFill
		return layer
	}

	isolated deinit {
		clearPendingDelivery?()
		clearPendingDelivery = nil
		sessionGate.end()
		for observer in observers { NotificationCenter.default.removeObserver(observer) }
		capture.stop()
	}
}
