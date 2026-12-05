import AppKit
import ApplicationServices
import GazeCore
import Security
import os

extension AdminPromptApproval {

	// MARK: - Finding a prompt

	internal func poll() {
		if let pausedUntil {
			guard ContinuousClock.now >= pausedUntil else { return }
			self.pausedUntil = nil
		}
		guard isMonitoringActive, !busy, let check, AXIsProcessTrusted(), AutofillConsoleSession.current() != nil else {
			if !busy { handled.removeAll() }
			return
		}
		guard !check.isBusy else { return }
		let agentPIDs = runningSecurityAgentsProvider()
		guard !agentPIDs.isEmpty else {
			handled.removeAll()
			return
		}
		for pid in agentPIDs {
			guard
				let prompt = Self.prompts(in: pid).first(where: { candidate in
					!handled.contains(where: { CFEqual($0, candidate.window) })
				})
			else { continue }
			handled.append(prompt.window)
			guard Self.isAppleSecurityAgent(pid: prompt.pid) else {
				Self.logger.error(
					"A password prompt came from a process that isn't Apple's SecurityAgent; ignoring it.")
				continue
			}
			// Re-read on every prompt rather than trusting the cached setting alone.
			guard Preferences.adminPromptApprovalIsStored() else {
				Self.logger.notice("Not handling the admin prompt: the setting is not confirmed in the keychain.")
				continue
			}
			let candidate: PrecheckedPrompt
			switch Self.precheck(prompt) {
			case .refused(let reason):
				Self.logger.notice("Not handling the admin prompt: \(reason, privacy: .public)")
				continue
			case .matched(let matched):
				candidate = matched
			}
			busy = true
			approveGeneration &+= 1
			let generation = approveGeneration
			approveTask = Task { [weak self] in
				guard let self else { return }
				defer {
					if self.approveGeneration == generation {
						self.busy = false
						self.approveTask = nil
					}
				}
				switch await Self.finishEvaluation(candidate) {
				case .refused(let reason):
					guard !Task.isCancelled else { return }
					Self.logger.notice("Not handling the admin prompt: \(reason, privacy: .public)")
				case .allowed(let requester):
					guard !Task.isCancelled, self.isMonitoringActive, self.approveGeneration == generation else {
						return
					}
					await self.approve(prompt, requester: requester)
				}
			}
			return
		}
	}

