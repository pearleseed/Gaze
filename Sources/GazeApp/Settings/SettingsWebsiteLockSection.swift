import AppKit
import GazeCore
import GazeDesign
import GazeRecognition
import SwiftUI

struct SettingsWebsiteLockSection: View {
	private struct SuggestedWebsite: Identifiable {
		let title: String
		let host: String
		var id: String { host }
	}

	private static let suggestedWebsites: [SuggestedWebsite] = [
		.init(title: "Gmail", host: "mail.google.com"),
		.init(title: "WhatsApp Web", host: "web.whatsapp.com"),
		.init(title: "Notion", host: "www.notion.so"),
		.init(title: "ChatGPT", host: "chatgpt.com"),
	]

	let enrollment: FaceEnrollmentStore

	private let websiteLock = WebsiteLockStore()
	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var isEnabled = false
	@State private var rules: [WebsiteLockRule] = []
	@State private var defaultRelockPolicy: WebsiteLockRelockPolicy = .afterFiveMinutes
	@State private var extensionPresent = true
	@State private var hasConnectedBrowser = false
	@State private var editor: WebsiteLockEditor.Draft?
	@State private var lockedAllNotice: String?
	@State private var pending = false

	private var availableSuggestions: [SuggestedWebsite] {
		let existingHosts = Set(rules.map(\.host))
		return Self.suggestedWebsites.filter { !existingHosts.contains($0.host) }
	}

	private var websiteLockSummary: String {
		guard isEnabled else {
			return rules.isEmpty
				? "Turn on to lock selected websites behind a face check in connected browsers"
				: "Turned off — turn on to shield \(rules.count == 1 ? rules[0].host : "\(rules.count) websites")"
		}
		switch rules.count {
		case 0: return "Add websites that should ask for your face before you view them"
		case 1: return "\(rules[0].host) asks for your face in connected browsers"
		default: return "\(rules.count) websites ask for your face in connected browsers"
		}
	}

	var body: some View {
		SettingsSection(
			title: "Locked Websites",
			footer: "Website Lock shields page contents in browsers connected to the Gaze extension. It doesn’t encrypt browser data. Sites added here still need one-time site access approval in the Gaze browser popup. Turning it off, removing a site, or loosening a rule asks for Touch ID or your password.",
			info: "Choose websites that stay hidden behind a Gaze privacy shield in connected browsers until verified with your face."
		) {
			SettingToggle(
				title: "Website Lock",
				detail: websiteLockSummary,
				symbol: "lock.shield",
				isEnabled: !pending,
				isOn: Binding(
					get: { isEnabled },
					set: { setWebsiteLockEnabled($0) }
				)
			)

			if !extensionPresent {
				RowDivider()
				StatusLine(kind: .warning, message: "BrowserExtension is missing from this build.")
			} else if !hasConnectedBrowser {
				RowDivider()
				StatusLine(
					kind: .warning,
					message: "No browser is connected yet. Connect a browser in Security → Browser Connection to shield websites."
				)
			}

			if rules.isEmpty {
				RowDivider()
				VStack(spacing: 10) {
					Image(systemName: "lock.shield")
						.font(.system(size: 30, weight: .light))
						.foregroundStyle(Theme.secondaryLabel)
						.accessibilityHidden(true)
					Text("No locked websites")
						.font(.system(size: 15, weight: .semibold))
						.foregroundStyle(Theme.label)
					Text("Add an HTTPS website, like Gmail or ChatGPT, to ask for your face before viewing it.")
						.font(Typography.detail)
						.foregroundStyle(Theme.secondaryLabel)
						.multilineTextAlignment(.center)
						.frame(maxWidth: 320)
					Button("Add Website…") { editor = .init(rule: nil) }
						.gazeButton()
						.padding(.top, 4)
						.accessibilityLabel("Add a website to lock")
						.disabled(pending)
				}
				.frame(maxWidth: .infinity)
				.padding(.vertical, 22)
			} else {
				ForEach(rules) { rule in
					RowDivider()
					ruleRow(rule)
				}
				RowDivider()
				Button { editor = .init(rule: nil) } label: {
					Label("Add Website…", systemImage: "plus")
						.font(.body)
						.frame(maxWidth: .infinity, alignment: .leading)
						.padding(.horizontal, Theme.rowInset)
						.padding(.vertical, 12)
						.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.foregroundStyle(Color.accentColor)
				.accessibilityLabel("Add a website to lock")
				.disabled(pending)
			}

			websiteSuggestions

			RowDivider()
			SettingRow(
				title: "Default lock again",
				detail: "Applied when locking a new website.",
				symbol: "timer"
			) {
				SettingsChoiceMenu(
					title: "Default lock again",
					valueLabel: defaultRelockPolicy.title,
					selection: Binding(
						get: { defaultRelockPolicy },
						set: { newValue in
							websiteLock.defaultRelockPolicy = newValue
							defaultRelockPolicy = newValue
						}
					)
				) {
					ForEach(WebsiteLockRelockPolicy.allCases, id: \.self) { policy in
						Text(policy.title).tag(policy)
					}
				}
				.disabled(pending)
			}

			RowDivider()
			SettingRow(
				title: "Lock open tabs now",
				detail: "Require face verification again on all protected browser tabs.",
				symbol: "lock.rotation"
			) {
				Button("Lock All Protected Websites") {
					websiteLock.bumpLockEpoch()
					lockedAllNotice = "All protected websites will require unlocking again."
				}
				.gazeButton()
				.fixedSize()
				.disabled(!isEnabled || rules.isEmpty || pending)
			}

			if let lockedAllNotice {
				StatusLine(kind: .ok, message: lockedAllNotice)
			}
		}
		.onAppear(perform: reload)
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			reload()
		}
		.onChange(of: enrollment.faces.map { "\($0.id)-\($0.isEnabled)-\($0.name)" }) { _, _ in
			reload()
		}
		.sheet(item: $editor) { draft in
			WebsiteLockEditor(
				draft: draft,
				allFaces: enrollment.faces,
				defaultRelockPolicy: defaultRelockPolicy
			) { host, allowedFaceIDs, relockPolicy in
				try await saveRule(draft: draft, host: host, allowedFaceIDs: allowedFaceIDs, relockPolicy: relockPolicy)
			}
		}
	}

