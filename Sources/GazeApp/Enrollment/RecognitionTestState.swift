import AVFoundation
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import GazeDesign
import GazeRecognition
import Observation
import Vision

@Observable
@MainActor
internal final class RecognitionTestState {
	enum EyeCheckStep: String, CaseIterable { case middle, left, right }

	final class PendingStats {
		var score: Float = 0
		var matched = false
		var peak: Float = 0
		var floor: Float = 1
		var samples = 0
		var lastProblem: String?
		var lockVerdict = "Not recognised"
		var lockWillUnlock = false
	}

	// Same face selection as the lock screen, so the test reflects what unlocking will do.
	let camera = CameraController(allowsBystanders: true)
	var score: Float = 0
	var matched = false
	var peak: Float = 0
	var floor: Float = 1
	var samples = 0
	var lastProblem: String?
	var testRevision = UUID()

	/// Object-detector anti-spoof (`SpoofDetector`): how confidently the Roboflow-trained
	/// detector sees a held phone/screen/photo in the frame. nil when no model is installed.
	var spoofConf: Float?
	let spoof = SpoofDetector.shared

	/// Active challenge–response liveness: a randomly chosen action the user has to perform.
	let challenge = LivenessChallenge()

	// ── Blink liveness ────────────────────────────────────────────────
	var eyeOpen: Float = 0
	var eyesShut = false
	var blinked = false
	var pose: FacePose = .zero

	/// Smoothed pupil offsets for the eyes readout: pixel-based, then Vision's
	/// landmark value for comparison. Nil until the first measurable frame.
	var pupilPixel: Double?
	var pupilVision: Double?
	@ObservationIgnored private var eyeReadTask: Task<Void, Never>?
	var eyeCheckStep: EyeCheckStep?
	private var eyeCheckReadings: [EyeCheckStep: [(pixel: Double?, vision: Double?)]] = [:]
	var eyeCheckResult: String?
	@ObservationIgnored private var speech: AVSpeechSynthesizer?

	/// One label per face in view, so the test can be run with a friend beside the owner.
	var faceLabels: [RecognitionFaceLabel] = []
	var frameSize: CGSize = .zero
	var lockVerdict = "Not recognised"
	var lockWillUnlock = false
	@ObservationIgnored var worker: RecognitionTestWorker?

	/// Accumulated between publishes. Deliberately a reference type so mutating it
	/// does not invalidate the view between throttled UI updates.
	let pending = PendingStats()

	/// Live pupil readout on the preview: bright dot is the pixel locator, faint
	/// dot is Vision's landmark value.
	static var showsEyeReadout: Bool { UserDefaults.standard.bool(forKey: "showEyeReadout") }

	func canChallenge(store: FaceEnrollmentStore) -> Bool {
		store.isEnrolled && camera.state == .running && !camera.faceMissing
	}

	func currentYaw(store: FaceEnrollmentStore) -> Double? {
		canChallenge(store: store) && pose.yaw.isFinite && pose.yawSource != .unavailable ? pose.yaw : nil
	}

	func currentPitch(store: FaceEnrollmentStore) -> Double? {
		canChallenge(store: store) && pose.pitch.isFinite && pose.pitchSource != .unavailable ? pose.pitch : nil
	}

	func companionMotion(store: FaceEnrollmentStore) -> GazeFaceMotion {
		guard canChallenge(store: store), challenge.isBaselineReady else { return .resting }
		if challenge.isComplete { return .accepted }
		if challenge.isReturningToRest { return .returnToCenter }
		switch challenge.action {
		case .turnLeft: return .turnLeft
		case .turnRight: return .turnRight
		case .nod: return .nod
		case .blink: return .blink
		case .openMouth: return .openMouth
		case .lookLeft, .lookRight: return .resting
		}
	}

	func statusText(store: FaceEnrollmentStore) -> String {
		if case .failed(let reason) = camera.state { return reason }
		if camera.state == .denied { return "Camera access is off" }
		if camera.state == .idle { return store.isEnrolled ? "Starting camera…" : "Not enrolled" }
		if camera.lastFrameCapturedAt == nil { return "Getting ready…" }
		if !store.isEnrolled { return "Not enrolled" }
		if camera.faceMissing { return camera.absence?.summary ?? "No face" }
		if canChallenge(store: store) && !challenge.isBaselineReady { return "Scanning. Hold still." }
		guard matched else { return "Not recognised" }
		return lockWillUnlock ? "Recognised" : lockVerdict
	}

