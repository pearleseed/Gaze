import GazeCamera
import GazeCore
import GazeDesign
import GazeRecognition
import SwiftUI

/// Live recognition, with the numbers shown.
///
/// This exists to answer one question before any system authentication is touched: is
/// recognition actually good enough to unlock with? Enrolling a face proves nothing on
/// its own — what matters is the margin between your score and a stranger's, and the only
/// way to see that is to watch it run.
///
/// The anti-spoof read-out mirrors what the lock screen actually checks (`AntiSpoofGate`):
/// the passive texture model and the object detector, the two signals that gate a real
/// unlock. Blink is shown alongside as the plainest demonstration that a photo can't pass.
///
/// Nothing here changes any setting or unlocks anything. It is safe to leave open.
struct RecognitionTestView: View {

	let store: FaceEnrollmentStore

	@Environment(\.openWindow) private var openWindow
	@Environment(\.dismissWindow) private var dismissWindow

	@State private var model = RecognitionTestState()
	@State private var showsDetail = false

	var body: some View {
		let onSetupAction: (() -> Void)? = store.isEnrolled ? nil : { handleSetup() }
		RecognitionTestPanel(
			readout: model.readout(store: store, includeDiagnostics: showsDetail),
			showsDetail: $showsDetail,
			next: { model.nextChallenge() },
			reset: { model.reset() },
			onSetup: onSetupAction,
			camera: { cameraPreview },
			companion: { GazeCompanionView(motion: model.companionMotion(store: store)) }
		)
		.onChange(of: model.challenge.isComplete) { _, complete in
			if complete { AccessibilityNotification.Announcement("Movement complete").post() }
		}
		.padding(.top, 18)
		.background(WindowGlass(keepsTitle: true))
		.preferredColorScheme(.dark)
		.task {
			AppActivation.bringToFront()
			IrisLocator.warmUp()
			// No enrollment means no capture: opening this test must not prompt for
			// camera access. The setup button owns the path forward instead.
			guard store.isEnrolled else { return }
			guard !ForegroundCameraClaim.shared.appLockIsScanning else { return }
			await model.camera.start(pinnedDeviceID: store.pinnedCameraID)
			await model.runRecognition(store: store)
		}
		.onDisappear {
			model.stopCapture()
			AppActivation.returnToBackgroundIfIdle()
		}
		.onChange(of: model.camera.frameID) { _, _ in model.updateMeasurements(store: store) }
		.onChange(of: ForegroundCameraClaim.shared.appLockIsScanning) { _, scanning in
			if scanning {
				model.stopCapture()
			} else {
				Task {
					guard store.isEnrolled else { return }
					await model.camera.start(pinnedDeviceID: store.pinnedCameraID)
					await model.runRecognition(store: store)
				}
			}
		}
		.onChange(of: model.camera.state) { _, state in
			model.handleCameraStateChange(state)
		}
		.onChange(of: store.faces.map(\.id)) { _, _ in
			model.handleFacesChange()
		}
	}

	@ViewBuilder private var cameraPreview: some View {
		if !store.isEnrolled {
			ZStack {
				Theme.surface
				VStack(spacing: 12) {
					Image(systemName: "person.crop.rectangle").font(.title2)
					Text("Enroll your face before testing recognition.")
						.multilineTextAlignment(.center)
				}.font(.callout).foregroundStyle(Theme.secondaryLabel).padding(24)
			}
		} else if ForegroundCameraClaim.shared.appLockIsScanning {
			ZStack {
				Theme.surface
				Text("Paused while App Lock checks your face")
					.multilineTextAlignment(.center)
			}.font(.callout).foregroundStyle(Theme.secondaryLabel).padding(24)
		} else if model.camera.state == .running {
			CameraPreview(controller: model.camera)
				.overlay {
					RecognitionFaceBoxOverlay(faceLabels: model.faceLabels, frameSize: model.frameSize)
				}
				// A tuning tool, not part of the test: it crowded the status pill and cost a
				// model run per frame. `defaults write com.pearleseed.Gaze showEyeReadout -bool YES`.
				.overlay(alignment: .bottomTrailing) {
					if RecognitionTestState.showsEyeReadout { eyesRow.padding(14) }
				}
		} else {
			ZStack {
				Theme.surface
				VStack(spacing: 12) {
					if model.camera.state == .idle {
						ProgressView().controlSize(.small)
						Text("Starting camera…")
					} else {
						Image(systemName: "video.slash").font(.title2)
						Text(model.statusText(store: store)).multilineTextAlignment(.center)
						if model.camera.state == .denied {
							Text(
								"Allow camera access in System Settings → Privacy & Security → Camera, then reopen this test."
							)
							.font(.caption).multilineTextAlignment(.center)
						}
					}
				}.font(.callout).foregroundStyle(Theme.secondaryLabel).padding(24)
			}
		}
	}

	private func handleSetup() {
		model.stopCapture()
		SetupRequest.beginOnboarding()
		AppActivation.bringToFront(userInitiated: true)
		openWindow(id: "enrollment")
		dismissWindow(id: "test")
	}

	@ViewBuilder private var eyesRow: some View {
		if model.canChallenge(store: store) {
			HStack(spacing: 8) {
				Text("Eyes").font(.caption).foregroundStyle(.white.opacity(0.7))
				ZStack {
					Capsule().fill(.white.opacity(0.2)).frame(width: 120, height: 4)
					if let vision = model.pupilVision {
						Circle().fill(.white.opacity(0.45)).frame(width: 7, height: 7)
							.offset(x: Self.dotX(vision))
					}
					if let pixel = model.pupilPixel {
						Circle().fill(.white).frame(width: 7, height: 7)
							.offset(x: Self.dotX(pixel))
					}
				}.frame(width: 120)
				Text(model.pupilPixel.map { String(format: "%+.2f", $0) } ?? "—")
					.font(.caption).monospacedDigit().foregroundStyle(.white)
				Button(model.eyeCheckStep != nil ? "Checking…" : (model.eyeCheckResult ?? "Check eyes")) {
					model.runEyeCheck()
				}
				.buttonStyle(.plain)
				.font(.caption.weight(.semibold)).monospacedDigit()
				.foregroundStyle(.white)
				.disabled(model.eyeCheckStep != nil)
			}
			.padding(.horizontal, 12).padding(.vertical, 7)
			.background(.black.opacity(0.55), in: Capsule())
			.background(.ultraThinMaterial, in: Capsule())
			.accessibilityElement(children: .combine)
			.accessibilityLabel("Pupil offset")
			.accessibilityValue(model.pupilPixel.map { String(format: "%+.2f", $0) } ?? "No reading")
		}
	}

	private static func dotX(_ value: Double) -> CGFloat {
		-min(max(value / 0.25, -1), 1) * 56
	}
}
