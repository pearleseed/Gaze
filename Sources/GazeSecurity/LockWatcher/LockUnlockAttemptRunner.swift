import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import IOKit
import IOKit.pwr_mgt

extension LockWatcher {

	/// How long to keep looking after the screen locks before giving up.
	///
	/// Bounded on purpose: a camera that runs for the whole time the Mac sits locked is a
	/// battery and privacy problem. If the user isn't there in the first few seconds they
	/// have walked away, and they can wake the screen to try again.
	internal static let searchWindow: TimeInterval = 12

	/// How long the face must keep matching, continuously, before the Mac unlocks.
	///
	/// Both a security and a feel decision. Recognition alone completes in under 200ms,
	/// which is fast enough that someone walking past the camera could unlock the machine
	/// before they had registered it happening — and fast enough that the animation reads
	/// as a glitch. Requiring the match to hold means a deliberate look unlocks and a
	/// glance does not.
	///
	/// 0.3 s: people who turn movements off chose speed. It still has to
	/// be a steady look, every frame of it still passes the photo and screen checks, and a
	/// face merely passing through the frame breaks the hold and starts it again.
	internal static let requiredMatchDuration: TimeInterval = 0.3

	/// The hold when a movement challenge is configured. The challenge itself is the
	/// proof of presence, so the hold can be shorter and the unlock feel sooner — but
	/// only on that path. With the challenge off, the full hold above is all that stands
	/// between a match and the password, and it stays.
	internal static let requiredMatchDurationWithChallenge: TimeInterval = 0.5

	/// How long a face must match before the movement is asked for. The full hold above
	/// still has to complete before the password goes in; this only starts the movement
	/// sooner, so the hold and the movement run at the same time.
	internal static let challengeLead: Duration = .milliseconds(200)

	/// How long a face has to be looked at, without matching, before it counts as rejected.
	///
	/// Comfortably longer than `requiredMatchDuration`, or a face that needs a moment to be
	/// recognised would be turned away before it had the chance.
	internal static let rejectAfter: TimeInterval = 4.0

	/// The pause between a rejection and the next attempt.
	internal static let retryCooldown: TimeInterval = 2.0

	/// Below this overlap a match counts as a different physical subject, even for the
	/// same enrolled face, and restarts the hold rather than inheriting it.
	internal static let subjectChangeOverlap: CGFloat = 0.2

	/// How far below the match threshold the tracked face may score while it is
	/// mid-movement the requested way, inside the interruption grace. Twice the turning
	/// allowance: a nod tips the face away from the enrolled prints more than a turn.
	internal static let movementExcursionScoreDrop: Float = 0.30

	/// How long Follow the light shows its tick before the next prompt or the unlock.
	internal static let lookConfirmation: Duration = .milliseconds(300)

	/// Cold cameras waking from sleep spend ~400 ms ramping auto-exposure and white balance.
	/// During this brief window, spoof-flagged frames are still skipped (fail-closed) without
	/// committing a hard lockout rejection, matching `SceneBrightness`'s exposure settle.
	internal static let exposureSettleWindow: Duration = .milliseconds(450)

	/// Intersection over union of two Vision-normalized boxes. Same space on both sides
	/// is all it needs; the values never leave this comparison.
	internal static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
		let intersection = a.intersection(b)
		guard !intersection.isNull, !intersection.isEmpty else { return 0 }
		let union = a.width * a.height + b.width * b.height - intersection.width * intersection.height
		guard union > 0 else { return 0 }
		return (intersection.width * intersection.height) / union
	}

	// MARK: - Attempt

	internal func attemptUnlock(
		inputBaseline: LockAttemptInputMonitor.Baseline, identifier: UUID,
		prestarted: (camera: CameraController, started: Task<Void, Never>)? = nil
	) async {
		// Whatever ends the scan — an unlock, a rejection, the lockout, a camera that
		// died — the edge light goes out with it.
		SceneBrightness.reset()
		defer { if attemptID == identifier { LockScreenLight.shared.hide() } }
		let telemetry = LockAttemptTelemetry(watcher: self, identifier: identifier)
		guard
			let session = await prepareAttemptSession(
				inputBaseline: inputBaseline, identifier: identifier, telemetry: telemetry, prestarted: prestarted)
		else { return }
		let camera = session.camera
		defer { camera.stop() }
		// Keep the screen awake during a scan and its movement challenge. Camera
		// and model startup do not hold this assertion while they wait.
		var displayAssertion = IOPMAssertionID(0)
		let holdsDisplay =
			IOPMAssertionCreateWithName(
				kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
				IOPMAssertionLevel(kIOPMAssertionLevelOn),
				"Gaze is checking for your face" as CFString,
				&displayAssertion) == kIOReturnSuccess
		defer { if holdsDisplay { IOPMAssertionRelease(displayAssertion) } }

		telemetry.logSearchStarted()

		// Keeps looking until the person gives up, not until a stopwatch runs out.
		//
		// This used to be a single 12-second window from the moment the screen locked, and
		// one failure ended the whole thing: after being rejected once you could stand in
		// front of the camera indefinitely and nothing would happen until you locked the
		// screen again. The window now measures *absence* — twelve seconds with nobody in
		// front of the camera means you walked away, and that is when it stops. A face that
		// is present and rejected simply gets another go.
		//
		// Still bounded, and by the thing that should bound it: six rejections and the
		// lockout takes over.
		let attemptDeadline = ContinuousClock.now.advanced(by: .seconds(60))
		guard session.inputMonitor.requestIsCurrent() else { return }

		let loop = LockUnlockLoop(
			watcher: self,
			identifier: identifier,
			telemetry: telemetry,
			session: session,
			attemptDeadline: attemptDeadline
		)
		await loop.run()
	}
}
