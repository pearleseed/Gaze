import CoreML
import CoreVideo
import Foundation
import Vision
@testable import GazeCamera
@testable import GazeRecognition

func measure(_ name: String, _ iterations: Int, _ operation: () -> Double) {
	guard CommandLine.arguments.count == 1 || CommandLine.arguments.contains(name) else { return }
	var times = [Double]()
	var checksum = 0.0
	for round in 0...9 {
		let start = DispatchTime.now().uptimeNanoseconds
		for _ in 0..<iterations { checksum += operation() }
		let elapsed = DispatchTime.now().uptimeNanoseconds - start
		if round > 0 { times.append(Double(elapsed) / Double(iterations)) }
	}
	print(name, String(format: "%.2f", times.sorted()[4]), "ns/op", checksum)
}

func requireMeasurement<T>(_ value: T?, _ name: String) -> T {
	guard let value else {
		print("Unable to measure \(name) with the synthetic frame.")
		exit(1)
	}
	return value
}

func frame(_ width: Int, _ height: Int, _ format: OSType) -> CVPixelBuffer {
	var result: CVPixelBuffer?
	let status = CVPixelBufferCreate(
		kCFAllocatorDefault, width, height, format,
		[kCVPixelBufferBytesPerRowAlignmentKey: 128] as CFDictionary, &result)
	precondition(status == kCVReturnSuccess)
	let buffer = result!
	precondition(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
	defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
	let packed = format == kCVPixelFormatType_32BGRA
	let base = packed ? CVPixelBufferGetBaseAddress(buffer)! : CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
	let stride = packed ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
	let pixels = base.assumingMemoryBound(to: UInt8.self)
	for i in 0..<(stride * height) { pixels[i] = UInt8(truncatingIfNeeded: (i * 13) ^ (i / 73)) }
	return buffer
}

let yuv = frame(1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
let bgra = frame(1280, 720, kCVPixelFormatType_32BGRA)
measure("brightness420f", 3000) { Double(FrameBrightness.mean(yuv)!) }
measure("brightnessBGRA", 3000) { Double(FrameBrightness.mean(bgra)!) }

for count in [2, 12] {
	let faces = (0..<count).map { i in
		let width = CGFloat((i * 7) % 13 + 5) / 48
		return VNFaceObservation(boundingBox: CGRect(x: 0.1, y: 0.1, width: width, height: 0.25))
	}
	measure("select\(count)", 20_000) {
		let selected = SampleProxy.candidateFaces(in: faces, allowsBystanders: true)
		return Double(selected[0].boundingBox.width)
	}
}

let nose = (0..<12).map { CGPoint(x: 0.45 + Double($0) / 125, y: 0.42) }
measure("pose", 100_000) {
	let pose = FacePose.estimate(leftPupil: CGPoint(x: 0.3, y: 0.7), rightPupil: CGPoint(x: 0.7, y: 0.68), nose: nose)
	return pose.yaw + pose.pitch + pose.roll
}

let outline = [(400, 314), (420, 300), (454, 298), (480, 312), (453, 326), (424, 325)]
	.map { CGPoint(x: $0.0, y: $0.1) }
measure("pupil420f", 2500) { PupilLocator.offset(inEye: outline, pixelBuffer: yuv)! }
measure("pupilBGRA", 2500) { PupilLocator.offset(inEye: outline, pixelBuffer: bgra)! }

let crop = frame(112, 112, kCVPixelFormatType_32BGRA)
let scratch = CoreMLEmbedder.TensorScratch(side: 112)!
measure("tensor", 2500) { Double(CoreMLEmbedder.fillTensor(from: crop, into: scratch)!.count) }

struct Cosine: FaceEmbedder {
	let identifier = "bench"
	let usesCosineSimilarity = true
	let matchThreshold: Float = 0.45
	func embed(_ sample: FaceSample) -> Faceprint? { nil }
}
let prints = (0..<16).map { phase in
	Faceprint(values: (0..<512).map { sin(Float($0 + phase)) }, source: "bench")
}
let matcher = FaceTemplateMatcher(templates: [prints], embedder: Cosine())
measure("normalize", 40_000) { Double(Faceprint.normalized(prints[0].values, source: "bench")!.values[5]) }
measure("match16", 10_000) { Double(try! matcher.bestMatch(to: prints[0])!.score) }
measure("index16", 2000) {
	let index = FaceTemplateMatcher(templates: [prints], embedder: Cosine())
	return Double(try! index.bestMatch(to: prints[0])!.score)
}

// Opt in to Core ML and Vision. No live camera, enrollment or credentials.
let embeddingCases = ["embed", "embedPair", "conditionalPair"]
if CommandLine.arguments.contains(where: { (embeddingCases + ["openness", "gaze"]).contains($0) }) {
	let box = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.55)
	let request = VNDetectFaceLandmarksRequest()
	request.inputFaceObservations = [VNFaceObservation(boundingBox: box)]
	do {
		try VNImageRequestHandler(cvPixelBuffer: bgra, options: [:]).perform([request])
	} catch {
		print("Vision could not analyze the synthetic frame: \(error)")
		exit(1)
	}
	let landmarks = requireMeasurement(request.results?.first?.landmarks, "Vision landmarks")
	measure("openness", 5000) {
		let eyes = requireMeasurement(LivenessChallenge.eyeOpenness(landmarks), "eye openness")
		let mouth = requireMeasurement(LivenessChallenge.mouthOpenness(landmarks), "mouth openness")
		return Double(eyes + mouth)
	}
	measure("gaze", 5000) { requireMeasurement(LivenessChallenge.gazeOffset(landmarks), "gaze") }
	guard CommandLine.arguments.contains(where: embeddingCases.contains) else { exit(0) }
	let url = URL(fileURLWithPath: "Resources/FaceEmbedding.mlmodelc")
	guard let embedder = CoreMLEmbedder(modelURL: url) else {
		print("The optional embedding benchmark requires Resources/FaceEmbedding.mlmodelc.")
		exit(1)
	}
	let sample = FaceSample(landmarks: landmarks, boundingBox: box,
		pose: .zero, quality: 1, hasQualityMeasurement: true, pixelBuffer: bgra)
	embedder.warmUp()
	measure("embed", 20) {
		autoreleasepool { Double(requireMeasurement(embedder.embed(sample)?.values.first, "embedding")) }
	}
	func checksum(_ pair: (full: Faceprint?, upper: Faceprint?)) -> Double {
		Double(requireMeasurement(pair.full?.values.first, "full face"))
			+ Double(requireMeasurement(pair.upper?.values.first, "upper face"))
	}
	let enrollment: any FaceEmbedder = embedder
	if CommandLine.arguments.contains("embedPair") {
		// Include the first verification in an eight-pair run before steady-state timing.
		let start = DispatchTime.now().uptimeNanoseconds
		let pair = enrollment.embedBoth(sample)
		let elapsed = DispatchTime.now().uptimeNanoseconds - start
		var total = checksum(pair)
		for _ in 1..<8 {
			total += autoreleasepool { checksum(enrollment.embedBoth(sample)) }
		}
		let series = DispatchTime.now().uptimeNanoseconds - start
		print("firstPair", elapsed, "ns/op", checksum(pair))
		print("firstEightPairs", series, "ns/op", total)
	}
	measure("embedPair", 12) {
		autoreleasepool { checksum(enrollment.embedBoth(sample)) }
	}
	#if REPORT_ENROLLMENT_BATCH
	if CommandLine.arguments.contains("embedPair") {
		print("Enrollment batch mode", String(describing: embedder.enrollmentBatchForTesting))
	}
	#endif
	measure("conditionalPair", 12) {
		autoreleasepool { checksum(embedder.embed(sample, alsoUpperIf: { _ in true })) }
	}
}