	@ViewBuilder private var websiteSuggestions: some View {
		if !availableSuggestions.isEmpty {
			RowDivider(inset: 0)
			VStack(alignment: .leading, spacing: 10) {
				Text("Suggested")
					.font(Typography.detail)
					.foregroundStyle(Theme.secondaryLabel)
				HStack(spacing: 8) {
					ForEach(availableSuggestions) { site in
						Button { lockSuggestedSite(site) } label: {
							HStack(spacing: 6) {
								Image(systemName: "globe")
									.font(.system(size: 12, weight: .medium))
									.foregroundStyle(Theme.secondaryLabel)
								Text(site.title)
									.font(.system(size: 12, weight: .medium))
								Image(systemName: "plus")
									.font(.system(size: 10, weight: .semibold))
									.foregroundStyle(Theme.secondaryLabel)
							}
							.padding(.leading, 8)
							.padding(.trailing, 10)
							.frame(height: 28)
							.background(Capsule().fill(Theme.surfaceRaised))
							.contentShape(Capsule())
						}
						.buttonStyle(.plain)
						.help("Lock \(site.title) (\(site.host))")
						.accessibilityLabel("Lock \(site.title) (\(site.host))")
						.disabled(pending)
					}
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
			.padding(.horizontal, Theme.rowInset)
			.padding(.vertical, 12)
		}
	}

	private func ruleRow(_ rule: WebsiteLockRule) -> some View {
		let hasUnavailableFace = hasMissingOrDisabledAllowedFace(rule)
		return SettingRow(
			title: rule.host,
			detail: "\(faceSummary(for: rule)) · \(rule.relockPolicy.title)",
			symbol: hasUnavailableFace ? "exclamationmark.triangle" : "globe",
			symbolTint: hasUnavailableFace ? Theme.warning : nil
		) {
			HStack(spacing: 8) {
				Button("Edit…") { editor = .init(rule: rule) }
					.gazeButton()
					.fixedSize()
					.accessibilityLabel("Edit \(rule.host)")
					.disabled(pending)
				Button {
					removeRule(rule)
				} label: {
					Label("Remove", systemImage: "minus.circle.fill")
						.labelStyle(.iconOnly)
						.font(.system(size: 16))
						.foregroundStyle(Theme.secondaryLabel)
						.contentShape(Circle())
				}
				.buttonStyle(.plain)
				.help("Remove \(rule.host)")
				.accessibilityLabel("Remove \(rule.host)")
				.disabled(pending)
			}
		}
		.contextMenu {
			Button("Edit…") { editor = .init(rule: rule) }
				.disabled(pending)
			Button("Remove \(rule.host)", role: .destructive) { removeRule(rule) }
				.disabled(pending)
		}
	}

	private func faceSummary(for rule: WebsiteLockRule) -> String {
		guard let ids = rule.allowedFaceIDs, !ids.isEmpty else {
			return "Any enrolled face"
		}
		return ids.map { id in
			guard let face = enrollment.faces.first(where: { $0.id == id }) else {
				return "Removed Face"
			}
			return face.isEnabled ? face.name : "\(face.name) (Disabled)"
		}
		.joined(separator: ", ")
	}

	private func hasMissingOrDisabledAllowedFace(_ rule: WebsiteLockRule) -> Bool {
		guard let ids = rule.allowedFaceIDs, !ids.isEmpty else { return false }
		return ids.contains { id in
			guard let face = enrollment.faces.first(where: { $0.id == id }) else { return true }
			return !face.isEnabled
		}
	}

	private func reload() {
		isEnabled = websiteLock.isEnabled
		rules = websiteLock.rules.sorted { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }
		defaultRelockPolicy = websiteLock.defaultRelockPolicy
		extensionPresent = BrowserPasswordConnection.extensionFolder != nil
		hasConnectedBrowser = AppFillTargets.Browser.allCases.contains(where: BrowserPasswordConnection.isRegistered)
	}

	private func setWebsiteLockEnabled(_ newValue: Bool) {
		guard newValue != isEnabled, !pending else { return }
		guard !newValue else {
			websiteLock.isEnabled = true
			isEnabled = true
			lockedAllNotice = nil
			return
		}
		pending = true
		Task {
			defer { pending = false }
			guard await BiometricGate.require(.changeWebsiteLock) else { return }
			websiteLock.isEnabled = false
			isEnabled = false
			lockedAllNotice = nil
		}
	}

	private enum SaveError: LocalizedError {
		case rulesChangedWhileSaving

		var errorDescription: String? {
			switch self {
			case .rulesChangedWhileSaving:
				return "Website Lock rules changed while saving. Review the updated rule and try again."
			}
		}
	}

	nonisolated static func requiresOwnerAuth(
		draftExisting: WebsiteLockRule?,
		proposed: WebsiteLockRule,
		in liveRules: [WebsiteLockRule]
	) -> Bool {
		if let draftExisting {
			if draftExisting.host != proposed.host || WebsiteLockStore.isWeakening(from: draftExisting, to: proposed) {
				return true
			}
		}
		for liveRule in matchingLiveRules(for: proposed, draftID: draftExisting?.id, in: liveRules) {
			if draftExisting != nil && liveRule.host != proposed.host {
				return true
			}
			if WebsiteLockStore.isWeakening(from: liveRule, to: proposed) {
				return true
			}
		}
		return false
	}

	nonisolated private static func matchingLiveRules(
		for proposed: WebsiteLockRule,
		draftID: UUID?,
		in liveRules: [WebsiteLockRule]
	) -> [WebsiteLockRule] {
		liveRules.filter { rule in
			rule.host == proposed.host || (draftID != nil && rule.id == draftID)
		}
	}

	private func lockSuggestedSite(_ site: SuggestedWebsite) {
		guard !pending else { return }
		guard websiteLock.rule(forHost: site.host) == nil else {
			reload()
			return
		}
		guard websiteLock.add(host: site.host) != nil else { return }
		lockedAllNotice = nil
		withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
			reload()
		}
	}

	private func removeRule(_ rule: WebsiteLockRule) {
		guard !pending else { return }
		pending = true
		Task {
			defer { pending = false }
			guard await BiometricGate.require(.changeWebsiteLock) else { return }
			websiteLock.remove(id: rule.id)
			lockedAllNotice = nil
			withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
				reload()
			}
		}
	}