	internal static func prompts(in pid: pid_t) -> [Prompt] {
		let app = AXUIElementCreateApplication(pid)
		var found: [Prompt] = []
		for window in elements(app, kAXWindowsAttribute) {
			var secure: AXUIElement?
			var usePasswordButton: AXUIElement?
			var userName: String?
			var texts: [String] = []
			var others: [String] = []
			walk(window, depth: 0) { element in
				let role = string(element, kAXRoleAttribute)
				for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
					if let text = string(element, attribute), !text.isEmpty { others.append(text) }
				}
				switch role {
				case kAXTextFieldRole:
					if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole {
						secure = element
					} else if userName == nil {
						userName = string(element, kAXValueAttribute)
					}
				case kAXStaticTextRole:
					if let text = string(element, kAXValueAttribute) { texts.append(text) }
				case kAXButtonRole:
					if usePasswordButton == nil {
						let title = string(element, kAXTitleAttribute) ?? string(element, kAXDescriptionAttribute)
						if title == "Use Password…" || title == "Use Password..." { usePasswordButton = element }
					}
				default: break
				}
			}
			// Gaze's own Touch ID prompts guard its settings; approving them with the
			// face they protect would make them pointless.
			guard !(texts + others).contains(where: { $0.contains("Gaze") }) else { continue }
			if let secure {
				guard let userName,
					userName == NSUserName() || userName == NSFullUserName()
				else { continue }
				found.append(
					Prompt(
						pid: pid, window: window, field: secure, usePasswordButton: usePasswordButton,
						texts: texts, otherStrings: others))
				continue
			}
			// Touch ID layout: no password field yet, so no user name to check; the
			// name check runs again once the button reveals the password field.
			guard let button = usePasswordButton else { continue }
			found.append(
				Prompt(
					pid: pid, window: window, field: nil, usePasswordButton: button,
					texts: texts, otherStrings: others))
		}
		return found
	}

	/// Apple-signed and identified as SecurityAgent: a lookalike window from any other
	/// process never gets the password.
	internal static func isAppleSecurityAgent(pid: pid_t) -> Bool {
		var code: SecCode?
		let attributes = [kSecGuestAttributePid: pid] as CFDictionary
		guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
			let code,
			let requirement = securityAgentRequirement.value
		else { return false }
		return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
	}

	/// Fast synchronous checks on MainActor before off-main signature verification.
	private static func precheck(_ prompt: Prompt) -> PrecheckResult {
		let title: AdminPromptRules.Title
		switch AdminPromptRules.evaluate(staticTexts: prompt.texts, otherStrings: prompt.otherStrings) {
		case .refused(let reason): return .refused(reason)
		case .allowed(let parsed): title = parsed
		}
		let name = title.name
		if riskyRequesterNames.contains(name.lowercased()) {
			return .refused("scripting tools are never approved")
		}
		let matches = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
		guard !matches.isEmpty else { return .refused("no running app matches the requester") }
		guard matches.count == 1, let match = matches.first else {
			return .refused("more than one running app matches the requester")
		}
		guard let bundleURL = match.bundleURL else { return .refused("the requesting app has no bundle") }
		let url = bundleURL.resolvingSymlinksInPath().standardizedFileURL
		let requiresAppleOnly = appleRequesterNames.contains(name.lowercased())
		return .matched(
			PrecheckedPrompt(
				title: title,
				matchPID: match.processIdentifier,
				matchBundleID: match.bundleIdentifier,
				bundleURL: url,
				requiresAppleOnly: requiresAppleOnly
			))
	}

	/// Completes prompt evaluation with off-MainActor code-sign verification, path rules,
	/// volume check, and frontmost requester validation.
	private static func finishEvaluation(_ candidate: PrecheckedPrompt) async -> Evaluation {
		let url = candidate.bundleURL
		let requiresAppleOnly = candidate.requiresAppleOnly
		let signature = await Task.detached(priority: .userInitiated) {
			Self.verifyBundleSignature(url: url, requiresAppleOnly: requiresAppleOnly)
		}.value
		guard !Task.isCancelled else {
			return .refused("the admin prompt check was cancelled")
		}
		let signer: String
		switch signature {
		case .refused(let reason):
			return .refused(reason)
		case .valid(let verifiedSigner):
			signer = verifiedSigner
		}
		let path = url.path
		if requiresAppleOnly {
			guard path.hasPrefix("/System/") || path.hasPrefix("/Applications/") else {
				return .refused("the requesting app is outside the system and applications folders")
			}
		} else {
			if let reason = AdminPromptRules.pathRefusal(path, home: realHome) { return .refused(reason) }
			guard isOnApplicationsVolume(url) else {
				return .refused("the requesting app is on a different volume from its Applications folder")
			}
		}
		guard let frontPID = frontmostPID,
			candidate.matchPID == frontPID,
			candidate.matchBundleID == frontmostBundleID
		else {
			return .refused("requester was not the app in front")
		}
		return .allowed(Requester(title: candidate.title, path: path, signer: signer))
	}

	/// Whether Gaze may handle this prompt. Never filled: prompts whose title is
	/// not in Apple's wording or that carry any other text (an app can add its own
	/// through the authorization environment), scripts, shells and scripting tools,
	/// anything not currently running as a signed app, unsigned or tampered apps,
	/// duplicated names, Apple names claimed from outside /System/ or /Applications/
	/// or without an Apple signature, other apps outside an Applications folder, and
	/// requesters that were not the app in front.
	internal static func evaluate(_ prompt: Prompt) async -> Evaluation {
		switch precheck(prompt) {
		case .refused(let reason):
			return .refused(reason)
		case .matched(let candidate):
			return await finishEvaluation(candidate)
		}
	}

	internal static var realHome: String {
		FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
	}

	/// A disk image mounted inside an Applications folder sits on its own volume;
	/// the app must share the volume of the folder it claims to be in.
	private static func isOnApplicationsVolume(_ url: URL) -> Bool {
		let home = realHome
		let folder =
			url.path.hasPrefix("/Applications/")
			? URL(fileURLWithPath: "/Applications")
			: URL(fileURLWithPath: home).appendingPathComponent("Applications")
		guard let appVolume = try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
			let folderVolume = try? folder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
		else { return false }
		return appVolume.isEqual(folderVolume)
	}

	/// Verifies the requesting bundle's signature once off-MainActor using cached requirements.
	package nonisolated static func verifyBundleSignature(url: URL, requiresAppleOnly: Bool) -> SignatureResult {
		let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
		var code: SecStaticCode?
		guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
			return .refused(
				requiresAppleOnly
					? "the requesting app is not Apple-signed" : "the requesting app is not signed and notarized")
		}
		if requiresAppleOnly {
			guard let requirement = appleRequirement.value,
				SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
			else {
				return .refused("the requesting app is not Apple-signed")
			}
			return .valid(signer: "Apple")
		}
		guard let requirement = appleOrNotarizedRequirement.value,
			SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
		else {
			return .refused("the requesting app is not signed and notarized")
		}
		if let appleOnly = appleRequirement.value,
			SecStaticCodeCheckValidity(code, flags, appleOnly) == errSecSuccess
		{
			return .valid(signer: "Apple")
		}
		return .valid(signer: signerName(from: code) ?? "Unknown developer")
	}

	/// The developer as the signature names it, e.g. "Example Inc (ABCDE12345)".
	nonisolated private static func signerName(from code: SecStaticCode) -> String? {
		var info: CFDictionary?
		guard
			SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
			let dict = info as? [String: Any]
		else { return nil }
		let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
		if let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
			let leaf = certificates.first,
			let summary = SecCertificateCopySubjectSummary(leaf) as String?
		{
			let prefix = "Developer ID Application: "
			let name = summary.hasPrefix(prefix) ? String(summary.dropFirst(prefix.count)) : summary
			if let team, !name.contains(team) { return "\(name) (\(team))" }
			return name
		}
		return team
	}
}
