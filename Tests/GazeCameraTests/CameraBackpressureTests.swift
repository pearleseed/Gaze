import CoreGraphics
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import Synchronization
import Testing
import Vision

@Test func cameraCaptureDriverPrefersBiPlanarFullRangeYUV() {
	let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
	let packed = kCVPixelFormatType_32BGRA
	let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
	#expect(CameraCaptureDriver.preferredPixelFormat == fullRange)
	#expect(CameraCaptureDriver.pixelFormat(available: [packed, videoRange, fullRange]) == fullRange)
	#expect(CameraCaptureDriver.pixelFormat(available: [packed, videoRange]) == packed)
}

private enum StubVisionError: Error {
	case detectionFailed
}

private final class CountingVisionRunner: FaceVisionRunning, @unchecked Sendable {
	struct Counts: Sendable, Equatable {
		var rectangles = 0
		var batchedFaceBoxes: [[CGRect]] = []
	}

	private let counts = Mutex(Counts())
	private let faces: [VNFaceObservation]
	private let shouldThrowOnDetect: Bool

	init(faces: [VNFaceObservation], shouldThrowOnDetect: Bool = false) {
		self.faces = faces
		self.shouldThrowOnDetect = shouldThrowOnDetect
	}

	var recordedCounts: Counts {
		counts.withLock { $0 }
	}

	func detectRectangles(using request: VNDetectFaceRectanglesRequest) throws -> [VNFaceObservation] {
		counts.withLock { $0.rectangles += 1 }
		if shouldThrowOnDetect {
			throw StubVisionError.detectionFailed
		}
		return faces
	}

	func analyseFaces(
		_ faces: [VNFaceObservation],
		using landmarksRequest: VNDetectFaceLandmarksRequest,
		qualityRequest: VNDetectFaceCaptureQualityRequest,
		buffer: CVPixelBuffer
	) -> [FaceSample] {
		counts.withLock { $0.batchedFaceBoxes.append(faces.map(\.boundingBox)) }
		return []
	}
}

private func makeStubPixelBuffer() throws -> CVPixelBuffer {
	var pixelBuffer: CVPixelBuffer?
	let status = CVPixelBufferCreate(
		kCFAllocatorDefault,
		32,
		32,
		kCVPixelFormatType_32BGRA,
		nil,
		&pixelBuffer
	)
	#expect(status == kCVReturnSuccess)
	return try #require(pixelBuffer)
}

private func makeStubFaceSample() throws -> FaceSample {
	let buffer = try makeStubPixelBuffer()
	let box = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)
	let face = VNFaceObservation(boundingBox: box)
	let request = VNDetectFaceLandmarksRequest()
	request.inputFaceObservations = [face]
	try VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
	let landmarks = try #require(request.results?.first?.landmarks)
	return FaceSample(
		landmarks: landmarks,
		boundingBox: box,
		pose: .zero,
		quality: 0.8,
		hasQualityMeasurement: true,
		pixelBuffer: buffer
	)
}

