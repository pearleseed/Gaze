import AppKit
import AuthenticationServices
import GazeCore
import GazeDesign
import GazePasskeys
import GazeRecognition
import SwiftUI

struct SettingsPasskeysSection: View {
	let enrollment: FaceEnrollmentStore
	let keychain: PasskeyStore
	@State private var selection: UUID?
	@State private var profile: PasskeyProfile?
	@State private var passkeys: [GazePasskey] = []
	@State private var pendingDeletion: GazePasskey?
	@State private var confirmDisable = false
	@State private var busy = false
	@State private var message: String?
	@State private var refreshCoalescer = ExternalRefreshCoalescer()

	private var faces: [FaceEnrollment] { enrollment.faces.filter(\.isEnabled) }

	var body: some View {
		SettingsSection(
			title: "Passkeys", info: "Use your face to create and sign in with passkeys stored on this Mac."
		) {
			if let profile {
				SettingRow(title: "Face for Passkeys", detail: profile.face.name, symbol: "faceid") {
					Button("Disable…") { confirmDisable = true }.gazeButton().disabled(busy)
				}
			} else if !faces.isEmpty {
				SettingRow(
					title: "Face for Passkeys", detail: "Choose a face enrolled with the built-in camera.",
					symbol: "faceid"
				) {
					Picker("Face for Passkeys", selection: $selection) {
						Text("Select a face").tag(nil as UUID?)
						ForEach(faces) { face in Text(face.name).tag(Optional(face.id)) }
					}
					.labelsHidden()
					Button("Set Up") { enable() }.gazeButton().disabled(selection == nil || busy)
				}
			} else {
				Text("Enroll a face in Gaze before setting up Passkeys.").foregroundStyle(.secondary)
			}

			if profile != nil {
				RowDivider(inset: 0)
				SettingRow(
					title: "AutoFill", detail: "Enable Gaze in macOS to use it on websites and in supported apps.",
					symbol: "key.horizontal"
				) {
					Button("Open AutoFill Settings") {
						Task {
							do { try await ASSettingsHelper.openCredentialProviderAppSettings() } catch {
								message = error.localizedDescription
							}
						}
					}.gazeButton()
				}
			}
			ForEach(passkeys) { credential in
				RowDivider(inset: 0)
				SettingRow(
					title: credential.relyingParty,
					detail: credential.username + (credential.isAuthorized(by: profile) ? "" : " · Disabled"),
					symbol: "person.badge.key"
				) {
					Button("Delete…", role: .destructive) { pendingDeletion = credential }
						.gazeButton().disabled(busy)
				}
			}
			if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
		}
		.onAppear { reload() }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload()
		}
		.onChange(of: faces.map(\.id)) { _, _ in reload(force: true) }
		.onDisappear { refreshCoalescer.reset() }
		.confirmationDialog(
			"Disable face verification for Passkeys?", isPresented: $confirmDisable, titleVisibility: .visible
		) {
			Button("Disable", role: .destructive) { disable() }
		} message: {
			Text("Passkeys created with this face will stop working. Keep another way to sign in to those accounts.")
		}
		.confirmationDialog(
			"Delete this passkey from Gaze?",
			isPresented: Binding(
				get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }), titleVisibility: .visible,
			presenting: pendingDeletion
		) { credential in
			Button("Delete", role: .destructive) { remove(credential) }
		} message: { credential in
			Text(
				"Make sure you can still sign in to \(credential.relyingParty). You can also remove the passkey from its account settings."
			)
		}
	}

	private func reload(force: Bool = false) {
		guard refreshCoalescer.shouldRefresh(force: force) else { return }
		do {
			profile = try keychain.profile()
			passkeys = try keychain.credentials()
		} catch { message = error.localizedDescription }
	}

	private func enable() {
		guard let selection else { return }
		manage(.setUpPasskeys) {
			guard let face = faces.first(where: { $0.id == selection }) else { throw PasskeyError.faceUnavailable }
			try keychain.setUp(PasskeyProfile(enrollment: face))
		}
	}

	private func disable() {
		manage(.disablePasskeys) {
			try keychain.disableFace()
		}
	}

	private func remove(_ credential: GazePasskey) {
		manage(.deletePasskey) {
			try keychain.remove(credential)
			ASCredentialIdentityStore.shared.removeCredentialIdentities(
				[credential.identity()] as [any ASCredentialIdentity],
				completion: nil)
		}
	}

	private func manage(_ reason: BiometricGate.Reason, change: @escaping @MainActor () throws -> Void) {
		guard !busy else { return }
		busy = true
		message = nil
		Task {
			defer { busy = false }
			guard await BiometricGate.require(reason) else { return }
			do {
				try change()
				reload(force: true)
			} catch { message = error.localizedDescription }
		}
	}
}
