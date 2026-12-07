import AppKit
import AuthenticationServices
import GazeRecognition

@MainActor
open class PasskeyProviderViewController: ASCredentialProviderViewController {
	private let titleLabel = NSTextField(labelWithString: "Gaze AutoFill")
	private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
	private let statusLabel = NSTextField(wrappingLabelWithString: "")
	private let accounts = NSPopUpButton(frame: .zero, pullsDown: false)
	private let actionButton = NSButton(title: "Scan Face", target: nil, action: nil)
	private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
	private var service: PasskeyService?
	private var operation: PasskeyService.Operation?
	private var candidates: [PasskeyService.Operation] = []
	private var job: Task<Void, Never>?
	private var generation = UUID()
	private var configuring = false
	private var finished = false
	private var memoryPressureSource: DispatchSourceMemoryPressure?

	isolated deinit {
		memoryPressureSource?.cancel()
		memoryPressureSource = nil
	}

	override public func loadView() {
		let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 220))
		self.view = view
		preferredContentSize = view.frame.size
		titleLabel.font = .preferredFont(forTextStyle: .title2)
		statusLabel.textColor = .secondaryLabelColor
		accounts.setAccessibilityLabel("Sign-in account")
		accounts.target = self
		accounts.action = #selector(selectAccount)
		actionButton.target = self
		actionButton.action = #selector(confirm)
		actionButton.keyEquivalent = "\r"
		cancelButton.target = self
		cancelButton.action = #selector(cancel)
		cancelButton.keyEquivalent = "\u{1b}"
		let buttons = NSStackView(views: [cancelButton, actionButton])
		buttons.spacing = 8
		let content = NSStackView(views: [titleLabel, subtitleLabel, accounts, statusLabel, buttons])
		content.orientation = .vertical
		content.alignment = .leading
		content.spacing = 12
		content.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(content)
		NSLayoutConstraint.activate([
			content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
			content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
			content.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
			content.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -16),
			subtitleLabel.widthAnchor.constraint(equalTo: content.widthAnchor),
			statusLabel.widthAnchor.constraint(equalTo: content.widthAnchor),
			accounts.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
		])
		installMemoryPressureObserver()
	}

	private func installMemoryPressureObserver() {
		guard memoryPressureSource == nil else { return }
		let source = DispatchSource.makeMemoryPressureSource(
			eventMask: [.warning, .critical],
			queue: .main
		)
		source.setEventHandler { [weak self] in
			MainActor.assumeIsolated {
				guard let self, self.job == nil else { return }
				ModelResidency.unloadAllNow()
			}
		}
		source.resume()
		memoryPressureSource = source
	}

	override public func prepareInterfaceForExtensionConfiguration() {
		reset()
		configuring = true
		titleLabel.stringValue = "Set up Gaze AutoFill"
		subtitleLabel.stringValue = "Open Gaze → Settings → Security to set up Passkeys or add website passwords."
		actionButton.title = "Done"
		actionButton.isEnabled = true
	}

	override public func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
		prepare { try $0.registration(from: registrationRequest) }
	}

	override public func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
		guard credentialRequest is ASPasskeyCredentialRequest else {
			// A direct password request reports the selected identity, without the page URL.
			fail(.credentialIdentityNotFound)
			return
		}
		prepare { try $0.assertion(from: credentialRequest) }
	}

	override public func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
		if credentialRequest is ASPasskeyCredentialRequest {
			fail(.userInteractionRequired)
		} else {
			fail(.credentialIdentityNotFound)
		}
	}

	override public func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
		prepareChoices {
			let passwords = try $0.matchingPasswords(for: serviceIdentifiers)
			guard !passwords.isEmpty else { throw WebsitePasswordError.noAccounts }
			return passwords
		}
	}

	override public func prepareCredentialList(
		for serviceIdentifiers: [ASCredentialServiceIdentifier],
		requestParameters: ASPasskeyCredentialRequestParameters
	) {
		prepareChoices { service in
			let passkeys = (try? service.matchingPasskeys(for: requestParameters)) ?? []
			let passwords = (try? service.matchingPasswords(for: serviceIdentifiers)) ?? []
			guard !passkeys.isEmpty || !passwords.isEmpty else { throw PasskeyError.credentialMissing }
			return passkeys.map { .assert($0, clientDataHash: requestParameters.clientDataHash) } + passwords
		}
	}

	private func prepareChoices(_ read: (PasskeyService) throws -> [PasskeyService.Operation]) {
		reset()
		do {
			let service = try PasskeyService()
			self.service = service
			candidates = try read(service)
			for (index, entry) in candidates.enumerated() {
				let label: String
				switch entry {
				case .assert(let credential, _): label = "\(accountLabel(credential.username)) · Passkey"
				case .password(let account, _): label = "\(accountLabel(account.username)) · Password"
				case .register: continue
				}
				let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
				item.tag = index
				accounts.menu?.addItem(item)
			}
			accounts.selectItem(at: 0)
			accounts.isHidden = candidates.count == 1
			selectAccount()
		} catch { show(error.localizedDescription) }
	}

	override public func viewWillDisappear() {
		job?.cancel()
		job = nil
		generation = UUID()
		ModelResidency.unloadAllNow()
		super.viewWillDisappear()
	}

	private func prepare(_ read: (PasskeyService) throws -> PasskeyService.Operation) {
		reset()
		do {
			let service = try PasskeyService()
			self.service = service
			display(try read(service))
		} catch PasskeyError.excluded {
			fail(.matchedExcludedCredential)
		} catch {
			show(error.localizedDescription)
		}
	}

	private func reset() {
		_ = view
		job?.cancel()
		job = nil
		generation = UUID()
		ModelResidency.unloadAllNow()
		finished = false
		configuring = false
		service = nil
		operation = nil
		candidates = []
		titleLabel.stringValue = "Gaze AutoFill"
		subtitleLabel.stringValue = ""
		statusLabel.stringValue = ""
		accounts.removeAllItems()
		accounts.isHidden = true
		accounts.isEnabled = true
		actionButton.title = "Scan Face"
		actionButton.isEnabled = false
	}

	private func display(_ operation: PasskeyService.Operation) {
		self.operation = operation
		let site: String
		let username: String
		switch operation {
		case .register(_, let identity):
			titleLabel.stringValue = "Create a passkey"
			site = identity.relyingPartyIdentifier
			username = identity.user
		case .assert(let credential, _):
			titleLabel.stringValue = "Sign in with a passkey"
			site = credential.relyingParty
			username = credential.username
		case .password(let credential, let host):
			titleLabel.stringValue = "Fill a website password"
			site = host
			username = credential.username
		}
		let account = accountLabel(username)
		subtitleLabel.stringValue = account.isEmpty ? site : "\(site)\n\(account)"
		statusLabel.stringValue = "Scan your face to continue."
		actionButton.isEnabled = true
	}

	private func show(_ message: String) { statusLabel.stringValue = message }

	private func accountLabel(_ username: String) -> String {
		username.prefix(100).split(whereSeparator: \.isWhitespace).joined(separator: " ")
	}

	@objc private func selectAccount() {
		guard let index = accounts.selectedItem?.tag, candidates.indices.contains(index) else { return }
		display(candidates[index])
	}

	@objc private func confirm() {
		guard !finished, job == nil else { return }
		if configuring {
			finished = true
			extensionContext.completeExtensionConfigurationRequest()
			return
		}
		guard let service, let operation, view.window != nil else { return }
		let requestID = generation
		actionButton.isEnabled = false
		accounts.isEnabled = false
		job = Task { [weak self] in
			guard let self else { return }
			defer {
				if generation == requestID {
					job = nil
					accounts.isEnabled = !finished
					actionButton.isEnabled = !finished
				}
			}
			do {
				let response = try await service.perform(
					operation,
					isCurrent: {
						self.generation == requestID && !self.finished && self.view.window != nil
					}, progress: { self.show($0) })
				guard self.generation == requestID, !Task.isCancelled, view.window != nil else {
					if case .registration(let credential, _) = response { try? PasskeyStore().remove(credential) }
					return
				}
				finished = true
				switch response {
				case .registration(let credential, let response):
					ASCredentialIdentityStore.shared.saveCredentialIdentities(
						[credential.identity()] as [any ASCredentialIdentity],
						completion: nil)
					extensionContext.completeRegistrationRequest(using: response, completionHandler: nil)
				case .assertion(let response):
					extensionContext.completeAssertionRequest(using: response, completionHandler: nil)
				case .password(let response):
					extensionContext.completeRequest(withSelectedCredential: response, completionHandler: nil)
				}
			} catch is CancellationError {
				if generation == requestID { fail(.userCanceled) }
			} catch PasskeyError.excluded {
				if generation == requestID { fail(.matchedExcludedCredential) }
			} catch {
				if generation == requestID { show(error.localizedDescription) }
			}
		}
	}

	@objc private func cancel() {
		guard !finished else { return }
		job?.cancel()
		generation = UUID()
		fail(.userCanceled)
	}

	private func fail(_ code: ASExtensionError.Code) {
		finished = true
		extensionContext.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: code.rawValue))
	}
}
