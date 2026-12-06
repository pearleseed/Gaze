import AVFoundation
import AppKit
import Combine
import GazeCore
import GazeDesign
import SwiftUI
import Synchronization

/// The native unlock animation: the iOS-style Face ID mark, shipped as clips.
///
/// This is what the panel draws when the setting asks for it, instead of the drawn head.
/// The head is a procedurally animated character — it turns, nods, smiles and frowns;
/// these are the mark most people mean when they say "unlock animation": the brackets
/// scanning, the swirl, and the tick.
///
/// The clips are black-backed, and they are composited with `.screen` so the black drops
/// out over whatever the panel is made of. On the Solid style that is a no-op — the panel
/// is black too — but on the glass styles a plain video layer would put a hard black
/// square on a translucent panel, which is the one thing that would give the setting away
/// as an add-on rather than part of the notch.
package enum NativeUnlockAssets {

	private struct AssetCacheKey: Hashable, Sendable {
		let bundlePath: String
		let name: String
		let ext: String
	}

	private static let urlCache = Mutex<[AssetCacheKey: URL?]>([:])

	private static func cachedURL(
		forResource name: String,
		withExtension ext: String,
		in bundle: Bundle
	) -> URL? {
		let key = AssetCacheKey(bundlePath: bundle.bundleURL.path, name: name, ext: ext)
		if let cached = urlCache.withLock({ $0[key] }) {
			return cached
		}
		let resolved = bundle.url(forResource: name, withExtension: ext, subdirectory: "Art")
		return urlCache.withLock { cache in
			if let existing = cache[key] {
				return existing
			}
			cache.updateValue(resolved, forKey: key)
			return resolved
		}
	}

	/// Which clip a phase plays.
	package enum Clip: String, Sendable {
		/// Waiting: locked, scanning, or macOS still deciding. Loops.
		///
		/// A movement prompt never reaches this — `NotchFaceMark` takes every challenge
		/// beat, so the pose a prompt stops on is not snapped back to neutral when the
		/// return-to-rest or tick beat arrives.
		case idle
		/// The unlock landed. Plays once, ending on the tick.
		case success
		/// The face did not get through. Plays once and holds.
		case failure

		/// The bundle resource for this clip, in a given colour.
		///
		/// Nil when the clips are not in the bundle — a build from a tree that predates
		/// them, or one where they were not copied. Callers fall back rather than showing
		/// an empty panel.
		package func url(colour: Preferences.UnlockAnimationColour, bundle: Bundle = .main) -> URL? {
			NativeUnlockAssets.cachedURL(
				forResource: "unlock-native-\(rawValue)-\(colour.rawValue)",
				withExtension: "mp4",
				in: bundle)
		}

		/// The mark's resting frame: shown under Reduce Motion, and used when a clip
		/// will not load.
		package func stillURL(colour: Preferences.UnlockAnimationColour, bundle: Bundle = .main) -> URL? {
			NativeUnlockAssets.stillURL(colour: colour, bundle: bundle)
		}

		package var isLooping: Bool { self == .idle }
	}

	/// The mark's resting frame: shown under Reduce Motion, and used when a clip
	/// will not load.
	package static func stillURL(colour: Preferences.UnlockAnimationColour, bundle: Bundle = .main) -> URL? {
		cachedURL(forResource: "unlock-native-static-\(colour.rawValue)", withExtension: "png", in: bundle)
	}

	package static func clearCacheForTesting() {
		urlCache.withLock { $0.removeAll() }
	}

	/// Which clip a phase plays.
	///
	/// `.unlocked` is the Mac agreeing to the unlock, and on this platform that is *the*
	/// unlock moment — the watcher goes straight from waiting to open, with no `.success`
	/// in between. Sending it to the resting clip is what left the panel with nothing to
	/// celebrate at the one instant worth celebrating.
	package static func clip(for phase: NotchCapsuleModel.Phase) -> Clip {
		switch phase {
		case .success, .unlocked:
			return .success
		case .notRecognised, .spoofRejected, .unavailable:
			return .failure
		case .locked, .preparingCamera, .scanning, .challenge, .pending:
			return .idle
		}
	}

	/// Whether this colour ships the success image.
	///
	/// The panel reads this before deciding to stay dropped through the unlock, so a
	/// build without the clips keeps the retract-immediately behaviour it always had.
	package static func isAvailable(colour: Preferences.UnlockAnimationColour) -> Bool {
		Clip.success.url(colour: colour) != nil || Clip.success.stillURL(colour: colour) != nil
	}
}

