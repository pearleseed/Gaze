import AppKit
import GazeCore
import GazeDesign
import GazeLockScreen
import GazeRecognition
import GazeSecurity
import SwiftUI

/// Retains input and validation feedback while the Settings window changes panes.
struct SettingsUnlockForm {
	var passwordEntry = ""
	var passwordError: String?
	var lockoutPassword = ""
	var lockoutError: String?
}

struct SettingsUnlockPane: View {
	internal static let relative: RelativeDateTimeFormatter = {
		let formatter = RelativeDateTimeFormatter()
		formatter.unitsStyle = .full
		return formatter
	}()

	let store: FaceEnrollmentStore
	let lockout: LockoutManager
	@Bindable var settings: Preferences
	let isPaused: Bool
	let cameraGranted: Bool
	let accessibilityGranted: Bool
	@Binding var hasStoredPassword: Bool
	@Binding var form: SettingsUnlockForm
	let highlightedSection: String?
	let openSetup: (SetupStep) -> Void
	let revealSettingsSection: (String) -> Void

	@Environment(\.openWindow) private var openWindow
	@Environment(\.colorScheme) internal var colorScheme

	@AppStorage("storedPasswordStale") private var storedPasswordStale = false
	@State private var readinessProblem: (kind: StatusLine.Kind, message: String)?
	@State private var isVerifyingPassword = false

	internal var currentReadinessProblem: (kind: StatusLine.Kind, message: String)? { readinessProblem }
	internal var isPasswordVerificationInFlight: Bool { isVerifyingPassword }

	var body: some View {
		if lockout.isLockedOut { lockoutSection }
		hero.settingsDestination("hero", highlightedSection: highlightedSection)
		if store.isEnrolled { manageSection }
		unlockSection
			.settingsDestination("unlockSection", highlightedSection: highlightedSection)
			.onAppear { refreshReadiness() }
			.onChange(of: settings.unlockBackend) { _, _ in refreshReadiness() }
			.onChange(of: hasStoredPassword) { _, _ in refreshReadiness() }
			.onChange(of: accessibilityGranted) { _, _ in refreshReadiness() }
			.onChange(of: cameraGranted) { _, _ in refreshReadiness() }
			.onChange(of: storedPasswordStale) { _, _ in refreshReadiness() }
			.onReceive(
				NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
			) { _ in
				refreshReadiness()
			}
			.onReceive(
				NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
			) { _ in
				refreshReadiness()
			}
		UnlockAttemptsSection().settingsDestination("unlockAttemptsSection", highlightedSection: highlightedSection)
	}

	// MARK: - Overview

	/// The glyph, the state, and the two things you can do about it.
	private var hero: some View {
		SettingsSection {
			// Laid out sideways, not as a centred stack.
			//
			// Centred, the glyph and its two buttons left a column of empty card either
			// side and the pane opened on a mostly blank box. A status row reads as part of
			// the settings rather than as a splash screen.
			HStack(spacing: 14) {
				Image(nsImage: GazeBrand.appIcon)
					.resizable()
					.interpolation(.high)
					.frame(width: 42, height: 42)
					.accessibilityHidden(true)

				VStack(alignment: .leading, spacing: 3) {
					Text(heroTitle)
						.font(Typography.heroTitle)
						.foregroundStyle(Theme.label)
					Text(heroDetail)
						.font(Typography.detail)
						.foregroundStyle(Theme.secondaryLabel)
						.fixedSize(horizontal: false, vertical: true)
				}

				Spacer(minLength: 8)

				// Equal widths.
				//
				// Two right-aligned buttons whose labels differ in length — "Set Up Again"
				// over "Test Recognition" — left a ragged left edge between them. Matching
				// their widths is what makes them read as a pair.
				VStack(alignment: .trailing, spacing: 6) {
					if isPaused {
						Button {
							settings.resume()
						} label: {
							Text("Resume Gaze").frame(maxWidth: .infinity)
						}
						.gazeButton(.primary, size: .large)
					}
					if store.isEnrolled, !cameraGranted {
						Button {
							revealSettingsSection("permissionsSection")
						} label: {
							Text("Review Permissions").frame(maxWidth: .infinity)
						}
						.gazeButton(.primary, size: .large)
					} else if store.isEnrolled, !isPaused, PasswordReplaySafety.isEnabled,
						settings.unlockBackend != .none, readinessProblem != nil
					{
						Button {
							revealSettingsSection(accessibilityGranted ? "unlockSection" : "permissionsSection")
						} label: {
							Text("Review Setup").frame(maxWidth: .infinity)
						}
						.gazeButton(.primary, size: .large)
					} else if !store.isEnrolled {
						Button {
							SetupRequest.beginOnboarding()
							AppActivation.bringToFront()
							openWindow(id: "enrollment")
						} label: {
							Text("Set Up Gaze")
								.frame(maxWidth: .infinity)
						}
						.gazeButton(.primary, size: .large)
						.disabled(!store.canAddFace)
						.help(
							store.canAddFace
								? "Add your face to unlock this Mac" : "Remove an enrolled face before adding another")
					}

					if store.isEnrolled {
						Button {
							AppActivation.bringToFront()
							openWindow(id: "test")
						} label: {
							Text("Test Recognition").frame(maxWidth: .infinity)
						}
						.gazeButton(size: .large)
					}
				}
				.frame(width: 168)
			}
			.padding(.horizontal, Theme.rowInset)
			.padding(.vertical, 14)
		}
	}

