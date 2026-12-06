import Foundation
import GazeDesign
import Metal
import Testing

struct ReferenceFaceUniforms: BitwiseCopyable {
	var pose: SIMD4<Float>
	var expression: SIMD4<Float>
	var transform: SIMD4<Float>
	var viewport: SIMD4<Float>

	init(
		pose: GazeCompanionPose, size: CGSize, angle: Double, opacity: Float = 0.68,
		material: GazeCompanionMaterial
	) {
		self.pose = SIMD4(
			Float(pose.face.turn), Float(pose.face.nod), Float(pose.face.eyesOpen), Float(pose.face.mouthOpen))
		self.expression = SIMD4(
			Float(pose.face.expression), Float(pose.face.gaze), material == .pearl ? 1 : 0,
			material == .ink ? 0.48 : 1)
		self.transform = SIMD4(Float(pose.roll), Float(pose.stretch), Float(pose.lift), Float(pose.drift))
		self.viewport = SIMD4(Float(size.width), Float(size.height), Float(angle), opacity)
	}
}

struct LiquidGlassProbeInput: BitwiseCopyable {
	var point: SIMD2<Float>
	var lo: SIMD2<Float>
	var hi: SIMD2<Float>
	var rt: Float
	var rb: Float
}

struct LiquidGlassProbeOutput: BitwiseCopyable {
	var analytic: SIMD3<Float>
	var reference: SIMD3<Float>
}

