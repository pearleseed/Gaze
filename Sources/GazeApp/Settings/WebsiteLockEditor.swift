import Foundation
import GazeCore
import GazeDesign
import GazeRecognition
import SwiftUI

internal struct WebsiteLockEditor: View {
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
									if isSelected {
										selectedFaceIDs.insert(face.id)
									} else {
										selectedFaceIDs.remove(face.id)
									}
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
									if isSelected { selectedFaceIDs.insert(id) } else { selectedFaceIDs.remove(id) }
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