	private var heroTitle: String {
		if lockout.isLockedOut { return "Gaze is locked out" }
		if !store.isEnrolled { return "Set up Gaze" }
		if isPaused { return "Gaze is paused" }
		if !cameraGranted { return "Camera access needed" }
		if !PasswordReplaySafety.isEnabled { return "Mac unlocking is off" }
		if settings.unlockBackend == .none { return "Recognition only" }
		if readinessProblem != nil { return "Unlock needs attention" }
		return "Gaze is ready"
	}

	private var heroDetail: String {
		if lockout.isLockedOut { return "Enter your account password below to enable Gaze again." }
		if store.isCorrupted { return "Your enrolled face couldn’t be read. Enroll it again." }
		if !store.isEnrolled { return "Add your face to get started." }
		if isPaused, let until = settings.pausedUntil {
			return
				"Face recognition resumes at \(until.formatted(date: .omitted, time: .shortened)). You can resume it sooner here."
		}
		if !cameraGranted { return "Allow the camera so Gaze can recognise you." }
		if !PasswordReplaySafety.isEnabled {
			return "Enable Unlock my Mac to use face verification. Your password and Touch ID remain available."
		}
		if settings.unlockBackend == .none {
			return "Try Test Recognition below. Nothing runs on the lock screen in this mode."
		}
		if let problem = readinessProblem { return problem.message }
		return store.faces.count == 1 ? "Your face can unlock this Mac." : "Your enrolled faces can unlock this Mac."
	}

