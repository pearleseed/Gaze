import AppKit
import CoreImage

extension LockScreenLight {
	/// Canonical quantized cache key for a rendered edge-glow bitmap.
	package struct GlowCacheKey: Hashable, Sendable {
		package let width: CGFloat
		package let height: CGFloat
		package let scale: CGFloat
		package let notchRect: CGRect?

		private let qWidth: Int
		private let qHeight: Int
		private let qScale: Int
		private let qNotchX: Int?
		private let qNotchY: Int?
		private let qNotchWidth: Int?
		private let qNotchHeight: Int?

		package init(width: CGFloat, height: CGFloat, scale: CGFloat, notchRect: CGRect? = nil) {
			let safeWidth = width.isFinite ? max(0, width) : 0
			let safeHeight = height.isFinite ? max(0, height) : 0
			let safeScale = scale.isFinite ? max(0, scale) : 0
			self.qWidth = Self.quantize(safeWidth)
			self.qHeight = Self.quantize(safeHeight)
			self.qScale = Self.quantize(safeScale)
			self.width = CGFloat(self.qWidth) / 100
			self.height = CGFloat(self.qHeight) / 100
			self.scale = CGFloat(self.qScale) / 100

			if let raw = notchRect,
				raw.origin.x.isFinite, raw.origin.y.isFinite,
				raw.size.width.isFinite, raw.size.height.isFinite,
				raw.size.width > 0, raw.size.height > 0
			{
				let standardized = raw.standardized
				let qx = Self.quantize(standardized.origin.x)
				let qy = Self.quantize(standardized.origin.y)
				let qw = Self.quantize(standardized.size.width)
				let qh = Self.quantize(standardized.size.height)
				self.qNotchX = qx
				self.qNotchY = qy
				self.qNotchWidth = qw
				self.qNotchHeight = qh
				self.notchRect = CGRect(
					x: CGFloat(qx) / 100,
					y: CGFloat(qy) / 100,
					width: CGFloat(qw) / 100,
					height: CGFloat(qh) / 100
				)
			} else {
				self.qNotchX = nil
				self.qNotchY = nil
				self.qNotchWidth = nil
				self.qNotchHeight = nil
				self.notchRect = nil
			}
		}

		package init(size: CGSize, scale: CGFloat, notch: CGRect? = nil) {
			self.init(width: size.width, height: size.height, scale: scale, notchRect: notch)
		}

		private static func quantize(_ value: CGFloat) -> Int {
			Int((value * 100).rounded())
		}

		package static func == (lhs: Self, rhs: Self) -> Bool {
			lhs.qWidth == rhs.qWidth
				&& lhs.qHeight == rhs.qHeight
				&& lhs.qScale == rhs.qScale
				&& lhs.qNotchX == rhs.qNotchX
				&& lhs.qNotchY == rhs.qNotchY
				&& lhs.qNotchWidth == rhs.qNotchWidth
				&& lhs.qNotchHeight == rhs.qNotchHeight
		}

		package func hash(into hasher: inout Hasher) {
			hasher.combine(qWidth)
			hasher.combine(qHeight)
			hasher.combine(qScale)
			hasher.combine(qNotchX)
			hasher.combine(qNotchY)
			hasher.combine(qNotchWidth)
			hasher.combine(qNotchHeight)
		}
	}

	/// Bounded LRU cache (1-2 entries for primary + external display) for blurred glow images.
	@MainActor
	package final class GlowCache {
		private let maxEntries: Int
		private let renderer: @MainActor (GlowCacheKey) -> CGImage?
		private var entries: [(key: GlowCacheKey, image: CGImage)] = []

		package init(
			maxEntries: Int = 2,
			renderer: @escaping @MainActor (GlowCacheKey) -> CGImage? = { LockScreenLight.renderGlowImage(for: $0) }
		) {
			self.maxEntries = max(1, maxEntries)
			self.renderer = renderer
		}

		package var count: Int { entries.count }

		package func cachedImage(for key: GlowCacheKey) -> CGImage? {
			entries.first(where: { $0.key == key })?.image
		}

		package func image(for key: GlowCacheKey) -> CGImage? {
			if let existingIndex = entries.firstIndex(where: { $0.key == key }) {
				let entry = entries.remove(at: existingIndex)
				entries.append(entry)
				return entry.image
			}
			guard let image = renderer(key) else { return nil }
			entries.append((key, image))
			while entries.count > maxEntries {
				entries.removeFirst()
			}
			return image
		}

		package func removeAll() {
			entries.removeAll()
		}
	}

