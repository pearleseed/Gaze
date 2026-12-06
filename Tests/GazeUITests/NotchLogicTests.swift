import AVFoundation
import AppKit
import GazeCore
import GazeDesign
import GazeRecognition
import SwiftUI
import Synchronization
import Testing

@testable import GazeLockScreen

private final class PlayerTrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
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

@Observable
@MainActor
private final class NativeMarkTestHost {
	var phase: NotchCapsuleModel.Phase
	var active: Bool

	init(phase: NotchCapsuleModel.Phase, active: Bool) {
		self.phase = phase
		self.active = active
	}
}

@Suite("Notch Panel Alignment, Companion Motion & Seam Geometry")
@MainActor
struct NotchLogicTests {
	@Test func confirmedUnlockPlaybackCompletes() async throws {
		let project = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let url = project.appending(path: "Resources/Art/unlock-native-success-blue.mp4")
		let playback = NativeUnlockPlayer.Coordinator()
		var didFinish = false
		playback.load(url: url, looping: false) { didFinish = true }
		#expect(!didFinish)

		let clock = ContinuousClock()
		// Allow for decoder startup under concurrent test load. The test verifies the end callback.
		let deadline = clock.now + .seconds(6)
		while !didFinish && clock.now < deadline {
			try await Task.sleep(for: .milliseconds(25))
		}
		#expect(didFinish)
	}

	@Test func nativeUnlockPlayerRespectsInactiveLoadAndTearsDownOnDismantle() {
		let project = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let url = project.appending(path: "Resources/Art/unlock-native-idle-blue.mp4")

		let coordinator = NativeUnlockPlayer.Coordinator()
		let layer = AVPlayerLayer()
		coordinator.layer = layer
		coordinator.load(url: url, looping: true, active: false, onCompletion: nil)

		#expect(coordinator.player != nil)
		#expect(coordinator.player?.rate == 0)
		#expect(coordinator.looper != nil)

		NativeUnlockPlayer.dismantleNSView(NSView(), coordinator: coordinator)
		#expect(coordinator.player == nil)
		#expect(coordinator.looper == nil)
		#expect(layer.player == nil)
		#expect(coordinator.url == nil)
		#expect(coordinator.looping == nil)
	}

	@Test func nativeUnlockAssetsCachesResolvedURLsAcrossRepeatedLookups() throws {
		NativeUnlockAssets.clearCacheForTesting()
		defer { NativeUnlockAssets.clearCacheForTesting() }

		let bundleDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-unlock-assets-\(UUID().uuidString).bundle", isDirectory: true)
		let artDir = bundleDir.appendingPathComponent("Contents/Resources/Art", isDirectory: true)
		try FileManager.default.createDirectory(at: artDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: bundleDir) }

		let plist = """
			<?xml version="1.0" encoding="UTF-8"?>
			<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
			<plist version="1.0"><dict>
				<key>CFBundleIdentifier</key><string>com.pearleseed.gaze.test.unlockassets</string>
				<key>CFBundleName</key><string>UnlockAssetsTest</string>
			</dict></plist>
			"""
		try plist.write(to: bundleDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

		for filename in [
			"unlock-native-success-blue.mp4",
			"unlock-native-static-blue.png",
			"unlock-native-static-green.png",
		] {
			try Data([0x00]).write(to: artDir.appendingPathComponent(filename))
		}

		let bundle = try #require(Bundle(url: bundleDir))
		let first = try #require(NativeUnlockAssets.Clip.success.url(colour: .blue, bundle: bundle))
		let blueStill = try #require(NativeUnlockAssets.stillURL(colour: .blue, bundle: bundle))
		let greenStill = try #require(NativeUnlockAssets.stillURL(colour: .green, bundle: bundle))
		#expect(blueStill != greenStill)
		#expect(NativeUnlockAssets.Clip.success.stillURL(colour: .blue, bundle: bundle) == blueStill)

		// Remove the files from disk to prove subsequent lookups hit the static cache rather than Bundle disk stats.
		try FileManager.default.removeItem(at: artDir)

		let second = try #require(NativeUnlockAssets.Clip.success.url(colour: .blue, bundle: bundle))
		let blueStillCached = try #require(NativeUnlockAssets.stillURL(colour: .blue, bundle: bundle))
		let greenStillCached = try #require(NativeUnlockAssets.stillURL(colour: .green, bundle: bundle))
		#expect(first == second)
		#expect(blueStillCached == blueStill)
		#expect(greenStillCached == greenStill)
	}

	@Test @MainActor func nativeUnlockPlayerPausesOnDesktopOcclusionPreservesLockScreenAndRemovesObserver() {
		let project = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let url = project.appending(path: "Resources/Art/unlock-native-idle-blue.mp4")

		let center = PlayerTrackingNotificationCenter()

		// 1. Desktop window pauses when occluded, respects active flag, resumes when visible, and tears down cleanly.
		let desktopCoordinator = NativeUnlockPlayer.Coordinator(notificationCenter: center)
		let desktopView = PlayerHostingView()
		desktopView.coordinator = desktopCoordinator
		desktopCoordinator.load(url: url, looping: true, active: true, onCompletion: nil)

		let desktopWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
			styleMask: [.titled],
			backing: .buffered,
			defer: false
		)
		desktopWindow.level = .normal
		desktopWindow.contentView = desktopView
		defer { desktopWindow.contentView = nil }

