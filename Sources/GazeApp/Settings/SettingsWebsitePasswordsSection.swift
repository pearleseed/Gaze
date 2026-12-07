import AppKit
import AuthenticationServices
import GazeCore
import GazeDesign
import GazePasskeys
import GazeRecognition
import SwiftUI

struct SettingsWebsitePasswordsSection: View {
	let enrollment: FaceEnrollmentStore
	let storage: WebsitePasswordStore
	@Environment(\.nativeSettingsForm) private var nativeForm
	@State private var accounts: [WebsitePasswordStore.Listing] = []
	@State private var search = ""
	@State private var editor: WebsitePasswordEditor.Draft?
	@State private var deletion: WebsitePasswordAccount?
	@State private var loadError: String?
	@State private var message: String?
	@State private var deleting = false
	@State private var refreshCoalescer = ExternalRefreshCoalescer()

	private var activeFaces: [FaceEnrollment] { enrollment.faces.filter(\.isEnabled) }
	private var filteredAccounts: [WebsitePasswordStore.Listing] {
		let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !query.isEmpty else { return accounts }
		return accounts.filter {
			$0.account.host.localizedStandardContains(query) || $0.account.username.localizedStandardContains(query)
		}
	}

	var body: some View {
		SettingsSection(
			title: "Website Passwords", footer: footer,
			info: "Choose which enrolled face can fill each website account."
		) {
			if let loadError {
				SettingRow(
					title: "Couldn’t Load Passwords", detail: loadError,
					symbol: "exclamationmark.triangle", symbolTint: Theme.warning
				) {
					Button("Try Again") { reload(force: true) }.gazeButton()
				}
			} else if accounts.isEmpty {
				SettingRow(
					title: "No Saved Accounts",
					detail: activeFaces.isEmpty
						? "Enroll a face to add a website password."
						: "Add a website account and choose a face to fill it.",
					symbol: "key.horizontal"
				) { addButton }
			} else {
				controls
				let results = filteredAccounts
				if results.isEmpty {
					RowDivider()
					SettingRow(title: "No Matching Accounts", symbol: "magnifyingglass") { EmptyView() }
				}
				ForEach(results) { listing in
					RowDivider()
					accountRow(listing)
				}
			}
			if storage.supportsSystemAutoFill {
				RowDivider()
				SettingRow(title: "macOS AutoFill", symbol: "key.horizontal") {
					Button("Open Settings") {
						Task {
							do { try await ASSettingsHelper.openCredentialProviderAppSettings() } catch {
								message = error.localizedDescription
							}
						}
					}.gazeButton()
				}
			}
			if let message {
				RowDivider()
				SettingRow(
					title: "Couldn’t Complete the Action", detail: message,
					symbol: "exclamationmark.triangle", symbolTint: Theme.warning
				) { EmptyView() }
			}
		}
		.onAppear { reload() }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload()
		}
		.onChange(of: activeFaces.map(\.id)) { _, _ in reload(force: true) }
		.onDisappear { refreshCoalescer.reset() }
		.sheet(item: $editor) { draft in
			WebsitePasswordEditor(draft: draft, faces: activeFaces) { website, username, password, totp, faceID in
				guard await BiometricGate.require(.saveWebsitePassword) else { throw CancellationError() }
				guard let face = activeFaces.first(where: { $0.id == faceID }) else {
					throw WebsitePasswordError.faceUnavailable
				}
				try storage.save(
					website: website, username: username, password: password, totp: totp, face: face,
					replacing: draft.account)
				message = nil
				reload(force: true)
			}
		}
		.confirmationDialog(
			"Delete this website password?",
			isPresented: Binding(
				get: { deletion != nil },
				set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion
		) { account in
			Button("Delete Password", role: .destructive) { remove(account) }
		} message: { account in
			Text("Gaze will stop offering \(account.username) for \(account.host).")
		}
	}

	private var footer: String? {
		if loadError != nil { return nil }
		if activeFaces.isEmpty { return accounts.isEmpty ? nil : "Enroll a face to add or edit accounts." }
		return storage.supportsSystemAutoFill ? nil : "Set up your browser in Browser Connection."
	}

	private var addButton: some View {
		Button("Add Website…", systemImage: "plus") { editor = .init(account: nil) }
			.gazeButton(.primary)
			.fixedSize()
			.disabled(activeFaces.isEmpty || deleting)
	}

