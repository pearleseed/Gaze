import Foundation
import GazeCore
import GazeRecognition
import GazeSecurity
import Testing

@Suite("Website Lock Face Approval Policy")
@MainActor
struct WebsiteLockApprovalTests {
	private func makeFace(
		id: UUID = UUID(),
		name: String = "Owner",
		cameraID: String = "builtin-camera",
		isEnabled: Bool = true
	) -> FaceEnrollment {
		FaceEnrollment(
			id: id,
			name: name,
			prints: [],
			embedder: "coreml:112x112:arcface-2.73",
			cameraID: cameraID,
			isEnabled: isEnabled
		)
	}

	@Test func allowWhilePausedPermitsWebsiteLockOnly() {
		let face = makeFace()

		let websiteLockContext = FaceApprovalCheck.resolveApprovalContext(
			enabled: [face],
			verificationFace: nil,
			allowedFaceIDs: nil,
			pinnedCameraID: "builtin-camera",
			allowWhilePaused: true,
			isPaused: true,
			isLockedOut: false,
			recordsGlobalLockout: false
		)
		#expect(websiteLockContext?.allowedFaces.map(\.id) == [face.id])
		#expect(websiteLockContext?.pinnedCameraID == "builtin-camera")

		let adminWhenPaused = FaceApprovalCheck.resolveApprovalContext(
			enabled: [face],
			verificationFace: nil,
			allowedFaceIDs: nil,
			pinnedCameraID: "builtin-camera",
			allowWhilePaused: false,
			isPaused: true,
			isLockedOut: false,
			recordsGlobalLockout: true
		)
		#expect(adminWhenPaused == nil)

		let passwordFillWhenPaused = FaceApprovalCheck.resolveApprovalContext(
			enabled: [face],
			verificationFace: face,
			allowedFaceIDs: nil,
			pinnedCameraID: "builtin-camera",
			allowWhilePaused: false,
			isPaused: true,
			isLockedOut: false,
			recordsGlobalLockout: true
		)
		#expect(passwordFillWhenPaused == nil)
	}

	@Test func recordsGlobalLockoutFalseIgnoresLockoutAndSkipsMutations() async {
		let face = makeFace()

		let websiteLockContext = FaceApprovalCheck.resolveApprovalContext(
			enabled: [face],
			verificationFace: nil,
			allowedFaceIDs: nil,
			pinnedCameraID: "builtin-camera",
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: true,
			recordsGlobalLockout: false
		)
		#expect(websiteLockContext?.allowedFaces.map(\.id) == [face.id])

		let globalCheckWhenLockedOut = FaceApprovalCheck.resolveApprovalContext(
			enabled: [face],
			verificationFace: nil,
			allowedFaceIDs: nil,
			pinnedCameraID: "builtin-camera",
			allowWhilePaused: false,
			isPaused: false,
			isLockedOut: true,
			recordsGlobalLockout: true
		)
		#expect(globalCheckWhenLockedOut == nil)

		var savedStates: [LockoutManager.State] = []
		let storedState = LockoutManager.State(consecutiveFailures: LockoutManager.maxAttempts, forcedLockout: true)
		let lockout = LockoutManager(
			load: { storedState },
			save: { savedStates.append($0) }
		)
		#expect(lockout.isLockedOut)

		let suite = "com.pearleseed.gaze.websiteLockApprovalTests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suite)!
		defer { defaults.removePersistentDomain(forName: suite) }
		let store = FaceEnrollmentStore(
			baseEmbedder: LandmarkEmbedder(),
			preferences: Preferences(defaults: defaults),
			defaults: defaults,
			loadVault: { _ in nil },
			storeVault: { _, _ in },
			removeVault: { _ in }
		)
		let check = FaceApprovalCheck(store: store, lockout: lockout)

		check.recordFailureIfNeeded(recordsGlobalLockout: false)
		check.recordSuccessIfNeeded(recordsGlobalLockout: false)
		#expect(savedStates.isEmpty)

		let outcome = await check.run(
			subject: "mail.google.com",
			allowedFaceIDs: nil,
			allowWhilePaused: true,
			recordsGlobalLockout: false,
			isStillWanted: { true },
			onApprovedFace: { _ in true }
		)
		#expect(outcome == .unavailable)
		#expect(savedStates.isEmpty)

		var activeState = LockoutManager.State(consecutiveFailures: 1, forcedLockout: false)
		var activeSaves = 0
		let activeLockout = LockoutManager(
			load: { activeState },
			save: {
				activeSaves += 1
				activeState = $0
			}
		)
		let activeCheck = FaceApprovalCheck(store: store, lockout: activeLockout)
		activeCheck.recordFailureIfNeeded(recordsGlobalLockout: false)
		#expect(activeSaves == 0 && activeState.consecutiveFailures == 1)

		activeCheck.recordFailureIfNeeded(recordsGlobalLockout: true)
		#expect(activeSaves == 1 && activeState.consecutiveFailures == 2)

		activeCheck.recordSuccessIfNeeded(recordsGlobalLockout: false)
		#expect(activeSaves == 1 && activeState.consecutiveFailures == 2)

		activeCheck.recordSuccessIfNeeded(recordsGlobalLockout: true)
		#expect(activeSaves == 2 && activeState.consecutiveFailures == 0)
	}

