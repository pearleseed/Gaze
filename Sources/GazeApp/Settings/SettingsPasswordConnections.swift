import AppKit
import GazeCamera
import GazeCore
import GazeDesign
import GazePasskeys
import GazeRecognition
import GazeSecurity
import SwiftUI

struct SettingsBrowserConnectionSection: View {
	let enrollment: FaceEnrollmentStore
	let cameraGranted: Bool
	@State private var connected: Set<AppFillTargets.Browser> = []
	@State private var installedBrowsers: [AppFillTargets.Browser] = []
	@State private var health: BrowserConnectionHealth?
	@State private var showHealthDetails = false
	@State private var copiedURLMessage: String?
	@State private var pending = false
	@State private var message: String?
	@State private var settings = Preferences.shared
	@State private var refreshCoalescer = ExternalRefreshCoalescer()

	private var otherBrowsers: [AppFillTargets.Browser] {
		let installed = Set(installedBrowsers)
		return AppFillTargets.Browser.allCases.filter { !installed.contains($0) }
	}

	private var primaryBrowser: AppFillTargets.Browser {
		AppFillTargets.Browser.allCases.first(where: { connected.contains($0) })
			?? installedBrowsers.first
			?? .chrome
	}

	private var hasBuiltInFace: Bool {
		enrollment.faces.filter(\.isEnabled).contains { face in
			(try? CameraDevice.trusted(pinnedID: face.cameraID)) != nil
		}
	}

	private var healthSummaryDetail: String {
		guard let health else {
			return "Verify the extension bundle, browser registration, camera, and face setup."
		}
		return health.isReady
			? "All browser connection checks passed."
			: "Some requirements need attention before using the extension."
	}

	var body: some View {
		let folder = BrowserPasswordConnection.extensionFolder
		return SettingsSection(
			title: "Browser Connection",
			info:
				"Choose which browsers can use Gaze Browser Companion to fill passwords, generate 2FA codes, and protect sites."
		) {
			ForEach(installedBrowsers) { browser in
				browserRow(browser, folderAvailable: folder != nil)
				RowDivider()
			}
			if !otherBrowsers.isEmpty {
				DisclosureGroup("Other Supported Browsers") {
					VStack(spacing: 0) {
						ForEach(otherBrowsers) { browser in
							RowDivider()
							browserRow(browser, folderAvailable: folder != nil)
						}
					}
					.padding(.horizontal, -Theme.rowInset)
				}
				.settingsDisclosureRow()
				RowDivider()
			}
			SettingRow(
				title: "Browser Extension",
				detail: folder == nil
					? "The extension is missing from this build."
					: "1. Open \(primaryBrowser.extensionsPageURL) and turn on Developer mode.\n2. Click Load unpacked and select the BrowserExtension folder.\n3. Connect your browser above to verify Gaze.",
				symbol: "puzzlepiece.extension", symbolTint: folder == nil ? Theme.warning : nil
			) {
				HStack(spacing: 6) {
					Button("Copy Extensions URL") {
						let url = primaryBrowser.extensionsPageURL
						NSPasteboard.general.clearContents()
						NSPasteboard.general.setString(url, forType: .string)
						copiedURLMessage = "Copied \(url) to the clipboard."
					}
					.gazeButton()
					.fixedSize()
					Button("Reveal in Finder") {
						guard let folder else { return }
						NSWorkspace.shared.activateFileViewerSelecting([folder])
					}
					.gazeButton()
					.fixedSize()
					.disabled(folder == nil)
				}
			}
			if let copiedURLMessage {
				StatusLine(kind: .ok, message: copiedURLMessage)
			}
			RowDivider()
			SettingRow(
				title: "Connection Health", detail: healthSummaryDetail,
				symbol: health?.isReady == true ? "checkmark.shield" : "stethoscope",
				symbolTint: health?.isReady == true ? Theme.faceID : nil
			) {
				Button("Check Connection") {
					showHealthDetails = true
					refreshHealth()
				}
				.gazeButton()
				.fixedSize()
			}
			if showHealthDetails, let health {
				VStack(spacing: 0) {
					StatusLine(
						kind: health.extensionPresent ? .ok : .error,
						message: health.extensionPresent
							? "Extension folder is bundled with Gaze."
							: "BrowserExtension folder is missing from this build."
					)
					StatusLine(
						kind: health.registeredBrowsers.isEmpty ? .warning : .ok,
						message: health.registeredBrowsers.isEmpty
							? "No supported browser is connected yet."
							: "Connected: \(health.registeredBrowsers.map(\.title).joined(separator: ", "))."
					)
					StatusLine(
						kind: health.cameraAuthorized ? .ok : .warning,
						message: health.cameraAuthorized
							? "Camera permission is allowed."
							: "Camera access is not allowed. Enable Camera in Permissions below."
					)
					StatusLine(
						kind: health.hasBuiltInFace ? .ok : .warning,
						message: health.hasBuiltInFace
							? "An active face is enrolled with the built-in camera."
							: "Enroll or enable a face with your Mac’s built-in camera."
					)
					StatusLine(
						kind: (!health.isPaused && !health.isLockedOut) ? .ok : .warning,
						message: health.isLockedOut
							? "Face verification is locked out. Unlock with your Mac password first."
							: (health.isPaused
								? "Gaze is paused. Resume Gaze in the Face pane."
								: "Gaze is active and ready for browser verification.")
					)
				}
			}
			if let message {
				RowDivider()
				SettingRow(
					title: "Couldn’t Update Connection", detail: message,
					symbol: "exclamationmark.triangle", symbolTint: Theme.warning
				) { EmptyView() }
			}
		}
		.onAppear { reload() }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload()
		}
		.onDisappear { refreshCoalescer.reset() }
		.onChange(of: cameraGranted) { _, _ in
			if showHealthDetails { refreshHealth() }
		}
		.onChange(of: enrollment.faces.map { "\($0.id)-\($0.isEnabled)-\($0.cameraID)" }) { _, _ in
			if showHealthDetails { refreshHealth() }
		}
		.onChange(of: settings.isPaused) { _, _ in
			if showHealthDetails { refreshHealth() }
		}
	}

	private func browserRow(_ browser: AppFillTargets.Browser, folderAvailable: Bool) -> some View {
		let registered = connected.contains(browser)
		return SettingRow(
			title: browser.title,
			detail: registered ? "Gaze is registered for this browser." : "Connect to use Gaze in this browser.",
			symbol: "globe"
		) {
			Button(registered ? "Disconnect" : "Connect") { change(browser) }
				.gazeButton()
				.fixedSize()
				.disabled(pending || !folderAvailable)
		}
	}

	private func reload(force: Bool = false) {
		guard refreshCoalescer.shouldRefresh(force: force) else { return }
		installedBrowsers = AppFillTargets.Browser.allCases.filter(\.isInstalled)
		connected = Set(AppFillTargets.Browser.allCases.filter(BrowserPasswordConnection.isRegistered))
		if showHealthDetails {
			refreshHealth()
		}
	}

	private func refreshHealth() {
		let lockout = LockoutManager()
		_ = lockout.refreshAndMayAttempt()
		health = BrowserPasswordConnection.checkHealth(
			hasBuiltInFace: hasBuiltInFace,
			cameraAuthorized: cameraGranted,
			isPaused: settings.isPaused,
			isLockedOut: lockout.isLockedOut
		)
	}

	private func change(_ browser: AppFillTargets.Browser) {
		pending = true
		Task {
			defer { pending = false }
			guard await BiometricGate.require(.configureBrowserFill) else { return }
			do {
				if connected.contains(browser) {
					try BrowserPasswordConnection.unregister(browser)
				} else {
					try BrowserPasswordConnection.register(browser)
				}
				message = nil
				reload(force: true)
			} catch { message = error.localizedDescription }
		}
	}
}

