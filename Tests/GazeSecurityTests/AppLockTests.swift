import Foundation
import GazeCamera
import GazeCore
import GazeLockScreen
import GazeRecognition
import GazeSecurity
import Testing

@Suite("App Lock Store, State Machine, Watcher & Finder URL")
@MainActor
struct AppLockTests {
	private static let lockedApp = "com.example.locked"
	private static let freeApp = "com.example.free"
	private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)
	private static let neverLockable = [
		"com.pearleseed.Gaze",
		"com.apple.finder",
		"com.apple.systempreferences",
		"com.apple.loginwindow",
	]

	private func makeIsolatedStore() throws -> (store: AppLockStore, cleanup: () -> Void) {
		let suiteName = "com.pearleseed.Gaze.AppLockTests.\(UUID().uuidString)"
		let groupName = suiteName + ".group"
		let defaults = try #require(UserDefaults(suiteName: suiteName))
		let group = try #require(UserDefaults(suiteName: groupName))
		defaults.removePersistentDomain(forName: suiteName)
		group.removePersistentDomain(forName: groupName)
		let store = AppLockStore(defaults: defaults, groupDefaults: group)
		return (
			store,
			{
				defaults.removePersistentDomain(forName: suiteName)
				group.removePersistentDomain(forName: groupName)
			}
		)
	}

	@Test func relockPolicyTitlesAndAfterQuitLifecycle() throws {
		#expect(AppLockRelockPolicy.afterQuit.title == "After quitting")
		#expect(AppLockRelockPolicy.afterFiveMinutesInBackground.title == "After 5 minutes in the background")
		#expect(AppLockRelockPolicy.everyTime.title == "Every time it opens")
		#expect(AppLockStateMachine.backgroundLimit == 5 * 60)

		let (store, cleanup) = try makeIsolatedStore()
		defer { cleanup() }

		#expect(store.relockPolicy == .afterQuit)
		store.relockPolicy = .afterQuit
		store.add(Self.lockedApp)
		let machine = AppLockStateMachine(store: store)
		#expect(machine.state(for: Self.lockedApp, now: Self.t0) == .locked)
		#expect(machine.needsShield(Self.lockedApp, now: Self.t0))

		machine.unlock(Self.lockedApp, now: Self.t0)
		#expect(machine.state(for: Self.lockedApp, now: Self.t0) == .unlocked)
		#expect(!machine.needsShield(Self.lockedApp, now: Self.t0))

		machine.appDidResign(Self.lockedApp, now: Self.t0)
		machine.appDidActivate(Self.lockedApp, now: Self.t0)
		#expect(machine.state(for: Self.lockedApp, now: Self.t0) == .unlocked)

		machine.appDidQuit(Self.lockedApp)
		#expect(machine.state(for: Self.lockedApp, now: Self.t0) == .locked)
		#expect(machine.needsShield(Self.lockedApp, now: Self.t0))

		// Late launch notice keeps the unlock it came after; genuinely new launch locks again.
		let launched = Self.t0.addingTimeInterval(10)
		machine.unlock(Self.lockedApp, now: launched.addingTimeInterval(1))
		machine.appDidLaunch(Self.lockedApp, launchedAt: launched)
		#expect(machine.state(for: Self.lockedApp, now: launched.addingTimeInterval(2)) == .unlocked)

		machine.appDidLaunch(Self.lockedApp, launchedAt: launched.addingTimeInterval(5))
		#expect(machine.state(for: Self.lockedApp, now: launched.addingTimeInterval(6)) == .locked)

		machine.unlock(Self.lockedApp, now: launched.addingTimeInterval(20))
		machine.appDidQuit(Self.lockedApp)
		#expect(machine.needsShield(Self.lockedApp, now: launched.addingTimeInterval(20.5)))
	}

	@Test func backgroundTimeoutEveryTimeSleepAndScreenLock() throws {
		// After 5 minutes in the background.
		let (store5, cleanup5) = try makeIsolatedStore()
		defer { cleanup5() }
		store5.relockPolicy = .afterFiveMinutesInBackground
		store5.add(Self.lockedApp)
		let machine5 = AppLockStateMachine(store: store5)
		machine5.unlock(Self.lockedApp, now: Self.t0)
		machine5.appDidResign(Self.lockedApp, now: Self.t0)
		#expect(machine5.state(for: Self.lockedApp, now: Self.t0.addingTimeInterval(4 * 60)) == .unlocked)
		#expect(machine5.state(for: Self.lockedApp, now: Self.t0.addingTimeInterval(5 * 60)) == .locked)
		#expect(machine5.needsShield(Self.lockedApp, now: Self.t0.addingTimeInterval(5 * 60)))

		// Coming back to the front clears the background clock.
		machine5.unlock(Self.lockedApp, now: Self.t0)
		machine5.appDidResign(Self.lockedApp, now: Self.t0)
		machine5.appDidActivate(Self.lockedApp, now: Self.t0.addingTimeInterval(60))
		#expect(machine5.state(for: Self.lockedApp, now: Self.t0.addingTimeInterval(6 * 60)) == .unlocked)

		// A later resign must not restart the clock.
		let (storeResign, cleanupResign) = try makeIsolatedStore()
		defer { cleanupResign() }
		storeResign.relockPolicy = .afterFiveMinutesInBackground
		storeResign.add(Self.lockedApp)
		let machineResign = AppLockStateMachine(store: storeResign)
		machineResign.unlock(Self.lockedApp, now: Self.t0)
		machineResign.appDidResign(Self.lockedApp, now: Self.t0)
		machineResign.appDidResign(Self.lockedApp, now: Self.t0.addingTimeInterval(2 * 60))
		#expect(machineResign.state(for: Self.lockedApp, now: Self.t0.addingTimeInterval(5 * 60)) == .locked)

		// Every time it opens.
		let (storeEvery, cleanupEvery) = try makeIsolatedStore()
		defer { cleanupEvery() }
		storeEvery.relockPolicy = .everyTime
		storeEvery.add(Self.lockedApp)
		let machineEvery = AppLockStateMachine(store: storeEvery)
		machineEvery.unlock(Self.lockedApp, now: Self.t0)
		#expect(machineEvery.state(for: Self.lockedApp, now: Self.t0) == .unlocked)
		machineEvery.appDidResign(Self.lockedApp, now: Self.t0)
		#expect(machineEvery.state(for: Self.lockedApp, now: Self.t0) == .locked)
		machineEvery.unlock(Self.lockedApp, now: Self.t0)
		machineEvery.appDidQuit(Self.lockedApp)
		#expect(machineEvery.state(for: Self.lockedApp, now: Self.t0) == .locked)

		// Sleep and screen lock relock under every policy.
		for policy in AppLockRelockPolicy.allCases {
			let (policyStore, policyCleanup) = try makeIsolatedStore()
			defer { policyCleanup() }
			policyStore.relockPolicy = policy
			policyStore.add(Self.lockedApp)
			let policyMachine = AppLockStateMachine(store: policyStore)
			policyMachine.unlock(Self.lockedApp, now: Self.t0)
			policyMachine.systemDidSleep()
			#expect(policyMachine.state(for: Self.lockedApp, now: Self.t0) == .locked)
			policyMachine.unlock(Self.lockedApp, now: Self.t0)
			policyMachine.screenDidLock()
			#expect(policyMachine.state(for: Self.lockedApp, now: Self.t0) == .locked)
		}
	}

	@Test func neverLockableListWatcherAndFaceMisses() throws {
		#expect(AppLockStore.appGroupID == "group.com.pearleseed.Gaze")
		#expect(AppIdentity.finderExtensionIdentifier == "com.pearleseed.Gaze.Finder")
		#expect(AppLockStore.neverLockable.count == 4)

		let (store, cleanup) = try makeIsolatedStore()
		defer { cleanup() }

		for bundleID in Self.neverLockable {
			#expect(AppLockStore.isNeverLockable(bundleID))
			#expect(!store.add(bundleID))
			#expect(!store.isLocked(bundleID))
		}
		store.add(Self.lockedApp)
		store.lockedBundleIDs = Set(Self.neverLockable).union([Self.lockedApp])
		#expect(store.lockedBundleIDs == [Self.lockedApp])

		let machine = AppLockStateMachine(store: store)
		for bundleID in Self.neverLockable {
			machine.unlock(bundleID, now: Self.t0)
			#expect(!machine.needsShield(bundleID, now: Self.t0))
		}

		// Watcher shield-needed callbacks.
		let (watcherStore, watcherCleanup) = try makeIsolatedStore()
		defer { watcherCleanup() }
		watcherStore.add(Self.lockedApp)
		let watcherMachine = AppLockStateMachine(store: watcherStore)
		let watcher = AppLockWatcher(store: watcherStore, machine: watcherMachine)
		#expect(watcher.shouldShield(bundleID: Self.lockedApp, now: Self.t0))
		#expect(!watcher.shouldShield(bundleID: Self.freeApp, now: Self.t0))

		var shielded: [String] = []
		watcher.onShieldNeeded = { shielded.append($0) }
		#expect(watcher.appDidActivate(bundleID: Self.lockedApp, now: Self.t0))
		#expect(shielded == [Self.lockedApp])

		watcherMachine.unlock(Self.lockedApp, now: Self.t0)
		#expect(!watcher.shouldShield(bundleID: Self.lockedApp, now: Self.t0))
		#expect(!watcher.appDidActivate(bundleID: Self.lockedApp, now: Self.t0))
		#expect(shielded == [Self.lockedApp])

		watcherMachine.appDidQuit(Self.lockedApp)
		#expect(watcher.appDidActivate(bundleID: Self.lockedApp, now: Self.t0))
		#expect(shielded == [Self.lockedApp, Self.lockedApp])

		for bundleID in Self.neverLockable {
			#expect(!watcher.shouldShield(bundleID: bundleID, now: Self.t0))
			#expect(!watcher.appDidActivate(bundleID: bundleID, now: Self.t0))
		}
		#expect(shielded == [Self.lockedApp, Self.lockedApp])

		// Face misses disable after 3 until unlock.
		let (missStore, missCleanup) = try makeIsolatedStore()
		defer { missCleanup() }
		missStore.add(Self.lockedApp)
		let missMachine = AppLockStateMachine(store: missStore)
		#expect(missMachine.faceMissCount(for: Self.lockedApp) == 0)
		#expect(!missMachine.isFaceDisabled(Self.lockedApp))
		missMachine.recordFaceMiss(Self.lockedApp)
		missMachine.recordFaceMiss(Self.lockedApp)
		#expect(missMachine.faceMissCount(for: Self.lockedApp) == 2)
		#expect(!missMachine.isFaceDisabled(Self.lockedApp))
		missMachine.recordFaceMiss(Self.lockedApp)
		#expect(missMachine.faceMissCount(for: Self.lockedApp) == AppLockStateMachine.maxFaceMisses)
		#expect(missMachine.isFaceDisabled(Self.lockedApp))
		missMachine.unlock(Self.lockedApp, now: Self.t0)
		#expect(missMachine.faceMissCount(for: Self.lockedApp) == 0)
		#expect(!missMachine.isFaceDisabled(Self.lockedApp))

		missMachine.recordFaceMiss(Self.lockedApp)
		missMachine.unlock(Self.lockedApp, now: Self.t0)
		#expect(missMachine.faceMissCount(for: Self.lockedApp) == 0)
	}

	@Test func finderMenuTitlesToggleURLAndAuthorization() async throws {
		#expect(
			FinderLockMenu.title(selectedCount: 1, appBundleID: Self.lockedApp, isLocked: true) == "Unlock with Gaze")
		#expect(
			FinderLockMenu.title(selectedCount: 1, appBundleID: Self.lockedApp, isLocked: false) == "Lock with Gaze")
		for bundleID in Self.neverLockable {
			#expect(FinderLockMenu.title(selectedCount: 1, appBundleID: bundleID, isLocked: false) == nil)
			#expect(FinderLockMenu.title(selectedCount: 1, appBundleID: bundleID, isLocked: true) == nil)
		}
		#expect(FinderLockMenu.title(selectedCount: 0, appBundleID: Self.lockedApp, isLocked: false) == nil)
		#expect(FinderLockMenu.title(selectedCount: 2, appBundleID: Self.lockedApp, isLocked: false) == nil)
		#expect(FinderLockMenu.title(selectedCount: 1, appBundleID: nil, isLocked: false) == nil)
		#expect(FinderLockMenu.title(selectedCount: 1, appBundleID: "", isLocked: false) == nil)

		let (store, cleanup) = try makeIsolatedStore()
		defer { cleanup() }

		let toggle = try #require(FinderLockMenu.toggleURL(for: Self.lockedApp))
		#expect(FinderLockMenu.bundleID(fromToggleURL: toggle) == Self.lockedApp)
		#expect(AppLockURLAction.bundleID(from: toggle) == Self.lockedApp)

		let badURLs = [
			"gaze://app-lock/toggle",
			"gaze://app-lock/toggle?bundle=",
			"https://example.com/",
			"gaze://other/toggle?bundle=\(Self.lockedApp)",
			"gaze://app-lock/other?bundle=\(Self.lockedApp)",
		].compactMap { URL(string: $0) }
		#expect(badURLs.count == 5)
		for bad in badURLs {
			#expect(FinderLockMenu.bundleID(fromToggleURL: bad) == nil)
			#expect(AppLockURLAction.bundleID(from: bad) == nil)
			let changed = await AppLockURLAction.perform(url: bad, store: store, authorize: { _ in true })
			#expect(!changed)
		}

		let lockURL = try #require(FinderLockMenu.toggleURL(for: Self.lockedApp))
		#expect(await AppLockURLAction.perform(url: lockURL, store: store, authorize: { _ in true }))
		#expect(store.isLocked(Self.lockedApp))
		#expect(!(await AppLockURLAction.perform(url: lockURL, store: store, authorize: { _ in false })))
		#expect(store.isLocked(Self.lockedApp))
		#expect(await AppLockURLAction.perform(url: lockURL, store: store, authorize: { _ in true }))
		#expect(!store.isLocked(Self.lockedApp))
		#expect(!(await AppLockURLAction.perform(url: lockURL, store: store, authorize: { _ in false })))
		#expect(!store.isLocked(Self.lockedApp))

		for bundleID in Self.neverLockable {
			let neverURL = try #require(FinderLockMenu.toggleURL(for: bundleID))
			#expect(!(await AppLockURLAction.perform(url: neverURL, store: store, authorize: { _ in true })))
			#expect(!store.isLocked(bundleID))
		}
	}

	@Test func appLockRecognizerAttachDoesNotRetainCycleAppLockShield() throws {
		let (store, cleanup) = try makeIsolatedStore()
		defer { cleanup() }
		let machine = AppLockStateMachine(store: store)
		let enrollment = FaceEnrollmentStore(
			loadVault: { _ in nil },
			storeVault: { _, _ in },
			removeVault: { _ in }
		)

		weak var weakShield: AppLockShield?
		weak var weakRecognizer: AppLockRecognizer?
		do {
			let shield = AppLockShield(machine: machine)
			let recognizer = AppLockRecognizer(store: enrollment, machine: machine)
			recognizer.attach(to: shield)
			weakShield = shield
			weakRecognizer = recognizer
		}
		#expect(weakShield == nil)
		#expect(weakRecognizer == nil)
	}

	@Test func appLockRechecksUSBPolicyAndEnrollmentPinForAnAlreadyBoundCamera() async throws {
		let (store, cleanup) = try makeIsolatedStore()
		defer { cleanup() }
		let suiteName = "com.pearleseed.Gaze.AppLockCameraTrustTests.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suiteName))
		let portraits = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
		defer {
			defaults.removePersistentDomain(forName: suiteName)
			try? FileManager.default.removeItem(at: portraits)
		}
		let preferences = Preferences(defaults: defaults)
		let embedder = LandmarkEmbedder()
		let enrollment = FaceEnrollmentStore(
			baseEmbedder: embedder, preferences: preferences, defaults: defaults,
			portraitsDirectory: portraits, loadVault: { _ in nil }, storeVault: { _, _ in }, removeVault: { _ in },
			authorizeAdd: { true })
		let print = Faceprint(values: [1, 0], source: embedder.identifier)
		let originalPin = "usb-camera"
		let replacementPin = "replacement-camera"
		try await enrollment.add(prints: [print], cameraID: originalPin)
		let recognizer = AppLockRecognizer(store: enrollment, machine: AppLockStateMachine(store: store))

		func eligible(state: CameraController.State = .running, boundDeviceID: String? = "usb-camera") -> Bool {
			recognizer.cameraRemainsEligible(
				pinnedCamera: originalPin, boundDeviceID: boundDeviceID,
				state: state, preferences: preferences,
				isTrusted: { pin, allowExternal in
					pin == originalPin && allowExternal
				})
		}

		preferences.allowExternalCamera = true
		#expect(eligible())
		#expect(!eligible(state: .idle))
		#expect(!eligible(boundDeviceID: replacementPin))
		preferences.allowExternalCamera = false
		#expect(!eligible())
		preferences.allowExternalCamera = true
		#expect(eligible())

		try enrollment.removeAll()
		try await enrollment.add(prints: [print], cameraID: replacementPin)
		#expect(enrollment.pinnedCameraID == replacementPin)
		#expect(!eligible())
	}

	@Test func mirroredAppLockReadsReflectLiveSharedGroupUpdatesWithoutStaleStandardDefaults() throws {
		let suiteA = "com.pearleseed.Gaze.AppLockTests.\(UUID().uuidString)"
		let suiteB = "com.pearleseed.Gaze.AppLockTests.\(UUID().uuidString)"
		let groupSuite = "com.pearleseed.Gaze.AppLockTests.group.\(UUID().uuidString)"
		let defaultsA = try #require(UserDefaults(suiteName: suiteA))
		let defaultsB = try #require(UserDefaults(suiteName: suiteB))
		let group = try #require(UserDefaults(suiteName: groupSuite))
		defer {
			defaultsA.removePersistentDomain(forName: suiteA)
			defaultsB.removePersistentDomain(forName: suiteB)
			group.removePersistentDomain(forName: groupSuite)
		}

		// Pre-seed conflicting stale values in Finder's sandboxed standard defaults to prove mirrored reads ignore them.
		defaultsB.set(true, forKey: "appLockEnabled")
		defaultsB.set([Self.lockedApp], forKey: "appLockLockedApps")

		let mainAppStore = AppLockStore(defaults: defaultsA, groupDefaults: group)
		let finderStore = AppLockStore(defaults: defaultsB, groupDefaults: group)

		#expect(!finderStore.mirroredIsEnabled)
		#expect(!finderStore.isMirroredLocked(Self.lockedApp))

		// Main app enables App Lock and locks an app AFTER finderStore was constructed.
		mainAppStore.isEnabled = true
		mainAppStore.add(Self.lockedApp)
		#expect(finderStore.mirroredIsEnabled)
		#expect(finderStore.isMirroredLocked(Self.lockedApp))

		// Main app disables App Lock and removes the app later: mirrored reads reflect both immediately.
		mainAppStore.isEnabled = false
		mainAppStore.remove(Self.lockedApp)
		#expect(!finderStore.mirroredIsEnabled)
		#expect(!finderStore.isMirroredLocked(Self.lockedApp))

		// Never-lockable apps still read false even if injected into shared defaults.
		group.set([AppIdentity.bundleIdentifier], forKey: "appLockLockedApps")
		#expect(!finderStore.isMirroredLocked(AppIdentity.bundleIdentifier))
	}

	@Test func finderLockMenuReadsBundleIDFromInfoPlistWithoutNonAppFalsePositives() throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("gaze-finder-test-\(UUID().uuidString)", isDirectory: true)
		let appURL = dir.appendingPathComponent("Sample.app", isDirectory: true)
		try FileManager.default.createDirectory(
			at: appURL.appendingPathComponent("Contents"), withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let plist = """
			<?xml version="1.0" encoding="UTF-8"?>
			<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
			<plist version="1.0"><dict>
				<key>CFBundleIdentifier</key><string>com.example.finder.sample</string>
			</dict></plist>
			"""
		try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

		#expect(FinderLockMenu.bundleID(forAppURL: appURL) == "com.example.finder.sample")
		#expect(FinderLockMenu.bundleID(forAppURL: dir) == nil)
		#expect(FinderLockMenu.bundleID(forAppURL: dir.appendingPathComponent("Missing.app", isDirectory: true)) == nil)
	}

	@Test func appLockShieldFollowPolicyBacksOffWhenStationaryOrAXActive() {
		// Before initial window appears -> fast 60 ms discovery
		#expect(
			AppLockShieldFollowPolicy.pollInterval(shown: false, hasAXObserver: true, stationaryDuration: .zero)
				.interval == .milliseconds(60))
		// With AXObserver active -> slow 1.5 s toleranced safety poll
		let axPoll = AppLockShieldFollowPolicy.pollInterval(shown: true, hasAXObserver: true, stationaryDuration: .zero)
		#expect(axPoll.interval == .milliseconds(1500))
		#expect(axPoll.tolerance >= .milliseconds(250))
		// Without AXObserver: 16 ms while moving -> 250 ms after 0.5 s stationary -> 500 ms after 2 s stationary
		#expect(
			AppLockShieldFollowPolicy.pollInterval(shown: true, hasAXObserver: false, stationaryDuration: .zero)
				.interval == .milliseconds(16))
		#expect(
			AppLockShieldFollowPolicy.pollInterval(
				shown: true, hasAXObserver: false, stationaryDuration: .milliseconds(600)
			).interval == .milliseconds(250))
		#expect(
			AppLockShieldFollowPolicy.pollInterval(shown: true, hasAXObserver: false, stationaryDuration: .seconds(2))
				.interval == .milliseconds(500))
		// Windowless app hide stops after bounded attempts instead of spinning 60 ms forever
		#expect(AppLockShieldFollowPolicy.windowlessHideDelay(hideAttempts: 0) == .milliseconds(500))
		#expect(AppLockShieldFollowPolicy.windowlessHideDelay(hideAttempts: 2) == .seconds(2))
		#expect(AppLockShieldFollowPolicy.windowlessHideDelay(hideAttempts: 3) == nil)
	}

	@Test @MainActor func appLockShieldStatusDisablesMarkAnimationWhenLockedOrHidden() {
		let status = AppLockShieldStatus()
		status.phase = .scanning
		status.isVisible = false
		#expect(status.shouldAnimateMark == false)

		status.isVisible = true
		#expect(status.shouldAnimateMark == true)

		status.phase = .locked
		#expect(status.shouldAnimateMark == false)
	}

	@Test func appLockStoreCachesLockedBundleIDsAndInvalidatesOnExternalDefaultsChange() throws {
		let suiteName = "com.pearleseed.Gaze.AppLockTests.\(UUID().uuidString)"
		let groupName = suiteName + ".group"
		let defaults = try #require(UserDefaults(suiteName: suiteName))
		let group = try #require(UserDefaults(suiteName: groupName))
		defaults.removePersistentDomain(forName: suiteName)
		group.removePersistentDomain(forName: groupName)
		defer {
			defaults.removePersistentDomain(forName: suiteName)
			group.removePersistentDomain(forName: groupName)
		}

		let store = AppLockStore(defaults: defaults, groupDefaults: group)
		#expect(store.add(Self.lockedApp))
		let readsAfterAdd = store.defaultsReadCountForTesting

		// Repeated lookups hit the in-memory Set cache without re-reading UserDefaults.
		#expect(store.isLocked(Self.lockedApp))
		#expect(!store.isLocked(Self.freeApp))
		#expect(store.lockedBundleIDs == [Self.lockedApp])
		#expect(store.defaultsReadCountForTesting == readsAfterAdd)

		// External UserDefaults write invalidates the cache via UserDefaults.didChangeNotification.
		defaults.set([Self.lockedApp, Self.freeApp], forKey: "appLockLockedApps")
		#expect(store.isLocked(Self.freeApp))
		#expect(store.defaultsReadCountForTesting == readsAfterAdd + 1)

		// Subsequent lookup stays cached.
		#expect(store.isLocked(Self.lockedApp))
		#expect(store.defaultsReadCountForTesting == readsAfterAdd + 1)
	}
}
