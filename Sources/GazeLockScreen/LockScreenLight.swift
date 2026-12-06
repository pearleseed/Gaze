import AppKit

/// A soft warm-white glow around the screen edges, modelled on macOS's Edge Light.
///
/// The camera needs some light on the face to unlock in a dark room, and the screen
/// itself is the only lamp available. This window paints that lamp: a quiet edge
/// gradient in warm white, nothing neon. It only renders and animates; the decision
/// of when the room is dark lives in the recognition layer, which drives `show()`
/// and `hide()`.
///
/// While the glow is up the built-in display is also ramped to full brightness, so
/// the lamp is at full strength, and restored to whatever it was on every way down.
@MainActor
package final class LockScreenLight {

	package static let shared = LockScreenLight()

	private var window: NSWindow?
	package private(set) var isShowing = false

	private var reduceMotion: Bool {
		NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
	}

	// MARK: - Display brightness boost

	/// The brightness keys use, resolved once and never again.
	private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
	private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Void

	private static var brightnessResolved = false
	private static var brightnessGet: GetBrightnessFn?
	private static var brightnessSet: SetBrightnessFn?

	/// Held while boosted so a quit mid-scan can still be recovered from, and cleared
	/// once the saved value is back on the display.
	private static let brightnessKey = "glowSavedBrightness"

	private var savedBrightness: Float?
	/// The value a restore ramp is heading back to. A show() that lands mid-restore saves
	/// this rather than the half-ramped brightness, which would otherwise become the
	/// "original" and leave the screen too bright or too dim afterwards.
	private var restoringTo: Float?
	private var rampTask: Task<Void, Never>?
	private var rampGeneration = 0
	private var memoryPressureSource: DispatchSourceMemoryPressure?

	private init() {
		// A quit mid-scan leaves the display maxed with nobody left to restore it.
		restoreStrandedBrightness()
		installMemoryPressureObserver()
	}

	private func installMemoryPressureObserver() {
		let source = DispatchSource.makeMemoryPressureSource(
			eventMask: [.warning, .critical], queue: .main)
		source.setEventHandler { [weak self] in
			MainActor.assumeIsolated {
				guard let self, !self.isShowing else { return }
				Self.evictGlowCacheOnMemoryPressure()
			}
		}
		source.resume()
		memoryPressureSource = source
	}

	/// The private API behind the brightness keys. Missing symbols mean silently
	/// skipping the brightness step and keeping the glow — never a crash, never an error.
	private static func brightnessFunctions() -> (get: GetBrightnessFn, set: SetBrightnessFn)? {
		if !brightnessResolved {
			brightnessResolved = true
			if let handle = dlopen(
				"/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
				RTLD_NOW),
				let get = dlsym(handle, "DisplayServicesGetBrightness"),
				let set = dlsym(handle, "DisplayServicesSetBrightness")
			{
				brightnessGet = unsafeBitCast(get, to: GetBrightnessFn.self)
				brightnessSet = unsafeBitCast(set, to: SetBrightnessFn.self)
			}
		}
		guard let get = brightnessGet, let set = brightnessSet else { return nil }
		return (get, set)
	}

	/// The built-in display, even when an external monitor is the main display.
	/// External monitors are never touched by DisplayServices brightness calls.
	private static func builtInDisplayID() -> CGDirectDisplayID? {
		var count: UInt32 = 0
		if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 {
			var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
			if CGGetOnlineDisplayList(count, &displays, &count) == .success {
				if let internalID = displays.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) {
					return internalID
				}
			}
		}
		let main = CGMainDisplayID()
		return CGDisplayIsBuiltin(main) != 0 ? main : nil
	}

	/// Saves the built-in display's brightness and ramps it to full. Built-in only —
	/// external monitors are never touched. Never runs while the display is asleep.
	private func boostBrightness() {
		guard let fns = Self.brightnessFunctions(), let displayID = Self.builtInDisplayID() else { return }
		guard CGDisplayIsAsleep(displayID) == 0 else { return }
		if savedBrightness == nil, let pending = restoringTo {
			savedBrightness = pending
			restoringTo = nil
			UserDefaults.standard.set(Double(pending), forKey: Self.brightnessKey)
		}
		if savedBrightness == nil {
			var current: Float = 0
			guard fns.get(displayID, &current) == 0 else { return }
			// Already full: nothing to save and nothing to undo later.
			guard current < 1 else { return }
			savedBrightness = current
			UserDefaults.standard.set(Double(current), forKey: Self.brightnessKey)
		}
		if reduceMotion {
			fns.set(displayID, 1)
		} else {
			startRamp(to: 1, on: displayID, clearingKeyOnCompletion: false)
		}
	}

	/// Ramps the built-in display back to the saved value. Safe to call twice: the
	/// second call finds nothing saved and does nothing. If the built-in display is
	/// already asleep, keeps the saved brightness in UserDefaults so wake restores it.
	private func restoreBrightness() {
		let saved: Float? =
			savedBrightness ?? (UserDefaults.standard.object(forKey: Self.brightnessKey) as? NSNumber)?.floatValue
		guard let saved else { return }
		savedBrightness = nil
		guard let fns = Self.brightnessFunctions(), let displayID = Self.builtInDisplayID() else {
			UserDefaults.standard.removeObject(forKey: Self.brightnessKey)
			return
		}
		// Display already asleep: setting brightness now can be ignored by the driver
		// and clearing UserDefaults would strand the screen at 100% on next wake.
		guard CGDisplayIsAsleep(displayID) == 0 else {
			rampTask?.cancel()
			rampTask = nil
			restoringTo = nil
			return
		}
		if reduceMotion {
			fns.set(displayID, saved)
			UserDefaults.standard.removeObject(forKey: Self.brightnessKey)
		} else {
			restoringTo = saved
			startRamp(to: saved, on: displayID, clearingKeyOnCompletion: true)
		}
	}

	/// A dozen small steps over about 0.4 s, the way the keys feel.
	private func startRamp(to target: Float, on displayID: CGDirectDisplayID, clearingKeyOnCompletion: Bool) {
		guard let fns = Self.brightnessFunctions() else { return }
		rampTask?.cancel()
		rampGeneration += 1
		let generation = rampGeneration
		var start = target
		_ = fns.get(displayID, &start)
		rampTask = Task { [weak self] in
			let steps = 12
			for step in 1...steps {
				try? await Task.sleep(for: .milliseconds(33))
				guard !Task.isCancelled else { return }
				guard CGDisplayIsAsleep(displayID) == 0 else { return }
				let t = Float(step) / Float(steps)
				fns.set(displayID, start + (target - start) * t)
			}
			guard !Task.isCancelled else { return }
			// Only the latest ramp clears the key: a show() that landed mid-restore
			// re-saved it, and clearing that would strand the new boost.
			if clearingKeyOnCompletion, self?.rampGeneration == generation {
				UserDefaults.standard.removeObject(forKey: Self.brightnessKey)
				self?.restoringTo = nil
			}
		}
	}

	/// Restores brightness if an earlier scan exited while the display was asleep
	/// or before the restore ramp completed. Safe to call on wake and at launch.
	package func restoreStrandedBrightnessIfNeeded() {
		guard !isShowing else { return }
		restoreStrandedBrightness()
	}

	/// Last launch or sleeping display ended boosted — put the saved value back before anything else runs.
	private func restoreStrandedBrightness() {
		guard
			let saved = UserDefaults.standard.object(forKey: Self.brightnessKey) as? NSNumber
		else { return }
		guard
			let fns = Self.brightnessFunctions(),
			let displayID = Self.builtInDisplayID(),
			CGDisplayIsAsleep(displayID) == 0
		else { return }
		fns.set(displayID, saved.floatValue)
		UserDefaults.standard.removeObject(forKey: Self.brightnessKey)
	}

	private func build(on screen: NSScreen) {
		let window = UnfocusableWindow(
			contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
		window.isOpaque = false
		window.backgroundColor = .clear
		window.hasShadow = false
		window.ignoresMouseEvents = true
		// One step below the notch capsule (overlay + 4): the light must never cover it.
		window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)) + 3)
		window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
		window.hidesOnDeactivate = false

		let glow = EdgeGlowView(frame: NSRect(origin: .zero, size: screen.frame.size), screen: screen)
		glow.autoresizingMask = [.width, .height]
		window.contentView = glow
		window.alphaValue = 0
		self.window = window
	}

	/// Fades and grows the glow in over 0.4 s, or appears instantly under Reduce Motion.
	package func show() {
		isShowing = true
		guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
		boostBrightness()
		if window == nil { build(on: screen) }
		guard let window, let glow = window.contentView as? EdgeGlowView else { return }
		window.orderFrontRegardless()
		// After ordering in, never before: the window number does not exist until then.
		LockScreenSpace.shared.adopt(window)
		glow.animateIn()
		fade(window, to: 1, duration: 0.4)
	}

	/// Fades the glow out, restores the display brightness, and removes the window.
	package func hide() {
		isShowing = false
		restoreBrightness()
		guard let window else { return }
		if reduceMotion {
			remove(window)
			return
		}
		NSAnimationContext.runAnimationGroup { context in
			context.duration = 0.3
			context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
			window.animator().alphaValue = 0
		} completionHandler: {
			MainActor.assumeIsolated {
				if !self.isShowing { self.remove(window) }
			}
		}
	}

	/// Out of the lock screen space and off screen, and forgotten, the way the notch
	/// capsule tears its window down: a window left adopted lingers into the next lock.
	private func remove(_ window: NSWindow) {
		// hide() already started the restore; this only covers a teardown that got
		// here another way, and no-ops when there is nothing saved.
		if savedBrightness != nil { restoreBrightness() }
		LockScreenSpace.shared.release(window)
		window.orderOut(nil)
		if self.window === window { self.window = nil }
	}

	private func fade(_ window: NSWindow, to alpha: CGFloat, duration: TimeInterval) {
		if reduceMotion {
			window.alphaValue = alpha
			return
		}
		NSAnimationContext.runAnimationGroup { context in
			context.duration = duration
			context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
			window.animator().alphaValue = alpha
		}
	}
}
