import AppKit
import ApplicationServices
import CoreGraphics
import GazeCore
import os

extension AdminPromptApproval {

	// MARK: - Approving

	internal func approve(_ prompt: Prompt, requester: Requester) async {
		guard let check, (try? PasswordVault.containsPassword()) == true, !PasswordVault.isStale else { return }
		let name = requester.title.name
		let subject = "\(name) \(requester.title.action)"
		let details = FaceApprovalCheck.Details(
			name: name, action: requester.title.action,
			rows: [
				(label: "Location", value: AdminPromptRules.abbreviated(requester.path, home: Self.realHome)),
				(label: "Signed by", value: requester.signer),
			])
		let outcome = await check.run(
			subject: subject, details: details,
			isStillWanted: { [weak self] in self?.isMonitoringActive == true && Self.isOpen(prompt.window) },
			onApproved: { [weak self] in
				guard let self else { return false }
				return await self.confirmAndFill(prompt, requester: requester)
			})
		guard !Task.isCancelled else { return }
		Self.logger.notice("Admin prompt check ended: \(String(describing: outcome), privacy: .public)")
		switch outcome {
		case .approved:
			declines = 0
		case .cancelled, .failed:
			declines += 1
			if declines >= 2 {
				declines = 0
				pausedUntil = ContinuousClock.now.advanced(by: .seconds(300))
				syncTimerState()
				Self.logger.notice(
					"Two admin prompts in a row were declined; not handling admin prompts for 5 minutes.")
			}
		case .unavailable:
			break
		}
	}

	/// Runs only after the face and nod passed. Reveals the password field if the
	/// prompt is the Touch ID layout, then fills only if the window is the same one
	/// that was checked and still passes every check.
	private func confirmAndFill(_ prompt: Prompt, requester: Requester) async -> Bool {
		var current = Self.prompts(in: prompt.pid).first { CFEqual($0.window, prompt.window) }
		if current?.field == nil {
			guard let button = current?.usePasswordButton ?? prompt.usePasswordButton else { return false }
			current = await waitForPasswordField(in: prompt, pressing: button)
		}
		guard let current, current.field != nil, CFEqual(current.window, prompt.window) else {
			Self.logger.notice("The checked prompt did not show its password field; not filling.")
			return false
		}
		if !handled.contains(where: { CFEqual($0, current.window) }) { handled.append(current.window) }
		guard isMonitoringActive, Preferences.adminPromptApprovalIsStored(), Self.isAppleSecurityAgent(pid: current.pid)
		else {
			return false
		}
		switch await Self.evaluate(current) {
		case .refused(let reason):
			Self.logger.notice("The prompt changed after the face check (\(reason, privacy: .public)); not filling.")
			return false
		case .allowed(let again):
			guard again.title == requester.title, again.path == requester.path, again.signer == requester.signer else {
				Self.logger.notice("The prompt's requester changed after the face check; not filling.")
				return false
			}
		}
		return fill(current)
	}

	private static func passwordFieldPrompt(matching prompt: Prompt) -> Prompt? {
		prompts(in: prompt.pid).first {
			CFEqual($0.window, prompt.window) && $0.field != nil
		}
	}

	private func waitForPasswordField(in prompt: Prompt, pressing button: AXUIElement) async -> Prompt? {
		let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		let axObserver = ManagedAXObserver.create(
			pid: prompt.pid,
			notifications: [
				kAXFocusedUIElementChangedNotification,
				kAXLayoutChangedNotification,
				kAXWindowCreatedNotification,
			],
			onEvent: { _ in
				_ = continuation.yield(())
			}
		)
		var fallbackTicker: Task<Void, Never>?
		defer {
			fallbackTicker?.cancel()
			axObserver?.invalidate()
			continuation.finish()
		}

		AXUIElementPerformAction(button, kAXPressAction as CFString)

		if let ready = Self.passwordFieldPrompt(matching: prompt) {
			return ready
		}

		let deadline = ContinuousClock.now.advanced(by: .seconds(2))
		fallbackTicker = Task { @MainActor in
			while !Task.isCancelled {
				let remaining = ContinuousClock.now.duration(to: deadline)
				if remaining <= .zero {
					continuation.finish()
					return
				}
				try? await Task.sleep(for: min(.milliseconds(250), remaining))
				if Task.isCancelled { return }
				_ = continuation.yield(())
			}
		}

		for await _ in events {
			guard !Task.isCancelled, isMonitoringActive else { return nil }
			if let ready = Self.passwordFieldPrompt(matching: prompt) {
				return ready
			}
			if ContinuousClock.now >= deadline {
				return nil
			}
		}
		return nil
	}

