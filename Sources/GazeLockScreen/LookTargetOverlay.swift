import AppKit
import GazeRecognition
import Observation
import SwiftUI

@MainActor
@Observable
private final class LookTargetModel {
	var progress: Double = 0
}

/// The edge light the look challenge asks the person to look at.
///
/// The notch panel sits right under the camera, so a dot drawn inside it is
/// almost the same as looking at the camera and the pupils barely move. This
/// window puts the target far from the camera instead: a small glowing light
/// centred vertically on the screen, just inside the prompted edge. It only
/// renders; NotchCapsuleController decides when a look prompt is up.
@MainActor
package final class LookTargetOverlay {

	package static let shared = LookTargetOverlay()
	package static let windowSide: CGFloat = 64

	private final class UnfocusableWindow: NSWindow {
		override var canBecomeKey: Bool { false }
		override var canBecomeMain: Bool { false }
	}

	/// The light itself: a white core with a soft radial glow, breathing gently.
	/// Steady under Reduce Motion. A thin ring round the core fills over each pass, so
	/// following it shows progress; a pass that doesn't count starts the ring again.
	private struct Target: View {
		private static let glowDiameter: CGFloat = 44
		private static let coreDiameter: CGFloat = 18
		private static let ringDiameter: CGFloat = 30

		let model: LookTargetModel

		@State private var breathing = false

		private var reduceMotion: Bool {
			NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		}

		var body: some View {
			ZStack {
				Circle()
					.fill(
						RadialGradient(
							colors: [.white.opacity(0.55), .white.opacity(0)],
							center: .center, startRadius: 0, endRadius: Self.glowDiameter / 2)
					)
					.frame(width: Self.glowDiameter, height: Self.glowDiameter)
				Circle()
					.stroke(.white.opacity(0.25), lineWidth: 2)
					.frame(width: Self.ringDiameter, height: Self.ringDiameter)
				Circle()
					.trim(from: 0, to: model.progress)
					.stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
					.rotationEffect(.degrees(-90))
					.frame(width: Self.ringDiameter, height: Self.ringDiameter)
				Circle()
					.fill(.white)
					.frame(width: Self.coreDiameter, height: Self.coreDiameter)
			}
			.scaleEffect(breathing && !reduceMotion ? 1.1 : (reduceMotion ? 1 : 0.9))
			.animation(
				reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
				value: breathing
			)
			.frame(width: LookTargetOverlay.windowSide, height: LookTargetOverlay.windowSide)
			.accessibilityHidden(true)
			.onAppear { breathing = true }
			.onDisappear { breathing = false }
		}
	}

	private let usesLockScreenSpace: Bool
	private let model = LookTargetModel()
	private var window: NSWindow?
	private var host: NSHostingView<Target>?
	private var timer: Timer?
	private var screenFrame: NSRect = .zero
	private var side: HorizontalEdge = .leading
	private var lastRequestedOrigin: NSPoint?
	package private(set) var isShowing = false
	package private(set) var windowMoveCountForTesting = 0

	package var hasActiveTimerForTesting: Bool { timer != nil }
	package var currentWindowForTesting: NSWindow? { window }
	package var currentProgressForTesting: Double { model.progress }

	package init(usesLockScreenSpace: Bool = true) {
		self.usesLockScreenSpace = usesLockScreenSpace
	}

	isolated deinit {
		timer?.invalidate()
	}

	private var reduceMotion: Bool {
		NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
	}

	/// The screen with the notch when there is one, else the main screen.
	private static func targetScreen() -> NSScreen? {
		NSScreen.screens.first(where: { NotchMetrics.hasNotch(on: $0) }) ?? NSScreen.main
	}

	/// Computes the compact 64×64 pt window frame on `screenFrame` along the pursuit path:
	/// centred while waiting, otherwise gliding to 56 pt inside the prompted edge and back
	/// on the same clock `LivenessChallenge` scores the eyes against.
	package static func windowFrame(
		on screenFrame: NSRect, elapsed: TimeInterval, seed: UInt64, isWaiting: Bool
	) -> NSRect {
		let halfSide = windowSide / 2
		if isWaiting {
			return NSRect(
				x: screenFrame.midX - halfSide,
				y: screenFrame.midY - halfSide,
				width: windowSide,
				height: windowSide
			)
		}
		// Each pass starts at the centre and heads for the screen's edge in the pass's own
		// direction, so the ellipse of reach follows the screen's shape.
		let reachX = max(0, screenFrame.width / 2 - 56 - 22)
		let reachY = max(0, screenFrame.height / 2 - 56 - 22)
		let clampedElapsed = max(0, elapsed)
		let position = LivenessChallenge.lookTargetPosition(elapsed: clampedElapsed)
		let cycle = Int(clampedElapsed / LivenessChallenge.lookPeriod)
		let angle = LivenessChallenge.lookAngle(cycle: cycle, seed: seed)
		let centerX = screenFrame.midX + cos(angle) * reachX * position
		// AppKit screen coordinates are y-up, matching SwiftUI `.offset(y: -sin(angle) * ...)`.
		let centerY = screenFrame.midY + sin(angle) * reachY * position
		return NSRect(
			x: centerX - halfSide,
			y: centerY - halfSide,
			width: windowSide,
			height: windowSide
		)
	}

	private func build(on screenFrame: NSRect) {
		let initialFrame = Self.windowFrame(
			on: screenFrame,
			elapsed: 0,
			seed: LivenessChallenge.lookSeed ?? 0,
			isWaiting: LivenessChallenge.lookOrigin == nil
		)
		let window = UnfocusableWindow(
			contentRect: initialFrame, styleMask: .borderless, backing: .buffered, defer: false)
		window.isOpaque = false
		window.backgroundColor = .clear
		window.hasShadow = false
		window.ignoresMouseEvents = true
		// Beside the edge glow (overlay + 3): the light must never cover the capsule.
		// Above the dark-room edge light, which may be showing too.
		window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)) + 4)
		window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
		window.hidesOnDeactivate = false

		// Sized to 64×64 pt on the target screen, never .zero, so the backing
		// scale is right and the light stays crisp on Retina without a full-screen surface.
		let host = NSHostingView(rootView: Target(model: model))
		host.frame = NSRect(origin: .zero, size: initialFrame.size)
		host.autoresizingMask = [.width, .height]
		window.contentView = host
		window.alphaValue = 0
		self.window = window
		self.host = host
		self.lastRequestedOrigin = nil
	}

	private func startTimerIfNeeded() {
		guard timer == nil else { return }
		let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated {
				self?.tick()
			}
		}
		timer.tolerance = 0.002
		RunLoop.main.add(timer, forMode: .common)
		self.timer = timer
	}

	private func stopTimer() {
		timer?.invalidate()
		timer = nil
	}

	private func tick() {
		step(at: ProcessInfo.processInfo.systemUptime)
	}

	package func stepForTesting(at now: TimeInterval) {
		step(at: now)
	}

	private func step(at now: TimeInterval) {
		guard isShowing, let lookOrigin = LivenessChallenge.lookOrigin else {
			if model.progress != 0 { model.progress = 0 }
			return
		}
		let elapsed = max(0, now - lookOrigin)
		let seed = LivenessChallenge.lookSeed ?? 0
		let frame = Self.windowFrame(on: screenFrame, elapsed: elapsed, seed: seed, isWaiting: false)
		model.progress =
			elapsed.truncatingRemainder(dividingBy: LivenessChallenge.lookPeriod) / LivenessChallenge.lookPeriod
		guard let window, lastRequestedOrigin != frame.origin else { return }
		lastRequestedOrigin = frame.origin
		guard window.frame.origin != frame.origin else { return }
		window.setFrameOrigin(frame.origin)
		windowMoveCountForTesting += 1
	}

	/// Fades the light in over 0.2 s, or shows it instantly under Reduce Motion.
	package func show(side: HorizontalEdge) {
		guard let screen = Self.targetScreen() else { return }
		show(side: side, screenFrame: screen.frame)
	}

	package func show(side: HorizontalEdge, screenFrame: NSRect) {
		let wasShowing = isShowing
		let screenChanged = self.screenFrame != screenFrame
		isShowing = true
		// A new prompt, or the other side, starts the path from the centre again.
		// The light waits at the centre until the eyes are being read: the challenge
		// starts its clock on the first steady frame, so the first pass is never half
		// over before scoring begins (which wasted it and made every unlock two passes).
		// It also waits out the lead-in, so the prompt is read before anything moves.
		let resetPath = !wasShowing || side != self.side
		if resetPath {
			LivenessChallenge.lookOrigin = nil
			LivenessChallenge.lookSeed = UInt64.random(in: .min ... .max)
			LivenessChallenge.lookOverlayWaiting = true
			LivenessChallenge.lookLeadInUntil = ProcessInfo.processInfo.systemUptime + LivenessChallenge.lookLeadIn
			model.progress = 0
			windowMoveCountForTesting = 0
			lastRequestedOrigin = nil
		}
		self.side = side
		self.screenFrame = screenFrame
		if window == nil {
			build(on: screenFrame)
		} else if resetPath || (screenChanged && LivenessChallenge.lookOrigin == nil) {
			let centered = Self.windowFrame(
				on: screenFrame,
				elapsed: 0,
				seed: LivenessChallenge.lookSeed ?? 0,
				isWaiting: true
			)
			window?.setFrame(centered, display: false)
			lastRequestedOrigin = nil
		} else {
			step(at: ProcessInfo.processInfo.systemUptime)
		}
		guard let window else { return }
		window.orderFrontRegardless()
		// After ordering in, never before: the window number does not exist until then.
		if usesLockScreenSpace { LockScreenSpace.shared.adopt(window) }
		startTimerIfNeeded()
		fade(window, to: 1, duration: 0.2)
	}

	/// Fades the light out and removes the window.
	package func hide() {
		isShowing = false
		stopTimer()
		LivenessChallenge.lookOrigin = nil
		LivenessChallenge.lookOverlayWaiting = false
		LivenessChallenge.lookLeadInUntil = nil
		LivenessChallenge.lookSeed = nil
		guard let window else { return }
		if reduceMotion {
			remove(window)
			return
		}
		NSAnimationContext.runAnimationGroup { context in
			context.duration = 0.15
			window.animator().alphaValue = 0
		} completionHandler: { [weak self, weak window] in
			MainActor.assumeIsolated {
				guard let self, let window, !self.isShowing else { return }
				self.remove(window)
			}
		}
	}

	/// Out of the lock screen space and off screen, and forgotten, the way the
	/// notch capsule tears its window down: a window left adopted lingers.
	private func remove(_ window: NSWindow) {
		stopTimer()
		if usesLockScreenSpace { LockScreenSpace.shared.release(window) }
		window.orderOut(nil)
		if self.window === window {
			self.window = nil
			self.host = nil
			self.lastRequestedOrigin = nil
		}
	}

	private func fade(_ window: NSWindow, to alpha: CGFloat, duration: TimeInterval) {
		if reduceMotion {
			window.alphaValue = alpha
			return
		}
		NSAnimationContext.runAnimationGroup { context in
			context.duration = duration
			window.animator().alphaValue = alpha
		}
	}
}