@Suite("Camera Backpressure & Presence-Only Pipeline")
struct CameraBackpressureTests {
	@Test func brightnessSkipsRowPaddingAndAlphaOnNarrowFrames() throws {
		let width = 17
		var result: CVPixelBuffer?
		try #require(CVPixelBufferCreate(
			kCFAllocatorDefault, width, 5, kCVPixelFormatType_32BGRA,
			[kCVPixelBufferBytesPerRowAlignmentKey: 128] as CFDictionary, &result) == kCVReturnSuccess)
		let buffer = try #require(result)
		try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
		let stride = CVPixelBufferGetBytesPerRow(buffer)
		let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
		memset(base, 255, 5 * stride)
		for y in 0..<5 {
			for x in 0..<width {
				let offset = y * stride + 4 * x
				base[offset] = UInt8(x)
				base[offset + 1] = UInt8(y)
				base[offset + 2] = 20
			}
		}
		CVPixelBufferUnlockBaseAddress(buffer, [])
		#expect(FrameBrightness.mean(buffer) == Float(10) / 255)
	}

	@Test func sampleProxyKeepsFirstThreeLargestFacesInStableOrder() throws {
		let boxes = [0.20, 0.25, 0.25, 0.25, 0.30, 0.25].enumerated().map { index, width in
			CGRect(x: CGFloat(index) / 10, y: 0.2, width: width, height: 0.3)
		}
		let runner = CountingVisionRunner(faces: boxes.map { VNFaceObservation(boundingBox: $0) })
		let proxy = SampleProxy(allowsBystanders: true, makeVisionRunner: { _ in runner }, onOutput: { _ in })
		proxy.process(buffer: try makeStubPixelBuffer(), capturedAt: .now)
		#expect(runner.recordedCounts.batchedFaceBoxes == [[boxes[4], boxes[1], boxes[2]]])
	}

	@Test func twoFaceSelectionPreservesSizeFilterAndTieOrder() throws {
		let first = CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.25)
		let tied = CGRect(x: 0.6, y: 0.1, width: 0.25, height: 0.25)
		let large = CGRect(x: 0.5, y: 0.1, width: 0.3, height: 0.4)
		let tiny = CGRect(x: 0.5, y: 0.1, width: 0.05, height: 0.05)
		let buffer = try makeStubPixelBuffer()
		for (boxes, expected) in [
			([first, tied], [first, tied]), ([first, large], [large, first]), ([large, first], [large, first]),
			([first, tiny], [first]), ([tiny, first], [first]), ([tiny, tiny], []),
		] {
			let runner = CountingVisionRunner(faces: boxes.map { VNFaceObservation(boundingBox: $0) })
			let proxy = SampleProxy(allowsBystanders: true, makeVisionRunner: { _ in runner }, onOutput: { _ in })
			proxy.process(buffer: buffer, capturedAt: .now)
			#expect(runner.recordedCounts.batchedFaceBoxes == (expected.isEmpty ? [] : [expected]))
		}
	}

	@Test(arguments: [0.1, Double.nan])
	func facePoseResolvedDoesNotEvaluateEstimateWhenVisionSuppliesAllAxes(visionYaw: Double) {
		var estimateCalls = 0
		let pose = FacePose.resolved(
			visionYaw: visionYaw, visionPitch: -0.05, visionRoll: 0.02,
			estimate: {
				estimateCalls += 1
				return .zero
			}()
		)

		#expect(estimateCalls == 0)
		#expect(pose.yawSource == .vision && pose.pitchSource == .vision && pose.rollSource == .vision)
		#expect(visionYaw.isNaN ? pose.yaw.isNaN : pose.yaw == visionYaw)
	}

	@Test func facePoseResolvedEvaluatesEstimateOnceAndPreservesNonfiniteVisionAxis() {
		var estimateCalls = 0
		let pose = FacePose.resolved(
			visionYaw: .nan, visionPitch: nil, visionRoll: nil,
			estimate: {
				estimateCalls += 1
				return FacePose(
					yaw: 0.2, pitch: 0.3, roll: .nan,
					yawSource: .landmarkEstimate, pitchSource: .landmarkEstimate, rollSource: .unavailable)
			}()
		)

		#expect(estimateCalls == 1)
		#expect(pose.yaw.isNaN && pose.yawSource == .vision)
		#expect(pose.pitch == 0.3 && pose.pitchSource == .landmarkEstimate)
		#expect(pose.roll.isNaN && pose.rollSource == .unavailable)
	}

	@Test func sampleProxySkipsLandmarksAndQualityForOneTinyFaceAndEmitsDistanceDiagnostic() throws {
		let tinyBox = CGRect(x: 0.45, y: 0.45, width: 0.05, height: 0.05)
		let runner = CountingVisionRunner(faces: [VNFaceObservation(boundingBox: tinyBox)])
		let emitted = Mutex<SampleProxy.Output?>(nil)
		let proxy = SampleProxy(
			analysisMode: .full, makeVisionRunner: { _ in runner },
			onOutput: { output in emitted.withLock { $0 = output } })

		let capturedAt = ContinuousClock.now
		proxy.process(buffer: try makeStubPixelBuffer(), capturedAt: capturedAt)

		#expect(runner.recordedCounts == .init(rectangles: 1))
		guard case .full(let sample, let absence, let outputCapturedAt)? = emitted.withLock({ $0 }) else {
			Issue.record("Expected a full result carrying the tiny face")
			return
		}
		#expect(absence == nil)
		#expect(outputCapturedAt == capturedAt)
		let face = try #require(sample)
		#expect(face.boundingBox == tinyBox)
		#expect(face.landmarks == nil)
		#expect(face.frameToken != 0)
		#expect(!face.hasQualityMeasurement)
		#expect(FrameQuality.rejection(face) == .tooSmall)
	}

	@Test func sampleProxyBatchesEligibleFacesIntoOneAnalysisInLargestFirstOrder() throws {
		let smaller = CGRect(x: 0.55, y: 0.2, width: 0.3, height: 0.35)
		let largest = CGRect(x: 0.1, y: 0.2, width: 0.35, height: 0.4)
		let tiny = CGRect(x: 0.9, y: 0.2, width: 0.04, height: 0.06)
		let runner = CountingVisionRunner(faces: [smaller, largest, tiny].map { VNFaceObservation(boundingBox: $0) })
		let proxy = SampleProxy(
			analysisMode: .full, allowsBystanders: true,
			makeVisionRunner: { _ in runner }, onOutput: { _ in })

		proxy.process(buffer: try makeStubPixelBuffer(), capturedAt: .now)

		#expect(runner.recordedCounts == .init(rectangles: 1, batchedFaceBoxes: [[largest, smaller]]))
	}

	@Test func sampleProxyPresenceOnlyEmitsNoPixelBufferForTinyFace() throws {
		let face = VNFaceObservation(boundingBox: CGRect(x: 0.45, y: 0.45, width: 0.05, height: 0.05))
		let runner = CountingVisionRunner(faces: [face])
		let emitted = Mutex<SampleProxy.Output?>(nil)
		let proxy = SampleProxy(
			analysisMode: .presenceOnly, makeVisionRunner: { _ in runner },
			onOutput: { output in emitted.withLock { $0 = output } })

		proxy.process(buffer: try makeStubPixelBuffer(), capturedAt: .now)

		guard case .presence(let verdict, _)? = emitted.withLock({ $0 }) else {
			Issue.record("Expected a presence-only result for the tiny face")
			return
		}
		#expect(verdict == .facePresent)
		#expect(runner.recordedCounts == .init(rectangles: 1))
	}

	@Test func rectangleOnlySampleDoesNotBecomeUsableAtAnAcceptedDistance() throws {
		let sample = FaceSample(
			landmarks: nil, boundingBox: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4),
			pose: .zero, quality: 0, hasQualityMeasurement: false, pixelBuffer: try makeStubPixelBuffer())

		#expect(FrameQuality.rejection(sample) == .invalidMeasurements)
	}

	@Test func mailboxRetainsOnlyLatestElementAndCountsDroppedFrames() throws {
		let mailbox = LatestFrameMailbox<Int>()

		#expect(mailbox.enqueue(1) == true)
		#expect(mailbox.enqueue(2) == false)
		#expect(mailbox.enqueue(3) == false)
		#expect(mailbox.enqueue(4) == false)
		#expect(mailbox.enqueue(5) == false)

		let first = try #require(mailbox.take())
		#expect(first.element == 5)
		#expect(first.droppedBefore == 4)
		#expect(mailbox.take() == nil)
	}

	@Test func mailboxReentrancyNeverStrandsFramesArrivingDuringProcessing() throws {
		let mailbox = LatestFrameMailbox<String>()

		#expect(mailbox.enqueue("frame-1") == true)
		#expect(mailbox.enqueue("frame-2") == false)

		let taken = try #require(mailbox.take())
		#expect(taken.element == "frame-2")
		#expect(taken.droppedBefore == 1)

		// Producer pushes new frames while consumer is processing `taken`:
		// the first must signal a new drain task, subsequent overwrites must not.
		#expect(mailbox.enqueue("frame-3") == true)
		#expect(mailbox.enqueue("frame-4") == false)

		let followUp = try #require(mailbox.take())
		#expect(followUp.element == "frame-4")
		#expect(followUp.droppedBefore == 1)
		#expect(mailbox.take() == nil)
	}

	@Test func mailboxClearDiscardsPendingItemAndResetsScheduleState() {
		let mailbox = LatestFrameMailbox<Int>()

		#expect(mailbox.enqueue(10) == true)
		#expect(mailbox.enqueue(20) == false)
		mailbox.clear()

		#expect(mailbox.take() == nil)
		#expect(mailbox.enqueue(30) == true)
		let afterClear = mailbox.take()
		#expect(afterClear?.element == 30)
		#expect(afterClear?.droppedBefore == 0)
	}

	@Test func mailboxPreservesTotalAccountingAcrossConcurrentProducers() async {
		let mailbox = LatestFrameMailbox<Int>()
		let totalFrames = 200
		let delivered = Mutex(0)
		let dropped = Mutex(0)
		let lastSeen = Mutex(0)

		await withTaskGroup(of: Void.self) { group in
			group.addTask {
				for frame in 1...totalFrames {
					_ = mailbox.enqueue(frame)
					if frame % 10 == 0 {
						await Task.yield()
					}
				}
			}
			group.addTask {
				while lastSeen.withLock({ $0 }) < totalFrames {
					if let batch = mailbox.take() {
						delivered.withLock { $0 += 1 }
						dropped.withLock { $0 += batch.droppedBefore }
						lastSeen.withLock { $0 = max($0, batch.element) }
					} else {
						await Task.yield()
					}
				}
			}
		}

		let totalDelivered = delivered.withLock { $0 }
		let totalDropped = dropped.withLock { $0 }
		#expect(lastSeen.withLock { $0 } == totalFrames)
		#expect(totalDelivered + totalDropped == totalFrames)
	}

	@Test func continuityInvalidatesPriorProofWhenFramesWereDroppedEvenWithinGapBudget() {
		var continuity = CameraEvidenceContinuity()
		let t0 = ContinuousClock.now
		let firstAccepted = continuity.record(usable: true, capturedAt: t0)
		#expect(firstAccepted)
		let priorRevision = continuity.revision
		#expect(continuity.permits(priorRevision, at: t0))

		// 33ms is well inside CameraEvidenceContinuity.maximumGap (240ms),
		// yet droppedBefore > 0 means intervening frames were missed.
		let t1 = t0.advanced(by: .milliseconds(33))
		let postDropAccepted = continuity.record(usable: true, capturedAt: t1, droppedBefore: 1)
		#expect(postDropAccepted)
		#expect(!continuity.permits(priorRevision, at: t1))

		let freshRevision = continuity.revision
		#expect(freshRevision != priorRevision)
		#expect(continuity.permits(freshRevision, at: t1))

		// Out-of-order timestamp with droppedBefore > 0 still fails closed.
		let outOfOrderAccepted = continuity.record(usable: true, capturedAt: t1, droppedBefore: 1)
		#expect(!outOfOrderAccepted)
		#expect(!continuity.permits(continuity.revision, at: t1))

		// Unusable (e.g. presenceOnly or quality-rejected) frames never satisfy recognition continuity.
		let t2 = t1.advanced(by: .milliseconds(33))
		let unusableAccepted = continuity.record(usable: false, capturedAt: t2, droppedBefore: 0)
		#expect(unusableAccepted)
		#expect(!continuity.permits(continuity.revision, at: t2))
	}

	@Test(arguments: [
		(0, true, PresenceObservation.Verdict.noFace),
		(1, true, PresenceObservation.Verdict.facePresent),
		(2, true, PresenceObservation.Verdict.facePresent),
		(5, true, PresenceObservation.Verdict.facePresent),
		(0, false, PresenceObservation.Verdict.indeterminate),
		(1, false, PresenceObservation.Verdict.indeterminate),
		(-1, true, PresenceObservation.Verdict.indeterminate),
	])
	func sampleProxyPresenceVerdictMapsCountsAndErrors(
		detectedCount: Int,
		detectionSucceeded: Bool,
		expected: PresenceObservation.Verdict
	) {
		#expect(
			SampleProxy.presenceVerdict(detectedCount: detectedCount, detectionSucceeded: detectionSucceeded)
				== expected
		)
	}

	@Test func sampleProxyPresenceOnlyRunsZeroLandmarkOrQualityRequests() throws {
		let buffer = try makeStubPixelBuffer()
		let face = VNFaceObservation(boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.4, height: 0.4))
		let observed = Mutex<[SampleProxy.Output]>([])

		let runnerWithFaces = CountingVisionRunner(faces: [face, face])
		let presenceProxy = SampleProxy(
			analysisMode: .presenceOnly,
			allowsBystanders: true,
			makeVisionRunner: { _ in runnerWithFaces },
			onOutput: { output in observed.withLock { $0.append(output) } }
		)
		let t1 = ContinuousClock.now
		presenceProxy.process(buffer: buffer, capturedAt: t1)

		let runnerEmpty = CountingVisionRunner(faces: [])
		let emptyProxy = SampleProxy(
			analysisMode: .presenceOnly,
			allowsBystanders: true,
			makeVisionRunner: { _ in runnerEmpty },
			onOutput: { output in observed.withLock { $0.append(output) } }
		)
		let t2 = t1.advanced(by: .milliseconds(33))
		emptyProxy.process(buffer: buffer, capturedAt: t2)

		let runnerError = CountingVisionRunner(faces: [], shouldThrowOnDetect: true)
		let errorProxy = SampleProxy(
			analysisMode: .presenceOnly,
			allowsBystanders: true,
			makeVisionRunner: { _ in runnerError },
			onOutput: { output in observed.withLock { $0.append(output) } }
		)
		let t3 = t2.advanced(by: .milliseconds(33))
		errorProxy.process(buffer: buffer, capturedAt: t3)

		let runnerStrictBystanders = CountingVisionRunner(faces: [face, face])
		let strictPresenceProxy = SampleProxy(
			analysisMode: .presenceOnly,
			allowsBystanders: false,
			makeVisionRunner: { _ in runnerStrictBystanders },
			onOutput: { output in observed.withLock { $0.append(output) } }
		)
		let t4 = t3.advanced(by: .milliseconds(33))
		strictPresenceProxy.process(buffer: buffer, capturedAt: t4)

		#expect(runnerWithFaces.recordedCounts == .init(rectangles: 1))
		#expect(runnerEmpty.recordedCounts == .init(rectangles: 1))
		#expect(runnerError.recordedCounts == .init(rectangles: 1))
		#expect(runnerStrictBystanders.recordedCounts == .init(rectangles: 1))

		let outputs = observed.withLock { $0 }
		#expect(outputs.count == 4)
		guard outputs.count == 4 else { return }
		if case .presence(let verdict, let capturedAt) = outputs[0] {
			#expect(verdict == .facePresent)
			#expect(capturedAt == t1)
		} else {
			Issue.record("Expected .presence output for facePresent")
		}
		if case .presence(let verdict, let capturedAt) = outputs[1] {
			#expect(verdict == .noFace)
			#expect(capturedAt == t2)
		} else {
			Issue.record("Expected .presence output for noFace")
		}
		if case .presence(let verdict, let capturedAt) = outputs[2] {
			#expect(verdict == .indeterminate)
			#expect(capturedAt == t3)
		} else {
			Issue.record("Expected .presence output for indeterminate")
		}
		if case .presence(let verdict, let capturedAt) = outputs[3] {
			#expect(verdict == .facePresent)
			#expect(capturedAt == t4)
		} else {
			Issue.record("Expected .presence output for strict-bystander facePresent")
		}
	}

	@Test func sampleProxyFullModeInvokesLandmarkAndQualityAnalysisWhenFaceFound() throws {
		let buffer = try makeStubPixelBuffer()
		let face = VNFaceObservation(boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.4, height: 0.4))
		let runner = CountingVisionRunner(faces: [face])
		let outputs = Mutex<[SampleProxy.Output]>([])

		let fullProxy = SampleProxy(
			analysisMode: .full,
			allowsBystanders: false,
			makeVisionRunner: { _ in runner },
			onOutput: { output in outputs.withLock { $0.append(output) } }
		)
		fullProxy.process(buffer: buffer, capturedAt: .now)

		#expect(runner.recordedCounts == .init(rectangles: 1, batchedFaceBoxes: [[face.boundingBox]]))

		let multiFaceRunner = CountingVisionRunner(faces: [face, face])
		let strictMultiProxy = SampleProxy(
			analysisMode: .full,
			allowsBystanders: false,
			makeVisionRunner: { _ in multiFaceRunner },
			onOutput: { output in outputs.withLock { $0.append(output) } }
		)
		strictMultiProxy.process(buffer: buffer, capturedAt: .now)
		#expect(multiFaceRunner.recordedCounts == .init(rectangles: 1))
		if case .full(let sample, let absence, _)? = outputs.withLock({ $0.last }) {
			#expect(sample == nil)
			#expect(absence == .multipleFaces(2))
		} else {
			Issue.record("Expected .full multipleFaces(2) output")
		}
	}

	@Test @MainActor func cameraControllerExposesAnalysisModeAndPresenceCallback() {
		let defaultController = CameraController()
		#expect(defaultController.analysisMode == .full)

		let presenceController = CameraController(
			accessScope: .foreground,
			allowsBystanders: true,
			analysisMode: .presenceOnly
		)
		#expect(presenceController.analysisMode == .presenceOnly)
		presenceController.onPresenceObserved = { _ in }
		presenceController.stop()
		#expect(presenceController.state == .idle)
	}

	@Test @MainActor func cameraControllerWaitForNextFrameDoesNotSuspendWhenStopped() async {
		let controller = CameraController(accessScope: .foreground)
		controller.stop()
		#expect(await !controller.waitForNextFrame(after: controller.frameID, timeout: .seconds(2)))
	}

	@Test @MainActor func cameraControllerWaitForNextFrameWakesOnAcceptedDelivery() async {
		var lease = CameraFrameLease()
		let generation = lease.begin()
		let controller = CameraController(lease: lease)
		let cursor = controller.frameID
		let waiter = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .seconds(2)) }

		let capturedAt = ContinuousClock.now
		controller.deliver(.full(sample: nil, absence: .noFace, capturedAt: capturedAt), generation: generation)

		#expect(await waiter.value)
		#expect(controller.frameID != cursor)
		#expect(controller.lastFrameCapturedAt == capturedAt)
		// A scan may have been suspended in inference when the next frame arrived.
		#expect(await controller.waitForNextFrame(after: cursor, timeout: .zero))
	}

	@Test @MainActor func cameraControllerWaitForNextFrameWakesOnRejectedDeliveryWithoutAdvancingEvidence() async {
		var lease = CameraFrameLease()
		let generation = lease.begin()
		let controller = CameraController(lease: lease)
		let cursor = controller.frameID
		var callback: FaceAbsence?
		controller.onFrameAnalyzed = { absence, _, _ in callback = absence }
		let waiter = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .seconds(2)) }

		let capturedAt = ContinuousClock.now
		controller.deliver(
			.full(sample: nil, absence: .noFace, capturedAt: capturedAt), generation: generation,
			now: capturedAt.advanced(by: .milliseconds(510)))

		#expect(await waiter.value)
		#expect(controller.frameID == cursor)
		#expect(controller.lastFrameCapturedAt == nil)
		#expect(callback == .detectionFailed)
	}

	@Test @MainActor func cameraControllerWaitForNextFrameUnblocksOnStop() async {
		var lease = CameraFrameLease()
		_ = lease.begin()
		let controller = CameraController(lease: lease)
		let start = ContinuousClock.now
		let waiter = Task.immediate {
			await controller.waitForNextFrame(after: controller.frameID, timeout: .seconds(2))
		}
		controller.stop()

		#expect(await !waiter.value)
		#expect(start.duration(to: .now) < .milliseconds(250))
	}

	@Test @MainActor func cameraControllerWaitForNextFrameCancellationLeavesOtherWaitersAlive() async {
		var lease = CameraFrameLease()
		let generation = lease.begin()
		let controller = CameraController(lease: lease)
		let cursor = controller.frameID
		let cancelled = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .seconds(2)) }
		let waiting = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .seconds(2)) }
		cancelled.cancel()
		#expect(await !cancelled.value)

		controller.deliver(.full(sample: nil, absence: .noFace, capturedAt: .now), generation: generation)
		#expect(await waiting.value)
		let cancelledBeforeWait = Task.immediate {
			withUnsafeCurrentTask { $0?.cancel() }
			return await controller.waitForNextFrame(after: cursor, timeout: .seconds(2))
		}
		#expect(await !cancelledBeforeWait.value)
	}

	@Test @MainActor func cameraControllerWaitForNextFrameTimesOutWithoutDelivery() async {
		var lease = CameraFrameLease()
		_ = lease.begin()
		let controller = CameraController(lease: lease)
		let start = ContinuousClock.now
		#expect(await !controller.waitForNextFrame(after: controller.frameID, timeout: .milliseconds(10)))
		#expect(start.duration(to: .now) >= .milliseconds(10))
	}

	@Test @MainActor func cameraControllerWaitForNextFrameRejectsDeliveryAfterWaitDeadline() async {
		var lease = CameraFrameLease()
		let generation = lease.begin()
		let controller = CameraController(lease: lease)
		let cursor = controller.frameID
		let capturedAt = ContinuousClock.now
		let expired = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .milliseconds(10)) }
		let pending = Task.immediate { await controller.waitForNextFrame(after: cursor, timeout: .seconds(2)) }

		// Keep MainActor occupied until after the short deadline so delivery gets to
		// resolve the waiter before its timeout task runs. The lease clock is separate.
		func blockMainActor() { Thread.sleep(forTimeInterval: 0.03) }
		blockMainActor()
		controller.deliver(
			.full(sample: nil, absence: .noFace, capturedAt: capturedAt), generation: generation, now: capturedAt)

		#expect(await !expired.value)
		#expect(await pending.value)
		#expect(controller.frameID != cursor)
	}

	@Test func sanitizeForQueueStripsStaleFullFramesAndPreservesFreshFullFrames() throws {
		let faceSample = try makeStubFaceSample()
		let capturedAt = ContinuousClock.now

		// Exact maximumAge boundary (500 ms) and zero age pass through untouched.
		for age in [Duration.zero, CameraFrameLease.maximumAge] {
			let now = capturedAt.advanced(by: age)
			let fresh = CameraController.sanitizeForQueue(
				.full(sample: faceSample, absence: nil, capturedAt: capturedAt),
				now: now
			)
			if case .full(let sample, let absence, let outputCapturedAt) = fresh {
				#expect(sample != nil)
				#expect(absence == nil)
				#expect(outputCapturedAt == capturedAt)
			} else {
				Issue.record("Expected fresh .full frame to pass through untouched at age \(age)")
			}
		}

		// Stale (> 500 ms) and future (> now) .full frames strip FaceSample / CVPixelBuffer -> .detectionFailed.
		for now in [
			capturedAt.advanced(by: .milliseconds(510)),
			capturedAt.advanced(by: .nanoseconds(-1)),
		] {
			let sanitized = CameraController.sanitizeForQueue(
				.full(sample: faceSample, absence: nil, capturedAt: capturedAt),
				now: now
			)
			if case .full(let sample, let absence, let outputCapturedAt) = sanitized {
				#expect(sample == nil)
				#expect(absence == .detectionFailed)
				#expect(outputCapturedAt == capturedAt)
			} else {
				Issue.record("Expected sanitized .full output")
			}
		}
	}

	@Test func sanitizeForQueueConvertsStalePresenceToIndeterminateAndPreservesFresh() {
		let capturedAt = ContinuousClock.now

		for verdict in [PresenceObservation.Verdict.facePresent, .noFace, .indeterminate] {
			let freshAtBoundary = CameraController.sanitizeForQueue(
				.presence(verdict: verdict, capturedAt: capturedAt),
				now: capturedAt.advanced(by: CameraFrameLease.maximumAge)
			)
			if case .presence(let outputVerdict, let outputCapturedAt) = freshAtBoundary {
				#expect(outputVerdict == verdict)
				#expect(outputCapturedAt == capturedAt)
			} else {
				Issue.record("Expected fresh .presence output to remain untouched")
			}

			for now in [
				capturedAt.advanced(by: .milliseconds(510)),
				capturedAt.advanced(by: .nanoseconds(-1)),
			] {
				let stale = CameraController.sanitizeForQueue(
					.presence(verdict: verdict, capturedAt: capturedAt),
					now: now
				)
				if case .presence(let outputVerdict, let outputCapturedAt) = stale {
					#expect(outputVerdict == .indeterminate)
					#expect(outputCapturedAt == capturedAt)
				} else {
					Issue.record("Expected stale .presence output")
				}
			}
		}
	}

	@Test @MainActor func deliverRejectsExpiredFramesInvalidatesContinuityAndEmitsIndeterminate() {
		let capturedAt = ContinuousClock.now
		let deliveredAt = capturedAt.advanced(by: .milliseconds(510))

		let presenceController = CameraController(
			accessScope: .foreground, allowsBystanders: true, analysisMode: .presenceOnly)
		var observedPresence: [PresenceObservation] = []
		var observedAbsence: [FaceAbsence?] = []
		presenceController.onPresenceObserved = { observedPresence.append($0) }
		presenceController.onFrameAnalyzed = { absence, _, _ in observedAbsence.append(absence) }

		let initialRevision = presenceController.evidenceContinuity.revision
		let sanitizedPresence = CameraController.sanitizeForQueue(
			.presence(verdict: .facePresent, capturedAt: capturedAt),
			now: deliveredAt
		)
		presenceController.deliver(sanitizedPresence, droppedBefore: 0, generation: UUID(), now: deliveredAt)

		#expect(presenceController.analyzedFrames == 1)
		#expect(presenceController.expiredFrames == 1)
		#expect(presenceController.evidenceContinuity.revision != initialRevision)
		#expect(observedPresence == [PresenceObservation(verdict: .indeterminate, frameID: 1, capturedAt: capturedAt)])
		#expect(observedAbsence == [.detectionFailed])

		let fullController = CameraController(accessScope: .foreground, allowsBystanders: false, analysisMode: .full)
		var fullAbsences: [FaceAbsence?] = []
		fullController.onFrameAnalyzed = { absence, _, _ in fullAbsences.append(absence) }

		let fullRevision = fullController.evidenceContinuity.revision
		let sanitizedFull = CameraController.sanitizeForQueue(
			.full(sample: nil, absence: .noFace, capturedAt: capturedAt),
			now: deliveredAt
		)
		fullController.deliver(sanitizedFull, droppedBefore: 0, generation: UUID(), now: deliveredAt)

		#expect(fullController.analyzedFrames == 1)
		#expect(fullController.expiredFrames == 1)
		#expect(fullController.evidenceContinuity.revision != fullRevision)
		#expect(fullAbsences == [.detectionFailed])
	}

	@Test func sampleProxyPresenceOnlyThrottlesFramesWithinMinimumInterval() throws {
		let runner = CountingVisionRunner(faces: [])
		let outputs = Mutex<[SampleProxy.Output]>([])
		let proxy = SampleProxy(
			analysisMode: .presenceOnly,
			makeVisionRunner: { _ in runner },
			onOutput: { output in outputs.withLock { $0.append(output) } }
		)

		let buffer = try makeStubPixelBuffer()
		let t0 = ContinuousClock.now
		proxy.process(buffer: buffer, capturedAt: t0)
		proxy.process(buffer: buffer, capturedAt: t0.advanced(by: .milliseconds(33)))
		proxy.process(buffer: buffer, capturedAt: t0.advanced(by: .milliseconds(150)))
		proxy.process(buffer: buffer, capturedAt: t0.advanced(by: .milliseconds(200)))

		#expect(SampleProxy.presenceMinimumInterval == .milliseconds(200))
		#expect(runner.recordedCounts.rectangles == 2)
		#expect(outputs.withLock { $0.count } == 2)
	}
}
