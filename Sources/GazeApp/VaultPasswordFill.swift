import AppKit
import ApplicationServices
import Carbon
import GazeCore
import GazePasskeys
import GazeSecurity

@MainActor
final class VaultPasswordFill {
	static let enabledKey = "gaze.vaultPasswordFill.enabled"
	static let shortcut = "⌃⌥⌘P"

	private let check: FaceApprovalCheck
	private let vault = LocalFillStorage(scope: .application)
	private var handler: EventHandlerRef?
	private var hotKey: EventHotKeyRef?
	private var running = false

	init(check: FaceApprovalCheck) { self.check = check }

	func synchronize(enabled: Bool) -> Bool {
		if !enabled {
			if let hotKey { UnregisterEventHotKey(hotKey) }
			if let handler { RemoveEventHandler(handler) }
			hotKey = nil
			handler = nil
			return true
		}
		if hotKey != nil { return true }
		var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
		let status = InstallEventHandler(
			GetApplicationEventTarget(),
			{ _, event, context in
				guard let event, let context else { return OSStatus(eventNotHandledErr) }
				var keyID = EventHotKeyID()
				guard
					GetEventParameter(
						event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID),
						nil, MemoryLayout<EventHotKeyID>.size, nil, &keyID) == noErr,
					keyID.signature == 0x4761_7a65, keyID.id == 1
				else { return OSStatus(eventNotHandledErr) }
				MainActor.assumeIsolated {
					let service = Unmanaged<VaultPasswordFill>.fromOpaque(context).takeUnretainedValue()
					Task { await service.fillFocusedVault() }
				}
				return noErr
			}, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
		guard status == noErr else { return false }
		let id = EventHotKeyID(signature: 0x4761_7a65, id: 1)
		if RegisterEventHotKey(
			UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey), id,
			GetApplicationEventTarget(), 0, &hotKey) == noErr
		{
			return true
		}
		_ = synchronize(enabled: false)
		return false
	}

	private func fillFocusedVault() async {
		guard !running, AppServices.executionPolicy == .normal else { return }
		guard AutofillConsoleSession.current() != nil else { return }
		guard let app = NSWorkspace.shared.frontmostApplication else { return }
		if app.bundleIdentifier == "com.apple.Passwords" {
			show("Unlock Apple Passwords with macOS authentication.")
			return
		}
		guard let identifier = app.bundleIdentifier, let target = AppFillTargets.Vault(rawValue: identifier),
			AppFillTargets.isSigned(pid: app.processIdentifier, identifiers: [identifier], team: target.team)
		else { return }
		guard AXIsProcessTrusted() else {
			show("Allow Gaze in System Settings → Privacy & Security → Accessibility.")
			return
		}
		guard let field = VaultField.capture(in: app) else {
			show(
				"Select an empty password field in \(target.title). Its current window must allow Accessibility to fill it."
			)
			return
		}
		let item: WebsitePasswordAccount
		let profile: PasskeyProfile
		do {
			guard let account = try vault.candidates(host: identifier).first else {
				show("Add a password and choose a face for \(target.title) in Gaze Settings → Security.")
				return
			}
			item = account
			profile = try vault.profile(for: account, target: identifier)
		} catch {
			show("Gaze could not read the saved vault password.")
			return
		}
		running = true
		defer { running = false }
		let details = FaceApprovalCheck.Details(
			name: target.title, action: "Fill the selected vault password field", rows: [])
		let outcome = await check.run(
			subject: target.title, details: details, verificationFace: profile.face,
			isStillWanted: { self.hotKey != nil && field.hasFocus(in: app) },
			onApproved: {
				guard hotKey != nil, field.hasFocus(in: app),
					AppFillTargets.isSigned(pid: app.processIdentifier, identifiers: [identifier], team: target.team),
					let password = try? vault.password(afterVerifying: item, target: identifier),
					field.isCurrent(in: app)
				else { return false }
				return field.write(password)
			})
		if outcome == .unavailable { show("Gaze could not start face verification for \(target.title).") }
	}

	private func show(_ message: String) {
		let alert = NSAlert()
		alert.messageText = "Gaze Vault Password Fill"
		alert.informativeText = message
		alert.addButton(withTitle: "OK")
		alert.runModal()
	}
}