	package static let glowRenderScale: CGFloat = 0.25

	private static let glowCIContext = CIContext(options: [.cacheIntermediates: false])
	private static let glowCache = GlowCache(maxEntries: 2)

	package static func cachedGlowImage(for key: GlowCacheKey) -> CGImage? {
		glowCache.image(for: key)
	}

	package static func evictGlowCacheOnMemoryPressure() {
		glowCache.removeAll()
	}

	package static func renderGlowImage(for key: GlowCacheKey) -> CGImage? {
		EdgeGlowView.render(
			size: CGSize(width: key.width, height: key.height),
			scale: key.scale,
			notch: key.notchRect
		)
	}

	package static var glowCacheCountForTesting: Int {
		glowCache.count
	}

	package static func clearGlowCacheForTesting() {
		glowCache.removeAll()
	}

	internal final class UnfocusableWindow: NSWindow {
		override var canBecomeKey: Bool { false }
		override var canBecomeMain: Bool { false }
	}

	/// A wide band of light around the screen's real shape, bright at the glass and
	/// melting inwards, like macOS's Edge Light.
	///
	/// Rendered once into an image: the screen's outline stroked wide, then a Gaussian
	/// blur, so the falloff is smooth with no banding and the inner edge rounds itself.
	/// Two earlier versions failed at a glance: 72 stacked rectangles (square corners,
	/// stripes, drawn over the notch) and a stroke blurred by its own shadow (either a
	/// solid frame or a thin outline, never a glow).
	internal final class EdgeGlowView: NSView {
		/// Warm white, about 5000 K.
		private static let tint = CGColor(red: 1, green: 0.95, blue: 0.88, alpha: 1)
		/// MacBook corners sit around here.
		private static let cornerRadius: CGFloat = 11

		/// The housing in view coordinates.
		private var notch: CGRect?
		private let initialScale: CGFloat
		private var renderedKey: GlowCacheKey?

		init(frame: NSRect, screen: NSScreen) {
			notch = Self.notchRect(on: screen, in: frame.size)
			initialScale = screen.backingScaleFactor
			super.init(frame: frame)
			wantsLayer = true
			layer?.contentsGravity = .resize
			rebuild()
		}

		required init?(coder: NSCoder) { nil }

		override func layout() {
			super.layout()
			rebuild()
		}

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			rebuild()
		}

		override func viewDidChangeBackingProperties() {
			super.viewDidChangeBackingProperties()
			rebuild()
		}

		/// The camera housing, or nil on a screen without one.
		///
		/// Derived the same way NotchMetrics does, from the two menu bar fragments
		/// either side of the cutout: whatever lies between them is the notch.
		private static func notchRect(on screen: NSScreen, in size: CGSize) -> CGRect? {
			guard
				let left = screen.auxiliaryTopLeftArea,
				let right = screen.auxiliaryTopRightArea,
				right.minX - left.maxX > 0
			else { return nil }
			let height = NotchMetrics.height(on: screen)
			guard height > 0 else { return nil }
			let x0 = left.maxX - screen.frame.minX
			let x1 = right.minX - screen.frame.minX
			return CGRect(x: x0, y: size.height - height, width: x1 - x0, height: height)
		}

		private func rebuild() {
			let scale = window?.backingScaleFactor ?? initialScale
			let key = GlowCacheKey(size: bounds.size, scale: scale, notch: notch)
			guard key.width > 0, key.height > 0, key != renderedKey else { return }
			renderedKey = key
			layer?.contentsScale = key.scale
			layer?.contents = LockScreenLight.cachedGlowImage(for: key)
		}

