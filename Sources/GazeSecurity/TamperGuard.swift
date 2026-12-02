import AppKit
import Foundation
import GazeCore
import Security
import os

/// Requires administrator authentication before the app can be quit, and notices when
/// its own bundle is modified or removed.
///
/// An honest statement of what this can and cannot do: anyone with administrator rights
/// on this Mac can delete the app. SIP protects Apple's software, not ours, and there is
/// no entitlement that makes a third-party app undeletable. What this buys is that
/// removal is *deliberate and noisy* — it cannot happen by someone casually hitting ⌘Q
/// or dragging the app to the Trash without an authentication prompt and a log entry.
/// Treat it as tamper *evidence* with a speed bump, not tamper *proofing*.
@MainActor
package final class TamperGuard {

	package static let shared = TamperGuard()

	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "TamperGuard")

	private var bundleWatcher: DispatchSourceFileSystemObject?
	private var pendingCheck: DispatchWorkItem?
	private var openWatcherCount = 0
	private let bundlePath: String
	private let debounceDelay: TimeInterval
	private let onTamperAlert: (@MainActor () -> Void)?
	package private(set) var bundleWasModified = false
	private var allowingUpdateRelaunch = false

	private init() {
		self.bundlePath = Bundle.main.bundlePath
		self.debounceDelay = 1.0
		self.onTamperAlert = nil
	}

	package init(
		bundlePath: String,
		debounceDelay: TimeInterval = 1.0,
		onTamperAlert: (@MainActor () -> Void)? = nil
	) {
		self.bundlePath = bundlePath
		self.debounceDelay = debounceDelay
		self.onTamperAlert = onTamperAlert
	}

	isolated deinit {
		stop()
	}

	package func start() {
		guard Preferences.shared.tamperProtection else { return }
		watchBundle()
		Self.logger.notice("Tamper protection active.")
	}

	package func stop() {
		pendingCheck?.cancel()
		pendingCheck = nil
		if bundleWatcher != nil {
			openWatcherCount = max(0, openWatcherCount - 1)
		}
		bundleWatcher?.cancel()
		bundleWatcher = nil
	}

	package func startWatchingForTesting() {
		watchBundle()
	}

	package var isWatchingForTesting: Bool {
		bundleWatcher != nil
	}

	package var hasPendingCheckForTesting: Bool {
		pendingCheck != nil
	}

	package var openWatcherCountForTesting: Int {
		openWatcherCount
	}

	/// Permits Sparkle to terminate and replace the bundle after an EdDSA-verified update
	/// approved by the user, without triggering a false quit-password prompt or tamper alert.
	package func prepareForAuthorizedUpdateRelaunch() {
		allowingUpdateRelaunch = true
		stop()
		Self.logger.notice("Prepared for verified update relaunch.")
	}

	// MARK: - Quitting

	/// Called from `applicationShouldTerminate`. Returns true when the quit may proceed.
	package func authorizeQuit() -> Bool {
		if allowingUpdateRelaunch {
			allowingUpdateRelaunch = false
			Self.logger.notice("Quit authorised for verified software update.")
			return true
		}
		guard Preferences.shared.tamperProtection else { return true }

		if requestAdminRights(
			prompt: "Gaze is protected. Authenticate to quit it.")
		{
			Self.logger.notice("Quit authorised by administrator.")
			return true
		}

		Self.logger.notice("Quit refused — administrator authentication failed.")
		return false
	}

	/// Prompts for administrator credentials through Authorization Services.
	///
	/// Uses `system.privilege.admin`, the same right the system uses for its own
	/// padlock buttons, so the prompt is the familiar one and we never see the password.
	private func requestAdminRights(prompt: String) -> Bool {
		var authRef: AuthorizationRef?
		guard AuthorizationCreate(nil, nil, [], &authRef) == errAuthorizationSuccess,
			let authRef
		else { return false }
		defer { AuthorizationFree(authRef, []) }

		return "system.privilege.admin".withCString { name -> Bool in
			var item = AuthorizationItem(
				name: name, valueLength: 0, value: nil, flags: 0)
			return withUnsafeMutablePointer(to: &item) { pointer in
				var rights = AuthorizationRights(count: 1, items: pointer)
				let flags: AuthorizationFlags = [
					.interactionAllowed, .extendRights, .preAuthorize,
				]
				let status = AuthorizationCopyRights(authRef, &rights, nil, flags, nil)
				return status == errAuthorizationSuccess
			}
		}
	}

	// MARK: - Bundle integrity

	/// Watches the app bundle for deletion, renaming or in-place modification.
	///
	/// This cannot prevent any of those — it observes them, so the next launch can warn
	/// that the app is not the one that was enrolled against.
	private func watchBundle() {
		stop()

		let path = bundlePath
		let descriptor = open(path, O_EVTONLY)
		guard descriptor >= 0 else {
			Self.logger.error("Could not watch the app bundle at \(path).")
			return
		}

		// Deletion and renaming only.
		//
		// `.write` and `.attrib` fire constantly for reasons that are not tampering — the
		// OS touches bundles, and a rebuild rewrites the whole thing. Worse, the alert
		// below is modal: showing it from the handler meant the alert's own run loop let
		// more events land, which raised another alert, which... The app sat at 79% CPU
		// doing nothing else, and dragged the window server with it.
		let source = DispatchSource.makeFileSystemObjectSource(
			fileDescriptor: descriptor,
			eventMask: [.delete, .rename],
			queue: .main)

		source.setEventHandler { [weak self] in
			MainActor.assumeIsolated {
				// Once only. This is tamper *evidence*, and the evidence does not improve by
				// being reported repeatedly.
				guard let self,
					!self.bundleWasModified,
					!self.allowingUpdateRelaunch,
					self.bundleWatcher != nil
				else { return }

				self.pendingCheck?.cancel()

				// Wait, then look again, because a *replacement* is not a removal.
				//
				// An update — `build.sh` swapping in a new bundle, or any installer — renames the
				// old bundle out and the new one in. The watcher sees the rename and, before this,
				// raised a critical "Gaze was modified" alert every single time the app was
				// rebuilt. A guard that fires on the normal update path is one people learn to
				// dismiss without reading, which costs exactly the signal it exists to give.
				//
				// A genuine removal leaves nothing at the path a moment later; a swap leaves a
				// valid bundle. Only the first is worth an alert.
				let workItem = DispatchWorkItem { [weak self] in
					MainActor.assumeIsolated {
						guard let self,
							!self.bundleWasModified,
							!self.allowingUpdateRelaunch,
							self.bundleWatcher != nil
						else { return }

						self.pendingCheck = nil

						if FileManager.default.fileExists(atPath: path) {
							Self.logger.notice("App bundle was replaced; re-arming the watcher.")
							// The old descriptor points at the bundle that was renamed away, so it
							// will never report on the new one. Watch the new bundle instead.
							self.stop()
							self.watchBundle()
							return
						}

						self.bundleWasModified = true
						Self.logger.fault("The Gaze app bundle was moved or removed.")
						(self.onTamperAlert ?? { self.warnAboutTampering() })()
					}
				}
				self.pendingCheck = workItem
				DispatchQueue.main.asyncAfter(deadline: .now() + self.debounceDelay, execute: workItem)
			}
		}
		source.setCancelHandler { close(descriptor) }
		source.resume()

		bundleWatcher = source
		openWatcherCount += 1
	}

	private func warnAboutTampering() {
		// A notification, not a modal alert. Blocking the main thread from a file-system
		// event handler is what turned one rebuild into a CPU spin.
		let alert = NSAlert()
		alert.alertStyle = .critical
		alert.messageText = "Gaze was modified"
		alert.informativeText = """
			The Gaze application bundle changed while it was running. If you didn't \
			update or move it, your enrolled face may no longer be trustworthy — remove \
			the enrolment and set it up again.
			"""
		alert.addButton(withTitle: "OK")
		// Deferred, so the event handler returns immediately and the source is free to be
		// cancelled while the alert is up.
		DispatchQueue.main.async {
			_ = MainActor.assumeIsolated { alert.runModal() }
		}
	}
}
