@preconcurrency import AVFoundation
import Foundation
import GazeCore
import Synchronization
import Vision

/// `@unchecked Sendable`: wraps non-Sendable AVFoundation capture handles (`AVCaptureSession`,
/// `AVCaptureVideoDataOutput`) and serialises all capture-session mutations on `sharedSessionQueue`
/// (with `allowsBystanders`, `fastFrames`, and `analysisMode` configured once on `MainActor` before `start`).
package final class CameraCaptureDriver: @unchecked Sendable {
	package static let preferredPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

	package static func pixelFormat(available formats: [OSType]) -> OSType {
		formats.contains(preferredPixelFormat) ? preferredPixelFormat : kCVPixelFormatType_32BGRA
	}

	let session = AVCaptureSession()
	private let output = AVCaptureVideoDataOutput()
	private static let sharedSessionQueue = DispatchQueue(
		label: "com.pearleseed.gaze.camera.session", qos: .userInitiated)
	private let frameQueue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).capture", qos: .userInitiated)
	private var proxy: SampleProxy?
	var analysisMode: CameraAnalysisMode = .full
	var allowsBystanders = false
	/// Smaller frames reach a first match sooner; enrolment keeps full size.
	var fastFrames = false

	func start(
		with device: AVCaptureDevice,
		onOutput: @escaping @Sendable (SampleProxy.Output) -> Void
	) async throws -> Bool {
		try await withCheckedThrowingContinuation { continuation in
			Self.sharedSessionQueue.async { [self] in
				do {
					try configure(with: device, onOutput: onOutput)
					session.startRunning()
					continuation.resume(returning: session.isRunning)
				} catch { continuation.resume(throwing: error) }
			}
		}
	}

	func stop() {
		Self.sharedSessionQueue.async { [self] in
			output.setSampleBufferDelegate(nil, queue: nil)
			if session.isRunning { session.stopRunning() }
			proxy = nil
		}
	}

	private func configure(
		with device: AVCaptureDevice,
		onOutput: @escaping @Sendable (SampleProxy.Output) -> Void
	) throws {
		try configureSession(with: device, onOutput: onOutput)
		// The available formats depend on the active input and format selected at commit.
		let pixelFormat = Self.pixelFormat(available: output.availableVideoPixelFormatTypes)
		output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
		guard fastFrames else { return }

		// Committing the preset selects the active format and resets frame durations.
		do {
			try device.lockForConfiguration()
			defer { device.unlockForConfiguration() }
			if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
				$0.minFrameRate <= 30 && 30 <= $0.maxFrameRate
			}) {
				device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
			}
		} catch {}
	}

	private func configureSession(
		with device: AVCaptureDevice,
		onOutput: @escaping @Sendable (SampleProxy.Output) -> Void
	) throws {
		session.beginConfiguration()
		defer { session.commitConfiguration() }

		session.outputs.forEach(session.removeOutput)
		// Clear the previous device's pixel format request before reconnecting the output.
		output.videoSettings = [:]
		session.inputs.forEach(session.removeInput)
		let input = try AVCaptureDeviceInput(device: device)
		guard session.canAddInput(input) else {
			throw NSError(
				domain: AppIdentity.bundleIdentifier, code: 1,
				userInfo: [NSLocalizedDescriptionKey: "Could not read from the built-in camera."])
		}
		session.addInput(input)
		let preferredPreset: AVCaptureSession.Preset = fastFrames ? .hd1280x720 : .hd1920x1080
		session.sessionPreset = session.canSetSessionPreset(preferredPreset) ? preferredPreset : .high

		let proxy = SampleProxy(analysisMode: analysisMode, allowsBystanders: allowsBystanders, onOutput: onOutput)
		self.proxy = proxy

		// Analysing stale frames just delays recognition, so drop rather than queue.
		output.alwaysDiscardsLateVideoFrames = true
		output.setSampleBufferDelegate(proxy, queue: frameQueue)

		guard session.canAddOutput(output) else {
			throw NSError(
				domain: AppIdentity.bundleIdentifier, code: 2,
				userInfo: [NSLocalizedDescriptionKey: "Could not attach the video output."])
		}
		session.addOutput(output)
	}
}

// MARK: - Vision

/// Abstracts Vision request execution per frame so `SampleProxy` can be tested
/// deterministically without camera hardware.
package protocol FaceVisionRunning {
	func detectRectangles(using request: VNDetectFaceRectanglesRequest) throws -> [VNFaceObservation]
	func analyseFaces(
		_ observations: [VNFaceObservation],
		using landmarksRequest: VNDetectFaceLandmarksRequest,
		qualityRequest: VNDetectFaceCaptureQualityRequest,
		buffer: CVPixelBuffer
	) -> [FaceSample]
}

private struct VisionFrameRunner: FaceVisionRunning {
	private let handler: VNImageRequestHandler

	init(buffer: CVPixelBuffer) {
		self.handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
	}