// Captures the application window and opaque AX element. Apple Passwords and
// isolated system authentication dialogs are never destinations for this path.
private struct VaultField {
	let field: AXUIElement
	let window: AXUIElement

	@MainActor
	private static func focused(in running: NSRunningApplication) -> Self? {
		let pid = running.processIdentifier
		guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !running.isTerminated else {
			return nil
		}
		let app = AXUIElementCreateApplication(pid)
		AXUIElementSetMessagingTimeout(app, 0.25)
		let system = AXUIElementCreateSystemWide()
		var fieldPID: pid_t = 0
		guard let field = element(system, kAXFocusedUIElementAttribute),
			AXUIElementGetPid(field, &fieldPID) == .success,
			fieldPID == pid, let window = element(app, kAXFocusedWindowAttribute)
		else { return nil }
		return Self(field: field, window: window)
	}

	@MainActor
	static func capture(in running: NSRunningApplication) -> Self? {
		guard let target = focused(in: running) else { return nil }
		let (field, window) = (target.field, target.window)
		guard let fieldWindow = element(field, kAXWindowAttribute), CFEqual(fieldWindow, window),
			value(field, kAXRoleAttribute) as? String == kAXTextFieldRole,
			value(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole,
			isLocalField(field, in: window, appBundle: running.bundleURL)
		else { return nil }
		var settable = DarwinBoolean(false)
		guard AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable) == .success,
			settable.boolValue, isEmpty(field)
		else { return nil }
		return .init(field: field, window: window)
	}

	// Poll identity while scanning. Recheck the full AX hierarchy before writing.
	@MainActor
	func hasFocus(in app: NSRunningApplication) -> Bool {
		guard let current = Self.focused(in: app) else { return false }
		return CFEqual(current.field, field) && CFEqual(current.window, window)
	}

	@MainActor
	func isCurrent(in app: NSRunningApplication) -> Bool {
		guard let current = Self.capture(in: app) else { return false }
		return CFEqual(current.field, field) && CFEqual(current.window, window)
	}

	func write(_ password: String) -> Bool {
		AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, password as CFString) == .success
	}

	private static func isEmpty(_ field: AXUIElement) -> Bool {
		if let count = value(field, "AXNumberOfCharacters") as? NSNumber { return count.intValue == 0 }
		return (value(field, kAXValueAttribute) as? String)?.isEmpty == true
	}

	private static func isLocalField(_ field: AXUIElement, in window: AXUIElement, appBundle: URL?) -> Bool {
		var cursor = field
		var insideWebArea = false
		for _ in 0..<40 {
			if CFEqual(cursor, window) { return true }
			if value(cursor, kAXRoleAttribute) as? String == "AXWebArea" {
				let raw = value(cursor, kAXURLAttribute)
				let address = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
				// Some Electron builds put the UI inside the signed application's
				// bundled files. Reject remote, unknown and nested web content.
				guard !insideWebArea, let address, address.isFileURL, address.host?.isEmpty != false, let appBundle,
					address.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(
						appBundle.standardizedFileURL.resolvingSymlinksInPath().path + "/Contents/Resources/")
				else { return false }
				insideWebArea = true
			}
			guard let parent = element(cursor, kAXParentAttribute) else { return false }
			cursor = parent
		}
		return false
	}

	private static func element(_ object: AXUIElement, _ attribute: String) -> AXUIElement? {
		guard let item = value(object, attribute), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
		let result = unsafeDowncast(item, to: AXUIElement.self)
		AXUIElementSetMessagingTimeout(result, 0.25)
		return result
	}

	private static func value(_ object: AXUIElement, _ attribute: String) -> CFTypeRef? {
		var result: CFTypeRef?
		return AXUIElementCopyAttributeValue(object, attribute as CFString, &result) == .success ? result : nil
	}
}