		#expect(desktopCoordinator.hasOcclusionObserverForTesting == true)
		#expect(center.activeTokenCount == 1)

		// Occluded desktop window pauses playback.
		desktopCoordinator.windowOcclusionStateForTesting = []
		center.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopCoordinator.player?.rate == 0)

		// Toggling active while occluded must not resume playback.
		desktopCoordinator.setActive(false)
		desktopCoordinator.setActive(true)
		#expect(desktopCoordinator.player?.rate == 0)

		// Reloading a clip while occluded preserves the occlusion observer and keeps the new player paused.
		desktopCoordinator.load(url: url, looping: false, active: true, onCompletion: nil)
		#expect(desktopCoordinator.hasOcclusionObserverForTesting == true)
		#expect(desktopCoordinator.player?.rate == 0)

		// Becoming visible resumes playback when active == true.
		desktopCoordinator.windowOcclusionStateForTesting = [.visible]
		center.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect((desktopCoordinator.player?.rate ?? 0) > 0)

		// Becoming inactive pauses even when visible, and visible occlusion notifications keep it paused.
		desktopCoordinator.setActive(false)
		#expect(desktopCoordinator.player?.rate == 0)
		center.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopCoordinator.player?.rate == 0)

		desktopCoordinator.setActive(true)
		#expect((desktopCoordinator.player?.rate ?? 0) > 0)

		// Detaching from an occluded desktop window keeps playback paused instead of calling play().
		desktopCoordinator.windowOcclusionStateForTesting = []
		center.post(name: NSWindow.didChangeOcclusionStateNotification, object: desktopWindow)
		#expect(desktopCoordinator.player?.rate == 0)
		desktopWindow.contentView = nil
		#expect(desktopCoordinator.hasOcclusionObserverForTesting == false)
		#expect(desktopCoordinator.player?.rate == 0)

		NativeUnlockPlayer.dismantleNSView(desktopView, coordinator: desktopCoordinator)
		#expect(desktopCoordinator.hasOcclusionObserverForTesting == false)
		#expect(center.activeTokenCount == 0)
		#expect(desktopCoordinator.player == nil)

		// 1b. Coordinator deallocation without viewDidMoveToWindow(nil) or dismantleNSView removes the observer via isolated deinit.
		weak var weakCoordinator: NativeUnlockPlayer.Coordinator?
		autoreleasepool {
			let tempWindow = NSWindow(
				contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
				styleMask: [.titled],
				backing: .buffered,
				defer: false
			)
			tempWindow.isReleasedWhenClosed = false
			tempWindow.level = .normal
			let tempView = PlayerHostingView()
			let tempCoordinator = NativeUnlockPlayer.Coordinator(notificationCenter: center)
			weakCoordinator = tempCoordinator
			tempView.coordinator = tempCoordinator
			tempCoordinator.load(url: url, looping: true, active: true, onCompletion: nil)
			tempWindow.contentView = tempView
			#expect(center.activeTokenCount == 1)
		}
		RunLoop.main.run(until: Date().addingTimeInterval(0.02))
		#expect(weakCoordinator == nil)
		#expect(center.activeTokenCount == 0)

		// 2. Lock-screen window (>= screenSaverWindow) never attaches occlusion pause or pauses on occlusion.
		let lockCoordinator = NativeUnlockPlayer.Coordinator(notificationCenter: center)
		let lockView = PlayerHostingView()
		lockView.coordinator = lockCoordinator
		lockCoordinator.load(url: url, looping: true, active: true, onCompletion: nil)

		let lockWindow = NSWindow(
			contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
			styleMask: [.borderless],
			backing: .buffered,
			defer: false
		)
		lockWindow.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 4)
		lockWindow.contentView = lockView
		defer { lockWindow.contentView = nil }

		#expect(lockCoordinator.hasOcclusionObserverForTesting == false)
		#expect(center.activeTokenCount == 0)

		lockCoordinator.windowOcclusionStateForTesting = []
		center.post(name: NSWindow.didChangeOcclusionStateNotification, object: lockWindow)
		#expect((lockCoordinator.player?.rate ?? 0) > 0)

		NativeUnlockPlayer.dismantleNSView(lockView, coordinator: lockCoordinator)
		#expect(center.activeTokenCount == 0)
	}

	@Test func hoverZoneCoversTheNotchAndItsTopEdge() {
		let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
		let zone = NotchMetrics.hoverZone(screenFrame: screen, cutoutWidth: 185, notchHeight: 38)
		#expect(zone.maxY == screen.maxY)
		#expect(abs(zone.midX - screen.midX) < 0.001)
		#expect(zone.width >= 185 * 1.56)
		#expect(zone.height > 38)
		// The pointer pressed against the top edge, right under the camera.
		#expect(NotchMetrics.zone(zone, includes: CGPoint(x: screen.midX, y: screen.maxY)))
		#expect(NotchMetrics.zone(zone, includes: CGPoint(x: screen.midX + 140, y: screen.maxY - 30)))
		#expect(!NotchMetrics.zone(zone, includes: CGPoint(x: 40, y: screen.maxY)))
		#expect(!NotchMetrics.zone(zone, includes: CGPoint(x: screen.midX, y: screen.midY)))

		// No notch: the same band still sits at the top centre, on any screen origin.
		let external = CGRect(x: -1920, y: 200, width: 1920, height: 1080)
		let plain = NotchMetrics.hoverZone(screenFrame: external, cutoutWidth: nil, notchHeight: 0)
		#expect(plain.maxY == external.maxY)
		#expect(abs(plain.midX - external.midX) < 0.001)
		#expect(plain.height >= 24)
	}

	@Test func panelAlignmentOutwardPixelRounding() {
		let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
		let actual = NotchMetrics.panelFrame(
			size: CGSize(width: 179 * 1.56, height: 98 - 0.001003440366972086),
			screenFrame: screen,
			scale: 2
		)
		#expect(actual == CGRect(x: 595, y: 858, width: 280, height: 98))

		var cases = 0
		for scale: CGFloat in [1, 2] {
			for candidateScreen in [
				screen,
				CGRect(x: -1920, y: -200, width: 1920, height: 1080),
				CGRect(x: 1470, y: 140, width: 1512.5, height: 982),
			] {
				for width: CGFloat in [179, 239.24, 279.24, 319.24] {
					for height: CGFloat in [32, 77.999, 98, 128.25, 256.4] {
						let desired = CGSize(width: width, height: height)
						let aligned = NotchMetrics.panelFrame(size: desired, screenFrame: candidateScreen, scale: scale)
						#expect(aligned.width >= width && aligned.height >= height)
						#expect((aligned.width - width) * scale < 2.000001)
						#expect((aligned.height - height) * scale < 1.000001)
						#expect(aligned.maxY == candidateScreen.maxY)
						#expect(abs(aligned.midX - candidateScreen.midX) * scale <= 0.5)
						for edge in [
							(aligned.minX - candidateScreen.minX) * scale,
							(aligned.maxX - candidateScreen.minX) * scale,
							aligned.height * scale,
						] {
							#expect(abs(edge - edge.rounded()) < 0.000001)
						}
						cases += 1
					}
				}
			}
		}
		#expect(cases == 2 * 3 * 4 * 5)
	}

	@Test func companionMotionMappingsContinuityAndPlaybackRetargeting() {
		let actions: [(NotchCapsuleModel.Phase, GazeFaceMotion)] = [
			(
				.challenge(
					prompt: "Turn your head left", symbol: "arrowshape.left.fill", hintX: -1, hintY: 0, pulses: false),
				.turnLeft
			),
			(
				.challenge(
					prompt: "Turn your head right", symbol: "arrowshape.right.fill", hintX: 1, hintY: 0, pulses: false),
				.turnRight
			),
			(
				.challenge(prompt: "Nod your head", symbol: "arrowshape.down.fill", hintX: 0, hintY: 1, pulses: false),
				.nod
			),
			(.challenge(prompt: "Blink", symbol: "eye.fill", hintX: 0, hintY: 0, pulses: true), .blink),
			(.challenge(prompt: "Open your mouth", symbol: "mouth.fill", hintX: 0, hintY: 0, pulses: true), .openMouth),
		]

		for (phase, expected) in actions {
			#expect(GazeFaceMotion(phase: phase) == expected)
		}
		#expect(
			GazeFaceMotion(
				phase: .challenge(
					prompt: "Look at the camera", symbol: "camera.fill", hintX: 0, hintY: 0, pulses: false)
			) == .resting
		)
		#expect(GazeFaceMotion(phase: .success) == .accepted)
		#expect(GazeFaceMotion(phase: .spoofRejected) == .rejected)

		for frame in 0...336 {
			let time = Double(frame) / 120
			let left = GazeFaceMotion.turnLeft.pose(at: time)
			let right = GazeFaceMotion.turnRight.pose(at: time)
			#expect(left.turn <= 0 && right.turn >= 0)
			#expect(abs(left.turn + right.turn) < 0.000001)
			for (_, motion) in actions {
				let current = motion.pose(at: time)
				let next = motion.pose(at: time + 1 / 120.0)
				#expect(abs(current.turn - next.turn) < 0.04)
				#expect(abs(current.nod - next.nod) < 0.04)
				#expect(abs(current.eyesOpen - next.eyesOpen) < 0.12)
				#expect(abs(current.mouthOpen - next.mouthOpen) < 0.04)
			}
		}

		for motion in [GazeFaceMotion.turnLeft, .turnRight] {
			let radians = abs(motion.pose(at: 1.2).turn) * 0.489
			#expect(radians > 0.30 && radians < 0.38)
		}
		#expect(GazeFaceMotion.blink.pose(at: 0.95).eyesOpen < 0.1)
		#expect(GazeFaceMotion.openMouth.pose(at: 1.2).mouthOpen == 1)
		#expect(GazeFaceMotion.nod.pose(at: 2.79).nod == 0)

		// Accepted / rejected settle and resting / scanning loop smoothly.
		#expect(GazeFaceMotion.accepted.pose(at: 0.18).nod > 0.4)
		#expect(GazeFaceMotion.accepted.pose(at: 0.45) == GazeFaceMotion.accepted.stillPose)
		#expect(GazeFaceMotion.rejected.pose(at: 0.15).turn > 0)
		#expect(GazeFaceMotion.rejected.pose(at: 0.28).turn < 0)
		for time in [0.9, 2.8, 10.0, 100.0] {
			#expect(GazeFaceMotion.accepted.pose(at: time) == GazeFaceMotion.accepted.stillPose)
			#expect(GazeFaceMotion.rejected.pose(at: time) == GazeFaceMotion.rejected.stillPose)
		}

		for motion in [GazeFaceMotion.resting, .scanning] {
			for frame in 0...960 {
				let idle = motion.pose(at: Double(frame) / 120)
				#expect(
					idle.eyesOpen == 1 && abs(idle.turn) <= 0.18 && idle.gaze == 0 && idle.nod == 0 && idle.breath == 0)
			}
			#expect(motion.pose(at: 1.7).turn > 0)
			#expect(motion.pose(at: 5.7).turn < 0)
			#expect(motion.pose(at: 8) == motion.pose(at: 0))
			#expect(motion.stillPose == GazeFacePose())
		}

		var playback = GazeFacePlayback(motion: .turnRight, at: 0)
		for (time, motion) in [
			(1.2, GazeFaceMotion.accepted),
			(1.23, .rejected),
			(1.27, .turnLeft),
			(1.32, .scanning),
		] {
			let before = playback.pose(at: time)
			playback.retarget(to: motion, at: time)
			#expect(playback.pose(at: time) == before)
			let settledTime = time + 0.2
			#expect(playback.pose(at: settledTime) == motion.pose(at: settledTime - time))
		}

		for motion in [GazeFaceMotion.accepted, .rejected, .scanning] {
			for frame in 0..<1200 {
				let time = Double(frame) / 120
				let current = motion.pose(at: time)
				let next = motion.pose(at: time + 1 / 120.0)
				#expect(abs(current.turn - next.turn) < 0.08)
				#expect(abs(current.nod - next.nod) < 0.08)
				#expect(abs(current.expression - next.expression) < 0.14)
				#expect(abs(current.eyesOpen - next.eyesOpen) < 0.14)
			}
		}
	}

	@Test func notchPanelShapeSeamContainsFlareJoinPoints() {
		var samples = 0
		for width: CGFloat in [200, 281.5, 346] {
			for height: CGFloat in [35, 64.5, 128] {
				for radius: CGFloat in [0, 4.25, 17] {
					let rect = CGRect(x: 3.25, y: 2.5, width: width, height: height)
					let path = NotchPanelShape(topRadius: radius, bottomRadius: 26).path(in: rect)
					for inset: CGFloat in [0.1, 0.5, 0.9, 1.5] {
						for offset: CGFloat in [0.1, 0.5, 1, 2, 4] {
							for edge in [rect.minX + radius + inset, rect.maxX - radius - inset] {
								#expect(path.contains(CGPoint(x: edge, y: rect.minY + offset)))
								samples += 1
							}
						}
					}
				}
			}
		}
		#expect(samples == 3 * 3 * 3 * 4 * 5 * 2)
	}

	@Test func connectedPanelAnimationMatchesGlanceScaleAndFitsCaptions() {
		#expect(ConnectedMetrics.dropHeight == ConnectedMetrics.baseDropHeight + ConnectedMetrics.challengeRoom)
		let notchInset: CGFloat = 32
		let defaultHeight = notchInset + ConnectedMetrics.dropHeight
		#expect(defaultHeight == 200)

		let model = NotchCapsuleModel()
		model.shape = .attached
		model.glyphPlacement = .centred
		model.phase = .scanning
		model.isExpanded = true

		let capsule = NotchCapsule(
			model: model, width: 278, height: defaultHeight,
			notchInset: notchInset, cutoutWidth: 180, hasNotch: true)
		let nativeVideoSide = capsule.glyphSide * 1.30
		#expect(nativeVideoSide >= 140 && nativeVideoSide <= 148)
		#expect(capsule.glyphTop > notchInset + 8)
		#expect(capsule.glyphTop + capsule.glyphSide + 30 < defaultHeight)

		let compact = NotchCapsule(
			model: model, width: 238, height: defaultHeight - 20,
			notchInset: notchInset, cutoutWidth: 180, hasNotch: true)
		#expect(compact.glyphTop > notchInset + 6)
		#expect(compact.glyphTop + compact.glyphSide + 30 < defaultHeight - 20)
	}

	@Test @MainActor func notchHoverZoneCacheReusesComputedRectsUntilScreenChangeNotification() {
		var screenQueries = 0
		let center = NotificationCenter()
		let cache = NotchHoverZoneCache(notificationCenter: center) {
			screenQueries += 1
			return [CGRect(x: 500, y: 800, width: 280, height: 40)]
		}
		defer { cache.stop() }

		#expect(cache.contains(CGPoint(x: 600, y: 820)) == true)
		// Inclusive on top/right edges just like NotchMetrics.zone(_:includes:)
		#expect(cache.contains(CGPoint(x: 780, y: 840)) == true)
		#expect(cache.contains(CGPoint(x: 100, y: 100)) == false)
		#expect(screenQueries == 1)

		center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
		#expect(cache.contains(CGPoint(x: 600, y: 820)) == true)
		#expect(screenQueries == 2)

		// After stop(), observer is removed so screen-change notifications no longer invalidate.
		cache.stop()
		_ = cache.contains(CGPoint(x: 600, y: 820))
		#expect(screenQueries == 3)
		center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
		_ = cache.contains(CGPoint(x: 600, y: 820))
		#expect(screenQueries == 3)
	}

	@Test func lookTargetOverlayUsesCompact64PtWindowCenteredWhenWaitingAndTrackingPursuitPath() {
		let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
		let waiting = LookTargetOverlay.windowFrame(on: screen, elapsed: 0, seed: 42, isWaiting: true)
		#expect(waiting.width == 64 && waiting.height == 64)
		#expect(abs(waiting.midX - screen.midX) < 0.5)
		#expect(abs(waiting.midY - screen.midY) < 0.5)

		// Halfway through a pass (peak excursion) stays inside the 56 pt edge inset and stays 64x64.
		let moving = LookTargetOverlay.windowFrame(
			on: screen,
			elapsed: LivenessChallenge.lookPeriod / 2,
			seed: 42,
			isWaiting: false
		)
		#expect(moving.width == 64 && moving.height == 64)
		#expect(moving.minX >= screen.minX + 30 && moving.maxX <= screen.maxX - 30)
		#expect(moving.minY >= screen.minY + 30 && moving.maxY <= screen.maxY - 30)
	}

	@Test func lookTargetOverlayMatchesAppKitYUpSignParityAndNonZeroScreenOrigins() {
		let screens = [
			NSRect(x: 0, y: 0, width: 1512, height: 982),
			NSRect(x: -1920, y: 200, width: 1920, height: 1080),
			NSRect(x: 1512, y: -300, width: 2560, height: 1440),
		]
		var sawPositiveSin = false
		var sawNegativeSin = false

		for screen in screens {
			let waiting = LookTargetOverlay.windowFrame(on: screen, elapsed: 0, seed: 7, isWaiting: true)
			#expect(waiting.width == LookTargetOverlay.windowSide && waiting.height == LookTargetOverlay.windowSide)
			#expect(abs(waiting.midX - screen.midX) < 0.001)
			#expect(abs(waiting.midY - screen.midY) < 0.001)

			let reachX = max(0, screen.width / 2 - 56 - 22)
			let reachY = max(0, screen.height / 2 - 56 - 22)

			for seed: UInt64 in 0..<20 {
				for cycle in 0..<3 {
					let elapsed = Double(cycle) * LivenessChallenge.lookPeriod + LivenessChallenge.lookPeriod / 2
					let frame = LookTargetOverlay.windowFrame(
						on: screen, elapsed: elapsed, seed: seed, isWaiting: false)
					let position = LivenessChallenge.lookTargetPosition(elapsed: elapsed)
					let angle = LivenessChallenge.lookAngle(cycle: cycle, seed: seed)
					let dx = frame.midX - screen.midX
					let dy = frame.midY - screen.midY

					#expect(frame.width == LookTargetOverlay.windowSide)
					#expect(frame.height == LookTargetOverlay.windowSide)
					#expect(abs(dx - cos(angle) * reachX * position) < 0.001)
					#expect(abs(dy - sin(angle) * reachY * position) < 0.001)

					let verticalTerm = sin(angle) * position
					if abs(verticalTerm) > 1e-6 {
						// AppKit y-up (positive dy = up) matches SwiftUI .offset(y: -sin(angle) * ...).
						#expect(dy * verticalTerm > 0)
						if verticalTerm > 0 { sawPositiveSin = true }
						if verticalTerm < 0 { sawNegativeSin = true }
					}
				}
			}
		}

		#expect(sawPositiveSin && sawNegativeSin)
	}

	@Test @MainActor func lookTargetOverlayStaysCenteredDuringIdleLeadInAndInvalidatesTimerOnHide() async throws {
		let savedOrigin = LivenessChallenge.lookOrigin
		let savedSeed = LivenessChallenge.lookSeed
		let savedWaiting = LivenessChallenge.lookOverlayWaiting
		let savedLeadInUntil = LivenessChallenge.lookLeadInUntil
		defer {
			LivenessChallenge.lookOrigin = savedOrigin
			LivenessChallenge.lookSeed = savedSeed
			LivenessChallenge.lookOverlayWaiting = savedWaiting
			LivenessChallenge.lookLeadInUntil = savedLeadInUntil
		}

		let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
		let overlay = LookTargetOverlay(usesLockScreenSpace: false)
		defer { overlay.hide() }

		overlay.show(side: .trailing, screenFrame: screen)
		#expect(overlay.isShowing)
		#expect(overlay.hasActiveTimerForTesting)
		#expect(LivenessChallenge.lookOrigin == nil)

		let window = try #require(overlay.currentWindowForTesting)
		#expect(window.frame.size == NSSize(width: 64, height: 64))
		#expect(abs(window.frame.midX - screen.midX) < 0.5)
		#expect(abs(window.frame.midY - screen.midY) < 0.5)

		let centeredOrigin = window.frame.origin
		overlay.stepForTesting(at: ProcessInfo.processInfo.systemUptime + 0.4)
		overlay.stepForTesting(at: ProcessInfo.processInfo.systemUptime + 2.0)
		#expect(overlay.windowMoveCountForTesting == 0)
		#expect(window.frame.origin == centeredOrigin)
		#expect(overlay.currentProgressForTesting == 0)

		let origin = ProcessInfo.processInfo.systemUptime
		LivenessChallenge.lookOrigin = origin
		LivenessChallenge.lookSeed = 42
		let peakTime = origin + LivenessChallenge.lookPeriod / 2
		overlay.stepForTesting(at: peakTime)

		let expectedFrame = LookTargetOverlay.windowFrame(
			on: screen,
			elapsed: LivenessChallenge.lookPeriod / 2,
			seed: 42,
			isWaiting: false
		)
		#expect(overlay.windowMoveCountForTesting == 1)
		#expect(window.frame.size == NSSize(width: 64, height: 64))
		#expect(abs(window.frame.origin.x - expectedFrame.origin.x) <= 1.0)
		#expect(abs(window.frame.origin.y - expectedFrame.origin.y) <= 1.0)
		#expect(overlay.currentProgressForTesting > 0.4 && overlay.currentProgressForTesting < 0.6)

		// Repeated step at the same stationary position skips redundant setFrameOrigin calls.
		overlay.stepForTesting(at: peakTime)
		#expect(overlay.windowMoveCountForTesting == 1)

		overlay.hide()
		#expect(!overlay.isShowing)
		#expect(!overlay.hasActiveTimerForTesting)
		#expect(LivenessChallenge.lookOrigin == nil)

		func pumpMainRunLoop() {
			RunLoop.main.run(until: Date().addingTimeInterval(0.02))
		}
		let clock = ContinuousClock()
		let deadline = clock.now + .seconds(5)
		while overlay.currentWindowForTesting != nil && clock.now < deadline {
			pumpMainRunLoop()
			if overlay.currentWindowForTesting != nil {
				try await Task.sleep(for: .milliseconds(20))
			}
		}
		#expect(overlay.currentWindowForTesting == nil)
		#expect(!overlay.hasActiveTimerForTesting)
	}

	@Test func nativeMovementMarkPausesTimelineWhenSettledOrInactive() {
		#expect(NativeMovementMark.shouldRunTimeline(canAnimate: false, isSettled: false) == false)
		#expect(NativeMovementMark.shouldRunTimeline(canAnimate: true, isSettled: true) == false)
		#expect(NativeMovementMark.shouldRunTimeline(canAnimate: true, isSettled: false) == true)
	}

	@Test func nativeMovementMarkSettlesNonLoopingPosesAndNeverFreezesLoopingMotions() throws {
		// Looping motions (scanning, resting idle glance, and challenge demos) never settle.
		let looping: [(GazeFaceMotion, CGFloat?)] = [
			(.scanning, nil),
			(.resting, nil),
			(.turnLeft, nil),
			(.turnRight, nil),
			(.nod, nil),
			(.blink, nil),
			(.openMouth, nil),
		]
		for (motion, look) in looping {
			#expect(NativeMovementMark.settleDuration(for: motion, look: look) == nil)
			let playback = GazeCompanionPlayback(motion: motion, at: 10, presentation: .notch)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: look, at: 10) == false)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: look, at: 1_000) == false)
			#expect(NativeMovementMark.remainingSettleDelay(for: playback, look: look, at: 10) == nil)
		}

		// Non-looping motions settle after their duration / blend completes, and retargeting wakes immediately.
		let settling: [(GazeFaceMotion, CGFloat?, Double)] = [
			(.accepted, nil, 0.44),
			(.rejected, nil, 0.80),
			(.returnToCenter, nil, 0.24),
			(.resting, 1, 2.55),
			(.resting, -1, 2.55),
		]
		for (motion, look, duration) in settling {
			#expect(NativeMovementMark.settleDuration(for: motion, look: look) == duration)
			var playback = GazeCompanionPlayback(motion: motion, at: 10, presentation: .notch)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: look, at: 10) == false)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: look, at: 10 + duration - 0.01) == false)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: look, at: 10 + duration) == true)
			let startDelay = try #require(NativeMovementMark.remainingSettleDelay(for: playback, look: look, at: 10))
			#expect(abs(startDelay - (duration + 0.04)) < 0.0001)
			#expect(NativeMovementMark.remainingSettleDelay(for: playback, look: look, at: 10 + duration) == 0)

			// Retargeting to a looping motion wakes playback immediately.
			playback.retarget(to: .turnLeft, at: 20)
			#expect(NativeMovementMark.isPlaybackSettled(playback, look: nil, at: 20) == false)
			#expect(NativeMovementMark.remainingSettleDelay(for: playback, look: nil, at: 20) == nil)
		}
	}

	@Test @MainActor func nativeMovementMarkResetsStartAndSettlesLiveOnWakeAndResume() async throws {
		struct HostedMark: View {
			let host: NativeMarkTestHost
			let onState: @MainActor @Sendable (NativeMovementMark.TimelineState) -> Void

			var body: some View {
				NativeMovementMark(phase: host.phase, colour: .blue, active: host.active)
					.frame(width: 64, height: 64)
					.environment(\.nativeMovementMarkObserverForTesting, onState)
			}
		}

		let returnToCenter = NotchCapsuleModel.Phase.challenge(
			prompt: "Hold still", symbol: "viewfinder", hintX: 0, hintY: 0, pulses: false)
		let host = NativeMarkTestHost(phase: returnToCenter, active: false)
		var states: [NativeMovementMark.TimelineState] = []

		let hostingView = NSHostingView(
			rootView: HostedMark(host: host) { state in
				states.append(state)
			})
		hostingView.frame = NSRect(x: 0, y: 0, width: 64, height: 64)
		let window = NSWindow(
			contentRect: hostingView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = hostingView
		defer { window.contentView = nil }

		func pumpUntil(timeout: TimeInterval = 2.0, condition: () -> Bool) async {
			let deadline = Date.timeIntervalSinceReferenceDate + timeout
			while !condition() && Date.timeIntervalSinceReferenceDate < deadline {
				hostingView.layoutSubtreeIfNeeded()
				try? await Task.sleep(for: .milliseconds(15))
			}
			hostingView.layoutSubtreeIfNeeded()
		}

		// Wait longer than `.returnToCenter` duration (0.24s) while inactive: must stay paused & unsettled.
		await pumpUntil(timeout: 0.35) { false }
		let inactiveState = try #require(states.last)
		#expect(inactiveState.running == false)
		#expect(inactiveState.isSettled == false)
		#expect(inactiveState.startedAt == nil)

		// Wake (`canAnimate` false -> true): must reset `startedAt` and NOT immediately settle.
		let wakeTime = Date.timeIntervalSinceReferenceDate
		host.active = true
		await pumpUntil(timeout: 1.0) { states.last?.startedAt != nil }
		let wokeState = try #require(states.last)
		let wokeStartedAt = try #require(wokeState.startedAt)
		#expect(wokeStartedAt >= wakeTime - 0.05)
		#expect(wokeState.running == true)
		#expect(wokeState.isSettled == false)

		// Live settlement completes after ~0.28s.
		await pumpUntil(timeout: 1.5) { states.last?.isSettled == true }
		let settledState = try #require(states.last)
		#expect(settledState.isSettled == true)
		#expect(settledState.running == false)
		#expect(settledState.motion == .returnToCenter)

		// Transitioning out of a settled phase to a looping motion wakes immediately.
		host.phase = .scanning
		await pumpUntil(timeout: 1.0) {
			states.last?.motion == .scanning && states.last?.running == true
		}
		let scanningState = try #require(states.last)
		#expect(scanningState.isSettled == false)
		#expect(scanningState.running == true)

		// Pausing mid-motion (`active` true -> false -> true) resets `startedAt` on resume.
		host.phase = .notRecognised
		await pumpUntil(timeout: 1.0) {
			states.last?.motion == .rejected && states.last?.startedAt != nil
		}
		await pumpUntil(timeout: 0.20) { false }
		host.active = false
		await pumpUntil(timeout: 1.0) {
			states.last?.running == false && states.last?.startedAt == nil
		}
		// Stay paused longer than `.rejected` duration (0.80s) so a stale clock would immediately settle.
		await pumpUntil(timeout: 0.70) { false }

		let resumeTime = Date.timeIntervalSinceReferenceDate
		host.active = true
		await pumpUntil(timeout: 1.0) {
			states.last?.running == true && (states.last?.startedAt ?? 0) >= resumeTime - 0.05
		}
		let resumedState = try #require(states.last)
		#expect(resumedState.isSettled == false)
		#expect(resumedState.running == true)

		// Must remain running well past a stale-clock deadline, then settle after full duration.
		await pumpUntil(timeout: 0.20) { false }
		#expect(states.last?.isSettled == false)
		#expect(states.last?.running == true)

		await pumpUntil(timeout: 1.5) { states.last?.isSettled == true }
		#expect(states.last?.isSettled == true)
		#expect(states.last?.running == false)
	}

	@Test @MainActor func notchAttachedBackgroundViewPreservesStructuralIdentityAcrossBarIsTheDrop() throws {
		#expect(NotchAttachedBackgroundView.dropMaskMode(shape: .island, barIsTheDrop: false) == .omitted)
		#expect(NotchAttachedBackgroundView.dropMaskMode(shape: .island, barIsTheDrop: true) == .omitted)
		#expect(NotchAttachedBackgroundView.dropMaskMode(shape: .attached, barIsTheDrop: false) == .solid)
		#expect(NotchAttachedBackgroundView.dropMaskMode(shape: .attached, barIsTheDrop: true) == .fade)

		func activeNodeTypes(in value: Any) -> [String] {
			let mirror = Mirror(reflecting: value)
			let typeName = String(describing: type(of: value))
			var result = [typeName]
			if mirror.displayStyle == .enum {
				for child in mirror.children {
					result.append(contentsOf: activeNodeTypes(in: child.value))
				}
				return result
			}
			for child in mirror.children {
				if child.label == "content" || child.label == "storage" {
					result.append(contentsOf: activeNodeTypes(in: child.value))
				}
			}
			return result
		}

		struct ProbeContainer: View {
			let model: NotchCapsuleModel
			let barIsTheDrop: Bool
			@Namespace var panelGlass

			var activeTypes: [String] {
				let view = NotchAttachedBackgroundView(
					model: model,
					shape: NotchPanelShape(topRadius: 17, bottomRadius: 36),
					width: 280,
					height: barIsTheDrop ? 200 : 33,
					barIsTheDrop: barIsTheDrop,
					panelGlass: panelGlass)
				return activeNodeTypes(in: view.body)
			}

			var body: some View { EmptyView() }
		}

		for style in [Preferences.NotchStyle.semiLiquidGlass, .liquidGlass] {
			let attachedModel = NotchCapsuleModel()
			attachedModel.shape = .attached
			attachedModel.style = style
			let restingTypes = ProbeContainer(model: attachedModel, barIsTheDrop: false).activeTypes
			let dropTypes = ProbeContainer(model: attachedModel, barIsTheDrop: true).activeTypes
			#expect(restingTypes == dropTypes)
			#expect(restingTypes.contains { $0.hasSuffix("_MaskAlignmentEffect<LinearGradient>>") })
			#expect(dropTypes.contains { $0.hasSuffix("_MaskAlignmentEffect<LinearGradient>>") })

			let islandModel = NotchCapsuleModel()
			islandModel.shape = .island
			islandModel.style = style
			let islandTypes = ProbeContainer(model: islandModel, barIsTheDrop: false).activeTypes
			#expect(!islandTypes.contains { $0.hasSuffix("_MaskAlignmentEffect<LinearGradient>>") })
		}
	}

	@Test @MainActor func notchCapsuleModelCompletionAssignmentDoesNotTriggerObservation() {
		let model = NotchCapsuleModel()
		let invalidated = Mutex(false)
		withObservationTracking {
			_ = model.unlockAnimationCompletion
		} onChange: {
			invalidated.withLock { $0 = true }
		}
		model.unlockAnimationCompletion = (UUID(), {})
		model.unlockAnimationCompletion = nil
		#expect(invalidated.withLock { $0 } == false)
	}

	@Test @MainActor func notchCapsuleIsolatesSurfaceAndOverlayObservationAndRendersAllModes() throws {
		let model = NotchCapsuleModel()
		model.shape = .attached
		model.glyphPlacement = .centred
		model.style = .semiLiquidGlass
		model.phase = .scanning
		model.isExpanded = true

		let panelShape = NotchPanelShape(topRadius: 17, bottomRadius: 36)
		let surface = NotchStyledSurface(model: model, shape: panelShape, outline: .panel(panelShape))
		let phaseMark = NotchPhaseMarkView(model: model, side: 112, isCompactPhase: false)
		let caption = NotchChallengeCaptionView(model: model, reduceMotion: false)
		let lockChip = NotchLockChipView(
			model: model, earWidth: 36, restingBarHeight: 33, compactBarWidth: 252, expanded: true)

		let surfaceInvalidated = Mutex(false)
		withObservationTracking {
			_ = surface.body
		} onChange: {
			surfaceInvalidated.withLock { $0 = true }
		}
		model.phase = .challenge(
			prompt: "Turn your head left", symbol: "arrowshape.left.fill", hintX: -1, hintY: 0, pulses: false)
		model.showsCaptions = false
		#expect(surfaceInvalidated.withLock { $0 } == false)

		let overlayInvalidated = Mutex(false)
		withObservationTracking {
			_ = phaseMark.body
			_ = caption.body
			_ = lockChip.body
		} onChange: {
			overlayInvalidated.withLock { $0 = true }
		}
		model.lightBehind = true
		model.transparency = 0.75
		model.style = .liquidGlass
		let context = try #require(
			CGContext(
				data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
				space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		let cgImage = try #require(context.makeImage())
		model.backdrop = GlassBackdrop(image: cgImage, scale: 1, size: CGSize(width: 4, height: 4))
		#expect(overlayInvalidated.withLock { $0 } == false)

		// Exercise NotchCapsule across all shapes, styles, and compact/dropped phases (barIsTheDrop true & false).
		let hostingView = NSHostingView(
			rootView: NotchCapsule(
				model: model, width: 280, height: 200, notchInset: 32, cutoutWidth: 180, hasNotch: true))
		hostingView.frame = NSRect(x: 0, y: 0, width: 280, height: 200)
		for shape in [Preferences.PanelShape.attached, .island, .dynamicIsland] {
			model.shape = shape
			for style in [Preferences.NotchStyle.normal, .semiLiquidGlass, .liquidGlass] {
				model.style = style
				for phase in [NotchCapsuleModel.Phase.locked, .scanning, .unlocked] {
					model.phase = phase
					hostingView.layoutSubtreeIfNeeded()
				}
			}
		}
		model.shape = .attached
		model.glyphPlacement = .ear
		model.phase = .scanning
		hostingView.layoutSubtreeIfNeeded()
	}
}