	private func saveRule(
		draft: WebsiteLockEditor.Draft,
		host: String,
		allowedFaceIDs: [UUID]?,
		relockPolicy: WebsiteLockRelockPolicy
	) async throws {
		let proposed = WebsiteLockRule(
			id: draft.rule?.id ?? UUID(),
			host: host,
			allowedFaceIDs: allowedFaceIDs,
			relockPolicy: relockPolicy
		)
		let liveBefore = websiteLock.rules
		let needsOwnerAuth = Self.requiresOwnerAuth(
			draftExisting: draft.rule,
			proposed: proposed,
			in: liveBefore
		)
		if needsOwnerAuth {
			guard await BiometricGate.require(.changeWebsiteLock) else {
				throw CancellationError()
			}
			let liveAfter = websiteLock.rules
			let matchingBefore = Self.matchingLiveRules(for: proposed, draftID: draft.rule?.id, in: liveBefore)
			let matchingAfter = Self.matchingLiveRules(for: proposed, draftID: draft.rule?.id, in: liveAfter)
			if matchingAfter != matchingBefore,
				Self.requiresOwnerAuth(draftExisting: draft.rule, proposed: proposed, in: liveAfter) {
				reload()
				throw SaveError.rulesChangedWhileSaving
			}
		} else if Self.requiresOwnerAuth(draftExisting: draft.rule, proposed: proposed, in: websiteLock.rules) {
			reload()
			throw SaveError.rulesChangedWhileSaving
		}

		if draft.rule != nil {
			websiteLock.update(proposed)
		} else {
			websiteLock.add(host: host, allowedFaceIDs: allowedFaceIDs, relockPolicy: relockPolicy)
		}
		lockedAllNotice = nil
		reload()
	}
}

