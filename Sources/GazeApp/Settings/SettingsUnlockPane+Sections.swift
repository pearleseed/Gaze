import AppKit
import GazeCore
import GazeDesign
import GazeLockScreen
import GazeRecognition
import GazeSecurity
import SwiftUI

extension SettingsUnlockPane {

	// MARK: - Unlocking

	internal var unlockSection: some View {
		SettingsSection(title: "Unlocking", info: unlockInfo) {
			SettingToggle(
				title: "Unlock my Mac",
				detail: !PasswordReplaySafety.isEnabled
					? "Off — your Mac stays locked"
					: settings.unlockBackend == .keystroke
						? "Use face recognition on the lock screen"
						: "Off — your Mac stays locked",
				portrait: GazeBrand.toolbarIcon(dark: (settings.appTheme.colorScheme ?? colorScheme) == .dark),
				isOn: Binding(
					get: { PasswordReplaySafety.isEnabled && settings.unlockBackend == .keystroke },
					set: { unlockBinding.wrappedValue = $0 ? .keystroke : .none })
			)
			.disabled(AppServices.isUIReview && !ProductCaptureDemo.isOn)

			if settings.unlockBackend == .keystroke {
				RowDivider()
				passwordRow
			}

			// A password stored under "Unlock my Mac" survives a step down to
			// recognition-only mode: switching modes never touches the vault. Say so
			// where it applies, with the same Change / Revoke actions — reusing them,
			// not re-enabling unlock. Gated on the `hasStoredPassword` state (re-read
			// whenever this window comes forward), never on a vault read at draw time.
			if settings.unlockBackend == .none, hasStoredPassword {
				RowDivider()
				retainedPasswordRow
			}

			RowDivider()
			SettingToggle(
				title: "Light up the screen when it’s dark",
				detail: "Turns up the brightness so the camera can see you",
				symbol: "sun.max",
				isOn: $settings.screenGlowInDark)

			RowDivider()
			SettingToggle(
				title: "Unlock with a mask",
				detail: maskUnlockAvailable
					? "Unlock while wearing a mask or glasses"
					: "Scan your face again to use this",
				symbol: "facemask.fill",
				isEnabled: maskUnlockAvailable,
				isOn: $settings.unlockWithMask)

			RowDivider()
			SettingRow(
				title: "Detection distance",
				detail: "How far away Gaze can recognise you",
				symbol: "ruler"
			) {
				SettingsStepSlider(
					title: "Detection distance",
					values: DetectionDistance.allCases,
					selection: $settings.detectionDistance,
					label: \.title)
			}

			if let problem = readinessProblem, PasswordReplaySafety.isEnabled {
				RowDivider(inset: 0)
				StatusLine(kind: problem.kind, message: problem.message)
			}
		}
	}

	private var unlockBinding: Binding<UnlockBackendKind> {
		Binding(
			get: { settings.unlockBackend },
			set: {
				guard !AppServices.isUIReview else { return }
				PasswordReplaySafety.setEnabled($0 == .keystroke)
				settings.unlockBackend = $0
				// Apply immediately rather than at next launch.
				AppServices.shared.startUnlockTrigger()
			})
	}

	/// Whether any switched-on face can unlock with a mask: only faces enrolled
	/// with upper-face prints can.
	private var maskUnlockAvailable: Bool {
		store.faces.contains { $0.isEnabled && !$0.upperPrints.isEmpty }
	}

	private var unlockInfo: String {
		"When enabled, Gaze enters your stored account password after verification. Password and Touch ID remain available. "
			+ "The password is stored on this Mac in recoverable form so Gaze can type it. Turning this off does not delete the stored password; use Revoke to remove it. "
			+ "Use Test Recognition to practice without unlocking anything."
	}

	internal var capsuleOutcomeLine: String {
		guard let capsule = NotchCapsuleController.lastBuildOutcome else { return "Not built yet" }
		return capsule.message + " (" + Self.relative.localizedString(for: capsule.at, relativeTo: Date()) + ")"
	}

	/// The readiness line, but only when there is something wrong with it.
	///
	/// A green "Ready." sitting permanently in the window is noise: the state it reports is
	/// the state the user already expects.
	internal var readinessProblem: (kind: StatusLine.Kind, message: String)? {
		let backend: UnlockBackend =
			switch settings.unlockBackend {
			case .none: NoUnlockBackend()
			case .keystroke: KeystrokeUnlockBackend()
			}

		switch backend.readiness() {
		case .ready: return nil
		case .needsSetup(let message): return (.warning, message)
		case .unavailable(let message): return (.error, message)
		}
	}

