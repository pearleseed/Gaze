import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import GazeCamera
import GazeCore
import IOSurface
import Synchronization
import Testing
import Vision

@testable import GazeRecognition

private let embeddingModelURL = URL(fileURLWithPath: #filePath)
	.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
	.appendingPathComponent("Resources/FaceEmbedding.mlmodelc")

private struct StubEmbedder: FaceEmbedder {
	let identifier = "coreml:test"
	let usesCosineSimilarity = true
	let matchThreshold: Float = 0.45
	let printToReturn: Faceprint?

	func embed(_ sample: FaceSample) -> Faceprint? {
		printToReturn
	}
}

private final class ConditionalStubEmbedder: FaceEmbedder {
	enum Call: Equatable {
		case full, upper, combinedFull, combinedUpper, enrollmentPair, similarity
	}

	let identifier = "coreml:test"
	let matchThreshold: Float = 0.45
	let full: Faceprint
	let upper: Faceprint
	let calls = Mutex<[Call]>([])

	init(full: Faceprint, upper: Faceprint) {
		self.full = full
		self.upper = upper
	}

	func embed(_ sample: FaceSample) -> Faceprint? {
		calls.withLock { $0.append(.full) }
		return full
	}

	func embedUpperFace(_ sample: FaceSample) -> Faceprint? {
		calls.withLock { $0.append(.upper) }
		return upper
	}

	func embedBoth(_ sample: FaceSample) -> (full: Faceprint?, upper: Faceprint?) {
		calls.withLock { $0.append(.enrollmentPair) }
		return (full, upper)
	}

	func embed(_ sample: FaceSample, alsoUpperIf shouldComputeUpper: (Faceprint) -> Bool)
		-> (full: Faceprint?, upper: Faceprint?)
	{
		calls.withLock { $0.append(.combinedFull) }
		guard shouldComputeUpper(full) else { return (full, nil) }
		calls.withLock { $0.append(.combinedUpper) }
		return (full, upper)
	}

	func similarity(_ a: Faceprint, _ b: Faceprint) -> Float {
		calls.withLock { $0.append(.similarity) }
		return a.similarity(to: b)
	}
}

private func makePixelBuffer(
	width: Int, height: Int, fillByte: UInt8 = 128, ioSurfaceBacked: Bool = false
) throws -> CVPixelBuffer {
	var pixelBuffer: CVPixelBuffer?
	let attributes = ioSurfaceBacked ? [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary : nil
	let status = CVPixelBufferCreate(
		kCFAllocatorDefault,
		width,
		height,
		kCVPixelFormatType_32BGRA,
		attributes,
		&pixelBuffer
	)
	#expect(status == kCVReturnSuccess)
	let buffer = try #require(pixelBuffer)
	#expect(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
	if let base = CVPixelBufferGetBaseAddress(buffer) {
		memset(base, Int32(fillByte), CVPixelBufferGetBytesPerRow(buffer) * height)
	}
	return buffer
}

private func makeStubLandmarks(pixelBuffer: CVPixelBuffer, boundingBox: CGRect) throws -> VNFaceLandmarks2D {
	let face = VNFaceObservation(boundingBox: boundingBox)
	let request = VNDetectFaceLandmarksRequest()
	request.inputFaceObservations = [face]
	try VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:]).perform([request])
	return try #require(request.results?.first?.landmarks)
}