private struct WebsiteLockEditor: View {
	struct Draft: Identifiable {
		let id = UUID()
		let rule: WebsiteLockRule?
	}

	private enum Field: Hashable { case website }

	let draft: Draft
	let allFaces: [FaceEnrollment]
	let defaultRelockPolicy: WebsiteLockRelockPolicy
	let save: (String, [UUID]?, WebsiteLockRelockPolicy) async throws -> Void

	@Environment(\.dismiss) private var dismiss
	@FocusState private var focusedField: Field?
	@State private var websiteInput: String
	@State private var allowAnyFace: Bool
	@State private var selectedFaceIDs: Set<UUID>
	@State private var relockPolicy: WebsiteLockRelockPolicy
	@State private var message: String?
	@State private var saving = false

	init(
		draft: Draft,
		allFaces: [FaceEnrollment],
		defaultRelockPolicy: WebsiteLockRelockPolicy,
		save: @escaping (String, [UUID]?, WebsiteLockRelockPolicy) async throws -> Void
	) {
		self.draft = draft
		self.allFaces = allFaces
		self.defaultRelockPolicy = defaultRelockPolicy
		self.save = save
		_websiteInput = State(initialValue: draft.rule?.host ?? "")
		let existingFaces = draft.rule?.allowedFaceIDs
		_allowAnyFace = State(initialValue: existingFaces == nil || existingFaces?.isEmpty == true)
		_selectedFaceIDs = State(initialValue: Set(existingFaces ?? []))
		_relockPolicy = State(initialValue: draft.rule?.relockPolicy ?? defaultRelockPolicy)
	}

	private var normalizedHost: String? {
		WebsiteLockStore.normalizeHost(websiteInput)
	}

	private var activeFaces: [FaceEnrollment] {
		allFaces.filter(\.isEnabled)
	}

	private var unavailableSelectedFaceIDs: [UUID] {
		let activeIDs = Set(activeFaces.map(\.id))
		return selectedFaceIDs.filter { !activeIDs.contains($0) }.sorted { $0.uuidString < $1.uuidString }
	}

	private var effectiveSelectedFaceIDs: [UUID]? {
		guard !allowAnyFace else { return nil }
		let ordered = activeFaces.map(\.id).filter { selectedFaceIDs.contains($0) } + unavailableSelectedFaceIDs
		return ordered.isEmpty ? nil : ordered
	}

	private var hasValidFaceSelection: Bool {
		allowAnyFace || activeFaces.contains { selectedFaceIDs.contains($0.id) }
	}