	@Test func allowedFaceIDsFiltersStrictlyAndResolvesMultiCamera() {
		let faceA = makeFace(name: "MacBook", cameraID: "builtin-cam")
		let faceB = makeFace(name: "Studio", cameraID: "usb-cam")
		let revokedID = UUID()

		// Filtering to a single allowed face resolves that face's camera even when store.pinnedCameraID == nil.
		let singleAllowed = FaceApprovalCheck.resolveApprovalContext(
			enabled: [faceA, faceB],
			verificationFace: nil,
			allowedFaceIDs: [faceA.id],
			pinnedCameraID: nil,
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: false,
			recordsGlobalLockout: false,
			resolveBuiltInCameraID: { nil }
		)
		#expect(singleAllowed?.allowedFaces.map(\.id) == [faceA.id])
		#expect(singleAllowed?.pinnedCameraID == "builtin-cam")
		#expect(singleAllowed?.usedBuiltInFallback == false)

		// Filtering when no enabled face matches returns nil (faceRevoked).
		let revoked = FaceApprovalCheck.resolveApprovalContext(
			enabled: [faceA, faceB],
			verificationFace: nil,
			allowedFaceIDs: [revokedID],
			pinnedCameraID: "builtin-cam",
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: false,
			recordsGlobalLockout: false,
			resolveBuiltInCameraID: { "builtin-cam" }
		)
		#expect(revoked == nil)

		let emptyFilter = FaceApprovalCheck.resolveApprovalContext(
			enabled: [faceA],
			verificationFace: nil,
			allowedFaceIDs: Set(),
			pinnedCameraID: "builtin-cam",
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: false,
			recordsGlobalLockout: false
		)
		#expect(emptyFilter == nil)

		// Multi-camera with no single shared camera falls back to trusted built-in camera when available.
		let multiCameraFallback = FaceApprovalCheck.resolveApprovalContext(
			enabled: [faceA, faceB],
			verificationFace: nil,
			allowedFaceIDs: [faceA.id, faceB.id],
			pinnedCameraID: nil,
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: false,
			recordsGlobalLockout: false,
			resolveBuiltInCameraID: { "builtin-cam" }
		)
		#expect(multiCameraFallback?.allowedFaces.map(\.id) == [faceA.id, faceB.id])
		#expect(multiCameraFallback?.pinnedCameraID == "builtin-cam")
		#expect(multiCameraFallback?.usedBuiltInFallback == true)

		// Multi-camera without a trusted built-in camera fails closed.
		let multiCameraNoBuiltIn = FaceApprovalCheck.resolveApprovalContext(
			enabled: [faceA, faceB],
			verificationFace: nil,
			allowedFaceIDs: nil,
			pinnedCameraID: nil,
			allowWhilePaused: true,
			isPaused: false,
			isLockedOut: false,
			recordsGlobalLockout: false,
			resolveBuiltInCameraID: { nil }
		)
		#expect(multiCameraNoBuiltIn == nil)
	}
}