	func detectRectangles(using request: VNDetectFaceRectanglesRequest) throws -> [VNFaceObservation] {
		try handler.perform([request])
		return request.results ?? []
	}

	/// Landmarks, capture quality and pose in the order of the input faces.
	func analyseFaces(
		_ observations: [VNFaceObservation],
		using landmarksRequest: VNDetectFaceLandmarksRequest,
		qualityRequest: VNDetectFaceCaptureQualityRequest,
		buffer: CVPixelBuffer
	) -> [FaceSample] {
		landmarksRequest.inputFaceObservations = observations
		qualityRequest.inputFaceObservations = observations
		do { try handler.perform([landmarksRequest, qualityRequest]) } catch { return [] }
		let landmarkResults = landmarksRequest.results ?? []
		let qualityResults = qualityRequest.results ?? []
		return observations.compactMap { face in
			// Vision preserves each observation's UUID, but can reorder the results.
			guard let landmarks = landmarkResults.first(where: { $0.uuid == face.uuid })?.landmarks else { return nil }
			// A reported zero means unusable; a missing measurement is a separate state.
			let quality = qualityResults.first(where: { $0.uuid == face.uuid })?.faceCaptureQuality
			let pose = FacePose.resolved(
				visionYaw: face.yaw?.doubleValue,
				visionPitch: face.pitch?.doubleValue,
				visionRoll: face.roll?.doubleValue,
				estimate: FacePose.estimate(from: landmarks))
			return FaceSample(
				landmarks: landmarks, boundingBox: face.boundingBox, pose: pose,
				quality: quality ?? 0, hasQualityMeasurement: quality != nil, pixelBuffer: buffer)
		}
	}
}