struct SettingsVaultPasswordsSection: View {
	let enrollment: FaceEnrollmentStore
	let accessibilityGranted: Bool
	private let storage = LocalFillStorage(scope: .application)
	@AppStorage(VaultPasswordFill.enabledKey) private var enabled = false
	@State private var accounts: [WebsitePasswordStore.Listing] = []
	@State private var draft: VaultPasswordEditor.Draft?
	@State private var deletion: WebsitePasswordAccount?
	@State private var message: String?
	@State private var pending = false
	@State private var refreshCoalescer = ExternalRefreshCoalescer()

	private var activeFaces: [FaceEnrollment] { enrollment.faces.filter(\.isEnabled) }

	var body: some View {
		SettingsSection(
			title: "Desktop Vault Passwords",
			info:
				"Choose an empty password field in a supported desktop app. Press \(VaultPasswordFill.shortcut), then verify your face."
		) {
			SettingRow(
				title: "Vault Password Shortcut",
				detail: accessibilityGranted
					? "Use \(VaultPasswordFill.shortcut) in 1Password or Bitwarden."
					: "Allow Gaze in macOS Accessibility before using the shortcut.", symbol: "keyboard"
			) {
				Toggle("Vault Password Shortcut", isOn: Binding(get: { enabled }, set: setEnabled))
					.labelsHidden().toggleStyle(.switch).disabled(pending)
			}
			ForEach(AppFillTargets.Vault.allCases) { target in
				RowDivider(inset: 0)
				vaultRow(target)
			}
			RowDivider(inset: 0)
			SettingRow(
				title: "Apple Passwords", detail: "Use the macOS authentication prompt to unlock.",
				symbol: "lock.shield"
			) { EmptyView() }
			if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
		}
		.onAppear { reload() }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload()
		}
		.onChange(of: activeFaces.map(\.id)) { _, _ in reload(force: true) }
		.onDisappear { refreshCoalescer.reset() }
		.sheet(item: $draft) { draft in
			VaultPasswordEditor(draft: draft, faces: activeFaces) { password, faceID in
				guard await BiometricGate.require(.saveVaultPassword) else { throw CancellationError() }
				guard let face = activeFaces.first(where: { $0.id == faceID }) else {
					throw WebsitePasswordError.faceUnavailable
				}
				try storage.save(
					target: draft.target.rawValue, username: draft.target.title, password: password,
					face: face, replacing: draft.account)
				message = nil
				reload(force: true)
			}
		}
		.confirmationDialog(
			"Delete this vault password?",
			isPresented: Binding(
				get: { deletion != nil },
				set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion
		) { account in
			Button("Delete Password", role: .destructive) { remove(account) }
		} message: { account in
			Text("This removes the copy saved in Gaze for \(account.username).")
		}
	}