	private var controls: some View {
		HStack(spacing: 10) {
			Image(systemName: "magnifyingglass")
				.foregroundStyle(Theme.secondaryLabel)
				.accessibilityHidden(true)
			SettingsField(placeholder: "Search websites or usernames", text: $search, isSecure: false)
				.accessibilityLabel("Search website accounts")
				.frame(maxWidth: 280)
			if !search.isEmpty {
				Button("Clear Search", systemImage: "xmark.circle.fill") { search = "" }
					.labelStyle(.iconOnly)
					.buttonStyle(.plain)
					.foregroundStyle(Theme.secondaryLabel)
			}
			Spacer(minLength: 4)
			addButton
		}
		.padding(.horizontal, nativeForm ? 0 : Theme.rowInset)
		.padding(.vertical, nativeForm ? 0 : 9)
	}

	private func accountRow(_ listing: WebsitePasswordStore.Listing) -> some View {
		let account = listing.account
		let faceName = listing.canFill ? enrollment.faces.first { $0.id == account.faceID && $0.isEnabled }?.name : nil
		let totpSuffix = account.hasTOTP ? " · 2FA" : ""
		return SettingRow(
			title: account.host, detail: "\(account.username) · \(faceName ?? "Face needs reassignment")\(totpSuffix)",
			symbol: faceName == nil ? "exclamationmark.triangle" : "globe",
			symbolTint: faceName == nil ? Theme.warning : nil
		) {
			Menu {
				Button("Edit…", systemImage: "pencil") { editor = .init(account: account) }
					.disabled(!enrollment.anyEnabled)
				Button("Delete…", systemImage: "trash", role: .destructive) { deletion = account }
			} label: {
				Label("Manage \(account.username) for \(account.host)", systemImage: "ellipsis.circle")
					.labelStyle(.iconOnly)
					.font(Typography.row)
			}
			.menuStyle(.borderlessButton)
			.menuIndicator(.hidden)
			.fixedSize()
			.help("Manage Account")
			.disabled(deleting)
		}
	}

	private func reload(force: Bool = false) {
		guard refreshCoalescer.shouldRefresh(force: force) else { return }
		do {
			accounts = try storage.list()
			loadError = nil
			if accounts.isEmpty { search = "" }
		} catch {
			accounts = []
			loadError = error.localizedDescription
		}
	}

	private func remove(_ account: WebsitePasswordAccount) {
		guard !deleting else { return }
		deleting = true
		Task {
			defer { deleting = false }
			guard await BiometricGate.require(.deleteWebsitePassword) else { return }
			do {
				try storage.remove(account)
				message = nil
				reload(force: true)
			} catch { message = error.localizedDescription }
		}
	}
}

private struct WebsitePasswordEditor: View {
	struct Draft: Identifiable {
		let id = UUID()
		let account: WebsitePasswordAccount?
	}

	private enum Field: Hashable { case website, username }

	let draft: Draft
	let faces: [FaceEnrollment]
	let save: (String, String, String?, TOTPUpdate, UUID) async throws -> Void
	@Environment(\.dismiss) private var dismiss
	@FocusState private var focusedField: Field?
	@State private var website: String
	@State private var username: String
	@State private var password = ""
	@State private var totpSecret = ""
	@State private var removeTOTP = false
	@State private var faceID: UUID?
	@State private var message: String?
	@State private var saving = false

	init(
		draft: Draft, faces: [FaceEnrollment],
		save: @escaping (String, String, String?, TOTPUpdate, UUID) async throws -> Void
	) {
		self.draft = draft
		self.faces = faces
		self.save = save
		_website = State(initialValue: draft.account?.host ?? "")
		_username = State(initialValue: draft.account?.username ?? "")
		_faceID = State(initialValue: faces.first(where: { $0.id == draft.account?.faceID })?.id)
	}

