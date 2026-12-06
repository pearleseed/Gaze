import AppKit
import CoreGraphics
import GazeCore
import GazeLockScreen
import GazeTourKit
import MetalKit
import SwiftUI
import Synchronization
import Testing

@testable import GazeDesign

private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
	private let activeIDs = Mutex<Set<ObjectIdentifier>>([])

	var activeTokenCount: Int {
		activeIDs.withLock { $0.count }
	}

	override func addObserver(
		forName name: NSNotification.Name?,
		object obj: Any?,
		queue: OperationQueue?,
		using block: @escaping @Sendable (Notification) -> Void
	) -> any NSObjectProtocol {
		let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
		activeIDs.withLock { _ = $0.insert(ObjectIdentifier(token as AnyObject)) }
		return token
	}

	override func removeObserver(_ observer: Any) {
		activeIDs.withLock { _ = $0.remove(ObjectIdentifier(observer as AnyObject)) }
		super.removeObserver(observer)
	}
}

@Suite("Render Cache & Metal Redraw Efficiency")
@MainActor
struct RenderCacheTests {

	@Test func glowCacheKeyMatchesIdenticalInputsAndInvalidatesOnDimensionScaleOrNotchChange() {
		let notch = CGRect(x: 656, y: 950, width: 200, height: 32)
		let base = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 982),
			scale: 2.0,
			notch: notch
		)
		let identical = LockScreenLight.GlowCacheKey(
			width: 1512,
			height: 982,
			scale: 2.0,
			notchRect: notch
		)

		#expect(base == identical)
		#expect(base.hashValue == identical.hashValue)

		// Width change invalidates
		let wider = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1728, height: 982),
			scale: 2.0,
			notch: notch
		)
		#expect(wider != base)

		// Height change invalidates
		let taller = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 1117),
			scale: 2.0,
			notch: notch
		)
		#expect(taller != base)

		// Backing scale change invalidates
		let scaled = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 982),
			scale: 1.0,
			notch: notch
		)
		#expect(scaled != base)

		// Notch rect position/size/presence change invalidates
		let movedNotch = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 982),
			scale: 2.0,
			notch: CGRect(x: 660, y: 950, width: 200, height: 32)
		)
		let resizedNotch = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 982),
			scale: 2.0,
			notch: CGRect(x: 656, y: 946, width: 200, height: 36)
		)
		let noNotch = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 1512, height: 982),
			scale: 2.0,
			notch: nil
		)
		#expect(movedNotch != base)
		#expect(resizedNotch != base)
		#expect(noNotch != base)
	}

	@Test func glowCacheHitsOnRepeatAndEvictsOldestBeyondTwoEntries() throws {
		var renderCount = 0
		let cache = LockScreenLight.GlowCache(maxEntries: 2) { key in
			renderCount += 1
			return LockScreenLight.renderGlowImage(for: key)
		}

		let primary = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 320, height: 200),
			scale: 2.0,
			notch: CGRect(x: 110, y: 180, width: 100, height: 20)
		)
		let external = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 400, height: 240),
			scale: 1.0,
			notch: nil
		)
		let third = LockScreenLight.GlowCacheKey(
			size: CGSize(width: 500, height: 300),
			scale: 2.0,
			notch: nil
		)

		let img1 = try #require(cache.image(for: primary))
		#expect(renderCount == 1)
		#expect(img1.width == 160)
		#expect(img1.height == 100)
		#expect(cache.count == 1)

		// Repeat hit reuses cached CGImage without re-rendering
		let img1Repeat = try #require(cache.image(for: primary))
		#expect(renderCount == 1)
		#expect(img1Repeat === img1)

		// Second distinct display entry fits in 2-entry cache
		_ = try #require(cache.image(for: external))
		#expect(renderCount == 2)
		#expect(cache.count == 2)

		// Third distinct entry evicts oldest (primary, since external was accessed more recently)
		_ = try #require(cache.image(for: third))
		#expect(renderCount == 3)
		#expect(cache.count == 2)
		#expect(cache.cachedImage(for: primary) == nil)
		#expect(cache.cachedImage(for: external) != nil)
		#expect(cache.cachedImage(for: third) != nil)

		// Also verify LockScreenLight's shared static cache helper works and stays bounded
		LockScreenLight.clearGlowCacheForTesting()
		defer { LockScreenLight.clearGlowCacheForTesting() }
		#expect(LockScreenLight.glowCacheCountForTesting == 0)
		let shared1 = try #require(LockScreenLight.cachedGlowImage(for: primary))
		let shared1Repeat = try #require(LockScreenLight.cachedGlowImage(for: primary))
		#expect(shared1 === shared1Repeat)
		#expect(LockScreenLight.glowCacheCountForTesting == 1)
	}

	@Test @MainActor func lockScreenLightEvictsGlowCacheOnMemoryPressure() {
		LockScreenLight.clearGlowCacheForTesting()
		defer { LockScreenLight.clearGlowCacheForTesting() }

		let key = LockScreenLight.GlowCacheKey(size: CGSize(width: 320, height: 200), scale: 2.0, notch: nil)
		#expect(LockScreenLight.cachedGlowImage(for: key) != nil)
		#expect(LockScreenLight.glowCacheCountForTesting == 1)

		LockScreenLight.evictGlowCacheOnMemoryPressure()
		#expect(LockScreenLight.glowCacheCountForTesting == 0)
	}

	@Test func pausedRenderStateDetectsChangesAcrossAllFields() {
		let base = GazeCompanionRenderer.PausedRenderState(
			revision: 1,
			angle: 0.25,
			material: .charcoal,
			opacity: 0.68
		)
		let identical = GazeCompanionRenderer.PausedRenderState(
			revision: 1,
			angle: 0.25,
			material: .charcoal,
			opacity: 0.68
		)
		#expect(base == identical)

		#expect(
			GazeCompanionRenderer.PausedRenderState(revision: 2, angle: 0.25, material: .charcoal, opacity: 0.68)
				!= base)
		#expect(
			GazeCompanionRenderer.PausedRenderState(revision: 1, angle: 0.5, material: .charcoal, opacity: 0.68) != base
		)
		#expect(
			GazeCompanionRenderer.PausedRenderState(revision: 1, angle: 0.25, material: .pearl, opacity: 0.68) != base)
		#expect(
			GazeCompanionRenderer.PausedRenderState(revision: 1, angle: 0.25, material: .ink, opacity: 0.68) != base)
		#expect(
			GazeCompanionRenderer.PausedRenderState(revision: 1, angle: 0.25, material: .charcoal, opacity: 1.0) != base
		)
		#expect(
			GazeCompanionRenderer.PausedRenderState(
				revision: 1, angle: 0.25, material: .charcoal, opacity: 0.68,
				pose: GazeCompanionPose(face: GazeFaceMotion.accepted.stillPose)) != base)
	}

	@Test func pausedRendererRedrawsWhenPausedPoseOrMotionChangesAtZeroRevision() {
		let coordinator = GazeCompanionRenderer.Coordinator()
		let view = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120), device: MTLCreateSystemDefaultDevice())
		view.delegate = coordinator

		func applyMotion(_ motion: GazeFaceMotion) {
			let sampler: (TimeInterval) -> GazeCompanionPose = { _ in GazeCompanionPose(face: motion.stillPose) }
			let renderer = GazeCompanionRenderer(
				pose: sampler,
				running: false,
				revision: 0,
				angle: 0.0,
				material: .charcoal,
				opacity: 0.68,
				failure: { _ in }
			)
			renderer.applyStateForTesting(to: view, coordinator: coordinator)
		}

		// Initial resting pose draws once; repeats with identical still pose skip.
		applyMotion(.resting)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)
		applyMotion(.resting)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)

		// Transitioning to .accepted under Reduce Motion / paused (revision stays 0) must redraw once.
		applyMotion(.accepted)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 2)
		applyMotion(.accepted)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 2)

		// Transitioning to .rejected (expression: -1) with revision 0 must redraw once.
		applyMotion(.rejected)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 3)
		applyMotion(.rejected)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 3)

		// Returning to .scanning (expression: 0) with revision 0 must redraw once.
		applyMotion(.scanning)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 4)
	}

	@Test func pausedRendererSkipsRedundantDrawsForUnchangedStateAndRedrawsOnChange() {
		let coordinator = GazeCompanionRenderer.Coordinator()
		let pose: (TimeInterval) -> GazeCompanionPose = { _ in GazeCompanionPose() }

		let initial = GazeCompanionRenderer.PausedRenderState(
			revision: 0,
			angle: 0.0,
			material: .charcoal,
			opacity: 0.68
		)

		// First paused draw must proceed
		#expect(coordinator.shouldRedrawWhenPaused(for: initial) == true)
		// Unchanged repeats must skip
		#expect(coordinator.shouldRedrawWhenPaused(for: initial) == false)
		#expect(coordinator.shouldRedrawWhenPaused(for: initial) == false)

		// Each field change triggers exactly one redraw
		let changedAngle = GazeCompanionRenderer.PausedRenderState(
			revision: 0, angle: 0.4, material: .charcoal, opacity: 0.68)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedAngle) == true)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedAngle) == false)

		let changedMaterial = GazeCompanionRenderer.PausedRenderState(
			revision: 0, angle: 0.4, material: .pearl, opacity: 0.68)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedMaterial) == true)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedMaterial) == false)

		let changedOpacity = GazeCompanionRenderer.PausedRenderState(
			revision: 0, angle: 0.4, material: .pearl, opacity: 1.0)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedOpacity) == true)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedOpacity) == false)

		let changedRevision = GazeCompanionRenderer.PausedRenderState(
			revision: 1, angle: 0.4, material: .pearl, opacity: 1.0)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedRevision) == true)
		#expect(coordinator.shouldRedrawWhenPaused(for: changedRevision) == false)

		// Verify live TransparentFaceView + Coordinator redraw trigger count
		let view = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120), device: MTLCreateSystemDefaultDevice())
		view.delegate = coordinator

		let renderer1 = GazeCompanionRenderer(
			pose: pose,
			running: false,
			revision: 0,
			angle: 0.0,
			material: .charcoal,
			opacity: 0.68,
			failure: { _ in }
		)
		renderer1.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)

		renderer1.applyStateForTesting(to: view, coordinator: coordinator)
		renderer1.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)

		// Running then settling again forces one fresh paused frame
		let runningRenderer = GazeCompanionRenderer(
			pose: pose,
			running: true,
			revision: 0,
			angle: 0.0,
			material: .charcoal,
			opacity: 0.68,
			failure: { _ in }
		)
		runningRenderer.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)

		renderer1.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 2)
		renderer1.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 2)
	}

	@Test func transparentFaceViewPausesWhenDetachedHiddenOrMiniaturizedAndResumesOnExpose() {
		let view = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 160, height: 160), device: MTLCreateSystemDefaultDevice())
		view.wantsContinuousRendering = true
		#expect(view.isPaused == true)

		let window = NSWindow(
			contentRect: CGRect(x: 0, y: 0, width: 160, height: 160),
			styleMask: [.titled, .closable, .miniaturizable],
			backing: .buffered,
			defer: false
		)
		defer {
			window.orderOut(nil)
			window.contentView = nil
		}

		window.contentView = view
		// Before orderFront, window.isVisible == false so continuous rendering must remain paused.
		#expect(window.isVisible == false)
		#expect(view.isPaused == true)

		window.orderFront(nil)
		RunLoop.main.run(until: Date().addingTimeInterval(0.05))
		if window.isVisible && !window.isMiniaturized {
			#expect(view.isPaused == false)
		}

		// Ordering out makes window invisible -> must pause continuous rendering.
		window.orderOut(nil)
		NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
		RunLoop.main.run(until: Date().addingTimeInterval(0.02))
		#expect(view.isPaused == true)

		// Re-exposing window via orderFront + notification must resume continuous rendering.
		window.orderFront(nil)
		NotificationCenter.default.post(name: NSWindow.didExposeNotification, object: window)
		RunLoop.main.run(until: Date().addingTimeInterval(0.02))
		if window.isVisible && !window.isMiniaturized {
			#expect(view.isPaused == false)
		}

		// Confirm observers are registered for all required wake/screen/window lifecycle events.
		let registered = Set(view.observedNotificationNamesForTesting)
		#expect(registered.contains(NSWindow.didChangeOcclusionStateNotification))
		#expect(registered.contains(NSWindow.didChangeScreenNotification))
		#expect(registered.contains(NSWorkspace.screensDidWakeNotification))
		#expect(registered.contains(NSWindow.didDeminiaturizeNotification))
		#expect(registered.contains(NSWindow.didExposeNotification))
	}

	@Test func transparentFaceViewRemovesNotificationObserversOnDismantleAndDeinit() {
		let localCenter = TrackingNotificationCenter()
		let workspaceCenter = TrackingNotificationCenter()

		// 1. dismantleNSView immediately unregisters all observers even if view remains in window.
		do {
			let coordinator = GazeCompanionRenderer.Coordinator()
			let view = TransparentFaceView(
				frame: CGRect(x: 0, y: 0, width: 120, height: 120),
				device: MTLCreateSystemDefaultDevice(),
				localNotificationCenter: localCenter,
				workspaceNotificationCenter: workspaceCenter
			)
			let window = NSWindow(
				contentRect: CGRect(x: 0, y: 0, width: 120, height: 120),
				styleMask: [.borderless],
				backing: .buffered,
				defer: false
			)
			window.contentView = view
			defer { window.contentView = nil }

			#expect(localCenter.activeTokenCount == 5)
			#expect(workspaceCenter.activeTokenCount == 1)
			#expect(view.activeDisplayObserverCountForTesting == 6)

			let restartsBefore = view.restartRenderingCountForTesting
			workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
			#expect(view.restartRenderingCountForTesting == restartsBefore + 1)

			GazeCompanionRenderer.dismantleNSView(view, coordinator: coordinator)

			#expect(localCenter.activeTokenCount == 0)
			#expect(workspaceCenter.activeTokenCount == 0)
			#expect(view.activeDisplayObserverCountForTesting == 0)
			#expect(view.observedNotificationNamesForTesting.isEmpty)

			workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
			localCenter.post(name: NSWindow.didExposeNotification, object: window)
			#expect(view.restartRenderingCountForTesting == restartsBefore + 1)
		}

		// 2. Direct teardown without viewDidMoveToWindow(nil) or dismantleNSView unregisters via deinit.
		weak var weakView: TransparentFaceView?
		autoreleasepool {
			let window = NSWindow(
				contentRect: CGRect(x: 0, y: 0, width: 120, height: 120),
				styleMask: [.borderless],
				backing: .buffered,
				defer: false
			)
			window.isReleasedWhenClosed = false
			let view = TransparentFaceView(
				frame: CGRect(x: 0, y: 0, width: 120, height: 120),
				device: MTLCreateSystemDefaultDevice(),
				localNotificationCenter: localCenter,
				workspaceNotificationCenter: workspaceCenter
			)
			weakView = view
			window.contentView = view

			#expect(localCenter.activeTokenCount == 5)
			#expect(workspaceCenter.activeTokenCount == 1)
			// Window & view drop at end of autoreleasepool without clearing contentView or calling dismantleNSView.
		}
		RunLoop.main.run(until: Date().addingTimeInterval(0.02))

		#expect(weakView == nil)
		#expect(localCenter.activeTokenCount == 0)
		#expect(workspaceCenter.activeTokenCount == 0)
	}

	@Test func bundleImageCacheReusesLoadedImageWithoutReReadingDiskAndTracksDistinctURLs() throws {
		BundleImageCache.clearForTesting()
		defer { BundleImageCache.clearForTesting() }

		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-img-cache-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		func writeTinyPNG(named filename: String, color: NSColor) throws -> URL {
			let rep = try #require(
				NSBitmapImageRep(
					bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
					bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
					colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
				))
			NSGraphicsContext.saveGraphicsState()
			NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
			color.setFill()
			NSRect(x: 0, y: 0, width: 4, height: 4).fill()
			NSGraphicsContext.restoreGraphicsState()
			let data = try #require(rep.representation(using: .png, properties: [:]))
			let url = dir.appendingPathComponent(filename)
			try data.write(to: url)
			return url
		}

		let urlA = try writeTinyPNG(named: "a.png", color: .systemBlue)
		let urlB = try writeTinyPNG(named: "b.png", color: .systemGreen)

		let firstA = try #require(BundleImageCache.image(at: urlA))
		// Removing the file proves the second call hits memory cache rather than disk.
		try FileManager.default.removeItem(at: urlA)
		let secondA = try #require(BundleImageCache.image(at: urlA))
		#expect(firstA === secondA)

		let imageB = try #require(BundleImageCache.image(at: urlB))
		#expect(imageB !== firstA)

		// Verify resource-lookup overload caches both resolved URL and decoded image across disk removal.
		let bundleDir = dir.appendingPathComponent("TestArt.bundle", isDirectory: true)
		let artDir = bundleDir.appendingPathComponent("Contents/Resources/Art", isDirectory: true)
		try FileManager.default.createDirectory(at: artDir, withIntermediateDirectories: true)
		let plist = """
			<?xml version="1.0" encoding="UTF-8"?>
			<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
			<plist version="1.0"><dict>
				<key>CFBundleIdentifier</key><string>com.pearleseed.gaze.test.bundlecache</string>
				<key>CFBundleName</key><string>BundleCacheTest</string>
			</dict></plist>
			"""
		try plist.write(to: bundleDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
		let bundledSource = try writeTinyPNG(named: "bundled-src.png", color: .systemRed)
		let bundledDest = artDir.appendingPathComponent("cached-art.png")
		try FileManager.default.moveItem(at: bundledSource, to: bundledDest)

		let testBundle = try #require(Bundle(url: bundleDir))
		let resourceFirst = try #require(
			BundleImageCache.image(forResource: "cached-art", withExtension: "png", subdirectory: "Art", in: testBundle)
		)
		try FileManager.default.removeItem(at: bundledDest)
		let resourceSecond = try #require(
			BundleImageCache.image(forResource: "cached-art", withExtension: "png", subdirectory: "Art", in: testBundle)
		)
		#expect(resourceFirst === resourceSecond)
		#expect(
			BundleImageCache.image(
				forResource: "nonexistent-\(UUID().uuidString)", withExtension: "png", subdirectory: "Art",
				in: testBundle) == nil)
		#expect(
			BundleImageCache.image(
				forResource: "nonexistent-\(UUID().uuidString)", withExtension: "png", subdirectory: "Art") == nil)
	}

	@Test func tourImageCacheReusesImageAcrossRepeatedResourceLookups() throws {
		TourImageCache.clearForTesting()
		defer { TourImageCache.clearForTesting() }

		let bundleDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-tour-\(UUID().uuidString).bundle", isDirectory: true)
		let artDir = bundleDir.appendingPathComponent("Contents/Resources/Art", isDirectory: true)
		try FileManager.default.createDirectory(at: artDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: bundleDir) }

		let plist = """
			<?xml version="1.0" encoding="UTF-8"?>
			<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
			<plist version="1.0"><dict>
				<key>CFBundleIdentifier</key><string>com.pearleseed.gaze.test.tour</string>
				<key>CFBundleName</key><string>TourTest</string>
			</dict></plist>
			"""
		try plist.write(to: bundleDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

		let project = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let samplePNG = project.appending(path: "Resources/Art/unlock-native-static-blue.png")
		let destPNG = artDir.appendingPathComponent("tour-backdrop.png")
		try FileManager.default.copyItem(at: samplePNG, to: destPNG)

		let bundle = try #require(Bundle(url: bundleDir))
		let first = try #require(TourImageCache.image(named: "Art/tour-backdrop.png", in: bundle))
		try FileManager.default.removeItem(at: destPNG)
		let second = try #require(TourImageCache.image(named: "Art/tour-backdrop.png", in: bundle))
		#expect(first === second)
	}

	@Test func wallpaperBrightnessCachesByURLAndMtimeAndReadsDownsampledLuminance() throws {
		WallpaperBrightness.clearCacheForTesting()
		defer { WallpaperBrightness.clearCacheForTesting() }

		let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
			"gaze-wb-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let url = try writeSolidTestPNG(
			to: dir.appendingPathComponent("wall.png"), width: 800, height: 600, color: .white)
		let fixedMtime = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970)))
		try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: url.path)

		let first = try #require(WallpaperBrightness.luminance(of: url, screenWidth: 1512, notchWidth: 200))
		#expect(first > 0.9)

		// Overwrite with black while preserving the exact mtime to prove memory cache hit without re-reading disk.
		try writeSolidTestPNG(to: url, width: 800, height: 600, color: .black)
		try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: url.path)
		let cachedHit = try #require(WallpaperBrightness.luminance(of: url, screenWidth: 1512, notchWidth: 200))
		#expect(cachedHit == first)
		#expect(cachedHit > 0.9)
		#expect(WallpaperBrightness.cachedLuminance(for: url, screenWidth: 1512, notchWidth: 200) == first)

		// Advancing mtime invalidates the cache entry and reads the new black image.
		try FileManager.default.setAttributes(
			[.modificationDate: fixedMtime.addingTimeInterval(10)], ofItemAtPath: url.path)
		let second = try #require(WallpaperBrightness.luminance(of: url, screenWidth: 1512, notchWidth: 200))
		#expect(second < 0.1)

		// Distinct dimensions produce distinct keys and bounded cache caps at 4 entries.
		for width in [1200, 1400, 1600, 1800, 2000] {
			_ = WallpaperBrightness.luminance(of: url, screenWidth: CGFloat(width), notchWidth: 200)
		}
		#expect(WallpaperBrightness.cacheCountForTesting == 4)
	}

	@Test func glassBackdropCapsCropScaleToMaxScale() throws {
		let huge = try makeTestCGImage(width: 6016, height: 3384)
		let backdrop = try #require(
			GlassBackdrop.make(
				from: huge,
				canvas: CGSize(width: 1504, height: 846),
				rect: CGRect(x: 600, y: 0, width: 200, height: 100),
				maxScale: 2.0
			))
		// Rect padded by 32 pt margin on each side -> 264x164 pt; at maxScale 2.0 <= 528x328 px (not 4x = 1056x656).
		#expect(backdrop.image.width <= 532)
		#expect(backdrop.image.height <= 332)
		#expect(backdrop.scale == 2.0)
	}

	@Test func notchCapsuleControllerSkipsBrightnessSamplingForNormalStyleAndOffloadsMisses() async throws {
		let controller = NotchCapsuleController(usesLockScreenSpace: false)
		let sampleCount = Mutex(0)
		let cacheLookupCount = Mutex(0)
		let ranOffMain = Mutex(false)
		let dummyURL = URL(fileURLWithPath: "/tmp/gaze-normal-skip-test.png")

		controller.syncBrightnessForTesting(
			style: .normal,
			wallpaperURL: dummyURL,
			screenWidth: 1512,
			notchWidth: 200,
			cachedLookup: { _, _, _ in
				cacheLookupCount.withLock { $0 += 1 }
				return 1.0
			},
			sampler: { _, _, _ in
				sampleCount.withLock { $0 += 1 }
				return 1.0
			}
		)
		#expect(cacheLookupCount.withLock { $0 } == 0)
		#expect(sampleCount.withLock { $0 } == 0)
		#expect(controller.lightBehindForTesting == false)

		// Cache miss on .liquidGlass must run sampler off @MainActor and update lightBehind on @MainActor.
		controller.syncBrightnessForTesting(
			style: .liquidGlass,
			wallpaperURL: dummyURL,
			screenWidth: 1512,
			notchWidth: 200,
			cachedLookup: { _, _, _ in
				cacheLookupCount.withLock { $0 += 1 }
				return nil
			},
			sampler: { _, _, _ in
				ranOffMain.withLock { $0 = !Thread.isMainThread }
				sampleCount.withLock { $0 += 1 }
				return 0.9
			}
		)
		let clock = ContinuousClock()
		let deadline = clock.now + .seconds(2)
		while !controller.lightBehindForTesting && clock.now < deadline {
			try await Task.sleep(for: .milliseconds(10))
		}
		#expect(cacheLookupCount.withLock { $0 } == 1)
		#expect(sampleCount.withLock { $0 } == 1)
		#expect(ranOffMain.withLock { $0 } == true)
		#expect(controller.lightBehindForTesting == true)

		// Switching back to .normal immediately resets lightBehind and prevents a slow in-flight sample from overwriting it.
		let slowSemaphore = DispatchSemaphore(value: 0)
		controller.syncBrightnessForTesting(
			style: .semiLiquidGlass,
			wallpaperURL: dummyURL,
			screenWidth: 1512,
			notchWidth: 200,
			cachedLookup: { _, _, _ in nil },
			sampler: { _, _, _ in
				slowSemaphore.wait()
				return 0.95
			}
		)
		controller.syncBrightnessForTesting(
			style: .normal,
			wallpaperURL: dummyURL,
			screenWidth: 1512,
			notchWidth: 200,
			cachedLookup: { _, _, _ in 0.95 },
			sampler: { _, _, _ in 0.95 }
		)
		slowSemaphore.signal()
		try await Task.sleep(for: .milliseconds(50))
		#expect(controller.lightBehindForTesting == false)
	}

	@Test func notchPreviewCanvasGatesBackdropToLiquidGlassAndRunsOffMain() async throws {
		let cgImage = try makeTestCGImage(width: 400, height: 300)
		let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: 400, height: 300))
		let canvas = CGSize(width: 400, height: 252)
		let panel = CGRect(x: 60, y: 0, width: 280, height: 200)

		let normalBackdrop = await NotchPreviewCanvas.resolveBackdrop(
			style: .normal, wallpaper: nsImage, canvas: canvas, panel: panel)
		#expect(normalBackdrop == nil)

		let semiBackdrop = await NotchPreviewCanvas.resolveBackdrop(
			style: .semiLiquidGlass, wallpaper: nsImage, canvas: canvas, panel: panel)
		#expect(semiBackdrop == nil)

		let liquidBackdrop = try #require(
			await NotchPreviewCanvas.resolveBackdrop(
				style: .liquidGlass, wallpaper: nsImage, canvas: canvas, panel: panel))
		#expect(liquidBackdrop.image.width > 0)
	}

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

	private func makeTestCGImage(width: Int, height: Int, color: NSColor = .white) throws -> CGImage {
		let rgb = try #require(color.usingColorSpace(.deviceRGB))
		let colorSpace = CGColorSpaceCreateDeviceRGB()
		let context = try #require(
			CGContext(
				data: nil,
				width: width,
				height: height,
				bitsPerComponent: 8,
				bytesPerRow: width * 4,
				space: colorSpace,
				bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
			))
		context.setFillColor(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: 1)
		context.fill(CGRect(x: 0, y: 0, width: width, height: height))
		return try #require(context.makeImage())
	}

	@discardableResult
	private func writeSolidTestPNG(to url: URL, width: Int, height: Int, color: NSColor) throws -> URL {
		let cgImage = try makeTestCGImage(width: width, height: height, color: color)
		let rep = NSBitmapImageRep(cgImage: cgImage)
		let data = try #require(rep.representation(using: .png, properties: [:]))
		try data.write(to: url)
		return url
	}
}