private func makeNeutralCameraBuffers(luma: UInt8) throws -> (bgra: CVPixelBuffer, yuv: CVPixelBuffer) {
	let width = 640
	let height = 480
	let bgra = try makePixelBuffer(width: width, height: height, fillByte: luma, ioSurfaceBacked: true)
	try #require(CVPixelBufferLockBaseAddress(bgra, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(bgra, []) }
	let bgraBase = try #require(CVPixelBufferGetBaseAddress(bgra)).assumingMemoryBound(to: UInt8.self)
	let bgraStride = CVPixelBufferGetBytesPerRow(bgra)
	for row in 0..<height {
		for column in 0..<width {
			bgraBase[row * bgraStride + column * 4 + 3] = 255
		}
	}

	var planarBuffer: CVPixelBuffer?
	try #require(
		CVPixelBufferCreate(
			kCFAllocatorDefault, width, height,
			kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
			[kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &planarBuffer) == kCVReturnSuccess)
	let yuv = try #require(planarBuffer)
	CVBufferSetAttachment(yuv, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
	try #require(CVPixelBufferLockBaseAddress(yuv, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(yuv, []) }
	for (plane, value) in [(0, luma), (1, 128)] {
		let base = try #require(CVPixelBufferGetBaseAddressOfPlane(yuv, plane))
		let size = CVPixelBufferGetBytesPerRowOfPlane(yuv, plane) * CVPixelBufferGetHeightOfPlane(yuv, plane)
		memset(base, Int32(value), size)
	}
	return (bgra, yuv)
}

private func makeDeviceBezelTestCrop(side: Int) throws -> CVPixelBuffer {
	let crop = try makePixelBuffer(width: side, height: side, fillByte: 0)
	try #require(CVPixelBufferLockBaseAddress(crop, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(crop, []) }
	let base = try #require(CVPixelBufferGetBaseAddress(crop))
	let stride = CVPixelBufferGetBytesPerRow(crop)
	for row in 20..<(side - 20) {
		memset(base + row * stride + 30 * 4, 255, (side - 60) * 4)
	}
	return crop
}

private func cropPixels(_ buffer: CVPixelBuffer) throws -> [UInt8] {
	try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
	let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
	let stride = CVPixelBufferGetBytesPerRow(buffer)
	let rowLength = CVPixelBufferGetWidth(buffer) * 4
	return (0..<CVPixelBufferGetHeight(buffer)).flatMap { row in
		UnsafeBufferPointer(start: base + row * stride, count: rowLength)
	}
}

private func makeGradientBGRACrop(side: Int, neutralRows: Range<Int> = 0..<0) throws -> CVPixelBuffer {
	let crop = try makePixelBuffer(width: side, height: side)
	try #require(CVPixelBufferLockBaseAddress(crop, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(crop, []) }
	let base = try #require(CVPixelBufferGetBaseAddress(crop)).assumingMemoryBound(to: UInt8.self)
	let stride = CVPixelBufferGetBytesPerRow(crop)
	for row in 0..<side {
		for column in 0..<side {
			let pixel = base + row * stride + column * 4
			if neutralRows.contains(row) {
				pixel[0] = 128
				pixel[1] = 128
				pixel[2] = 128
				pixel[3] = 255
			} else {
				pixel[0] = UInt8(truncatingIfNeeded: row + 7 * column)
				pixel[1] = UInt8(truncatingIfNeeded: 13 * row + 3 * column)
				pixel[2] = UInt8(truncatingIfNeeded: 23 * row + 11 * column)
				pixel[3] = UInt8(truncatingIfNeeded: 31 * row + 5 * column)
			}
		}
	}
	return crop
}

private func dirtyCropSurface(side: Int, bounds: CGRect) throws -> IOSurfaceID {
	let green = CIImage(color: .green).cropped(to: bounds)
	let buffer = try #require(FaceAligner.renderAlignedCrop(green, transform: .identity, side: side))
	let surface = try #require(CVPixelBufferGetIOSurface(buffer)).takeUnretainedValue()
	return IOSurfaceGetID(surface)
}

private func naiveScalarCosine(_ a: [Float], _ b: [Float]) -> Float {
	var dot: Float = 0
	var normA: Float = 0
	var normB: Float = 0
	for i in a.indices {
		dot += a[i] * b[i]
		normA += a[i] * a[i]
		normB += b[i] * b[i]
	}
	guard dot.isFinite, normA.isFinite, normB.isFinite, normA > 0, normB > 0 else { return 0 }
	let denom = sqrt(normA) * sqrt(normB)
	guard denom.isFinite, denom > 0 else { return 0 }
	let score = dot / denom
	return score.isFinite ? score : 0
}

private func withStridedMultiArray<T>(
	backing: inout [T],
	shape: [NSNumber],
	dataType: MLMultiArrayDataType,
	strides: [NSNumber],
	verify: (MLMultiArray) throws -> Void
) throws {
	try backing.withUnsafeMutableBytes { raw in
		let baseAddress = try #require(raw.baseAddress)
		let array = try MLMultiArray(
			dataPointer: baseAddress,
			shape: shape,
			dataType: dataType,
			strides: strides,
			deallocator: nil
		)
		try verify(array)
	}
}

private final class FakeIdleUnloadable: IdleUnloadable, Sendable {
	private let onUnloadNow: @Sendable () -> Void

	init(onUnload: @escaping @Sendable () -> Void) {
		self.onUnloadNow = onUnload
	}

	func unloadIfIdle(for interval: TimeInterval) {}

	func unloadNow() {
		onUnloadNow()
	}
}

@Suite("Face Aligner Rendering", .serialized)
struct FaceAlignerRenderingTests {

	@Test func faceAlignerProducesParityCropsFromBiPlanar420fAnd32BGRABuffers() throws {
		let (bgra, yuv) = try makeNeutralCameraBuffers(luma: 140)
		let box = CGRect(x: 0.25, y: 0.20, width: 0.50, height: 0.55)
		let landmarks = try makeStubLandmarks(pixelBuffer: bgra, boundingBox: box)
		let side = 112
		func crop(_ buffer: CVPixelBuffer) throws -> [UInt8] {
			let sample = FaceSample(
				landmarks: landmarks, boundingBox: box, pose: .zero,
				quality: 1, hasQualityMeasurement: true, pixelBuffer: buffer)
			let aligned = try #require(FaceAligner.alignedCrop(sample, side: side))
			try #require(CVPixelBufferGetPixelFormatType(aligned) == kCVPixelFormatType_32BGRA)
			try #require(CVPixelBufferGetWidth(aligned) == side && CVPixelBufferGetHeight(aligned) == side)
			return try cropPixels(aligned)
		}
		let bgraPixels = try crop(bgra)
		let yuvPixels = try crop(yuv)
		let center = (side / 2 * side + side / 2) * 4
		#expect(Array(bgraPixels[center..<(center + 4)]) == [140, 140, 140, 255])
		let difference = zip(bgraPixels, yuvPixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
		#expect(Double(difference) / Double(bgraPixels.count) <= 2.0)
	}

	@Test func frameBrightnessMatchesNeutralLumaInBiPlanar420fAnd32BGRA() throws {
		let (bgra, yuv) = try makeNeutralCameraBuffers(luma: 140)
		let expected = Float(140) / 255
		#expect(FrameBrightness.mean(bgra) == expected)
		#expect(FrameBrightness.mean(yuv) == expected)
	}

	@Test func faceAlignerReturnsIOSurfacePooledBuffersAndMatchingCombinedFaceRect() throws {
		FaceAligner.flushPoolsForTesting()
		let box = CGRect(x: 0.3, y: 0.25, width: 0.3, height: 0.4)
		let frameBuffer = try makePixelBuffer(width: 640, height: 480)
		let landmarks = try makeStubLandmarks(pixelBuffer: frameBuffer, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks, boundingBox: box, pose: .zero,
			quality: 0.85, hasQualityMeasurement: true, pixelBuffer: frameBuffer
		)

		let combined = try #require(FaceAligner.contextCropWithFaceRect(sample, side: 224))
		let separateRect = try #require(FaceAligner.contextFaceRect(sample, side: 224))
		#expect(CVPixelBufferGetWidth(combined.crop) == 224)
		#expect(CVPixelBufferGetHeight(combined.crop) == 224)
		#expect(CVPixelBufferGetPixelFormatType(combined.crop) == kCVPixelFormatType_32BGRA)
		#expect(CVPixelBufferGetIOSurface(combined.crop) != nil)
		#expect(combined.faceRect == separateRect)
		// The 480×480 source window starts at (48, 0) after sliding into the frame.
		#expect(abs(combined.faceRect.minX - 67.2) < 1e-4)
		#expect(abs(combined.faceRect.minY - 56) < 1e-4)
		#expect(abs(combined.faceRect.width - 89.6) < 1e-4)
		#expect(abs(combined.faceRect.height - 89.6) < 1e-4)

		let aligned = try #require(FaceAligner.alignedCrop(sample, side: 112))
		#expect(CVPixelBufferGetIOSurface(aligned) != nil)
	}

	@Test func alignedCropClearsUncoveredPixelsWhenReusingACropSurface() throws {
		let frameBuffer = try makePixelBuffer(width: 112, height: 112, ioSurfaceBacked: true)
		do {
			try #require(CVPixelBufferLockBaseAddress(frameBuffer, []) == kCVReturnSuccess)
			defer { CVPixelBufferUnlockBaseAddress(frameBuffer, []) }
			let base = try #require(CVPixelBufferGetBaseAddress(frameBuffer)).assumingMemoryBound(to: UInt8.self)
			let stride = CVPixelBufferGetBytesPerRow(frameBuffer)
			for y in 0..<112 {
				for x in 0..<112 {
					let offset = y * stride + x * 4
					base[offset] = UInt8(truncatingIfNeeded: x * 17 + y * 13)
					base[offset + 1] = UInt8(truncatingIfNeeded: x * 3 + y * 23)
					base[offset + 2] = UInt8(truncatingIfNeeded: x * 31 + y * 47)
					base[offset + 3] = 255
				}
			}
		}
		let side = 113
		let bounds = CGRect(x: 0, y: 0, width: side, height: side)
		let image = CIImage(cvPixelBuffer: frameBuffer)
		let transform = CGAffineTransform(translationX: 38.29, y: 60.31)
			.rotated(by: 0.4)
			.scaledBy(x: 0.7, y: 0.7)
			.translatedBy(x: -11, y: -31)
		let reference = try makePixelBuffer(width: side, height: side, fillByte: 0)
		CIContext(options: [.useSoftwareRenderer: false])
			.render(image.transformed(by: transform).cropped(to: bounds), to: reference)
		let fresh = try cropPixels(reference)
		let alpha = stride(from: 3, to: fresh.count, by: 4).map { fresh[$0] }
		#expect(alpha.contains(0))
		#expect(alpha.contains(255))
		let dirtySurfaceID = try dirtyCropSurface(side: side, bounds: bounds)

		let reused = try #require(FaceAligner.renderAlignedCrop(image, transform: transform, side: side))
		let reusedSurface = try #require(CVPixelBufferGetIOSurface(reused)).takeUnretainedValue()
		#expect(IOSurfaceGetID(reusedSurface) == dirtySurfaceID)
		let reusedPixels = try cropPixels(reused)
		let differingBytes = zip(fresh, reusedPixels).count(where: { $0 != $1 })
		#expect(differingBytes == 0)
	}
}

@Suite("Recognition & Core ML Performance")
struct RecognitionPerformanceTests {
	@Test @MainActor func livenessMeasurementsMatchLandmarkExtrema() throws {
		let landmarks = try makeStubLandmarks(
			pixelBuffer: makePixelBuffer(width: 640, height: 480),
			boundingBox: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.55))
		let left = try #require(landmarks.leftEye?.normalizedPoints)
		let right = try #require(landmarks.rightEye?.normalizedPoints)
		let lips = try #require(landmarks.innerLips?.normalizedPoints)
		func aspect(_ points: [CGPoint]) -> Float {
			let xs = points.map(\.x)
			let ys = points.map(\.y)
			return Float((ys.max()! - ys.min()!) / (xs.max()! - xs.min()!))
		}
		func shift(_ eye: [CGPoint], _ pupil: [CGPoint]) -> Double {
			let xs = eye.map(\.x)
			let x = pupil.map(\.x).reduce(0, +) / Double(pupil.count)
			return (x - (xs.min()! + xs.max()!) / 2) / (xs.max()! - xs.min()!)
		}
		let leftShift = shift(left, try #require(landmarks.leftPupil?.normalizedPoints))
		let rightShift = shift(right, try #require(landmarks.rightPupil?.normalizedPoints))
		#expect(LivenessChallenge.eyeOpenness(landmarks) == max(aspect(left), aspect(right)))
		#expect(LivenessChallenge.mouthOpenness(landmarks) == aspect(lips))
		#expect(LivenessChallenge.gazeOffset(landmarks) == (leftShift + rightShift) / 2)
	}

	@Test func pupilCentroidWeightsEveryPixelTiedAtCutoff() throws {
		let buffer = try makePixelBuffer(width: 32, height: 16, fillByte: 180)
		try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
		let stride = CVPixelBufferGetBytesPerRow(buffer)
		let base = CVPixelBufferGetBaseAddress(buffer)!
		for row in 0..<16 {
			memset(base + row * stride + 4 * 6, 10, 2 * 4)
			memset(base + row * stride + 4 * 16, 30, 4 * 4)
		}
		CVPixelBufferUnlockBaseAddress(buffer, [])
		let outline = [CGPoint(x: 4, y: 0), CGPoint(x: 28, y: 0), CGPoint(x: 28, y: 16), CGPoint(x: 4, y: 16)]
		let actual = try #require(PupilLocator.offset(inEye: outline, pixelBuffer: buffer))
		let centroid = (6.5 * 2 * 21 + 17.5 * 4) / (2 * 21 + 4)
		#expect(actual == (centroid - 16) / 24)
	}

	@Test(arguments: [17, 112])
	func tensorMatchesScalarRGBOnEveryRow(side: Int) throws {
		let crop = try makeGradientBGRACrop(side: side)
		let scratch = try #require(CoreMLEmbedder.TensorScratch(side: side))
		let input = try cropPixels(crop)
		let expected = [2, 1, 0].flatMap { channel in
			stride(from: channel, to: input.count, by: 4).map { (Float(input[$0]) - 127.5) / 128 }
		}
		let tensor = try #require(CoreMLEmbedder.fillTensor(from: crop, into: scratch))
		let actual = CoreMLEmbedder.extractFloats(from: tensor)
		#expect(actual.count == expected.count)
		#expect(zip(actual, expected).allSatisfy { $0.bitPattern == $1.bitPattern })
	}

	@Test(arguments: [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
	func pupilLocatorMatchesPackedLumaOnConcaveOutline(format: OSType) throws {
		let width = 62
		let height = 48
		let bgra = try makePixelBuffer(width: width, height: height)
		var planarBuffer: CVPixelBuffer?
		try #require(
			CVPixelBufferCreate(
				kCFAllocatorDefault, width, height, format,
				[kCVPixelBufferBytesPerRowAlignmentKey: 128] as CFDictionary, &planarBuffer) == kCVReturnSuccess)
		let planar = try #require(planarBuffer)
		func fill(_ buffer: CVPixelBuffer, isPlanar: Bool) throws {
			try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
			defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
			let address = try #require(
				isPlanar
					? CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
					: CVPixelBufferGetBaseAddress(buffer))
			let stride = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
			let channels = isPlanar ? 1 : 4
			for y in 0..<height {
				for x in 0..<width {
					let luma = y >= 14 && (25..<35).contains(x) ? 0 : (15..<23).contains(x) ? 40 : 160
					memset(address.advanced(by: y * stride + x * channels), Int32(luma), channels)
				}
			}
		}
		try fill(bgra, isPlanar: false)
		try fill(planar, isPlanar: true)

		// The dark middle lies outside the outline. Its pixels would dominate if each
		// scanline were filled by one min-to-max span instead of crossing pairs.
		let outline = [(10, 10), (10, 32), (23, 32), (23, 14), (37, 14), (37, 32), (50, 32), (50, 10)]
			.map { CGPoint(x: $0.0, y: $0.1) }
		let packedOffset = try #require(PupilLocator.offset(inEye: outline, pixelBuffer: bgra))
		let planarOffset = try #require(PupilLocator.offset(inEye: outline, pixelBuffer: planar))
		#expect(abs(planarOffset - packedOffset) < 0.000_001)
		#expect(packedOffset < -0.15)
	}

	@Test func warmUpOnceCoalescesTenConcurrentCallersAndRewarmsAfterIdleUnload() async {
		let loadCount = Mutex(0)
		let warmCount = Mutex(0)
		let registry = ModelResidencyRegistry(startsTimer: false)

		let slot = ModelSlot<String>(
			load: {
				let n = loadCount.withLock { count -> Int in
					count += 1
					return count
				}
				Thread.sleep(forTimeInterval: 0.02)
				return "model-\(n)"
			},
			registry: registry
		)

		let outcomes = await withTaskGroup(of: Bool.self) { group in
			for _ in 0..<10 {
				group.addTask {
					slot.warmUpOnce { _ in
						warmCount.withLock { $0 += 1 }
						Thread.sleep(forTimeInterval: 0.02)
						return true
					}
				}
			}
			var results: [Bool] = []
			for await ok in group {
				results.append(ok)
			}
			return results
		}

		#expect(outcomes.count == 10)
		#expect(outcomes.allSatisfy { $0 })
		#expect(loadCount.withLock { $0 } == 1)
		#expect(warmCount.withLock { $0 } == 1)

		// Already warmed in the same residency cycle: second call must not re-run warm-up.
		let secondRun = slot.warmUpOnce { _ in
			warmCount.withLock { $0 += 1 }
			return true
		}
		#expect(secondRun)
		#expect(loadCount.withLock { $0 } == 1)
		#expect(warmCount.withLock { $0 } == 1)

		// Idle unload resets warmed state and drops the model.
		slot.unloadIfIdle(for: 0)
		#expect(slot.ifLoaded { _ in true } == nil)

		let postUnload = slot.warmUpOnce { _ in
			warmCount.withLock { $0 += 1 }
			return true
		}
		#expect(postUnload)
		#expect(loadCount.withLock { $0 } == 2)
		#expect(warmCount.withLock { $0 } == 2)
	}

	@Test func warmUpOnceRetriesAfterBodyFailureAndNilLoad() {
		let canLoad = Mutex(false)
		let loadCount = Mutex(0)
		let warmAttempts = Mutex(0)
		let registry = ModelResidencyRegistry(startsTimer: false)

		let slot = ModelSlot<String>(
			load: {
				guard canLoad.withLock({ $0 }) else { return nil }
				loadCount.withLock { $0 += 1 }
				return "model"
			},
			registry: registry
		)

		let nilAttempt = slot.warmUpOnce { _ in
			warmAttempts.withLock { $0 += 1 }
			return true
		}
		#expect(!nilAttempt)
		#expect(warmAttempts.withLock { $0 } == 0)

		canLoad.withLock { $0 = true }

		let failedWarm = slot.warmUpOnce { _ in
			warmAttempts.withLock { $0 += 1 }
			return false
		}
		#expect(!failedWarm)
		#expect(loadCount.withLock { $0 } == 1)
		#expect(warmAttempts.withLock { $0 } == 1)

		let retriedWarm = slot.warmUpOnce { _ in
			warmAttempts.withLock { $0 += 1 }
			return true
		}
		#expect(retriedWarm)
		#expect(loadCount.withLock { $0 } == 1)
		#expect(warmAttempts.withLock { $0 } == 2)

		let settledWarm = slot.warmUpOnce { _ in
			warmAttempts.withLock { $0 += 1 }
			return true
		}
		#expect(settledWarm)
		#expect(warmAttempts.withLock { $0 } == 2)
	}

	@Test func faceprintSimilarityMatchesScalarCosineAcrossNormalAndEdgeVectors() {
		let source = "coreml:112x112:test"
		let pairs: [([Float], [Float])] = [
			([1], [1]),
			([3, 4], [4, 3]),
			([1, 0], [0, 1]),
			([1, 0], [-1, 0]),
			((0..<128).map { Float(sin(Double($0) * 0.37)) }, (0..<128).map { Float(cos(Double($0) * 0.21)) }),
			(
				(0..<512).map { Float(sin(Double($0 * 13 + 5)) * 2.5) },
				(0..<512).map { Float(cos(Double($0 * 7 + 1)) * 0.4) }
			),
		]

		for (lhs, rhs) in pairs {
			let a = Faceprint(values: lhs, source: source)
			let b = Faceprint(values: rhs, source: source)
			let expected = naiveScalarCosine(lhs, rhs)
			let actual = a.similarity(to: b)
			#expect(abs(actual - expected) < 1e-5)
		}

		// Edge cases: zero, non-finite, empty, mismatched source, mismatched length.
		let unit = Faceprint(values: [0.6, 0.8, 0, 0], source: source)
		#expect(Faceprint(values: [0, 0, 0, 0], source: source).similarity(to: unit) == 0)
		#expect(unit.similarity(to: Faceprint(values: [0, 0, 0, 0], source: source)) == 0)
		#expect(Faceprint(values: [.nan, 1, 0, 0], source: source).similarity(to: unit) == 0)
		#expect(unit.similarity(to: Faceprint(values: [0, .infinity, 0, 0], source: source)) == 0)
		#expect(Faceprint(values: [-.infinity, 1, 0, 0], source: source).similarity(to: unit) == 0)
		#expect(Faceprint(values: [.greatestFiniteMagnitude, 1, 0, 0], source: source).similarity(to: unit) == 0)
		#expect(Faceprint(values: [], source: source).similarity(to: Faceprint(values: [], source: source)) == 0)
		#expect(Faceprint(values: [1, 0], source: "").similarity(to: Faceprint(values: [1, 0], source: "")) == 0)
		#expect(unit.similarity(to: Faceprint(values: unit.values, source: "coreml:other")) == 0)
		#expect(unit.similarity(to: Faceprint(values: [1, 0], source: source)) == 0)
	}

	@Test func extractFloatsMatchesSubscriptForContiguousFloat32AndFloat16AndStridedFallbacks() throws {
		// Contiguous Float32 [1, 512]
		let f32 = try MLMultiArray(shape: [1, 512], dataType: .float32)
		for i in 0..<f32.count {
			f32[i] = NSNumber(value: Float(sin(Double(i) * 0.19) * 3.25))
		}
		let expectedF32 = (0..<f32.count).map { f32[$0].floatValue }
		#expect(CoreMLEmbedder.extractFloats(from: f32) == expectedF32)

		// Contiguous Float16 [1, 512] (including -0.0 and fractional values)
		let f16 = try MLMultiArray(shape: [1, 512], dataType: .float16)
		for i in 0..<f16.count {
			let value: Float = i == 0 ? -0.0 : Float(cos(Double(i) * 0.23) * 12.5)
			f16[i] = NSNumber(value: value)
		}
		let expectedF16 = (0..<f16.count).map { f16[$0].floatValue }
		#expect(CoreMLEmbedder.extractFloats(from: f16) == expectedF16)

		// Non-contiguous Float32 (row stride 4 for 3 columns, skipping padding 999 / 888)
		var paddedF32: [Float] = [1.25, -2.5, 3.75, 999.0, 4.5, -5.25, 6.125, 888.0]
		try withStridedMultiArray(
			backing: &paddedF32,
			shape: [2, 3],
			dataType: .float32,
			strides: [4, 1]
		) { stridedF32 in
			#expect(CoreMLEmbedder.extractFloats(from: stridedF32) == [1.25, -2.5, 3.75, 4.5, -5.25, 6.125])
		}

		// Transposed non-contiguous Float32 (strides [1, 2] on shape [2, 3])
		var transposedBacking: [Float] = [10, 20, 30, 40, 50, 60]
		try withStridedMultiArray(
			backing: &transposedBacking,
			shape: [2, 3],
			dataType: .float32,
			strides: [1, 2]
		) { transposedF32 in
			let expectedTransposed = (0..<transposedF32.count).map { transposedF32[$0].floatValue }
			#expect(CoreMLEmbedder.extractFloats(from: transposedF32) == expectedTransposed)
		}

		// Non-contiguous Float16 (row stride 4 for 3 columns)
		var paddedF16Raw: [UInt16] = [0x3c00, 0x4000, 0x4200, 0x7c00, 0xc400, 0xc600, 0x3800, 0x7e00]
		try withStridedMultiArray(
			backing: &paddedF16Raw,
			shape: [2, 3],
			dataType: .float16,
			strides: [4, 1]
		) { stridedF16 in
			let expectedStridedF16 = (0..<stridedF16.count).map { stridedF16[$0].floatValue }
			#expect(CoreMLEmbedder.extractFloats(from: stridedF16) == expectedStridedF16)
		}

		// Other data type (.double / .int32) falls back to subscript safely
		let f64 = try MLMultiArray(shape: [2, 2], dataType: .double)
		for i in 0..<f64.count { f64[i] = NSNumber(value: Double(i) * 1.5 - 2.0) }
		#expect(CoreMLEmbedder.extractFloats(from: f64) == [-2.0, -0.5, 1.0, 2.5])
	}

	@Test func coreMLEmbedderLowerTensorMaskMatchesNeutralGreyBGRABytesBitForBit() throws {
		let side = CoreMLEmbedder.expectedSide
		let crop = try makeGradientBGRACrop(side: side)
		let legacyCrop = try makeGradientBGRACrop(side: side, neutralRows: 61..<side)
		let scratch = try #require(CoreMLEmbedder.TensorScratch(side: side))
		let legacyScratch = try #require(CoreMLEmbedder.TensorScratch(side: side))
		let tensor = try #require(CoreMLEmbedder.fillTensor(from: crop, into: scratch))
		CoreMLEmbedder.maskLowerTensorRowsForUpperFace(tensor, side: side)
		let legacyTensor = try #require(CoreMLEmbedder.fillTensor(from: legacyCrop, into: legacyScratch))
		let actual = CoreMLEmbedder.extractFloats(from: tensor)
		let legacy = CoreMLEmbedder.extractFloats(from: legacyTensor)
		let bytes = try cropPixels(legacyCrop)
		let scalar = [2, 1, 0].flatMap { channel in
			stride(from: channel, to: bytes.count, by: 4).map { (Float(bytes[$0]) - 127.5) / 128 }
		}
		try #require(actual.count == 3 * side * side)
		try #require(actual.count == legacy.count)
		#expect(zip(actual, legacy).allSatisfy { $0.bitPattern == $1.bitPattern })
		#expect(zip(actual, scalar).allSatisfy { $0.bitPattern == $1.bitPattern })
	}

	@Test func enrollmentDispatchesPairThroughAdjustedEmbedder() throws {
		let sample = FaceSample(
			landmarks: nil, boundingBox: .zero, pose: .zero, quality: 1,
			hasQualityMeasurement: true, pixelBuffer: try makePixelBuffer(width: 32, height: 32))
		let full = Faceprint(values: [1, 0], source: "coreml:test")
		let upper = Faceprint(values: [0, 1], source: full.source)
		let base = ConditionalStubEmbedder(full: full, upper: upper)
		let embedder: any FaceEmbedder = AdjustedThresholdEmbedder(base: base, offset: 0.1)
		let pair = embedder.embedBoth(sample)
		#expect(pair.full == full && pair.upper == upper)
		#expect(base.calls.withLock { $0 } == [.enrollmentPair])
	}

	@Test func enrollmentBatchRequiresExactParityAndDisablesOnFailure() {
		let full = Faceprint(values: [1, 0], source: "fixture")
		let upper = Faceprint(values: [0, 1], source: "fixture")
		let changed = Faceprint(values: [0, Float(1).nextDown], source: "fixture")
		var mode = CoreMLEmbedder.EnrollmentBatch.unchecked
		var sequentialCalls = 0
		func sequential() -> (Faceprint?, Faceprint?) {
			sequentialCalls += 1
			return (full, upper)
		}
		for _ in 0..<3 {
			let result = mode.predict(batch: { (full, upper) }, sequential: sequential)
			#expect(result.full == full && result.upper == upper)
		}
		#expect(sequentialCalls == 1)
		let recovered = mode.predict(batch: { nil }, sequential: sequential)
		#expect(recovered.full == full && recovered.upper == upper)
		#expect(mode == .disabled)
		for candidate in [(full, changed), (changed, upper), (upper, full)] {
			mode = .unchecked
			let reference = mode.predict(batch: { candidate }, sequential: sequential)
			#expect(reference.full == full && reference.upper == upper)
			#expect(mode == .disabled)
			_ = mode.predict(batch: { Issue.record("Retried a disabled batch"); return nil }, sequential: sequential)
		}
		mode = .unchecked
		let missing = mode.predict(batch: { (full, upper) }, sequential: { (nil, nil) })
		#expect(missing.full == nil && missing.upper == nil && mode == .disabled)
	}

	@Test(.enabled(if: FileManager.default.fileExists(atPath: embeddingModelURL.path)))
	func bundledEmbeddingPairsMatchSequentialVectorsAndDecisions() throws {
		let model = try #require(CoreMLEmbedder(modelURL: embeddingModelURL))
		let embedder: any FaceEmbedder = model
		let buffer = try makeGradientBGRACrop(side: 256)
		let landmarks = try makeStubLandmarks(
			pixelBuffer: buffer, boundingBox: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.55))
		var previous: Faceprint?
		var batchedPairs = 0
		for index in 0..<16 {
			let box = CGRect(
				x: 0.1 + Double(index % 4) * 0.08, y: 0.12 + Double(index / 4) * 0.07,
				width: 0.5, height: 0.55)
			let sample = FaceSample(
				landmarks: landmarks, boundingBox: box, pose: .zero, quality: 1,
				hasQualityMeasurement: true, pixelBuffer: buffer)
			let reference = embedder.embed(sample, alsoUpperIf: { _ in true })
			let verified = model.enrollmentBatchForTesting == .verified
			let pair = embedder.embedBoth(sample)
			if verified && model.enrollmentBatchForTesting == .verified { batchedPairs += 1 }
			let full = try #require(pair.full)
			let upper = try #require(pair.upper)
			#expect(full != previous && full != upper)
			previous = full
			for (candidate, original, threshold) in [
				(full, reference.full, embedder.matchThreshold),
				(upper, reference.upper, embedder.matchThreshold + 0.05),
			] {
				let expected = try #require(original)
				#expect(candidate.source == expected.source && candidate.values.count == 512)
				#expect(candidate.values.elementsEqual(expected.values) { $0.bitPattern == $1.bitPattern })
				let opposite = Faceprint(values: expected.values.map { -$0 }, source: expected.source)
				for template in [expected, opposite] {
					let matcher = FaceTemplateMatcher(templates: [[template, template]], embedder: embedder)
					let before = try #require(try matcher.bestMatch(to: expected))
					let after = try #require(try matcher.bestMatch(to: candidate))
					#expect(after.score.bitPattern == before.score.bitPattern)
					#expect((after.score >= threshold) == (template == expected))
				}
			}
		}
		print("Bundled model parity checked 16 pairs, including \(batchedPairs) returned by batch inference.")
	}

	@Test(arguments: [true, false])
	func unlockFrameEvaluatorTriesUpperOnlyForBelowThresholdFullScores(fullMatches: Bool) async throws {
		let box = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
		let buffer = try makePixelBuffer(width: 256, height: 256, fillByte: 120)
		let sample = FaceSample(
			landmarks: try makeStubLandmarks(pixelBuffer: buffer, boundingBox: box),
			boundingBox: box, pose: .zero, quality: 0.85, hasQualityMeasurement: true,
			pixelBuffer: buffer)
		let owner = Faceprint(values: [1, 0], source: "coreml:test")
		let upper = Faceprint(values: [0, 1], source: owner.source)
		let full = fullMatches ? owner : Faceprint(values: [0.5, sqrt(0.75)], source: owner.source)
		let base = ConditionalStubEmbedder(full: full, upper: upper)
		// The 0.5 full score misses the adjusted threshold of 0.55.
		let embedder = AdjustedThresholdEmbedder(base: base, offset: 0.1)
		let face = FaceEnrollment(
			name: "Owner", prints: [owner], upperPrints: [upper],
			embedder: owner.source, cameraID: "cam")
		let evaluator = UnlockFrameEvaluator(
			embedder: embedder, faces: [face], antiSpoof: nil,
			allowsMaskUnlock: true)

		let result = await evaluator.evaluate(sample)
		#expect(result.face?.id == face.id)
		#expect(result.matched)
		#expect(result.viaUpperFace == !fullMatches)
		#expect(result.matchedPrint == (fullMatches ? full : upper))
		let expectedCalls: [ConditionalStubEmbedder.Call] =
			fullMatches
			? [.combinedFull, .similarity]
			: [.combinedFull, .similarity, .combinedUpper, .similarity]
		#expect(base.calls.withLock { $0 } == expectedCalls)
	}

	@Test func unlockFrameEvaluatorSharesSingleContextCropAndRecordsSpoofResult() async throws {
		let box = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
		let frameBuffer = try makePixelBuffer(width: 640, height: 480, fillByte: 120)
		let landmarks = try makeStubLandmarks(pixelBuffer: frameBuffer, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks,
			boundingBox: box,
			pose: .zero,
			quality: 0.85,
			hasQualityMeasurement: true,
			pixelBuffer: frameBuffer
		)

		let enrolledPrint = Faceprint(values: [1, 0], source: "coreml:test")
		let mismatchedPrint = Faceprint(values: [0, 1], source: "coreml:test")
		let face = FaceEnrollment(name: "Owner", prints: [enrolledPrint], embedder: "coreml:test", cameraID: "cam")

		let cropCalls = Mutex(0)
		let builtCropInfo = Mutex<(id: ObjectIdentifier, width: Int, height: Int)?>(nil)
		let observedGateCropID = Mutex<ObjectIdentifier?>(nil)
		let gateConfidence = Mutex<Float?>(0.18)

		let gate = AntiSpoofGate(usesSharedContextCrop224: true) { _, crop in
			observedGateCropID.withLock { $0 = crop.map(ObjectIdentifier.init) }
			return gateConfidence.withLock { $0 }
		}

		let matchingEvaluator = UnlockFrameEvaluator(
			embedder: StubEmbedder(printToReturn: enrolledPrint),
			faces: [face],
			antiSpoof: gate,
			makeContextCrop: { sample, side in
				cropCalls.withLock { $0 += 1 }
				guard let rendered = FaceAligner.contextCrop(sample, side: side) else { return nil }
				builtCropInfo.withLock {
					$0 = (ObjectIdentifier(rendered), CVPixelBufferGetWidth(rendered), CVPixelBufferGetHeight(rendered))
				}
				return rendered
			}
		)

		let matchResult = await matchingEvaluator.evaluate(sample)
		#expect(matchResult.matched)
		#expect(matchResult.spoofDecision == .live)
		#expect(matchResult.didRunSpoofClassifier)
		#expect(matchResult.spoofConfidence == 0.18)
		#expect(cropCalls.withLock { $0 } == 1)

		let builtCrop = try #require(builtCropInfo.withLock { $0 })
		let seenCropID = try #require(observedGateCropID.withLock { $0 })
		#expect(builtCrop.id == seenCropID)
		#expect(builtCrop.width == 224)
		#expect(builtCrop.height == 224)

		// Non-matching frame skips denyChecked and invokes context crop builder 0 times.
		cropCalls.withLock { $0 = 0 }
		let nonMatchingEvaluator = UnlockFrameEvaluator(
			embedder: StubEmbedder(printToReturn: mismatchedPrint),
			faces: [face],
			antiSpoof: gate,
			makeContextCrop: { sample, side in
				cropCalls.withLock { $0 += 1 }
				return FaceAligner.contextCrop(sample, side: side)
			}
		)
		let missResult = await nonMatchingEvaluator.evaluate(sample)
		#expect(!missResult.matched)
		#expect(!missResult.didRunSpoofClassifier)
		#expect(missResult.spoofConfidence == nil)
		#expect(cropCalls.withLock { $0 } == 0)

		// Spoof-scored frame still shares the single crop and records confidence & classifier flag.
		cropCalls.withLock { $0 = 0 }
		gateConfidence.withLock { $0 = 0.95 }
		let spoofResult = await matchingEvaluator.evaluate(sample)
		#expect(spoofResult.matched)
		#expect(spoofResult.didRunSpoofClassifier)
		#expect(spoofResult.spoofConfidence == 0.95)
		if case .suspect(let score)? = spoofResult.spoofDecision {
			#expect(score == 0.95)
		} else {
			Issue.record(
				"Expected .suspect(0.95) on first spoof frame, got \(String(describing: spoofResult.spoofDecision))")
		}
		#expect(cropCalls.withLock { $0 } == 1)
	}

	@Test func coreMLEmbedderDefersModelLoadAndFailsClosedOnInvalidBundleDirectory() throws {
		#expect(CoreMLEmbedder(modelURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString).mlmodelc")) == nil)

		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"fake-face-embedding-\(UUID().uuidString).mlmodelc")
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }

		let embedder = try #require(CoreMLEmbedder(modelURL: tempDir))
		#expect(embedder.identifier == "coreml:112x112:\(CoreMLEmbedder.modelTag)")
		embedder.warmUp()

		let frameBuffer = try makePixelBuffer(width: 256, height: 256, fillByte: 120)
		let box = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
		let landmarks = try makeStubLandmarks(pixelBuffer: frameBuffer, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks,
			boundingBox: box,
			pose: .zero,
			quality: 0.85,
			hasQualityMeasurement: true,
			pixelBuffer: frameBuffer
		)
		#expect(embedder.embed(sample) == nil)
		let pair = embedder.embedBoth(sample)
		#expect(pair.full == nil && pair.upper == nil)
	}

	@Test func spoofDetectorInitDoesNotSynchronouslyLoadModel() throws {
		let invalidModel = FileManager.default.temporaryDirectory
			.appendingPathComponent("invalid-spoof-\(UUID().uuidString).mlmodelc")
		#expect(SpoofDetector(modelURL: invalidModel) == nil)
		try FileManager.default.createDirectory(at: invalidModel, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: invalidModel) }

		let detector = try #require(SpoofDetector(modelURL: invalidModel))
		#expect(!detector.isLoadedForTesting)
		let crop = try makePixelBuffer(width: 360, height: 360)
		#expect(detector.spoofConfidence(preRenderedCrop: crop) == nil)
		#expect(!detector.isLoadedForTesting)
	}

	@Test func spoofDetectorKeepsBundledModelInputAndReusesVisionRequest() async throws {
		let modelSource = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
			.appendingPathComponent("Resources/Spoof.mlmodel")
		let modelURL = try await MLModel.compileModel(at: modelSource)
		defer { try? FileManager.default.removeItem(at: modelURL) }
		let detector = try #require(SpoofDetector(modelURL: modelURL))
		#expect(!detector.isLoadedForTesting)
		#expect(detector.inputSide == 360)
		#expect(detector.isLoadedForTesting)

		var reused: VNCoreMLRequest?
		var reuseID: ObjectIdentifier?
		for fill: UInt8 in [64, 192, 64] {
			let crop = try makePixelBuffer(width: 360, height: 360, fillByte: fill)
			let handler = VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
			let score = try #require(detector.spoofConfidence(on: handler, reusableRequest: &reused))
			let requestID = ObjectIdentifier(try #require(reused))
			#expect((0...1).contains(score))
			#expect(score == detector.spoofConfidence(preRenderedCrop: crop))
			if let reuseID { #expect(requestID == reuseID) }
			reuseID = requestID
		}

		let frame = try makeDeviceBezelTestCrop(side: 480)
		let box = CGRect(x: 0.25, y: 0.25, width: 0.50, height: 0.50)
		let landmarks = try makeStubLandmarks(pixelBuffer: frame, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks, boundingBox: box, pose: .zero,
			quality: 0.85, hasQualityMeasurement: true, pixelBuffer: frame)
		let nativeCrop = try #require(FaceAligner.contextCrop(sample, side: 360))
		let nativeScore = try #require(detector.spoofConfidence(preRenderedCrop: nativeCrop))
		let owner = Faceprint(values: [1, 0], source: "coreml:test")
		let passiveCropSides = Mutex<[Int]>([])
		let evaluator = UnlockFrameEvaluator(
			embedder: StubEmbedder(printToReturn: owner),
			faces: [FaceEnrollment(name: "Owner", prints: [owner], embedder: "coreml:test", cameraID: "cam")],
			antiSpoof: AntiSpoofGate(spoof: detector, spoofRejectThreshold: nativeScore.nextUp),
			makeContextCrop: { _, side in
				passiveCropSides.withLock { $0.append(side) }
				return try? makePixelBuffer(width: side, height: side)
			}
		)
		let result = await evaluator.evaluate(sample)
		#expect(result.spoofConfidence == nativeScore)
		#expect(result.spoofDecision == .live)
		#expect(passiveCropSides.withLock { $0 } == [224])
	}

	@Test func deviceBezelGateSkipsVisionAfterFiring() throws {
		var gate = DeviceBezelGate()
		let crop = try makeDeviceBezelTestCrop(side: 224)
		let faceRect = CGRect(x: 80, y: 80, width: 64, height: 64)
		let cropSize = CGSize(width: 224, height: 224)
		let request = DeviceBezelGate.makeRequest()
		for _ in 1...3 {
			let handler = VNImageRequestHandler(cvPixelBuffer: crop, orientation: .up)
			_ = gate.record(on: handler, request: request, cropSize: cropSize, faceRect: faceRect)
		}
		try #require(gate.fired)
		let firingLevel = gate.level
		let firingObservation = try #require(request.results?.first?.uuid)
		#expect(firingLevel >= 0.6)
		let blank = try makePixelBuffer(width: 224, height: 224, fillByte: 0)
		let blankHandler = VNImageRequestHandler(cvPixelBuffer: blank, orientation: .up)
		let handlerLatched = gate.record(on: blankHandler, request: request, cropSize: cropSize, faceRect: faceRect)
		let cropLatched = gate.record(frame: blank, faceRect: faceRect)
		#expect(handlerLatched && cropLatched)
		#expect(request.results?.first?.uuid == firingObservation)
		#expect(gate.level == firingLevel)
		#expect(gate.framesCounted == 3)

		gate.reset()
		let fresh = gate.record(on: blankHandler, request: request, cropSize: cropSize, faceRect: faceRect)
		#expect(!fresh)
		#expect(gate.level == 0)
		#expect(gate.framesCounted == 0)
	}

	@Test func unlockFrameEvaluatorRoutesSharedCropToDenyCuesAndHandlesNilAntiSpoof() async throws {
		let box = CGRect(x: 0.4, y: 0.38, width: 0.2, height: 0.25)
		let frameBuffer = try makePixelBuffer(width: 640, height: 480, fillByte: 120)
		let landmarks = try makeStubLandmarks(pixelBuffer: frameBuffer, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks,
			boundingBox: box,
			pose: .zero,
			quality: 0.85,
			hasQualityMeasurement: true,
			pixelBuffer: frameBuffer
		)
		let enrolledPrint = Faceprint(values: [1, 0], source: "coreml:test")
		let face = FaceEnrollment(name: "Owner", prints: [enrolledPrint], embedder: "coreml:test", cameraID: "cam")

		// Nil antiSpoof leaves classifier flag false and never builds context crop.
		let cropCalls = Mutex(0)
		let noGateEvaluator = UnlockFrameEvaluator(
			embedder: StubEmbedder(printToReturn: enrolledPrint),
			faces: [face],
			antiSpoof: nil,
			makeContextCrop: { sample, side in
				cropCalls.withLock { $0 += 1 }
				return FaceAligner.contextCrop(sample, side: side)
			}
		)
		let noGateResult = await noGateEvaluator.evaluate(sample)
		#expect(noGateResult.matched)
		#expect(noGateResult.spoofDecision == nil)
		#expect(!noGateResult.didRunSpoofClassifier)
		#expect(noGateResult.spoofConfidence == nil)
		#expect(cropCalls.withLock { $0 } == 0)

		// Enclosing device-bezel rectangle in the shared 224x224 crop triggers DeviceBezelGate
		// after fireFrames frames while invoking makeContextCrop strictly once per frame.
		cropCalls.withLock { $0 = 0 }
		let bezelGate = AntiSpoofGate(usesSharedContextCrop224: true) { _, _ in 0.12 }
		let bezelEvaluator = UnlockFrameEvaluator(
			embedder: StubEmbedder(printToReturn: enrolledPrint),
			faces: [face],
			antiSpoof: bezelGate,
			makeContextCrop: { _, side in
				cropCalls.withLock { $0 += 1 }
				return try? makeDeviceBezelTestCrop(side: side)
			}
		)

		var finalDecision: AntiSpoofGate.Decision?
		for _ in 0..<DeviceBezelGate.fireFrames {
			let result = await bezelEvaluator.evaluate(sample)
			#expect(result.didRunSpoofClassifier)
			#expect(result.spoofConfidence == 0.12)
			finalDecision = result.spoofDecision
		}
		#expect(cropCalls.withLock { $0 } == DeviceBezelGate.fireFrames)
		if case .spoof(let reason, _)? = finalDecision {
			#expect(reason.contains("device-bezel"))
		} else {
			Issue.record("Expected device-bezel .spoof decision, got \(String(describing: finalDecision))")
		}
	}

	@Test func antiSpoofGateTwoArgEvaluatePreservesFailClosedThresholds() throws {
		let frameBuffer = try makePixelBuffer(width: 64, height: 64, fillByte: 120)
		let box = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
		let landmarks = try makeStubLandmarks(pixelBuffer: frameBuffer, boundingBox: box)
		let sample = FaceSample(
			landmarks: landmarks,
			boundingBox: box,
			pose: .zero,
			quality: 0.85,
			hasQualityMeasurement: true,
			pixelBuffer: frameBuffer
		)

		let disabled = AntiSpoofGate(spoof: nil)
		#expect(disabled.evaluate(sample, contextCrop: nil) == (.unavailable, nil))
		#expect(disabled.evaluate(sample) == .unavailable)

		for badScore: Float in [.nan, .infinity, -.infinity, -0.01, 1.01] {
			let badGate = AntiSpoofGate { _, _ in badScore }
			#expect(badGate.evaluate(sample, contextCrop: nil) == (.unavailable, nil))
		}

		let nilScoreGate = AntiSpoofGate { _, _ in nil }
		#expect(nilScoreGate.evaluate(sample, contextCrop: nil) == (.unavailable, nil))

		let liveGate = AntiSpoofGate { _, _ in 0.89 }
		#expect(liveGate.evaluate(sample, contextCrop: frameBuffer) == (.live, 0.89))
		#expect(liveGate.evaluate(sample) == .live)

		let spoofGate = AntiSpoofGate { _, _ in 0.90 }
		let (decision, confidence) = spoofGate.evaluate(sample, contextCrop: frameBuffer)
		#expect(confidence == 0.90)
		if case .spoof(_, let score) = decision {
			#expect(score == 0.90)
		} else {
			Issue.record("Expected .spoof at 0.90 threshold, got \(decision)")
		}
	}

	@Test func irisLocatorDoesNotRetainPixelBufferAndSkipsCacheForZeroToken() throws {
		IrisLocator.forgetFrame()
		defer { IrisLocator.forgetFrame() }

		let buffer = try makePixelBuffer(width: 64, height: 64, fillByte: 120)
		let retainBefore = CFGetRetainCount(buffer)
		let box = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
		let landmarks = try makeStubLandmarks(pixelBuffer: buffer, boundingBox: box)
		do {
			let sample = FaceSample(
				landmarks: landmarks, boundingBox: box, pose: .zero,
				quality: 0.85, hasQualityMeasurement: true, pixelBuffer: buffer, frameToken: 42
			)
			_ = IrisLocator.gaze(sample)
		}
		// IrisLocator must hold zero references to buffer even without calling forgetFrame().
		#expect(CFGetRetainCount(buffer) == retainBefore)
		#expect(IrisLocator.cachedFrameTokenForTesting == 42)

		// Direct cache hit for a seeded non-zero frameToken returns the cached gaze without re-running Core ML.
		IrisLocator.seedCachedGazeForTesting(token: 42, gaze: IrisLocator.Gaze(x: 0.42, y: -0.24))
		let cachedSample = FaceSample(
			landmarks: landmarks, boundingBox: box, pose: .zero,
			quality: 0.85, hasQualityMeasurement: true, pixelBuffer: buffer, frameToken: 42
		)
		let cachedHit = try #require(IrisLocator.gaze(cachedSample))
		#expect(cachedHit.x == 0.42 && cachedHit.y == -0.24)

		// Synthetic FaceSample with default frameToken == 0 must not collide with cached results.
		IrisLocator.seedCachedGazeForTesting(token: 0, gaze: IrisLocator.Gaze(x: 0.99, y: 0.99))
		let synthetic = FaceSample(
			landmarks: landmarks, boundingBox: box, pose: .zero,
			quality: 0.85, hasQualityMeasurement: true, pixelBuffer: buffer
		)
		#expect(synthetic.frameToken == 0)
		#expect(IrisLocator.gaze(synthetic)?.x != 0.99)
	}

	@Test func modelResidencyDoesNotStronglyRetainRegisteredSlotsAndPrunesOnReap() {
		let registry = ModelResidencyRegistry(startsTimer: false)
		weak var weakSlot: ModelSlot<String>?
		do {
			let ephemeral = ModelSlot<String>(load: { "ephemeral" }, registry: registry)
			weakSlot = ephemeral
			#expect(ephemeral.withModel { $0 } == "ephemeral")
			#expect(registry.storedSlotCountForTesting == 1)
			#expect(registry.liveSlotCountForTesting == 1)
		}
		#expect(weakSlot == nil)
		#expect(registry.storedSlotCountForTesting == 1)
		#expect(registry.liveSlotCountForTesting == 0)
		registry.reap()
		#expect(registry.storedSlotCountForTesting == 0)
		#expect(registry.liveSlotCountForTesting == 0)
	}

	@Test @MainActor func modelResidencyRegistryUnloadAllNowImmediatelyUnloadsRegisteredLiveSlots() {
		let registry = ModelResidencyRegistry(startsTimer: false)
		let unloads = Mutex(0)
		let fakeSlot = FakeIdleUnloadable {
			unloads.withLock { $0 += 1 }
		}
		registry.register(fakeSlot)
		#expect(unloads.withLock { $0 } == 0)

		let loadCount = Mutex(0)
		let modelSlot = ModelSlot<String>(
			load: {
				let count = loadCount.withLock { current -> Int in
					current += 1
					return current
				}
				return "model-\(count)"
			},
			registry: registry
		)
		#expect(modelSlot.withModel { $0 } == "model-1")
		#expect(loadCount.withLock { $0 } == 1)

		registry.unloadAllNow()
		#expect(unloads.withLock { $0 } == 1)
		#expect(modelSlot.ifLoaded { _ in true } == nil)
		#expect(modelSlot.withModel { $0 } == "model-2")
		#expect(loadCount.withLock { $0 } == 2)

		let passkeyCamera = CameraController(allowsBystanders: false, allowExternalDevices: false, fastFrames: true)
		#expect(passkeyCamera.usesFastFramesForTesting)
	}
}