		static func render(size: CGSize, scale: CGFloat, notch: CGRect?) -> CGImage? {
			guard size.width.isFinite, size.height.isFinite, scale.isFinite,
				size.width > 0, size.height > 0, scale > 0
			else { return nil }
			// The light reaches about seven percent of the short side inwards.
			let reach = min(size.width, size.height) * 0.07
			let effectiveScale = max(0.25, scale * LockScreenLight.glowRenderScale)
			let pixelWidth = max(1, Int((size.width * effectiveScale).rounded()))
			let pixelHeight = max(1, Int((size.height * effectiveScale).rounded()))
			guard
				let space = CGColorSpace(name: CGColorSpace.sRGB),
				let context = CGContext(
					data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
					bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
			else { return nil }
			context.scaleBy(x: effectiveScale, y: effectiveScale)
			let rect = CGRect(origin: .zero, size: size)
			var bypass = notch
			if let raw = notch { bypass = raw.insetBy(dx: -2, dy: -2) }
			context.addPath(edgePath(in: rect, cornerRadius: cornerRadius, notch: bypass))
			context.setStrokeColor(tint)
			// Centred on the glass, so half the stroke is off screen and the blur below
			// turns the visible half into a soft falloff.
			context.setLineWidth(reach * 1.4)
			context.strokePath()
			guard let line = context.makeImage() else { return nil }

			let input = CIImage(cgImage: line)
			guard
				let blur = CIFilter(
					name: "CIGaussianBlur",
					parameters: [
						kCIInputImageKey: input.clampedToExtent(),
						kCIInputRadiusKey: reach * 0.55 * effectiveScale,
					])?.outputImage?.cropped(to: input.extent)
			else { return line }
			return LockScreenLight.glowCIContext.createCGImage(blur, from: input.extent)
		}

		/// Fades in, or appears instantly under Reduce Motion. The window fades with it.
		func animateIn() {
			guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
			let fade = CABasicAnimation(keyPath: "opacity")
			fade.fromValue = 0
			fade.toValue = 1
			fade.duration = 0.4
			fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
			layer.add(fade, forKey: "fadeIn")
		}

		/// The screen's outline: rounded corners, and a top edge that dips below the
		/// housing instead of crossing it, so the glow never draws over the notch.
		private static func edgePath(in rect: CGRect, cornerRadius r: CGFloat, notch: CGRect?) -> CGPath {
			guard let notch, notch.width > 0, notch.minY > rect.minY else {
				return CGPath(
					roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
			}
			let notchRadius: CGFloat = 6
			let path = CGMutablePath()
			path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
			path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
			path.addArc(
				tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
				tangent2End: CGPoint(x: rect.maxX, y: rect.minY + r), radius: r)
			path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
			path.addArc(
				tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
				tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
			path.addLine(to: CGPoint(x: notch.maxX, y: rect.maxY))
			path.addLine(to: CGPoint(x: notch.maxX, y: notch.minY + notchRadius))
			path.addArc(
				tangent1End: CGPoint(x: notch.maxX, y: notch.minY),
				tangent2End: CGPoint(x: notch.maxX - notchRadius, y: notch.minY), radius: notchRadius)
			path.addLine(to: CGPoint(x: notch.minX + notchRadius, y: notch.minY))
			path.addArc(
				tangent1End: CGPoint(x: notch.minX, y: notch.minY),
				tangent2End: CGPoint(x: notch.minX, y: notch.minY + notchRadius), radius: notchRadius)
			path.addLine(to: CGPoint(x: notch.minX, y: rect.maxY))
			path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
			path.addArc(
				tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
				tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
			path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
			path.addArc(
				tangent1End: CGPoint(x: rect.minX, y: rect.minY),
				tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
			path.closeSubpath()
			return path
		}
	}
}