extension RenderCacheTests {
	@Test @MainActor func transparentFaceViewUpdatesPreferredFPSAndRespectsDesktopVsLockScreenLevel() {
		let desktopWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
			styleMask: [.titled], backing: .buffered, defer: false
		)
		desktopWindow.level = .normal
		#expect(TransparentFaceView.shouldRespectOcclusionState(for: desktopWindow) == true)

		let lockWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
			styleMask: [.borderless], backing: .buffered, defer: false
		)
		lockWindow.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 4)
		#expect(TransparentFaceView.shouldRespectOcclusionState(for: lockWindow) == false)

		let localCenter = TrackingNotificationCenter()
		let workspaceCenter = TrackingNotificationCenter()
		let view = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120),
			device: MTLCreateSystemDefaultDevice(),
			localNotificationCenter: localCenter,
			workspaceNotificationCenter: workspaceCenter
		)
		view.preferredFramesPerSecond = 30
		view.screenMaxFPSForTesting = 120
		desktopWindow.contentView = view
		defer { desktopWindow.contentView = nil }
		#expect(view.preferredFramesPerSecond == 120)

		view.screenMaxFPSForTesting = 60
		localCenter.post(name: NSWindow.didChangeScreenNotification, object: desktopWindow)
		#expect(view.preferredFramesPerSecond == 60)

		view.screenMaxFPSForTesting = 240
		localCenter.post(name: NSWindow.didChangeScreenNotification, object: desktopWindow)
		#expect(view.preferredFramesPerSecond == 120)

		view.screenMaxFPSForTesting = 24
		view.viewDidChangeBackingProperties()
		#expect(view.preferredFramesPerSecond == 60)
	}

	@Test @MainActor func transparentFaceViewOcclusionUpdatesWithoutRestartChurnAndPreservesLockScreenVisibility() {
		let localCenter = TrackingNotificationCenter()
		let workspaceCenter = TrackingNotificationCenter()

		// 1. Desktop window pauses when occluded after occlusion update without calling restartRendering().
		let desktopView = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120),
			device: MTLCreateSystemDefaultDevice(),
			localNotificationCenter: localCenter,
			workspaceNotificationCenter: workspaceCenter
		)
		desktopView.wantsContinuousRendering = true
		desktopView.windowOcclusionStateForTesting = []
		let desktopWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
			styleMask: [.titled, .miniaturizable],
			backing: .buffered,
			defer: false
		)
		desktopWindow.level = .normal
		desktopWindow.contentView = desktopView
		desktopWindow.orderFront(nil)
		RunLoop.main.run(until: Date().addingTimeInterval(0.05))
		defer {
			desktopWindow.orderOut(nil)
			desktopWindow.contentView = nil
		}

		// Before didChangeOcclusionStateNotification fires, empty occlusionState does not falsely pause.
		if desktopWindow.isVisible && !desktopWindow.isMiniaturized && desktopWindow.isOnActiveSpace {
			#expect(desktopView.isPaused == false)
		}

		let restartsBeforeOcclusion = desktopView.restartRenderingCountForTesting
		// Once didChangeOcclusionStateNotification fires, empty occlusionState pauses without restartRendering().
		localCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopView.restartRenderingCountForTesting == restartsBeforeOcclusion)
		#expect(desktopView.isPaused == true)

		// Uncovering the window resumes via updateRenderingState() without restartRendering() churn.
		desktopView.windowOcclusionStateForTesting = [.visible]
		localCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopView.restartRenderingCountForTesting == restartsBeforeOcclusion)
		if desktopWindow.isVisible && !desktopWindow.isMiniaturized && desktopWindow.isOnActiveSpace {
			#expect(desktopView.isPaused == false)
		}

		// Occlude again, then verify miniaturize calls updateRenderingState() without restartRendering() churn.
		desktopView.windowOcclusionStateForTesting = []
		localCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopView.isPaused == true)
		localCenter.post(name: NSWindow.didMiniaturizeNotification, object: desktopWindow)
		#expect(desktopView.restartRenderingCountForTesting == restartsBeforeOcclusion)

		// Expose resets occlusion gate and restarts rendering if visible.
		localCenter.post(name: NSWindow.didExposeNotification, object: desktopWindow)
		#expect(desktopView.restartRenderingCountForTesting == restartsBeforeOcclusion + 1)
		if desktopWindow.isVisible && !desktopWindow.isMiniaturized && desktopWindow.isOnActiveSpace {
			#expect(desktopView.isPaused == false)
		}

		// 2. Lock-screen level window (>= screenSaverWindow) must never pause on occlusion notifications.
		let lockView = TransparentFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120),
			device: MTLCreateSystemDefaultDevice(),
			localNotificationCenter: localCenter,
			workspaceNotificationCenter: workspaceCenter
		)
		lockView.wantsContinuousRendering = true
		lockView.windowOcclusionStateForTesting = []
		let lockWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
			styleMask: [.borderless],
			backing: .buffered,
			defer: false
		)
		lockWindow.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 4)
		lockWindow.contentView = lockView
		lockWindow.orderFront(nil)
		RunLoop.main.run(until: Date().addingTimeInterval(0.05))
		defer {
			lockWindow.orderOut(nil)
			lockWindow.contentView = nil
		}

		localCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: lockWindow)
		if lockWindow.isVisible && !lockWindow.isMiniaturized {
			#expect(lockView.isPaused == false)
		}
	}

	@Test @MainActor func pausedRendererMarksNeedsDisplayWithoutSynchronousDrawCall() {
		final class SpyFaceView: TransparentFaceView {
			var syncDrawCount = 0
			override func draw() {
				syncDrawCount += 1
				super.draw()
			}
		}

		let coordinator = GazeCompanionRenderer.Coordinator()
		let view = SpyFaceView(
			frame: CGRect(x: 0, y: 0, width: 120, height: 120), device: MTLCreateSystemDefaultDevice())
		view.delegate = coordinator

		let window = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
			styleMask: [.titled],
			backing: .buffered,
			defer: false
		)
		window.contentView = view
		window.orderFront(nil)
		defer {
			window.orderOut(nil)
			window.contentView = nil
		}

		view.syncDrawCount = 0
		view.needsDisplay = false
		let renderer = GazeCompanionRenderer(
			pose: { _ in GazeCompanionPose() },
			running: false,
			revision: 1,
			angle: 0.0,
			material: .charcoal,
			opacity: 0.68,
			failure: { _ in }
		)
		renderer.applyStateForTesting(to: view, coordinator: coordinator)
		#expect(coordinator.pausedDrawTriggerCountForTesting == 1)
		#expect(view.needsDisplay == true)
		#expect(view.syncDrawCount == 0)
	}

	@Test @MainActor func gazeFaceMarkAndNotchFaceMarkDefaultAndForwardRunsWhileInactive() {
		let defaultGazeMark = GazeFaceMark(phase: .scanning)
		#expect(defaultGazeMark.runsWhileInactive == true)

		let previewGazeMark = GazeFaceMark(phase: .scanning, active: true, runsWhileInactive: false)
		#expect(previewGazeMark.runsWhileInactive == false)

		let defaultNotchMark = NotchFaceMark(
			phase: .scanning, usesNativeAnimation: false, colour: .blue)
		#expect(defaultNotchMark.runsWhileInactive == true)

		let previewNotchMark = NotchFaceMark(
			phase: .scanning, usesNativeAnimation: false, colour: .blue, active: true, runsWhileInactive: false)
		#expect(previewNotchMark.runsWhileInactive == false)
	}

	@Test @MainActor func windowGlassUsesOpaqueHostWhenNotExtraTranslucent() {
		let host = OpaqueTitlebarHostView(hidesTitle: true)
		let window = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
			styleMask: [.titled],
			backing: .buffered,
			defer: false
		)
		window.isOpaque = false
		window.contentView?.addSubview(host)
		#expect(window.isOpaque == true)
		#expect(window.titlebarAppearsTransparent == true)
		#expect(window.styleMask.contains(.fullSizeContentView) == true)
		#expect(window.titleVisibility == .hidden)
		#expect(window.isMovableByWindowBackground == true)

		// Hosting WindowGlass(extraTranslucent: false) mounts OpaqueTitlebarHostView with zero NSVisualEffectView.
		let opaqueWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
			styleMask: [.titled],
			backing: .buffered,
			defer: false
		)
		opaqueWindow.isOpaque = false
		let opaqueHosting = NSHostingView(rootView: WindowGlass(keepsTitle: true, extraTranslucent: false))
		opaqueHosting.frame = NSRect(x: 0, y: 0, width: 240, height: 180)
		opaqueWindow.contentView = opaqueHosting
		opaqueHosting.layoutSubtreeIfNeeded()
		defer { opaqueWindow.contentView = nil }

		func containsSubview<T: NSView>(ofType _: T.Type, in root: NSView) -> Bool {
			if root is T { return true }
			return root.subviews.contains { containsSubview(ofType: T.self, in: $0) }
		}

		#expect(opaqueWindow.isOpaque == true)
		#expect(opaqueWindow.titlebarAppearsTransparent == true)
		#expect(opaqueWindow.titleVisibility == .visible)
		#expect(containsSubview(ofType: OpaqueTitlebarHostView.self, in: opaqueHosting) == true)
		#expect(containsSubview(ofType: NSVisualEffectView.self, in: opaqueHosting) == false)

		// Hosting WindowGlass(extraTranslucent: true) uses VibrantBackground (NSVisualEffectView) and non-opaque window.
		let glassWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
			styleMask: [.titled],
			backing: .buffered,
			defer: false
		)
		let glassHosting = NSHostingView(rootView: WindowGlass(keepsTitle: true, extraTranslucent: true))
		glassHosting.frame = NSRect(x: 0, y: 0, width: 240, height: 180)
		glassWindow.contentView = glassHosting
		glassHosting.layoutSubtreeIfNeeded()
		defer { glassWindow.contentView = nil }

		#expect(glassWindow.isOpaque == false)
		#expect(containsSubview(ofType: NSVisualEffectView.self, in: glassHosting) == true)
		#expect(containsSubview(ofType: OpaqueTitlebarHostView.self, in: glassHosting) == false)
	}
}