/// The mark the lock-screen panel draws.
///
/// A single switch rather than three call sites each making it for themselves: the
/// native animation and the drawn head have to change together, and a panel where one
/// mark swapped and the other two did not would be a worse bug than no option at all.
package struct NotchFaceMark: View {
	package let phase: NotchCapsuleModel.Phase
	/// Mirrors `Preferences.nativeUnlockAnimation`, captured when the panel was shown.
	package let usesNativeAnimation: Bool
	package let colour: Preferences.UnlockAnimationColour
	package var active = true
	package var runsWhileInactive = true

	package init(
		phase: NotchCapsuleModel.Phase,
		usesNativeAnimation: Bool,
		colour: Preferences.UnlockAnimationColour,
		active: Bool = true,
		runsWhileInactive: Bool = true
	) {
		self.phase = phase
		self.usesNativeAnimation = usesNativeAnimation
		self.colour = colour
		self.active = active
		self.runsWhileInactive = runsWhileInactive
	}

	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	package var body: some View {
		// A movement prompt is drawn rather than clipped: the idle clip has no idea what
		// is being asked for and would sit there breathing through the instruction.		//
		// Every challenge beat uses the drawn mark, not only the ones that demonstrate an
		// action. Skipping the two that do not — return-to-rest and the brief tick — handed
		// those back to the idle clip, and because the mark is usually mid-turn or mid-nod
		// when they arrive, the swap snapped it from there back to the clip's neutral
		// position: measurably up and to the right, and nothing to do with either
		// animation. One mark for the whole prompt, so the pose it stops on is the pose it
		// keeps animating from.
		if usesNativeAnimation && isChallenge {
			NativeMovementMark(phase: phase, colour: colour, active: active)
		} else if let clip {
			NativeUnlockAnimation(
				clip: clip, colour: colour, phase: phase, active: active,
				runsWhileInactive: runsWhileInactive)
		} else {
			GazeFaceMark(phase: phase, active: active, runsWhileInactive: runsWhileInactive)
		}
	}

	/// True for any challenge — the whole prompt sequence, whatever the beat.
	private var isChallenge: Bool {
		if case .challenge = phase { return true }
		return false
	}

	/// The clip this phase plays, or nil to draw the head instead.
	///
	/// Anything that would end with nothing on screen — the option off, or a colour with
	/// no images in the bundle — resolves to nil here, so `body` has exactly two outcomes
	/// and one of them is always the mark that used to be there.
	///
	/// Reduce Motion settles on the still rather than a clip. If this colour ships no
	/// still, that is a nil too, and the drawn head takes over — it already settles to a
	/// static pose under Reduce Motion, so the setting's promise holds either way. Playing
	/// the clip regardless would be the one branch that ignores what Reduce Motion asks.
	private var clip: NativeUnlockAssets.Clip? {
		guard usesNativeAnimation else { return nil }
		let clip = NativeUnlockAssets.clip(for: phase)
		if reduceMotion {
			guard clip.stillURL(colour: colour) != nil else { return nil }
		} else {
			guard clip.url(colour: colour) != nil || clip.stillURL(colour: colour) != nil else { return nil }
		}
		return clip
	}
}