	/// A stored password kept while recognition-only mode is selected.
	///
	/// Same state and same actions as the stored branch of `passwordRow` (Change
	/// opens the setup screen that verifies before saving; Revoke clears the vault
	/// through the existing `authorize(.storePassword)` path). Nothing here flips
	/// the backend back to keystroke, so automatic unlock stays off.
	private var retainedPasswordRow: some View {
		VStack(spacing: 0) {
			SettingRow(
				title: "Account password",
				detail: "Stored earlier. Gaze doesn’t use it to unlock in this mode.",
				symbol: "key.fill"
			) {
				HStack(spacing: 6) {
					Label("Stored", systemImage: "checkmark.circle.fill")
						.font(.system(.callout, weight: .medium))
						.foregroundStyle(Theme.faceID)
					Button("Change") { openSetup(.password) }
						.gazeButton()
						.fixedSize()
					Button("Revoke", role: .destructive) { revokePassword() }
						.gazeButton()
						.fixedSize()
				}
			}
			if let passwordError = form.passwordError {
				StatusLine(kind: .error, message: passwordError)
			}
		}
	}

	private var passwordRow: some View {
		VStack(spacing: 0) {
			SettingRow(
				title: "Account password",
				detail: hasStoredPassword
					? "Encrypted with a key from this Mac's Secure Enclave"
					: "Checked against your account before it's stored",
				symbol: "key.fill"
			) {
				HStack(spacing: 6) {
					// Once it's stored there's nothing to type — the field goes away and a
					// Revoke replaces Store. Leaving an editable field sitting there after
					// the password is saved was the confusing part (Jis' note): it looked
					// unsaved. Revoke clears it and brings the field back.
					if hasStoredPassword {
						Label("Stored", systemImage: "checkmark.circle.fill")
							.font(.system(.callout, weight: .medium))
							.foregroundStyle(Theme.faceID)
						// Change, not just Revoke.
						//
						// Revoke was the only way to a stored password, so changing one meant
						// deleting it first and typing the new one into a settings row with no
						// verification screen around it — and leaving the Mac with no stored
						// password in between. This opens the setup screen built for the job,
						// which checks the password against the account before saving it.
						Button("Change") { openSetup(.password) }
							.gazeButton()
							.fixedSize()
						Button("Revoke", role: .destructive) { revokePassword() }
							.gazeButton()
							.fixedSize()
					} else {
						SettingsField(placeholder: "Required", text: $form.passwordEntry)
							.frame(width: 140)
						Button("Store") { storePassword() }
							.gazeButton()
							.disabled(form.passwordEntry.isEmpty)
							.fixedSize()
					}

					// The answer where the question gets asked.
					//
					// "How is my password stored?" is the first thing anyone security-minded
					// wants to know, and it was only answered in a file on GitHub. It belongs
					// at the field you type the password into, at the moment you are deciding
					// whether to.
					InfoButton(title: "How your password is stored") {
						Text(
							"It's encrypted with a key generated inside this Mac's Secure "
								+ "Enclave, which never leaves it. Copied to another Mac, the "
								+ "stored file is useless."
						)
						Text(
							"It is not hashed. The app has to reproduce your exact password in "
								+ "order to type it, so it keeps something it can decrypt — and "
								+ "anything running as your user account could decrypt it too. "
								+ "Your face decides when it gets typed; it isn't part of the "
								+ "encryption."
						)
						Text(
							"\"Just recognise me\" does not use an account password to unlock your Mac. "
								+ "Switching modes does not delete an existing password. Use Revoke and "
								+ "check that removal succeeds; saved autofill passwords are separate."
						)
					}
				}
			}
			if let passwordError = form.passwordError {
				StatusLine(kind: .error, message: passwordError)
			}
		}
	}

	// MARK: - Actions

	private func storePassword() {
		Task {
			guard await BiometricGate.authorize(.storePassword) else { return }
			do {
				if try PasswordVault.store(form.passwordEntry) {
					form.passwordEntry = ""
					form.passwordError = nil
					hasStoredPassword = true
				} else {
					form.passwordError = "That password didn't match your account."
				}
			} catch {
				form.passwordError = error.localizedDescription
			}
		}
	}

	/// Clear the stored password. Brings the entry field (and Store) back, so it reads as
	/// a toggle between "stored" and "not stored" rather than a one-way door.
	private func revokePassword() {
		Task {
			guard await BiometricGate.authorize(.storePassword) else { return }
			do {
				try PasswordVault.remove()
				form.passwordEntry = ""
				form.passwordError = nil
				hasStoredPassword = false
			} catch {
				form.passwordError = error.localizedDescription
			}
		}
	}

	internal func clearLockout() {
		if PasswordVault.verify(form.lockoutPassword) {
			lockout.clearAfterPasswordAuth()
			form.lockoutError = nil
			form.lockoutPassword = ""
		} else {
			form.lockoutPassword = ""
			form.lockoutError = "That password didn’t match. Try again."
		}
	}
}