	/// The enrolled faces, one row each.
	///
	/// A list rather than a single "Remove enrolled face" button, because there can
	/// be several now. The footer is the important part: every face here opens
	/// *this* account with *this* password, so a second face is not a second user —
	/// it is giving somebody your login. That has to be said where faces are added,
	/// not buried in a document nobody opens.
	private var manageSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(store.faces.count == 1 ? "Enrolled face" : "Enrolled faces")
				.font(Typography.groupTitle)
				.foregroundStyle(Theme.secondaryLabel)
				.padding(.horizontal, 4)
			if !store.faces.isEmpty, !store.anyEnabled {
				Text(FaceEnrollmentStore.allFacesOffMessage)
					.font(Typography.detail)
					.foregroundStyle(Theme.secondaryLabel)
					.fixedSize(horizontal: false, vertical: true)
					.padding(.horizontal, 4)
			}
			// Tiles in a row, the way Touch ID & Password lists fingerprints.
			//
			// Apple has already answered this exact question — several enrolments of
			// the same biometric, each named, added and removed — and the answer is
			// not a list of rows. A tile is the size of the thing it represents, the
			// name sits under it where a name belongs, and adding one is a tile in the
			// same row rather than a button somewhere else in the pane.
			HStack(alignment: .top, spacing: 12) {
				ForEach(store.faces) { face in
					// Touched so the tile redraws when a picture is chosen.
					//
					// Portraits live on disk rather than on `face`, and `portrait(for:)` is
					// a method, so calling it observes nothing — without this read the tile
					// would keep its initials until something else invalidated the body.
					// It was written as `portraitRevision >= 0 ? … : nil`, which did perform
					// the read but is unsigned and therefore always true, leaving a dead
					// branch the compiler rightly complained about.
					// A ViewBuilder needs the `let` to discard the value; it subscribes to the observable.
					// swiftlint:disable:next redundant_discardable_let
					let _ = store.portraitRevision
					FaceTile(
						face: face,
						avatar: store.avatar(for: face.id),
						isEnabled: Binding(
							get: { store.faces.first(where: { $0.id == face.id })?.isEnabled ?? face.isEnabled },
							set: { enabled in
								Task {
									// Switching off only narrows who can unlock, so it
									// needs no check. Switching on widens it again, so
									// it goes through the same confirmation as removing
									// a face. The store is untouched when the prompt is
									// cancelled, and the switch reads back from the
									// store, so it settles back on its own.
									if enabled {
										guard await BiometricGate.authorize(.removeEnrollment) else { return }
									}
									store.setEnabled(face.id, enabled)
								}
							}),
						rename: { store.rename(face.id, to: $0) },
						setPortrait: { store.setPortrait($0, for: face.id) },
						setAvatarPreset: { store.setAvatarPreset($0, for: face.id) },
						remove: {
							Task {
								guard await BiometricGate.authorize(.removeEnrollment) else { return }
								store.remove(face.id)
							}
						})
				}

				if store.canAddFace {
					AddFaceTile {
						SetupRequest.begin()
						AppActivation.bringToFront()
						openWindow(id: "enrollment")
					}
				}

				Spacer(minLength: 0)
			}
			.frame(maxWidth: .infinity)
			.padding(.horizontal, Theme.rowInset)
			.padding(.vertical, 8)
			if !manageFooter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
				Text(manageFooter)
					.font(Typography.detail)
					.foregroundStyle(Theme.secondaryLabel)
					.fixedSize(horizontal: false, vertical: true)
					.padding(.horizontal, 4)
			}
		}
	}

	private var manageFooter: String {
		var lines: [String] = []
		if store.faces.count > 1 {
			lines.append(
				"Any of these faces unlocks this Mac with your password. "
					+ "They are not separate accounts.")
		}
		if !store.canAddFace {
			lines.append("Gaze holds up to \(FaceEnrollmentStore.maximumFaces) faces.")
		}
		if store.embedder.identifier.hasPrefix("landmark") {
			lines.append(
				"No recognition model is installed, so Gaze is matching face geometry only. "
					+ "That tells you from a stranger but is much weaker than a trained model.")
		}
		return lines.joined(separator: " ")
	}

	// MARK: - Lockout

	private var lockoutSection: some View {
		SettingsSection(
			title: "Locked out",
			footer: "Gaze is disabled after \(LockoutManager.maxAttempts) failed attempts."
		) {
			VStack(spacing: 0) {
				SettingRow(
					title: "Account password",
					symbol: "exclamationmark.lock.fill", symbolTint: Theme.danger
				) {
					HStack(spacing: 6) {
						SettingsField(placeholder: "Required", text: $form.lockoutPassword)
							.frame(width: 140)
							.onChange(of: form.lockoutPassword) { _, value in
								if !value.isEmpty { form.lockoutError = nil }
							}
						Button("Unlock") { clearLockout() }
							.gazeButton()
							.disabled(form.lockoutPassword.isEmpty || isVerifyingPassword)
					}
				}
				if let lockoutError = form.lockoutError {
					StatusLine(kind: .error, message: lockoutError)
				}
			}
		}
	}

	// MARK: - Readiness & Password Verification

	internal func refreshReadiness() {
		let backend: UnlockBackend =
			switch settings.unlockBackend {
			case .none: NoUnlockBackend()
			case .keystroke: KeystrokeUnlockBackend()
			}

		switch backend.readiness() {
		case .ready:
			readinessProblem = nil
		case .needsSetup(let message):
			readinessProblem = (.warning, message)
		case .unavailable(let message):
			readinessProblem = (.error, message)
		}
	}

	internal func storePassword() {
		guard !isVerifyingPassword else { return }
		let entered = form.passwordEntry
		isVerifyingPassword = true
		Task {
			guard await BiometricGate.authorize(.storePassword) else {
				isVerifyingPassword = false
				return
			}
			let outcome = await Task.detached(priority: .userInitiated) { () -> Result<Bool, Error> in
				do { return .success(try PasswordVault.store(entered)) } catch { return .failure(error) }
			}.value
			isVerifyingPassword = false
			switch outcome {
			case .success(true):
				form.passwordEntry = ""
				form.passwordError = nil
				hasStoredPassword = true
			case .success(false):
				form.passwordError = "That password didn't match your account."
			case .failure(let error):
				form.passwordError = error.localizedDescription
			}
		}
	}

	private func clearLockout() {
		guard !isVerifyingPassword else { return }
		let entered = form.lockoutPassword
		isVerifyingPassword = true
		Task {
			let verified = await Task.detached(priority: .userInitiated) {
				PasswordVault.verify(entered)
			}.value
			isVerifyingPassword = false
			if verified {
				lockout.clearAfterPasswordAuth()
				form.lockoutError = nil
				form.lockoutPassword = ""
			} else {
				form.lockoutPassword = ""
				form.lockoutError = "That password didn’t match. Try again."
			}
		}
	}
}