	func readout(store: FaceEnrollmentStore, includeDiagnostics: Bool = true) -> RecognitionTestReadout {
		let yaw = currentYaw(store: store)
		let pitch = currentPitch(store: store)
		let challenging = canChallenge(store: store)
		var rows: [(String, String)] = []
		if includeDiagnostics {
			rows = [
				("At the lock screen", lockVerdict),
				("Analyzed / expired frames", "\(camera.analyzedFrames) / \(camera.expiredFrames)"),
				("Requested movement", challenge.guidancePrompt),
				("Match score", String(format: "%.3f", score)),
				("Match threshold", String(format: "%.2f", store.embedder.matchThreshold)),
				("Lowest / highest", String(format: "%.3f / %.3f", floor == 1 ? 0 : floor, peak)),
				("Samples", "\(samples)"),
				("Last problem", lastProblem ?? "None"),
				("Yaw (raw)", yaw.map { String(format: "%+.2f rad", $0) } ?? "—"),
				("Pitch (raw)", pitch.map { String(format: "%+.2f rad", $0) } ?? "—"),
				("Blink observed", blinked ? "Yes" : "Not yet"),
				("Eye openness", String(format: "%.3f · %@", eyeOpen, eyesShut ? "shut" : "open")),
			]
			if challenging,
				let movement = challenge.poseMeasurement(
					yaw: pose.yaw, pitch: pose.pitch,
					yawSource: pose.yawSource, pitchSource: pose.pitchSource)
			{
				rows.append(("Movement from start", String(format: "%+.2f rad", movement.offset)))
				rows.append(("Requested excursion", String(format: "%+.2f rad", movement.target)))
				rows.append(("Return to start", String(format: "within ±%.2f rad", movement.returnTolerance)))
			}
			if spoof != nil {
				let threshold = AntiSpoofGate.defaultSpoofRejectThreshold
				rows.append(
					(
						"Photo / screen detector",
						spoofConf.map { $0 < threshold ? "Clear" : "Device seen" } ?? "Not evaluated"
					))
				rows.append(
					(
						"Detector score / threshold",
						spoofConf.map { String(format: "%.3f / %.2f", $0, threshold) } ?? "—"
					))
			} else {
				rows.append(("Photo / screen detector", "Model unavailable"))
			}
		}
		let instruction: String
		if !store.isEnrolled {
			instruction = "Enroll your face to try this."
		} else if !challenging {
			instruction = "Look at the camera when you're ready."
		} else if !challenge.isBaselineReady {
			instruction = "Face the camera and hold still."
		} else {
			instruction = challenge.isComplete ? "Nicely done." : challenge.guidancePrompt
		}
		return RecognitionTestReadout(
			status: statusText(store: store), matched: matched, score: score,
			threshold: store.embedder.matchThreshold, instruction: instruction,
			complete: challenging && challenge.isComplete, canChallenge: challenging, diagnosticRows: rows,
			yaw: yaw, pitch: pitch,
			isCollectingBaseline: challenging && !challenge.isBaselineReady)
	}

	func stopCapture() {
		eyeReadTask?.cancel()
		camera.stop()
	}

	func handleCameraStateChange(_ state: CameraController.State) {
		guard state != .running else { return }
		eyeReadTask?.cancel()
		clearMatch()
		challenge.reset()
	}

	func handleFacesChange() {
		eyeReadTask?.cancel()
		if let worker { Task { await worker.reset() } }
	}

	func reset() {
		testRevision = UUID()
		pending.peak = 0
		pending.floor = 1
		pending.samples = 0
		pending.lastProblem = nil
		pending.lockVerdict = "Not recognised"
		pending.lockWillUnlock = false
		blinked = false
		eyesShut = false
		nextChallenge()
		if let worker { Task { await worker.reset() } }
		publish()
	}

	func nextChallenge() {
		eyeReadTask?.cancel()
		challenge.next()
	}

	func updateMeasurements(store: FaceEnrollmentStore) {
		guard store.isEnrolled, camera.state == .running, !camera.faceMissing, let sample = camera.sample,
			FrameQuality.isUsable(sample)
		else {
			eyeReadTask?.cancel()
			clearMatch()
			pupilPixel = nil
			pupilVision = nil
			challenge.reset()
			return
		}
		pose = sample.pose
		updateBlink(sample)
		let needsGaze = !challenge.isComplete && challenge.needsPupilGaze(sample)
		if !needsGaze { challenge.consume(sample, gaze: nil) }
		let readsEyes = Self.showsEyeReadout
		// The live readout and Follow the light share one measurement. Skip frames
		// while it runs, including when cancellation is waiting for prediction to finish.
		guard needsGaze || readsEyes, eyeReadTask == nil, let capturedAt = camera.lastFrameCapturedAt else { return }
		let continuity = camera.evidenceContinuity.revision
		let action = challenge.action
		let step = eyeCheckStep
		let enrolledIDs = store.faces.map(\.id)
		eyeReadTask = Task(priority: needsGaze ? .userInitiated : .utility) {
			defer { eyeReadTask = nil }
			let gaze = await PupilLocator.gazeOffMain(sample)
			let now = ContinuousClock.now
			guard !Task.isCancelled, camera.state == .running, store.faces.map(\.id) == enrolledIDs,
				camera.evidenceContinuity.permits(continuity, at: now), capturedAt <= now,
				capturedAt.duration(to: now) <= CameraFrameLease.maximumAge
			else { return }
			if needsGaze, challenge.action == action { challenge.consume(sample, gaze: gaze) }
			if readsEyes, Self.showsEyeReadout {
				let rawVision = LivenessChallenge.gazeOffset(sample.landmarks)
				pupilPixel = Self.smooth(pupilPixel, gaze?.x)
				pupilVision = Self.smooth(pupilVision, rawVision)
				if let step, step == eyeCheckStep {
					eyeCheckReadings[step, default: []].append((gaze?.x, rawVision))
				}
			}
		}
	}