	private var host: String? { WebsitePasswordSite.host(fromInput: website) }
	private var cleanUser: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
	private var trimmedTOTP: String { totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }
	private var totpValidationError: String? {
		guard !removeTOTP, !trimmedTOTP.isEmpty else { return nil }
		do {
			_ = try TOTPConfiguration.parse(trimmedTOTP)
			return nil
		} catch {
			return error.localizedDescription
		}
	}
	private var totpUpdate: TOTPUpdate {
		if removeTOTP { return .clear }
		if !trimmedTOTP.isEmpty { return .set(trimmedTOTP) }
		return .keep
	}
	private var needsPassword: Bool {
		guard let previous = draft.account else { return true }
		return previous.host != host || previous.username != cleanUser
	}
	private var canSave: Bool {
		!saving && host != nil && !cleanUser.isEmpty && (!needsPassword || !password.isEmpty)
			&& totpValidationError == nil && faces.contains(where: { $0.id == faceID })
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 15) {
			HStack(spacing: 9) {
				IconTile(symbol: "key.horizontal")
				Text(draft.account == nil ? "Add Website Password" : "Edit Website Password")
					.font(.title2.weight(.semibold))
					.accessibilityAddTraits(.isHeader)
			}
			accountFields.disabled(saving)
			faceField.disabled(saving)
			if let message {
				Label(message, systemImage: "exclamationmark.circle")
					.font(Typography.detail)
					.foregroundStyle(Theme.warning)
					.fixedSize(horizontal: false, vertical: true)
			}
			footer
		}
		.padding(22)
		.frame(width: 490)
		.environment(\.nativeSettingsForm, false)
		.defaultFocus($focusedField, draft.account == nil ? .website : .username)
		.interactiveDismissDisabled(saving)
	}

	private var accountFields: some View {
		SettingsSection(
			title: "Account",
			footer: host.map { "Gaze offers this account only on \($0)." }
				?? "Enter the sign-in domain, such as login.example.com."
		) {
			SettingRow(title: "Website", symbol: "globe") {
				SettingsField(placeholder: "login.example.com", text: $website, isSecure: false)
					.focused($focusedField, equals: .website)
					.accessibilityLabel("Website")
					.frame(width: 215)
			}
			RowDivider()
			SettingRow(title: "Username", symbol: "person") {
				SettingsField(placeholder: "Username or email", text: $username, isSecure: false)
					.focused($focusedField, equals: .username)
					.accessibilityLabel("Username or email")
					.frame(width: 215)
			}
			RowDivider()
			SettingRow(title: "Password", symbol: "lock") {
				SettingsField(placeholder: needsPassword ? "Enter password" : "Leave blank to keep", text: $password)
					.accessibilityLabel("Password")
					.frame(width: 215)
			}
			RowDivider()
			SettingRow(title: "2FA Secret (TOTP)", symbol: "number.square") {
				SettingsField(
					placeholder: draft.account?.hasTOTP == true ? "2FA set — enter to replace" : "Base32 or otpauth://",
					text: $totpSecret,
					isSecure: false
				)
				.accessibilityLabel("2FA Secret (TOTP)")
				.frame(width: 215)
				.disabled(removeTOTP)
			}
			if let totpValidationError {
				StatusLine(kind: .warning, message: totpValidationError)
			}
			if draft.account?.hasTOTP == true {
				RowDivider()
				SettingToggle(
					title: "Remove 2FA",
					detail: "Stop generating verification codes for this account.",
					symbol: "trash",
					isOn: $removeTOTP
				)
				.onChange(of: removeTOTP) { _, removing in
					if removing { totpSecret = "" }
				}
			}
		}
	}

	private var faceField: some View {
		SettingsSection(title: "Face Verification") {
			SettingRow(title: "Assigned Face", symbol: "faceid") {
				SettingsChoiceMenu(
					title: "Assigned Face",
					valueLabel: faces.first { $0.id == faceID }?.name ?? "Choose a Face", selection: $faceID
				) {
					Text("Choose a Face").tag(nil as UUID?)
					ForEach(faces) { face in Text(face.name).tag(Optional(face.id)) }
				}
			}
		}
	}

	private var footer: some View {
		HStack(spacing: 10) {
			if saving {
				ProgressView().controlSize(.small).accessibilityHidden(true)
				Text("Waiting for verification…")
					.font(Typography.detail)
					.foregroundStyle(Theme.secondaryLabel)
			}
			Spacer()
			Button("Cancel", role: .cancel) { dismiss() }
				.gazeButton()
				.keyboardShortcut(.cancelAction)
				.disabled(saving)
			Button("Save", action: submit)
				.gazeButton(.primary)
				.keyboardShortcut(.defaultAction)
				.disabled(!canSave)
		}
	}

	private func submit() {
		guard canSave, let faceID else { return }
		let pendingWebsite = website
		let pendingUsername = username
		let pendingPassword = password.isEmpty ? nil : password
		let pendingTOTP = totpUpdate
		saving = true
		message = nil
		Task {
			defer { saving = false }
			do {
				try await save(pendingWebsite, pendingUsername, pendingPassword, pendingTOTP, faceID)
				password = ""
				totpSecret = ""
				dismiss()
			} catch is CancellationError {
				message = "Owner verification was canceled."
			} catch { message = error.localizedDescription }
		}
	}
}