package struct NativeUnlockAnimation: View {
	package let clip: NativeUnlockAssets.Clip
	package let colour: Preferences.UnlockAnimationColour
	package let phase: NotchCapsuleModel.Phase
	package var active = true
	package var runsWhileInactive = true

	package init(
		clip: NativeUnlockAssets.Clip,
		colour: Preferences.UnlockAnimationColour,
		phase: NotchCapsuleModel.Phase,
		active: Bool = true,
		runsWhileInactive: Bool = true
	) {
		self.clip = clip
		self.colour = colour
		self.phase = phase
		self.active = active
		self.runsWhileInactive = runsWhileInactive
	}

	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	@Environment(NotchCapsuleModel.self) private var capsuleModel: NotchCapsuleModel?

	/// The drawn head overscales itself by this much, so the clip does too — swapping
	/// one mark for the other should not change how large it reads in the panel.
	private static let overscale = 1.30

	package var body: some View {
		media
			.scaleEffect(Self.overscale)
			.accessibilityElement(children: .ignore)
			.accessibilityHidden(false)
			.accessibilityLabel(phase.markAccessibilityLabel)
	}

	@ViewBuilder
	private var media: some View {
		// Reduce Motion asks for no moving image, and a looping mark is exactly that.
		// The still is the same mark's own resting frame, so nothing is lost but the motion.
		if reduceMotion, let still = clip.stillURL(colour: colour) {
			NativeUnlockStill(url: still)
		} else if let url = clip.url(colour: colour) {
			NativeUnlockPlayer(
				url: url, looping: clip.isLooping, active: active,
				onCompletion: phase == .unlocked ? capsuleModel?.unlockAnimationCompletion?.action : nil
			)
			.blendMode(.screen)
		} else if let still = clip.stillURL(colour: colour) {
			NativeUnlockStill(url: still)
		} else {
			GazeFaceMark(phase: phase, active: active, runsWhileInactive: runsWhileInactive)
		}
	}
}

/// One clip, muted, with no controls.
///
/// An `NSViewRepresentable` around `AVPlayerLayer` rather than SwiftUI's `VideoPlayer`,
/// which draws controls on hover — there is nothing here to control.
struct NativeUnlockPlayer: NSViewRepresentable {

	let url: URL
	let looping: Bool
	let active: Bool
	let onCompletion: (@MainActor @Sendable () -> Void)?

	func makeCoordinator() -> Coordinator { Coordinator() }

	func makeNSView(context: Context) -> NSView {
		let view = PlayerHostingView()
		view.wantsLayer = true

		let layer = AVPlayerLayer()
		layer.videoGravity = .resizeAspect
		// No autoresizing. The layer is created while the view's bounds are still zero, and
		// CALayer's autoresizing worked from that zero-sized base: every subsequent layout
		// pass nudged it a pixel larger, and it never came back down. Because an NSView does
		// not clip its sublayers, a layer that had outgrown its view drew the mark oversized
		// and outside the frame SwiftUI laid it out at — which is what made the mark jump up
		// and to the right the moment a caption arrived, since a caption arriving is a burst
		// of layout passes. The frame is pinned on every layout instead (see
		// `PlayerHostingView.layout()`), so it can only ever equal the view.
		layer.frame = view.bounds
		view.layer?.addSublayer(layer)

		context.coordinator.layer = layer
		context.coordinator.load(url: url, looping: looping, active: active, onCompletion: onCompletion)
		view.coordinator = context.coordinator
		return view
	}

	func updateNSView(_ nsView: NSView, context: Context) {
		let coordinator = context.coordinator
		if coordinator.url != url || coordinator.looping != looping {
			coordinator.load(url: url, looping: looping, active: active, onCompletion: onCompletion)
		} else {
			// Paused, never torn down. The panel goes compact between phases, and a rebuild
			// on every one of those would restart the clip from frame zero each time.
			coordinator.setActive(active)
		}
	}

