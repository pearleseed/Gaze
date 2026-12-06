import CoreGraphics
import Foundation
import Metal
import Testing
import simd

@testable import GazeDesign

@Suite("Metal Shader Parity")
@MainActor
struct MetalShaderParityTests {

	@Test func gazeCompanionPrecompiledMetalFileMatchesFallbackShaderSourceAndRendersCleanly() throws {
		let projectRoot = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let metalFile = projectRoot.appending(path: "Sources/GazeEntry/GazeCompanion.metal")
		let fileContents = try String(contentsOf: metalFile, encoding: .utf8)
		#expect(
			fileContents.trimmingCharacters(in: .whitespacesAndNewlines)
				== GazeCompanionShader.source.trimmingCharacters(in: .whitespacesAndNewlines))

		guard let device = MTLCreateSystemDefaultDevice() else { return }
		let library = try device.makeLibrary(source: GazeCompanionShader.source, options: nil)
		#expect(library.makeFunction(name: "faceVertex") != nil)
		#expect(library.makeFunction(name: "faceFragment") != nil)

		let gpu = try SoftFaceGPU()
		var neutralUniforms = SoftFaceUniforms(pose: GazeCompanionPose(), size: CGSize(width: 96, height: 96))
		let pixels = try MetalShaderParitySupport.renderCompanionPixels(
			device: gpu.device, queue: gpu.queue, pipeline: gpu.pipeline, size: 96
		) {
			$0.setFragmentBytes(&neutralUniforms, length: MemoryLayout<SoftFaceUniforms>.stride, index: 0)
		}
		let centerIndex = (48 * 96 + 48) * 4
		#expect(pixels[centerIndex + 3] > 0)
	}

	@Test func softFaceUniformsAffineTransformMatchesOriginalLocalPoint() {
		#expect(MemoryLayout<SoftFaceUniforms>.stride == 112)
		func rotatePlane(_ point: SIMD2<Float>, _ angle: Float) -> SIMD2<Float> {
			let cosAngle = cos(angle)
			let sinAngle = sin(angle)
			return SIMD2(cosAngle * point.x - sinAngle * point.y, sinAngle * point.x + cosAngle * point.y)
		}
		func originalLocalPoint(_ point: SIMD3<Float>, pose: GazeCompanionPose, angle: Double) -> SIMD3<Float> {
			var current = point
			current.x -= Float(pose.drift) * 2.2
			current.y += Float(pose.lift) * 2.2
			let xy = rotatePlane(SIMD2(current.x, current.y), -(Float(pose.roll) - 3) * .pi / 180)
			current.x = xy.x
			current.y = xy.y
			let yz = rotatePlane(SIMD2(current.y, current.z), -Float(pose.face.nod) * 0.384)
			current.y = yz.x
			current.z = yz.y
			let xz = rotatePlane(SIMD2(current.x, current.z), Float(pose.face.turn) * 0.489 - Float(angle))
			current.x = xz.x
			current.z = xz.y
			current.x /= 1 - Float(pose.stretch) * 0.5
			current.y /= 1 + Float(pose.stretch)
			return current
		}

		let cases: [(GazeCompanionPose, Double)] = [
			(GazeCompanionPose(), 0.0),
			(
				GazeCompanionPose(
					face: GazeFacePose(
						turn: 0.72, nod: -0.58, eyesOpen: 0.9, mouthOpen: 0.2, gaze: 0.35, expression: 0.5),
					roll: 14.0, stretch: 0.18, lift: 0.08, drift: -0.11),
				0.32
			),
			(
				GazeCompanionPose(
					face: GazeFacePose(turn: -0.65, nod: 0.44),
					roll: -11.5, stretch: -0.14, lift: -0.09, drift: 0.15),
				-0.27
			),
		]
		let testPoints: [SIMD3<Float>] = [.zero, SIMD3(0.5, -0.3, 0.4), SIMD3(-0.7, 0.65, -0.45)]

		for (pose, angle) in cases {
			let uniforms = SoftFaceUniforms(
				pose: pose, size: CGSize(width: 240, height: 240), angle: angle, opacity: 0.68, material: .charcoal)
			for point in testPoints {
				let p4 = SIMD4<Float>(point, 1.0)
				let actual = SIMD3<Float>(
					simd_dot(uniforms.localRow0, p4),
					simd_dot(uniforms.localRow1, p4),
					simd_dot(uniforms.localRow2, p4))
				let expected = originalLocalPoint(point, pose: pose, angle: angle)
				let maxDiff = max(
					abs(actual.x - expected.x),
					max(abs(actual.y - expected.y), abs(actual.z - expected.z)))
				#expect(maxDiff < 1e-5, "Affine mismatch \(maxDiff) for point \(point)")
			}
		}
	}

	@Test func gazeCompanionOptimizedShaderMatchesReferencePixelsAcrossAllPoses() throws {
		guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return }
		let referenceLibrary = try device.makeLibrary(
			source: MetalShaderParitySupport.referenceGazeCompanionShader, options: nil)
		let refDescriptor = MTLRenderPipelineDescriptor()
		let refVertex = referenceLibrary.makeFunction(name: "faceVertex")
		let refFragment = referenceLibrary.makeFunction(name: "faceFragment")
		#expect(refVertex != nil)
		#expect(refFragment != nil)
		refDescriptor.vertexFunction = refVertex
		refDescriptor.fragmentFunction = refFragment
		refDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
		let referencePipeline = try device.makeRenderPipelineState(descriptor: refDescriptor)
		let optimizedGPU = try SoftFaceGPU()

		let size = 128
		let renderSize = CGSize(width: size, height: size)
		let poses: [(String, GazeCompanionPose, Double, GazeCompanionMaterial)] = [
			("neutral", GazeCompanionPose(), 0.0, .charcoal),
			("smiling", GazeCompanionPose(face: GazeFacePose(gaze: 0.25, expression: 1.0)), 0.0, .pearl),
			(
				"sad",
				GazeCompanionPose(face: GazeFacePose(eyesOpen: 0.85, gaze: -0.3, expression: -0.9)),
				0.0,
				.charcoal
			),
			(
				"squinted",
				GazeCompanionPose(face: GazeFacePose(eyesOpen: 0.15, mouthOpen: 0.6, expression: 0.4)),
				0.0,
				.ink
			),
			(
				"rotated",
				GazeCompanionPose(
					face: GazeFacePose(
						turn: 0.72, nod: -0.58, eyesOpen: 0.9, mouthOpen: 0.2, gaze: 0.35, expression: 0.5),
					roll: 14.0, stretch: 0.18, lift: 0.08, drift: -0.11),
				0.32,
				.charcoal
			),
		]

		for (label, pose, angle, material) in poses {
			var refUniforms = ReferenceFaceUniforms(pose: pose, size: renderSize, angle: angle, material: material)
			var optUniforms = SoftFaceUniforms(pose: pose, size: renderSize, angle: angle, material: material)
			let refPixels = try MetalShaderParitySupport.renderCompanionPixels(
				device: device, queue: queue, pipeline: referencePipeline, size: size
			) {
				$0.setFragmentBytes(&refUniforms, length: MemoryLayout<ReferenceFaceUniforms>.stride, index: 0)
			}
			let optPixels = try MetalShaderParitySupport.renderCompanionPixels(
				device: optimizedGPU.device, queue: optimizedGPU.queue, pipeline: optimizedGPU.pipeline, size: size
			) {
				$0.setFragmentBytes(&optUniforms, length: MemoryLayout<SoftFaceUniforms>.stride, index: 0)
			}

			var maxDiff = 0
			var nonZeroAlphaCount = 0
			for idx in stride(from: 0, to: refPixels.count, by: 4) {
				if optPixels[idx + 3] > 0 { nonZeroAlphaCount += 1 }
				for channel in 0..<4 {
					maxDiff = max(maxDiff, abs(Int(optPixels[idx + channel]) - Int(refPixels[idx + channel])))
				}
			}
			#expect(nonZeroAlphaCount > 100, "Pose \(label) rendered empty")
			#expect(maxDiff <= 2, "Pose \(label) max channel diff \(maxDiff) exceeded 2/255")
		}
	}

	@Test func liquidGlassAnalyticNormalAndEarlyOutMatchReference() throws {
		let projectRoot = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let metalURL = projectRoot.appending(path: "Sources/GazeEntry/LiquidGlass.metal")
		let metalSource = try String(contentsOf: metalURL, encoding: .utf8)
		#expect(metalSource.contains("p.x < -1.0 || p.y < -1.0 || p.x > size.x + 1.0 || p.y > size.y + 1.0"))

		let funcStart = try #require(metalSource.range(of: "static float3 roundedBoxWithNormal(")?.lowerBound)
		let stitchStart = try #require(metalSource.range(of: "[[ stitchable ]]")?.lowerBound)
		let analyticFunc = String(metalSource[funcStart..<stitchStart])

		guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return }
		let kernelSource = """
			#include <metal_stdlib>
			using namespace metal;
			\(MetalShaderParitySupport.referenceRoundedBoxMSL)
			\(analyticFunc)
			struct ProbeInput { float2 p; float2 lo; float2 hi; float rt; float rb; };
			struct ProbeOutput { float3 analytic; float3 reference; };
			kernel void probeLiquidGlass(
				device const ProbeInput *inputs [[buffer(0)]],
				device ProbeOutput *outputs [[buffer(1)]],
				uint id [[thread_position_in_grid]])
			{
				ProbeInput in = inputs[id];
				outputs[id].analytic = roundedBoxWithNormal(in.p, in.lo, in.hi, in.rt, in.rb);
				float sd = roundedBox(in.p, in.lo, in.hi, in.rt, in.rb);
				const float e = 0.005;
				float2 grad = float2(
					roundedBox(in.p + float2(e, 0), in.lo, in.hi, in.rt, in.rb)
						- roundedBox(in.p - float2(e, 0), in.lo, in.hi, in.rt, in.rb),
					roundedBox(in.p + float2(0, e), in.lo, in.hi, in.rt, in.rb)
						- roundedBox(in.p - float2(0, e), in.lo, in.hi, in.rt, in.rb));
				float2 n = length(grad) > 1e-4 ? normalize(grad) : float2(0, -1);
				outputs[id].reference = float3(sd, n.x, n.y);
			}
			"""
		let library = try device.makeLibrary(source: kernelSource, options: nil)
		let pipeline = try device.makeComputePipelineState(
			function: try #require(library.makeFunction(name: "probeLiquidGlass")))

		let inputs = MetalShaderParitySupport.liquidGlassProbeInputs()
		let panelSize = SIMD2<Float>(280, 200)
		for probe in [SIMD2<Float>(0, 0), SIMD2(280, 200), SIMD2(-0.5, 100), SIMD2(280.5, 100)] {
			#expect(!(probe.x < -1.0 || probe.y < -1.0 || probe.x > panelSize.x + 1.0 || probe.y > panelSize.y + 1.0))
		}
		for probe in [SIMD2<Float>(-1.5, 100), SIMD2(140, 201.5)] {
			#expect(probe.x < -1.0 || probe.y < -1.0 || probe.x > panelSize.x + 1.0 || probe.y > panelSize.y + 1.0)
		}

		let inBuf = try #require(
			device.makeBuffer(bytes: inputs, length: MemoryLayout<LiquidGlassProbeInput>.stride * inputs.count))
		let outBuf = try #require(
			device.makeBuffer(length: MemoryLayout<LiquidGlassProbeOutput>.stride * inputs.count))
		let cmd = try #require(queue.makeCommandBuffer())
		let enc = try #require(cmd.makeComputeCommandEncoder())
		enc.setComputePipelineState(pipeline)
		enc.setBuffer(inBuf, offset: 0, index: 0)
		enc.setBuffer(outBuf, offset: 0, index: 1)
		enc.dispatchThreads(
			MTLSize(width: inputs.count, height: 1, depth: 1),
			threadsPerThreadgroup: MTLSize(width: min(inputs.count, 32), height: 1, depth: 1))
		enc.endEncoding()
		cmd.commit()
		cmd.waitUntilCompleted()
		if let error = cmd.error { throw error }

		let ptr = outBuf.contents().bindMemory(to: LiquidGlassProbeOutput.self, capacity: inputs.count)
		for idx in 0..<inputs.count {
			let analytic = ptr[idx].analytic
			let ref = ptr[idx].reference
			let normalLen = hypot(analytic.y, analytic.z)
			#expect(abs(normalLen - 1.0) < 1e-4, "Sample \(idx) normal not unit length: \(normalLen)")
			#expect(abs(analytic.x - ref.x) < 1e-4, "Sample \(idx) sd mismatch: \(analytic.x) vs \(ref.x)")
			if idx < 3 {
				#expect(abs(analytic.y) < 1e-4 && abs(analytic.z + 1.0) < 1e-4)
			} else {
				#expect(hypot(analytic.y - ref.y, analytic.z - ref.z) < 2e-3, "Sample \(idx) normal mismatch")
			}
		}
	}
}