/// Runs Vision off the main actor and hands finished samples back.
package final class SampleProxy: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
	package enum Output: Sendable {
		case full(sample: FaceSample?, absence: FaceAbsence?, capturedAt: ContinuousClock.Instant)
		case presence(verdict: PresenceObservation.Verdict, capturedAt: ContinuousClock.Instant)

		package var capturedAt: ContinuousClock.Instant {
			switch self {
			case .full(_, _, let capturedAt), .presence(_, let capturedAt):
				return capturedAt
			}
		}
	}

	package static let presenceMinimumInterval: Duration = .milliseconds(200)
	private static let nextFrameToken = Atomic<UInt64>(1)

	private static func allocateFrameToken() -> UInt64 {
		let token = nextFrameToken.wrappingAdd(1, ordering: .relaxed).oldValue
		return token == 0 ? 1 : token
	}

	private let analysisMode: CameraAnalysisMode
	private let onOutput: @Sendable (Output) -> Void
	private let makeVisionRunner: @Sendable (CVPixelBuffer) -> any FaceVisionRunning
	private let rectanglesRequest = VNDetectFaceRectanglesRequest()
	private let landmarksRequest = VNDetectFaceLandmarksRequest()
	private let qualityRequest = VNDetectFaceCaptureQualityRequest()
	private let allowsBystanders: Bool
	private var lastPresenceProcessedAt: ContinuousClock.Instant?

	package init(
		analysisMode: CameraAnalysisMode = .full,
		allowsBystanders: Bool = false,
		makeVisionRunner: @escaping @Sendable (CVPixelBuffer) -> any FaceVisionRunning = {
			VisionFrameRunner(buffer: $0)
		},
		onOutput: @escaping @Sendable (Output) -> Void
	) {
		self.analysisMode = analysisMode
		self.allowsBystanders = allowsBystanders
		self.makeVisionRunner = makeVisionRunner
		self.onOutput = onOutput

		// Pose comes from the *rectangles* request, not the landmarks one, and only from
		// revision 3 onwards. Running landmarks alone returns observations whose yaw and
		// pitch are nil, which reads downstream as a head that never moves.
		if VNDetectFaceRectanglesRequest.supportedRevisions.contains(
			VNDetectFaceRectanglesRequestRevision3)
		{
			rectanglesRequest.revision = VNDetectFaceRectanglesRequestRevision3
		}
	}

	package static func presenceVerdict(detectedCount: Int, detectionSucceeded: Bool) -> PresenceObservation.Verdict {
		guard detectionSucceeded, detectedCount >= 0 else { return .indeterminate }
		return detectedCount > 0 ? .facePresent : .noFace
	}

	/// Faces analysed per frame when bystanders are allowed. Recognition runs on each, so
	/// this bounds the per-frame cost.
	static let maximumCandidates = 3

	/// The faces to analyse, largest first: the only one, or with bystanders allowed up to
	/// `maximumCandidates`. Recognition then decides which one, if any, is enrolled.
	static func candidateFaces(in faces: [VNFaceObservation], allowsBystanders: Bool) -> [VNFaceObservation] {
		if faces.count == 1 { return faces }
		guard allowsBystanders, faces.count > 1 else { return [] }
		// Faces below FrameQuality.minFaceHeight can never be used downstream
		// (LockWatcher filters every candidate through FrameQuality.rejection before
		// matching), so drop them before the landmark pass instead of analysing them.
		let minFaceHeight = FrameQuality.minFaceHeight
		// With a single bystander, one comparison is enough.
		if faces.count == 2 {
			let first = faces[0].boundingBox
			let second = faces[1].boundingBox
			guard first.height >= minFaceHeight else {
				return second.height >= minFaceHeight ? [faces[1]] : []
			}
			guard second.height >= minFaceHeight else { return [faces[0]] }
			return second.width * second.height > first.width * first.height ? [faces[1], faces[0]] : faces
		}
		// Keep only the largest candidates. Insert after equal areas to preserve
		// Vision's order when several faces tie at the cutoff.
		var best: [(face: VNFaceObservation, area: CGFloat)] = []
		best.reserveCapacity(maximumCandidates)
		for face in faces {
			let box = face.boundingBox
			guard box.height >= minFaceHeight else { continue }
			let area = box.width * box.height
			let index = best.firstIndex { $0.area < area } ?? best.count
			guard index < maximumCandidates else { continue }
			if best.count == maximumCandidates { best.removeLast() }
			best.insert((face, area), at: index)
		}
		return best.map(\.face)
	}

	package func captureOutput(
		_ output: AVCaptureOutput,
		didOutput sampleBuffer: CMSampleBuffer,
		from connection: AVCaptureConnection
	) {
		let capturedAt = ContinuousClock.now
		guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
		process(buffer: buffer, capturedAt: capturedAt)
	}

	package func process(buffer: CVPixelBuffer, capturedAt: ContinuousClock.Instant) {
		if analysisMode == .presenceOnly {
			if let last = lastPresenceProcessedAt,
				capturedAt >= last,
				last.duration(to: capturedAt) < Self.presenceMinimumInterval
			{
				return
			}
			lastPresenceProcessedAt = capturedAt
		} else {
			SceneBrightness.record(buffer, at: capturedAt)
		}

		let runner = makeVisionRunner(buffer)

		// Detect once, then hand the same observation to the two follow-up requests
		// rather than letting each re-detect. In `.presenceOnly` mode, stop after
		// rectangles so neither landmarks/quality nor pixel buffers leave this queue.
		let detected: [VNFaceObservation]
		do {
			detected = try runner.detectRectangles(using: rectanglesRequest)
		} catch {
			switch analysisMode {
			case .presenceOnly:
				onOutput(
					.presence(
						verdict: Self.presenceVerdict(detectedCount: 0, detectionSucceeded: false),
						capturedAt: capturedAt))
			case .full:
				onOutput(.full(sample: nil, absence: .detectionFailed, capturedAt: capturedAt))
			}
			return
		}

		if analysisMode == .presenceOnly {
			let verdict = Self.presenceVerdict(detectedCount: detected.count, detectionSucceeded: true)
			onOutput(.presence(verdict: verdict, capturedAt: capturedAt))
			return
		}

		if detected.count == 1, let face = detected.first, face.boundingBox.height < FrameQuality.minFaceHeight {
			let pose = FacePose.resolved(
				visionYaw: face.yaw?.doubleValue, visionPitch: face.pitch?.doubleValue,
				visionRoll: face.roll?.doubleValue, estimate: .unavailable)
			let sample = FaceSample(
				landmarks: nil, boundingBox: face.boundingBox, pose: pose,
				quality: 0, hasQualityMeasurement: false, pixelBuffer: buffer, frameToken: Self.allocateFrameToken())
			onOutput(.full(sample: sample, absence: nil, capturedAt: capturedAt))
			return
		}

		// Exactly one face during enrolment, or we decline to guess which one is the
		// user. Two faces in frame is also the shoulder-surfing case, so refusing is
		// the safe default there. The lock screen and Test Recognition (allowsBystanders)
		// analyse up to three faces and use the one that matches.
		// Exactly one, and the count is worth reporting rather than flattening.
		//
		// "No face" was shown for both an empty room and a room with two faces in it, which
		// are opposite problems: one means step closer, the other means something in the
		// background is being read as a person. Anybody debugging the second one from the
		// first one's wording is going to conclude the camera is broken.
		let candidates = Self.candidateFaces(in: detected, allowsBystanders: allowsBystanders)
		guard !candidates.isEmpty else {
			onOutput(
				.full(
					sample: nil, absence: detected.isEmpty ? .noFace : .multipleFaces(detected.count),
					capturedAt: capturedAt))
			return
		}
		var samples = runner.analyseFaces(
			candidates, using: landmarksRequest, qualityRequest: qualityRequest, buffer: buffer)
		for index in samples.indices {
			samples[index].frameToken = Self.allocateFrameToken()
		}
		guard var primary = samples.first else {
			onOutput(.full(sample: nil, absence: .analysisFailed, capturedAt: capturedAt))
			return
		}
		primary.bystanders = Array(samples.dropFirst())
		onOutput(.full(sample: primary, absence: nil, capturedAt: capturedAt))
	}
}
