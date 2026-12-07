import AppKit
import Foundation
import LocalAuthentication
import Synchronization

/// Touch ID (or the account password) as authorisation for changes inside the app.
///
/// This is *in-app* biometrics and is unrelated to unlocking the Mac. It guards the
/// actions that would weaken the app — removing an enrolment, turning off tamper
/// protection, revealing settings — so someone at a borrowed, already-unlocked Mac
/// cannot quietly enrol their own face.
///
/// Note this still works when the authorization-plugin backend has disabled Touch ID on
/// the *lock screen*: that change only affects `system.login.screensaver`, not
/// `LAContext` inside a running app.
package enum BiometricGate {

	/// macOS shows these after "Gaze is trying to", so each is a plain lowercase action.
	package enum Reason: String, Sendable {
		case removeEnrollment = "remove a face"
		case changeSettings = "change Gaze settings"
		case disableTamperProtection = "turn off tamper protection"
		case storePassword = "save your Mac password"
		case addEnrollment = "add a face"
		case replaceAutofillIdentity = "trust the selected application with a saved autofill password"
		case toggleAppLock = "lock or unlock an app"
		case changeAppLock = "change App Lock"
		case approveAdminPrompts = "fill administrator password prompts with your face"
		case setUpPasskeys = "set up face verification for passkeys"
		case disablePasskeys = "disable face verification for passkeys"
		case deletePasskey = "delete a passkey"
		case saveWebsitePassword = "save a website password"
		case deleteWebsitePassword = "delete a website password"
		case configureBrowserFill = "change the browser password connection"
		case configureVaultFill = "change the vault password shortcut"
		case saveVaultPassword = "save a vault password"
		case deleteVaultPassword = "delete a vault password"
		case approveSudo = "approve sudo in Terminal with your face"
		case changeWebsiteLock = "change Website Lock"
		case unlockWebsite = "unlock a protected website"
	}

	private static let availabilityCache = Mutex<(value: Bool, at: ContinuousClock.Instant)?>(nil)

	private static let availabilityObserverToken: Void = {
		_ = NotificationCenter.default.addObserver(
			forName: NSApplication.didBecomeActiveNotification,
			object: nil,
			queue: nil
		) { _ in
			availabilityCache.withLock { $0 = nil }
		}
	}()

	package static var isAvailable: Bool {
		cachedAvailability(ttl: .seconds(5), now: .now) {
			var error: NSError?
			return LAContext().canEvaluatePolicy(
				.deviceOwnerAuthenticationWithBiometrics, error: &error)
		}
	}

	package static func invalidateAvailabilityCacheForTesting() {
		availabilityCache.withLock { $0 = nil }
	}

	package static func cachedAvailabilityForTesting(
		ttl: Duration,
		now: ContinuousClock.Instant,
		probe: () -> Bool
	) -> Bool {
		cachedAvailability(ttl: ttl, now: now, probe: probe)
	}

	private static func cachedAvailability(
		ttl: Duration,
		now: ContinuousClock.Instant,
		probe: () -> Bool
	) -> Bool {
		_ = availabilityObserverToken
		if let cached = availabilityCache.withLock({ $0 }),
			cached.at <= now,
			cached.at.duration(to: now) < ttl
		{
			return cached.value
		}
		let value = probe()
		availabilityCache.withLock { $0 = (value: value, at: now) }
		return value
	}

	/// Prompts for Touch ID, falling back to the account password automatically.
	///
	/// Returns false when the user cancels. Callers must treat false as "do not proceed"
	/// rather than retrying, so a cancelled prompt is never a way through.
	@discardableResult
	@MainActor
	package static func authorize(_ reason: Reason) async -> Bool {
		guard Preferences.shared.touchIDFallback else { return true }
		return await evaluate(reason)
	}

	/// Authorisation the in-app preference cannot switch off.
	///
	/// `authorize` is skippable by design: it guards conveniences, and someone who has
	/// turned the setting off has said they do not want prompting. Enrolment is not a
	/// convenience. Adding a face grants a new person the ability to unlock this Mac and
	/// to release its saved passwords, and a setting reachable from inside the app must
	/// not be able to disable the check on that — otherwise the weakest state the app can
	/// be left in is the one that decides who gets in.
	@MainActor
	package static func require(_ reason: Reason) async -> Bool {
		await evaluate(reason, keepAccessoryPolicy: false)
	}

	@MainActor
	package static func require(_ reason: Reason, keepAccessoryPolicy: Bool) async -> Bool {
		await evaluate(reason, keepAccessoryPolicy: keepAccessoryPolicy)
	}

	@MainActor
	private static func evaluate(_ reason: Reason, keepAccessoryPolicy: Bool = false) async -> Bool {
		let session = AutofillSessionLease()
		guard session.isValid else { return false }
		if keepAccessoryPolicy {
			NSApplication.shared.activate(ignoringOtherApps: true)
		} else {
			// The prompt is a system panel attached to this app. From an accessory app that
			// never activates it can end up behind other windows, where it reads as the
			// action having silently failed — so come forward first.
			AppActivation.bringToFront()
		}

		let box = SendableLAContext()
		session.onInvalidation = { box.invalidate() }
		defer {
			session.onInvalidation = nil
			box.invalidate()
		}
		box.context.touchIDAuthenticationAllowableReuseDuration = 0
		box.context.localizedFallbackTitle = "Use Password…"

		// `deviceOwnerAuthentication` — not `…WithBiometrics` — so a Mac without Touch ID,
		// or a finger that will not read, falls through to the password sheet.
		return await withTaskCancellationHandler {
			do {
				let approved = try await box.context.evaluatePolicy(
					.deviceOwnerAuthentication,
					localizedReason: "\(reason.rawValue)")
				return approved && session.isValid && !Task.isCancelled
			} catch { return false }
		} onCancel: {
			box.invalidate()
		}
	}
}
