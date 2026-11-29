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
	@State private var accounts: [WebsitePasswordStore.Listing] = []
	@State private var search = ""
	@State private var editor: WebsitePasswordEditor.Draft?
	@State private var deletion: WebsitePasswordAccount?
	@State private var message: String?
	@State private var deleting = false

	private var activeFaces: [FaceEnrollment] { enrollment.faces.filter(\.isEnabled) }
	private var filteredAccounts: [WebsitePasswordStore.Listing] {
		let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
		return accounts.filter {
			query.isEmpty || $0.account.host.localizedStandardContains(query) || $0.account.username.localizedStandardContains(query)
		}
	}

	var body: some View {
		SettingsSection(title: "Website Passwords", info: "Assign a face to each website account for browser password fill.") {
			controls
			if accounts.isEmpty {
				Text(activeFaces.isEmpty ? "Enroll a face in Gaze to add a website password." : "No website passwords yet.")
					.foregroundStyle(.secondary)
			} else {
				TextField("Search websites or usernames", text: $search)
					.textFieldStyle(.roundedBorder)
				if filteredAccounts.isEmpty {
					Text("No matching accounts.").foregroundStyle(.secondary)
				}
				ForEach(filteredAccounts) { listing in
					RowDivider(inset: 0)
					accountRow(listing)
				}
			}
			if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
		}
		.onAppear(perform: reload)
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
		.onChange(of: activeFaces.map(\.id)) { _, _ in reload() }
		.sheet(item: $editor) { draft in
			WebsitePasswordEditor(draft: draft, faces: activeFaces) { website, username, password, faceID in
				guard await BiometricGate.require(.saveWebsitePassword) else { throw CancellationError() }
				guard let face = activeFaces.first(where: { $0.id == faceID }) else { throw WebsitePasswordError.faceUnavailable }
				try storage.save(website: website, username: username, password: password, face: face, replacing: draft.account)
				message = nil
				reload()
			}
		}
		.confirmationDialog("Delete this website password?", isPresented: Binding(get: { deletion != nil },
			set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion) { account in
				Button("Delete Password", role: .destructive) { remove(account) }
			} message: { account in
				Text("Gaze will stop offering \(account.username) for \(account.host).")
			}
	}

	private var controls: some View {
		HStack {
			if storage.supportsSystemAutoFill {
				Button("Open AutoFill Settings") {
					Task {
						do { try await ASSettingsHelper.openCredentialProviderAppSettings() }
						catch { message = error.localizedDescription }
					}
				}.gazeButton()
			} else {
				Text("Use Browser Connection to set up Chrome or Edge.").font(.footnote).foregroundStyle(.secondary)
			}
			Spacer()
			Button("Add Website…", systemImage: "plus") { editor = .init(account: nil) }
				.gazeButton().disabled(activeFaces.isEmpty || deleting)
		}
	}

	private func accountRow(_ listing: WebsitePasswordStore.Listing) -> some View {
		let account = listing.account
		let face = activeFaces.first(where: { $0.id == account.faceID })
		let assignment = (listing.canFill ? face?.name : nil) ?? "Face needs reassignment"
		return SettingRow(title: account.host, detail: "\(account.username) · \(assignment)", symbol: "globe") {
			Button("Edit…") { editor = .init(account: account) }
				.gazeButton().disabled(activeFaces.isEmpty || deleting)
			Button("Delete…", role: .destructive) { deletion = account }
				.gazeButton().disabled(deleting)
		}
	}

	private func reload() {
		do { accounts = try storage.list() }
		catch { accounts = []; message = error.localizedDescription }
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
				reload()
			} catch { message = error.localizedDescription }
		}
	}
}

private struct WebsitePasswordEditor: View {
	struct Draft: Identifiable {
		let id = UUID()
		let account: WebsitePasswordAccount?
	}

	let draft: Draft
	let faces: [FaceEnrollment]
	let save: (String, String, String?, UUID) async throws -> Void
	@Environment(\.dismiss) private var dismiss
	@State private var website: String
	@State private var username: String
	@State private var password = ""
	@State private var faceID: UUID?
	@State private var message: String?
	@State private var saving = false

	init(draft: Draft, faces: [FaceEnrollment], save: @escaping (String, String, String?, UUID) async throws -> Void) {
		self.draft = draft
		self.faces = faces
		self.save = save
		_website = State(initialValue: draft.account?.host ?? "")
		_username = State(initialValue: draft.account?.username ?? "")
		_faceID = State(initialValue: faces.first(where: { $0.id == draft.account?.faceID })?.id)
	}

	private var host: String? { WebsitePasswordSite.host(fromInput: website) }
	private var cleanUser: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
	private var needsPassword: Bool {
		guard let previous = draft.account else { return true }
		return previous.host != host || previous.username != cleanUser
	}
	private var canSave: Bool {
		!saving && host != nil && !cleanUser.isEmpty && (!needsPassword || !password.isEmpty)
			&& faces.contains(where: { $0.id == faceID })
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 13) {
			Text(draft.account == nil ? "Add a Website Password" : "Edit Website Password")
				.font(.title2.weight(.semibold))
			Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
				GridRow {
					Text("Website")
					TextField("login.example.com", text: $website).accessibilityLabel("Website")
				}
				GridRow {
					Text("Username")
					TextField("Username or email", text: $username).accessibilityLabel("Username or email")
				}
				GridRow {
					Text("Password")
					SecureField(needsPassword ? "Enter password" : "Leave blank to keep", text: $password)
						.accessibilityLabel("Password")
				}
				GridRow {
					Text("Face")
					Picker("Face", selection: $faceID) {
						Text("Select a face").tag(nil as UUID?)
						ForEach(faces) { face in Text(face.name).tag(Optional(face.id)) }
					}.labelsHidden()
				}
			}
			.textFieldStyle(.roundedBorder)
			let websiteHelp = host.map { "Gaze will offer this account only on \($0)." } ?? "Enter a website address such as login.example.com."
			Text(websiteHelp).font(.footnote).foregroundStyle(.secondary)
			if let message { Text(message).font(.footnote).foregroundStyle(.red) }
			Divider()
			HStack {
				Spacer()
				Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
				Button("Save", action: submit).keyboardShortcut(.defaultAction).disabled(!canSave)
			}
		}
		.padding(22)
		.frame(width: 460)
		.interactiveDismissDisabled(saving)
	}

	private func submit() {
		guard canSave, let faceID else { return }
		let pendingPassword = password.isEmpty ? nil : password
		saving = true
		message = nil
		Task {
			defer { saving = false }
			do {
				try await save(website, username, pendingPassword, faceID)
				password = ""
				dismiss()
			} catch is CancellationError {
				message = "Owner verification was canceled."
			} catch { message = error.localizedDescription }
		}
	}
}