	private func vaultRow(_ target: AppFillTargets.Vault) -> some View {
		let item = accounts.first { $0.account.host == target.rawValue }
		let face = item.flatMap { listing in activeFaces.first(where: { $0.id == listing.account.faceID }) }
		let detail =
			item.map { ($0.canFill ? face?.name : nil) ?? "Face needs reassignment" } ?? "No password saved in Gaze."
		return SettingRow(title: target.title, detail: detail, symbol: "lock") {
			Button(item == nil ? "Add Password…" : "Edit…") { draft = .init(target: target, account: item?.account) }
				.gazeButton().disabled(activeFaces.isEmpty || pending)
			if let item {
				Button("Delete…", role: .destructive) { deletion = item.account }.gazeButton().disabled(pending)
			}
		}
	}

	private func reload(force: Bool = false) {
		guard refreshCoalescer.shouldRefresh(force: force) else { return }
		do { accounts = try storage.list() } catch {
			accounts = []
			message = error.localizedDescription
		}
	}

	private func setEnabled(_ value: Bool) {
		guard !pending else { return }
		pending = true
		Task {
			defer { pending = false }
			guard await BiometricGate.require(.configureVaultFill) else { return }
			enabled = value
			if AppServices.shared.syncVaultPasswordFill() {
				message = nil
			} else {
				enabled = false
				message = "Gaze could not register \(VaultPasswordFill.shortcut)."
			}
		}
	}

	private func remove(_ account: WebsitePasswordAccount) {
		pending = true
		Task {
			defer { pending = false }
			guard await BiometricGate.require(.deleteVaultPassword) else { return }
			do {
				try storage.remove(account)
				message = nil
				reload(force: true)
			} catch {
				message = error.localizedDescription
				reload(force: true)
			}
		}
	}
}

private struct VaultPasswordEditor: View {
	struct Draft: Identifiable {
		var id: String { target.id }
		let target: AppFillTargets.Vault
		let account: WebsitePasswordAccount?
	}

	let draft: Draft
	let faces: [FaceEnrollment]
	let save: (String?, UUID) async throws -> Void
	@Environment(\.dismiss) private var dismiss
	@State private var faceID: UUID?
	@State private var password = ""
	@State private var message: String?
	@State private var saving = false

	var body: some View {
		VStack(alignment: .leading, spacing: 13) {
			Text("\(draft.target.title) Vault Password").font(.title2.weight(.semibold))
			Text("Gaze stores an encrypted copy of the password you enter on this Mac.").foregroundStyle(.secondary)
			SecureField(
				draft.account == nil ? "Vault password" : "Leave blank to keep the saved password", text: $password
			)
			.accessibilityLabel("Vault password")
			Picker("Face", selection: $faceID) {
				Text("Select a face").tag(nil as UUID?)
				ForEach(faces) { face in Text(face.name).tag(Optional(face.id)) }
			}
			if let message { Text(message).font(.footnote).foregroundStyle(.red) }
			Divider()
			HStack {
				Spacer()
				Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
				Button("Save", action: submit).keyboardShortcut(.defaultAction)
					.disabled(
						saving || !faces.contains(where: { $0.id == faceID })
							|| (draft.account == nil && password.isEmpty))
			}
		}
		.textFieldStyle(.roundedBorder)
		.padding(22)
		.frame(width: 440)
		.onAppear { faceID = faces.first { $0.id == draft.account?.faceID }?.id }
		.interactiveDismissDisabled(saving)
	}

	private func submit() {
		guard !saving, let faceID else { return }
		saving = true
		let entered = password.isEmpty ? nil : password
		Task {
			defer { saving = false }
			do {
				try await save(entered, faceID)
				password = ""
				dismiss()
			} catch is CancellationError { message = "Owner verification was canceled." } catch {
				message = error.localizedDescription
			}
		}
	}
}