	/// Talks the person through looking at the middle, left edge and right edge,
	/// since they cannot watch the readout while looking away, then shows the
	/// averages and writes the raw readings to /tmp/gaze-eyes.csv.
	func runEyeCheck() {
		guard eyeCheckStep == nil else { return }
		eyeCheckReadings = [:]
		eyeCheckResult = nil
		Task { @MainActor in
			let prompts: [(EyeCheckStep, String)] = [
				(.middle, "Keep your head still and look at the middle of the screen."),
				(.left, "Now look at the left edge of the screen."),
				(.right, "Now look at the right edge of the screen."),
			]
			for (step, line) in prompts {
				speak(line)
				try? await Task.sleep(for: .seconds(1.8))
				eyeCheckStep = step
				try? await Task.sleep(for: .seconds(2.5))
				eyeCheckStep = nil
			}
			speak("Done. You can look back.")
			let readings = eyeCheckReadings
			func mean(_ step: EyeCheckStep, _ pick: ((pixel: Double?, vision: Double?)) -> Double?) -> Double? {
				let values = (readings[step] ?? []).compactMap(pick)
				return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
			}
			func show(_ value: Double?) -> String { value.map { String(format: "%+.2f", $0) } ?? "—" }
			eyeCheckResult = EyeCheckStep.allCases.map { step in
				"\(step.rawValue.prefix(1).uppercased()) \(show(mean(step, \.pixel)))"
			}.joined(separator: "  ")
			var csv = "step,pixel,vision\n"
			for step in EyeCheckStep.allCases {
				for reading in eyeCheckReadings[step] ?? [] {
					csv +=
						"\(step.rawValue),\(reading.pixel.map { String($0) } ?? ""),\(reading.vision.map { String($0) } ?? "")\n"
				}
			}
			try? csv.write(toFile: "/tmp/gaze-eyes.csv", atomically: true, encoding: .utf8)
		}
	}

	private func speak(_ line: String) {
		let synthesizer = speech ?? AVSpeechSynthesizer()
		speech = synthesizer
		synthesizer.speak(AVSpeechUtterance(string: line))
	}

	/// One inference at a time, at most 10Hz. The actor keeps both neural passes off
	/// the UI thread, and the loop reads the latest frame instead of queueing old ones.
	func runRecognition(store: FaceEnrollmentStore) async {
		let enrolledIDs = store.faces.map(\.id)
		// Faces switched off in Settings are left out, as on the lock screen.
		let testWorker = RecognitionTestWorker(
			embedder: store.embedder, faces: store.faces.filter(\.isEnabled), spoof: spoof)
		worker = testWorker
		var frames = RecognitionFrameGate()
		while !Task.isCancelled, camera.state == .running, store.faces.map(\.id) == enrolledIDs {
			let start = ContinuousClock.now
			let observation = frames.observe(id: camera.frameID, capturedAt: camera.lastFrameCapturedAt, now: start)
			if observation == .stalled {
				clearMatch()
				return
			}
			if case .fresh = observation, !camera.faceMissing, let sample = camera.sample,
				let capturedAt = camera.lastFrameCapturedAt, FrameQuality.isUsable(sample)
			{
				let continuity = camera.evidenceContinuity.revision
				let revision = testRevision
				// Same rule as the lock screen: with several faces in view, the one that matches.
				let faces = [sample] + sample.bystanders.filter(FrameQuality.isUsable)
				let (results, chosen, confidence) = await testWorker.evaluate(faces)
				let result = results[chosen]
				guard !Task.isCancelled, camera.state == .running else {
					clearMatch()
					return
				}
				if revision == testRevision, store.faces.map(\.id) == enrolledIDs,
					capturedAt.duration(to: .now) <= CameraFrameLease.maximumAge,
					camera.evidenceContinuity.permits(continuity, at: .now), result.failure == nil
				{
					pending.peak = max(pending.peak, result.score)
					pending.floor = min(pending.floor, result.score)
					pending.samples += 1
					pending.matched = result.matched
					pending.score = result.score
					(pending.lockVerdict, pending.lockWillUnlock) = Self.lockScreenVerdict(
						matched: result.matched, decision: result.spoofDecision)
					spoofConf = confidence
					faceLabels = zip(faces, results).map { face, verdict in
						RecognitionFaceLabel(
							box: face.boundingBox,
							text: Self.labelText(score: verdict.score, matched: verdict.matched),
							matched: verdict.matched)
					}
					frameSize = CGSize(
						width: CVPixelBufferGetWidth(sample.pixelBuffer),
						height: CVPixelBufferGetHeight(sample.pixelBuffer))
					publish()
				} else {
					// Shown in the details: a frame that fails before comparison used to
					// leave only "Samples 0", with nothing saying why.
					if let failure = result.failure {
						pending.lastProblem = Self.problemText(failure)
						lastProblem = pending.lastProblem
					}
					clearMatch()
				}
			}
			let delay = max(.zero, Duration.milliseconds(100) - start.duration(to: .now))
			do { try await Task.sleep(for: delay) } catch { break }
		}
		clearMatch()
	}