	private var canSave: Bool {
		!saving && normalizedHost != nil && hasValidFaceSelection
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			HStack(spacing: 9) {
				IconTile(symbol: "lock.shield")
				Text(draft.rule == nil ? "Add Locked Website" : "Edit Locked Website")
					.font(.title2.weight(.semibold))
					.accessibilityAddTraits(.isHeader)
			}
			.padding(.horizontal, 22)
			.padding(.top, 22)
			.padding(.bottom, 15)

			ScrollView {
				VStack(alignment: .leading, spacing: 15) {
					websiteSection.disabled(saving)
					facesSection.disabled(saving)
					relockSection.disabled(saving)

					if let message {
						Label(message, systemImage: "exclamationmark.circle")
							.font(Typography.detail)
							.foregroundStyle(Theme.warning)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				.padding(.horizontal, 22)
				.padding(.vertical, 2)
			}
			.scrollBounceBehavior(.basedOnSize)

			footer
				.padding(.horizontal, 22)
				.padding(.top, 15)
				.padding(.bottom, 22)
		}
		.frame(width: 490)
		.environment(\.nativeSettingsForm, false)
		.defaultFocus($focusedField, .website)
		.interactiveDismissDisabled(saving)
	}

	private var websiteSection: some View {
		SettingsSection(
			title: "Website",
			footer: normalizedHost.map { "Gaze will lock https://\($0) in connected browsers." }
				?? "Enter an HTTPS domain, such as mail.google.com."
		) {
			SettingRow(title: "Website", symbol: "globe") {
				SettingsField(placeholder: "mail.google.com", text: $websiteInput, isSecure: false)
					.focused($focusedField, equals: .website)
					.accessibilityLabel("Website")
					.frame(width: 230)
			}
		}
	}

	private var facesSection: some View {
		SettingsSection(
			title: "Allowed Faces",
			footer: !allowAnyFace && !hasValidFaceSelection
				? "Select at least one active enrolled face, or turn on Any enrolled face."
				: nil
		) {
			SettingToggle(
				title: "Any enrolled face",
				detail: "Allow any active enrolled face to unlock this site.",
				symbol: "person.2",
				isOn: $allowAnyFace
			)

			if !allowAnyFace {
				if activeFaces.isEmpty && unavailableSelectedFaceIDs.isEmpty {
					RowDivider()
					SettingRow(
						title: "No Enrolled Faces",
						detail: "Enroll a face in Unlock settings or turn on Any enrolled face.",
						symbol: "exclamationmark.triangle",
						symbolTint: Theme.warning
					) { EmptyView() }
				} else {
					ForEach(activeFaces) { face in
						RowDivider()
						SettingToggle(
							title: face.name,
							symbol: "faceid",
							isOn: Binding(
								get: { selectedFaceIDs.contains(face.id) },
								set: { isSelected in
									if isSelected { selectedFaceIDs.insert(face.id) }
									else { selectedFaceIDs.remove(face.id) }
								}
							)
						)
					}
					ForEach(unavailableSelectedFaceIDs, id: \.self) { id in
						RowDivider()
						let knownFace = allFaces.first { $0.id == id }
						SettingToggle(
							title: knownFace.map { "\($0.name) (Disabled)" } ?? "Removed Face",
							detail: knownFace == nil
								? "This face is no longer enrolled."
								: "This face is currently turned off in Unlock settings.",
							symbol: "exclamationmark.triangle",
							symbolTint: Theme.warning,
							isOn: Binding(
								get: { selectedFaceIDs.contains(id) },
								set: { isSelected in
									if isSelected { selectedFaceIDs.insert(id) }
									else { selectedFaceIDs.remove(id) }
								}
							)
						)
					}
				}
			}
		}
	}

	private var relockSection: some View {
		SettingsSection(title: "Relock Policy") {
			SettingRow(title: "Lock again", symbol: "timer") {
				SettingsChoiceMenu(
					title: "Lock again",
					valueLabel: relockPolicy.title,
					selection: $relockPolicy
				) {
					ForEach(WebsiteLockRelockPolicy.allCases, id: \.self) { policy in
						Text(policy.title).tag(policy)
					}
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
		guard canSave, let host = normalizedHost else { return }
		let faceIDs = effectiveSelectedFaceIDs
		let policy = relockPolicy
		saving = true
		message = nil
		Task {
			defer { saving = false }
			do {
				try await save(host, faceIDs, policy)
				dismiss()
			} catch is CancellationError {
				message = "Owner verification was canceled."
			} catch {
				message = error.localizedDescription
			}
		}
	}
}