enum MetalShaderParitySupport {
	static func renderCompanionPixels(
		device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, size: Int,
		bindUniforms: (MTLRenderCommandEncoder) -> Void
	) throws -> [UInt8] {
		let descriptor = MTLTextureDescriptor.texture2DDescriptor(
			pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
		descriptor.usage = [.renderTarget]
		descriptor.storageMode = .shared
		let texture = try #require(device.makeTexture(descriptor: descriptor))
		let command = try #require(queue.makeCommandBuffer())
		let pass = MTLRenderPassDescriptor()
		pass.colorAttachments[0].texture = texture
		pass.colorAttachments[0].loadAction = .clear
		pass.colorAttachments[0].storeAction = .store
		let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
		encoder.setRenderPipelineState(pipeline)
		bindUniforms(encoder)
		encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
		encoder.endEncoding()
		command.commit()
		command.waitUntilCompleted()
		if let error = command.error { throw error }
		var pixels = [UInt8](repeating: 0, count: size * size * 4)
		texture.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
		return pixels
	}

	static func liquidGlassProbeInputs() -> [LiquidGlassProbeInput] {
		var inputs: [LiquidGlassProbeInput] = [
			// Exact centers & degenerate box -> fallback (0, -1)
			.init(point: .init(140, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(100, 100), lo: .init(0, 0), hi: .init(200, 200), rt: 24, rb: 24),
			.init(point: .init(50, 50), lo: .init(50, 50), hi: .init(50, 50), rt: 0, rb: 0),
			// Straight sides (inside & outside, left/right/top/bottom) and symmetry axes
			.init(point: .init(0.5, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(-0.5, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(279.5, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(280.5, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, 0.5), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, -0.5), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, 199.5), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, 200.5), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, 20), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(140, 180), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(20, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(260, 100), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			// All 4 rounded corners (inside & outside surface) + capsule
			.init(point: .init(8, 8), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(272, 8), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(8, 192), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(272, 192), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(1, 1), lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24),
			.init(point: .init(10, 22), lo: .init(0, 0), hi: .init(120, 44), rt: 10_000, rb: 10_000),
			.init(point: .init(22, 10), lo: .init(0, 0), hi: .init(44, 120), rt: 10_000, rb: 10_000),
			// openTop > 0.5 panels (lo.y = -400, topRadius = 0)
			.init(point: .init(18.5, 40), lo: .init(18, -400), hi: .init(262, 160), rt: 0, rb: 28),
			.init(point: .init(261.5, 40), lo: .init(18, -400), hi: .init(262, 160), rt: 0, rb: 28),
			.init(point: .init(140, 159.5), lo: .init(18, -400), hi: .init(262, 160), rt: 0, rb: 28),
			.init(point: .init(254, 152), lo: .init(18, -400), hi: .init(262, 160), rt: 0, rb: 28),
			.init(point: .init(261.5, 100), lo: .init(18, -400), hi: .init(262, 600), rt: 0, rb: 28),
			.init(point: .init(254, 592), lo: .init(18, -400), hi: .init(262, 600), rt: 0, rb: 28),
		]
		for step in 0...8 {
			let angle = Float(step) * (.pi / 16)
			inputs.append(
				.init(
					point: .init(24 - 23.5 * cos(angle), 24 - 23.5 * sin(angle)),
					lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24))
			inputs.append(
				.init(
					point: .init(256 + 23.5 * cos(angle), 176 + 23.5 * sin(angle)),
					lo: .init(0, 0), hi: .init(280, 200), rt: 24, rb: 24))
		}
		return inputs
	}

	static let referenceRoundedBoxMSL = #"""
		static float roundedBox(float2 p, float2 lo, float2 hi, float rt, float rb) {
			float2 c = (lo + hi) * 0.5;
			float2 h = (hi - lo) * 0.5;
			float2 q = p - c;
			float r = q.y < 0 ? rt : rb;
			r = min(r, min(h.x, h.y));
			float2 d = abs(q) - h + r;
			return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
		}
		"""#

	static let referenceGazeCompanionShader = #"""
		#include <metal_stdlib>
		using namespace metal;
		struct FaceUniforms { float4 pose; float4 expression; float4 transform; float4 viewport; };
		struct VertexOut { float4 position [[position]]; float2 uv; };
		vertex VertexOut faceVertex(uint index [[vertex_id]]) {
			float2 p[] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
			VertexOut o; o.position = float4(p[index], 0, 1); o.uv = p[index]; return o;
		}
		float2 rotatePlane(float2 p, float a) {
			float c = cos(a), s = sin(a);
			return float2(c * p.x - s * p.y, s * p.x + c * p.y);
		}
		float3 localPoint(float3 p, constant FaceUniforms &u) {
			p.x -= u.transform.w * 2.2; p.y += u.transform.z * 2.2;
			p.xy = rotatePlane(p.xy, -(u.transform.x - 3) * M_PI_F / 180);
			p.yz = rotatePlane(p.yz, -u.pose.y * 0.384);
			p.xz = rotatePlane(p.xz, u.pose.x * 0.489 - u.viewport.z);
			p.xy /= float2(1 - u.transform.y * 0.5, 1 + u.transform.y);
			return p;
		}
		float bodyDistance(float3 p) {
			float2 pl = abs(p.xy);
			float r = pow(pow(pl.x, 3.5) + pow(pl.y, 3.5), 1.0 / 3.5);
			return (pow(pow(r / 0.88, 4.0) + pow(abs(p.z) / 0.68, 4.0), 0.25) - 1.0) * 0.60;
		}
		float worldDistance(float3 p, constant FaceUniforms &u) { return bodyDistance(localPoint(p, u)) * 0.85; }
		float3 surfaceNormal(float3 p, constant FaceUniforms &u) {
			const float e = 0.001;
			return normalize(float3(
				worldDistance(p + float3(e, 0, 0), u) - worldDistance(p - float3(e, 0, 0), u),
				worldDistance(p + float3(0, e, 0), u) - worldDistance(p - float3(0, e, 0), u),
				worldDistance(p + float3(0, 0, e), u) - worldDistance(p - float3(0, 0, e), u)));
		}
		float segmentDistance(float2 p, float2 a, float2 b) {
			float2 s = b - a;
			return length(p - a - clamp(dot(p - a, s) / max(dot(s, s), 0.000001), 0.0, 1.0) * s);
		}
		float eyeDistance(float2 p, float sad, float open, float side) {
			p = rotatePlane(p, side * sad * 0.16); p.y /= max(0.09, open);
			float d = 10; float2 prev;
			for (int i = 0; i <= 10; i++) {
				float2 cur = float2(0, (float(i) / 5 - 1) * (0.110 - sad * 0.022));
				if (i > 0) d = min(d, segmentDistance(p, prev, cur));
				prev = cur;
			}
			return d - 0.110;
		}
		float mouthDistance(float2 p, float expr, float open) {
			if (open > 0.001) return (length(p / float2(0.065 + open * 0.045, 0.014 + open * 0.125)) - 1) * 0.09;
			float d = 10; float2 prev;
			for (int i = 0; i <= 14; i++) {
				float f = float(i) / 7 - 1;
				float2 cur = float2(f * 0.138, -expr * 0.065 * (1 - f * f));
				if (i > 0) d = min(d, segmentDistance(p, prev, cur));
				prev = cur;
			}
			return d - mix(0.034, 0.044, clamp(expr, 0.0, 1.0));
		}
		float4 facePixel(float2 uv, constant FaceUniforms &u) {
			uv.x *= u.viewport.x / u.viewport.y;
			float3 orig = float3(0, 0, 5.2), dir = normalize(float3(uv * 1.24, -5.2)), pos;
			float travel = 3.6; bool hit = false;
			for (int s = 0; s < 48; s++) {
				pos = orig + dir * travel;
				float d = worldDistance(pos, u);
				if (d < 0.0007) { hit = true; break; }
				travel += d; if (travel > 6.6) break;
			}
			if (!hit) return float4(0);
			float3 n = surfaceNormal(pos, u), loc = localPoint(pos, u), v = -dir;
			float3 kl = normalize(float3(-3.2, 4.8, 5.5) - pos);
			float diff = max(0.0, dot(n, kl)), broad = pow(max(dot(n, normalize(kl + v)), 0.0), 18.0);
			float rim = pow(1 - max(dot(n, v), 0.0), 3.0), front = smoothstep(0.30, 0.58, loc.z);
			float grad = clamp((pos.x - pos.y + 1.6) / 3.2, 0.0, 1.0);
			float tone = grad < 0.5 ? mix(0.30, 0.13, grad * 2) : mix(0.13, 0.20, (grad - 0.5) * 2);
			tone = mix(tone, 0.23, (1 - pow(clamp(loc.z / 0.68, 0.0, 1.0), 8.0)) * 0.65);
			float edge = exp(-pow(max(dot(n, v), 0.0) / 0.22, 2.0));
			float stroke = grad < 0.5 ? mix(0.09, 0.015, grad * 2) : mix(0.015, 0.055, (grad - 0.5) * 2);
			float2 gp = rotatePlane(loc.xy - float2(-0.48, 0.54), -0.6);
			float gleam = exp(-dot(gp / float2(0.21, 0.095), gp / float2(0.21, 0.095))) * 0.12;
			float3 enc = float3(tone + edge * stroke + gleam * front + broad * 0.035 + rim * diff * 0.025);
			float sad = max(0.0, -u.expression.x);
			float2 ep = loc.xy - float2(u.expression.y * 0.176, -0.158);
			float left = eyeDistance(ep + float2(0.242, 0), sad, u.pose.z, -1);
			float right = eyeDistance(ep - float2(0.242, 0), sad, u.pose.z, 1);
			float fd = min(left, right);
			float so = u.pose.w > 0.001 ? 0.0 : 0.06 * clamp(u.expression.x, 0.0, 1.0);
			float mouth = mouthDistance(loc.xy - float2(0, -0.475 - so), u.expression.x, u.pose.w);
			float mv = max(abs(u.expression.x), u.pose.w), pw = 2.6 / u.viewport.y;
			float feature = max(1 - smoothstep(-pw, pw, fd), (1 - smoothstep(-pw, pw, mouth)) * mv) * front;
			enc += exp(-max(0.0, fd) * 55.0) * 0.008 * front * float3(1.0);
			float pearl = u.expression.z;
			enc = mix(enc, float3(0.80) + enc * 0.50, pearl) * u.expression.w;
			enc = mix(enc, mix(float3(1.0), float3(0.10), pearl), feature);
			float alpha = mix(clamp(u.viewport.w + rim * 0.16, 0.0, 1.0), 1.0, feature);
			return float4(enc * alpha, alpha);
		}
		fragment float4 faceFragment(VertexOut input [[stage_in]], constant FaceUniforms &uniforms [[buffer(0)]]) {
			return facePixel(input.uv, uniforms);
		}
		"""#
}