	/// Sets the password via the accessibility value and presses the prompt's
	/// default button, falling back to keystrokes only if setting the value
	/// fails, with the system-wide focused element re-checked before each
	/// posted event so the password can never land in another app.
	@discardableResult
	private func fill(_ prompt: Prompt) -> Bool {
		guard let field = prompt.field else { return false }
		let systemWide = AXUIElementCreateSystemWide()
		var focused: CFTypeRef?
		guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
			let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
			CFEqual(unsafeDowncast(focused, to: AXUIElement.self), field)
		else {
			Self.logger.notice("The prompt's password field lost focus; not typing.")
			return false
		}
		do {
			guard let password = try PasswordVault.password() else { return false }
			if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, password as CFString) == .success {
				var readable = false
				var nonEmpty = false
				var countValue: CFTypeRef?
				if AXUIElementCopyAttributeValue(field, "AXNumberOfCharacters" as CFString, &countValue) == .success {
					readable = true
					if let n = countValue as? Int {
						nonEmpty = n > 0
					} else if let n = countValue as? NSNumber {
						nonEmpty = n.intValue > 0
					}
				} else {
					var value: CFTypeRef?
					if AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value) == .success,
						let text = value as? String
					{
						readable = true
						nonEmpty = !text.isEmpty
					}
				}
				guard !readable || nonEmpty else {
					Self.logger.notice("The prompt's password field did not take the value; not submitting.")
					return false
				}
				if let button = Self.defaultButton(in: prompt.window) {
					AXUIElementPerformAction(button, kAXPressAction as CFString)
				} else {
					Self.logger.notice("The prompt has no default button; leaving it for the user to submit.")
				}
				Self.logger.notice("Admin prompt filled after a face check.")
				return true
			}
			let events = try Keystrokes.clearFieldEvents() + Keystrokes.passwordEvents(password)
			guard CGPreflightPostEventAccess() else { return false }
			for event in events {
				var current: CFTypeRef?
				guard
					AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &current)
						== .success,
					let current, CFGetTypeID(current) == AXUIElementGetTypeID(),
					CFEqual(unsafeDowncast(current, to: AXUIElement.self), field)
				else {
					Self.logger.notice("The prompt's password field lost focus while typing; stopped.")
					return false
				}
				event.post(tap: .cghidEventTap)
			}
			Self.logger.notice("Admin prompt filled after a face check.")
			return true
		} catch {
			Self.logger.error("Could not fill the admin prompt: \(error.localizedDescription, privacy: .public)")
			return false
		}
	}

	/// The prompt's submit button: the window's default button, a button marked
	/// as the default, or a known submit title.
	private static func defaultButton(in window: AXUIElement) -> AXUIElement? {
		var def: CFTypeRef?
		if AXUIElementCopyAttributeValue(window, kAXDefaultButtonAttribute as CFString, &def) == .success,
			let def, CFGetTypeID(def) == AXUIElementGetTypeID()
		{
			return unsafeDowncast(def, to: AXUIElement.self)
		}
		let titles: Set<String> = ["Allow Access", "OK", "Unlock", "Install Software", "Modify Configuration"]
		var titled: AXUIElement?
		var marked: AXUIElement?
		walk(window, depth: 0) { element in
			guard string(element, kAXRoleAttribute) == kAXButtonRole else { return }
			if marked == nil {
				if string(element, kAXSubroleAttribute) == "AXDefaultButton" {
					marked = element
				} else {
					var flag: CFTypeRef?
					if AXUIElementCopyAttributeValue(element, "AXDefaultButton" as CFString, &flag) == .success {
						if let b = flag as? Bool, b {
							marked = element
						} else if let n = flag as? NSNumber, n.boolValue {
							marked = element
						}
					}
				}
			}
			if titled == nil, let title = string(element, kAXTitleAttribute), titles.contains(title) {
				titled = element
			}
		}
		return marked ?? titled
	}

	// MARK: - Accessibility helpers

	/// Whether the window still exists: a closed window's element stops answering.
	internal static func isOpen(_ window: AXUIElement) -> Bool {
		var value: CFTypeRef?
		return AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &value) == .success
	}

	internal static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
		var value: CFTypeRef?
		guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
		return value as? [AXUIElement] ?? []
	}

	internal static func string(_ element: AXUIElement, _ attribute: String) -> String? {
		var value: CFTypeRef?
		guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
		return value as? String
	}

	internal static func walk(_ element: AXUIElement, depth: Int, _ visit: (AXUIElement) -> Void) {
		guard depth < 12 else { return }
		visit(element)
		for child in elements(element, kAXChildrenAttribute) { walk(child, depth: depth + 1, visit) }
	}
}