	static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
		(nsView as? PlayerHostingView)?.coordinator = nil
		coordinator.teardown()
	}

	/// Holds the player, its looper, and the layer they draw into.
	///
	/// Without a strong reference to the looper it is collected as soon as `makeNSView`
	/// returns and the clip plays exactly once.
	@MainActor
	final class Coordinator {
		var player: AVQueuePlayer?
		var looper: AVPlayerLooper?
		var layer: AVPlayerLayer?
		var url: URL?
		var looping: Bool?
		var windowOcclusionStateForTesting: NSWindow.OcclusionState?
		private let notificationCenter: NotificationCenter
		private var completionObserver: AnyCancellable?
		private var occlusionObserver: (any NSObjectProtocol)?
		private weak var observedWindow: NSWindow?
		private var isActive = true
		private var isOccluded = false

		var hasOcclusionObserverForTesting: Bool { occlusionObserver != nil }

		static func shouldRespectOcclusionState(for window: NSWindow) -> Bool {
			window.level.rawValue < Int(CGWindowLevelForKey(.screenSaverWindow))
		}

		init(notificationCenter: NotificationCenter = .default) {
			self.notificationCenter = notificationCenter
		}

		isolated deinit {
			teardown()
		}

		func load(url: URL, looping: Bool, active: Bool = true, onCompletion: (@MainActor @Sendable () -> Void)?) {
			teardownPlayer()
			self.url = url
			self.looping = looping
			self.isActive = active

			let player = AVQueuePlayer()
			player.isMuted = true
			// Nothing on the lock screen makes a sound, and a player that ducks the user's
			// music in order to play silence is a thing real apps do.
			player.audiovisualBackgroundPlaybackPolicy = .pauses

			if looping {
				// A looper rather than seeking on `didPlayToEndTime`: the notification
				// approach leaves a frame or two of nothing at the seam, which on a
				// three-second idle loop is a stutter every three seconds.
				looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
			} else {
				// Pause on the last frame rather than cutting to black. The success clip
				// ends on the tick and the failure clip on the mark dismissing itself,
				// and both endings are the part worth reading.
				let item = AVPlayerItem(url: url)
				player.actionAtItemEnd = .pause
				if let onCompletion {
					player.defaultRate = 1.25
					completionObserver = NotificationCenter.default.publisher(
						for: AVPlayerItem.didPlayToEndTimeNotification, object: item
					)
					.prefix(1)
					.receive(on: DispatchQueue.main)
					.sink { _ in MainActor.assumeIsolated { onCompletion() } }
				}
				player.insert(item, after: nil)
			}

			self.player = player
			layer?.player = player
			syncPlayback()
		}

		func setActive(_ active: Bool) {
			isActive = active
			syncPlayback()
		}

		func attachOcclusionObserver(to window: NSWindow?) {
			removeOcclusionObserver()
			guard let window else {
				player?.pause()
				return
			}
			guard Self.shouldRespectOcclusionState(for: window) else {
				isOccluded = false
				syncPlayback()
				return
			}
			observedWindow = window
			occlusionObserver = notificationCenter.addObserver(
				forName: NSWindow.didChangeOcclusionStateNotification,
				object: window,
				queue: .main
			) { [weak self] _ in
				MainActor.assumeIsolated {
					self?.updateOcclusionState()
				}
			}
			updateOcclusionState()
		}

		func updateOcclusionState() {
			guard let window = observedWindow, Self.shouldRespectOcclusionState(for: window) else {
				isOccluded = false
				syncPlayback()
				return
			}
			let state = windowOcclusionStateForTesting ?? window.occlusionState
			isOccluded = !state.contains(.visible)
			syncPlayback()
		}

		private func syncPlayback() {
			guard let player else { return }
			if isActive && !isOccluded {
				if player.rate == 0 {
					player.play()
				}
			} else {
				player.pause()
			}
		}

		func removeOcclusionObserver() {
			if let occlusionObserver {
				notificationCenter.removeObserver(occlusionObserver)
				self.occlusionObserver = nil
			}
			observedWindow = nil
			isOccluded = false
		}

		func teardown() {
			removeOcclusionObserver()
			teardownPlayer()
		}

		private func teardownPlayer() {
			completionObserver = nil
			looper?.disableLooping()
			looper = nil
			player?.pause()
			player?.removeAllItems()
			player = nil
			layer?.player = nil
			url = nil
			looping = nil
		}
	}
}

/// Hosts the player layer and pins it to the view on every layout pass.
///
/// Pinning rather than autoresizing is the whole point: autoresizing drifted a pixel per
/// pass from the layer's zero-sized origin and left the mark drawing outside its frame.
final class PlayerHostingView: NSView {
	weak var coordinator: NativeUnlockPlayer.Coordinator?

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		coordinator?.attachOcclusionObserver(to: window)
	}

	override func layout() {
		super.layout()
		for sub in layer?.sublayers ?? [] {
			sub.frame = bounds
		}
	}
}

/// The mark's resting frame, for Reduce Motion and for a clip that will not load.
private struct NativeUnlockStill: View {
	let url: URL

	var body: some View {
		if let image = BundleImageCache.image(at: url) {
			Image(nsImage: image)
				.resizable()
				.interpolation(.high)
				.aspectRatio(1, contentMode: .fit)
				// The still is drawn on black, for the same reason the clips are.
				.blendMode(.screen)
		}
	}
}