	private func clearMatch() {
		matched = false
		score = 0
		pending.matched = false
		pending.score = 0
		spoofConf = nil
		faceLabels = []
		lockVerdict = "Not recognised"
		lockWillUnlock = false
		pending.lockVerdict = "Not recognised"
		pending.lockWillUnlock = false
	}

	private func updateBlink(_ sample: FaceSample) {
		guard let landmarks = sample.landmarks, let openness = eyeOpenness(landmarks) else { return }
		eyeOpen = openness
		if openness < 0.15 {
			eyesShut = true
		} else if eyesShut && openness > 0.22 {
			blinked = true
			eyesShut = false
		}
	}

	private func eyeOpenness(_ landmarks: VNFaceLandmarks2D) -> Float? {
		func openness(_ region: VNFaceLandmarkRegion2D?) -> Float? {
			guard let points = region?.normalizedPoints, points.count >= 4 else { return nil }
			let xValues = points.map(\.x)
			let yValues = points.map(\.y)
			guard let minX = xValues.min(), let maxX = xValues.max(),
				let minY = yValues.min(), let maxY = yValues.max(), maxX - minX > 0.0001
			else { return nil }
			return Float((maxY - minY) / (maxX - minX))
		}
		let vals = [openness(landmarks.leftEye), openness(landmarks.rightEye)].compactMap { $0 }
		guard !vals.isEmpty else { return nil }
		return vals.reduce(0, +) / Float(vals.count)
	}

	private func publish() {
		score = pending.score
		matched = pending.matched
		peak = pending.peak
		floor = pending.floor
		samples = pending.samples
		lastProblem = pending.lastProblem
		lockVerdict = pending.lockVerdict
		lockWillUnlock = pending.lockWillUnlock
	}

	private static func lockScreenVerdict(matched: Bool, decision: AntiSpoofGate.Decision?) -> (String, Bool) {
		guard matched else { return ("Not recognised", false) }
		switch decision {
		case .live:
			return ("Would unlock", true)
		case .spoof(let reason, _):
			let text = reason.lowercased()
			if text.contains("device-bezel") { return ("Blocked: a rectangle around your face", false) }
			if text.contains("glare") { return ("Blocked: glare on your face", false) }
			return ("Blocked: looks like a photo or screen", false)
		case .suspect:
			return ("Checking: this frame looked like a photo", false)
		case .unavailable, nil:
			return ("Blocked: photo check unavailable", false)
		}
	}

	private static func labelText(score: Float, matched: Bool) -> String {
		matched ? "\(Int((score * 100).rounded()))%" : "Not you"
	}

	private static func problemText(_ failure: UnlockFrameEvaluator.Failure) -> String {
		switch failure {
		case .noEnrollment: "No saved face is on"
		case .embeddingUnavailable: "Recognition model unavailable"
		case .invalidSimilarity: "Saved face needs adding again"
		case .unusableFrame: "Face too small or blurry"
		case .invalidConfiguration: "Recognition settings are invalid"
		case .cancelled: "Scan was cancelled"
		}
	}

	private static func smooth(_ old: Double?, _ fresh: Double?) -> Double? {
		guard let fresh, fresh.isFinite else { return old }
		guard let old else { return fresh }
		return 0.35 * fresh + 0.65 * old
	}
}
