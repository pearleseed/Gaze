import AppKit
import ApplicationServices
import CoreGraphics
import GazeCore
import GazeRecognition
import Security
import os

/// Fills macOS's own administrator password prompts ("Allow administrator access…")
/// after a face check: an enrolled face held for two
/// seconds, anti-spoof, and a movement.
///
/// Off by default, and only ever acts on a prompt that:
/// - belongs to Apple's signed SecurityAgent,
/// - asks for this account (the user name field is this user),
/// - is not one of Gaze's own prompts (Gaze never approves itself),
/// - has a title in Apple's exact wording and no other text (an app can add its
///   own words to the prompt, so those refuse it),
/// - uniquely names a running app Gaze may handle: no scripts, no shells or
///   scripting tools, exactly one running app with that name, Apple-used names
///   must be Apple-signed from /System/ or /Applications/, others Apple-signed
///   or notarized from /Applications or ~/Applications, and the requester must be
///   the app that was in front,
/// - fills via the accessibility value first and presses the prompt's default
///   button, falling back to keystrokes only with focus re-checked before each
///   event, so the password can never land in another app.
/// Touch ID prompts get their Use Password button pressed only after the nod, and
/// the revealed window must be the one that was checked and pass every check again.
/// Each prompt gets one try; a prompt that stays open afterwards is left to the user.
@MainActor
package final class AdminPromptApproval {
	package enum SignatureResult: Equatable, Sendable {
		case valid(signer: String)
		case refused(String)
	}

	@MainActor
	private final class AXObserverTarget {
		private var handler: (@MainActor (String) -> Void)?

		init(handler: @escaping @MainActor (String) -> Void) {
			self.handler = handler
		}

		func fire(notification: String) {
			handler?(notification)
		}

		func invalidate() {
			handler = nil
		}
	}

	@MainActor
	private final class ManagedAXObserver {
		private var observer: AXObserver?
		private let applicationElement: AXUIElement
		private let notifications: [String]
		private let target: AXObserverTarget

		private init(
			observer: AXObserver,
			applicationElement: AXUIElement,
			notifications: [String],
			target: AXObserverTarget
		) {
			self.observer = observer
			self.applicationElement = applicationElement
			self.notifications = notifications
			self.target = target
		}

		isolated deinit {
			invalidate()
		}

		static func create(
			pid: pid_t,
			notifications: [String],
			onEvent: @escaping @MainActor (String) -> Void
		) -> ManagedAXObserver? {
			guard AXIsProcessTrusted() else { return nil }
			var created: AXObserver?
			let callback: AXObserverCallback = { _, _, notification, refcon in
				guard let refcon, Thread.isMainThread else { return }
				let name = notification as String
				MainActor.assumeIsolated {
					let target = Unmanaged<AXObserverTarget>.fromOpaque(refcon).takeUnretainedValue()
					target.fire(notification: name)
				}
			}
			guard AXObserverCreate(pid, callback, &created) == .success, let observer = created else {
				return nil
			}
			let element = AXUIElementCreateApplication(pid)
			let target = AXObserverTarget(handler: onEvent)
			let refcon = Unmanaged.passUnretained(target).toOpaque()
			var registered: [String] = []
			for name in notifications {
				if AXObserverAddNotification(observer, element, name as CFString, refcon) == .success {
					registered.append(name)
				}
			}
			guard !registered.isEmpty else {
				target.invalidate()
				return nil
			}
			CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
			return ManagedAXObserver(
				observer: observer,
				applicationElement: element,
				notifications: registered,
				target: target
			)
		}

		func invalidate() {
			target.invalidate()
			guard let observer else { return }
			self.observer = nil
			for name in notifications {
				AXObserverRemoveNotification(observer, applicationElement, name as CFString)
			}
			let source = AXObserverGetRunLoopSource(observer)
			CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
			CFRunLoopSourceInvalidate(source)
		}
	}

	private let preferences: Preferences
	private let isPasswordReplayEnabled: @MainActor () -> Bool
	private let observesSharedPasswordReplaySafety: Bool
	private let executionPolicy: UnlockExecutionPolicy
	private let runningSecurityAgentsProvider: @MainActor () -> [pid_t]
	private let isScreenLockedProvider: @MainActor () -> Bool
	private let unlockRetryInterval: Duration
	private let workspaceCenter: NotificationCenter
	private let distributedCenter: NotificationCenter
	private var isStarted = false
	private var isSleeping = false
	private var isLockedByNotification = false
	private var wasMonitoringActive = false
	private var timer: Timer?
	private var resumeTimer: Timer?
	private var unlockRetryTask: Task<Void, Never>?
	private var unlockRetryGeneration: UInt64 = 0
	private var busy = false
	private var approveTask: Task<Void, Never>?
	private var approveGeneration: UInt64 = 0
	private let check: FaceApprovalCheck?
	/// Prompts already tried, so a refused or cancelled one is never retried.
	private var handled: [AXUIElement] = []
	private var axObservers: [pid_t: ManagedAXObserver] = [:]
	private static let maxUnlockLagRetries = 8
	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "AdminPrompt")
	private nonisolated static let agentIdentifier = "com.apple.SecurityAgent"
	/// `SecRequirement` is an immutable compiled Security framework expression;
	/// instances are created once in static initializers and read concurrently without mutation.
	private struct CompiledRequirement: @unchecked Sendable {
		let value: SecRequirement?

		nonisolated init(_ expression: String) {
			var requirement: SecRequirement?
			if SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess {
				self.value = requirement
			} else {
				self.value = nil
			}
		}
	}

	private nonisolated static let appleRequirement = CompiledRequirement("anchor apple")
	private nonisolated static let appleOrNotarizedRequirement = CompiledRequirement(
		"(anchor apple) or (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and notarized)"
	)
	private nonisolated static let securityAgentRequirement = CompiledRequirement(
		"anchor apple and identifier \"\(agentIdentifier)\""
	)
	/// Most recent frontmost app that is not SecurityAgent, for the requester check.
	private static var frontmostBundleID: String?
	private static var frontmostPID: pid_t?
	private var activationObserver: NSObjectProtocol?
	private var launchObserver: NSObjectProtocol?
	private var terminateObserver: NSObjectProtocol?
	private var powerObservers: [NSObjectProtocol] = []
	private var lockObservers: [NSObjectProtocol] = []
	private var preferenceObserver: NSObjectProtocol?
	private var passwordReplayObserver: NSObjectProtocol?
	private static let appleRequesterNames: Set<String> = ["installer", "system settings",
		"system preferences", "software update", "disk utility", "finder",
		"migration assistant", "directory utility", "keychain access"]
	private static let riskyRequesterNames: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
		"osascript", "python", "python3", "perl", "ruby", "node", "swift",
		"sudo", "security", "curl", "launchctl",
		// Signed, but they run whatever code they're handed, so a signature says
		// nothing about what is asking.
		"terminal", "iterm2", "iterm", "warp", "ghostty", "script editor", "automator",
		"shortcuts", "shortcuts events"]

	package static func defaultRunningSecurityAgents() -> [pid_t] {
		NSRunningApplication.runningApplications(withBundleIdentifier: agentIdentifier).map(\.processIdentifier)
	}

	package static func defaultIsScreenLocked() -> Bool {
		guard
			let session = CGSessionCopyCurrentDictionary() as? [String: Any],
			let locked = session["CGSSessionScreenIsLocked"] as? Bool
		else {
			return false
		}
		return locked
	}

	package var isMonitoringActive: Bool {
		isStarted
			&& basePolicyEnabled
			&& !isPausedNow
			&& !isSleeping
			&& !isLockedByNotification
			&& !isScreenLockedProvider()
	}

	package var isPollingActive: Bool { timer != nil }
	package var isUnlockRetryActiveForTesting: Bool { unlockRetryTask != nil }
	package static var frontmostAttributionForTesting: (bundleID: String?, pid: pid_t?) {
		(frontmostBundleID, frontmostPID)
	}

	package convenience init(
		store: FaceEnrollmentStore,
		lockout: LockoutManager,
		check: FaceApprovalCheck,
		preferences: Preferences = .shared,
		isPasswordReplayEnabled: (@MainActor () -> Bool)? = nil,
		executionPolicy: UnlockExecutionPolicy = .current,
		runningSecurityAgentsProvider: @escaping @MainActor () -> [pid_t] = AdminPromptApproval.defaultRunningSecurityAgents,
		isScreenLockedProvider: @escaping @MainActor () -> Bool = AdminPromptApproval.defaultIsScreenLocked,
		unlockRetryInterval: Duration = .milliseconds(250),
		workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
		distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
	) {
		self.init(
			check: check,
			preferences: preferences,
			isPasswordReplayEnabled: isPasswordReplayEnabled,
			executionPolicy: executionPolicy,
			runningSecurityAgentsProvider: runningSecurityAgentsProvider,
			isScreenLockedProvider: isScreenLockedProvider,
			unlockRetryInterval: unlockRetryInterval,
			workspaceCenter: workspaceCenter,
			distributedCenter: distributedCenter
		)
	}

	package init(
		check: FaceApprovalCheck? = nil,
		preferences: Preferences = .shared,
		isPasswordReplayEnabled: (@MainActor () -> Bool)? = nil,
		executionPolicy: UnlockExecutionPolicy = .current,
		runningSecurityAgentsProvider: @escaping @MainActor () -> [pid_t] = AdminPromptApproval.defaultRunningSecurityAgents,
		isScreenLockedProvider: @escaping @MainActor () -> Bool = AdminPromptApproval.defaultIsScreenLocked,
		unlockRetryInterval: Duration = .milliseconds(250),
		workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
		distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
	) {
		self.check = check
		self.preferences = preferences
		self.observesSharedPasswordReplaySafety = (isPasswordReplayEnabled == nil)
		self.isPasswordReplayEnabled = isPasswordReplayEnabled ?? { PasswordReplaySafety.isEnabled }
		self.executionPolicy = executionPolicy
		self.runningSecurityAgentsProvider = runningSecurityAgentsProvider
		self.isScreenLockedProvider = isScreenLockedProvider
		self.unlockRetryInterval = unlockRetryInterval
		self.workspaceCenter = workspaceCenter
		self.distributedCenter = distributedCenter
	}

	package func start() {
		isStarted = true
		if preferenceObserver == nil {
			preferenceObserver = observeSyncNotification(name: .gazeAdminPromptPolicyChanged, object: preferences)
		}
		if observesSharedPasswordReplaySafety, passwordReplayObserver == nil {
			passwordReplayObserver = observeSyncNotification(name: .gazePasswordReplaySafetyChanged, object: nil)
		}
		syncTimerState()
	}

	package func stop() {
		isStarted = false
		tearDownTimersAndObservers()
	}

	isolated deinit {
		tearDownTimersAndObservers()
	}

	private func observeSyncNotification(name: Notification.Name, object: Any?) -> NSObjectProtocol {
		NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
			if Thread.isMainThread {
				MainActor.assumeIsolated { self?.syncTimerState() }
			} else {
				Task { @MainActor [weak self] in self?.syncTimerState() }
			}
		}
	}

	private func attachPowerAndLockObserversIfNeeded() {
		if powerObservers.isEmpty {
			for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
				powerObservers.append(
					workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
						MainActor.assumeIsolated {
							guard let self else { return }
							self.isSleeping = true
							self.syncTimerState()
						}
					}
				)
			}
			for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
				powerObservers.append(
					workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
						MainActor.assumeIsolated {
							guard let self else { return }
							self.isSleeping = false
							self.syncTimerState()
						}
					}
				)
			}
		}
		if lockObservers.isEmpty {
			lockObservers.append(
				distributedCenter.addObserver(
					forName: Notification.Name("com.apple.screenIsLocked"),
					object: nil,
					queue: .main
				) { [weak self] _ in
					MainActor.assumeIsolated {
						guard let self else { return }
						self.isLockedByNotification = true
						self.syncTimerState()
					}
				}
			)
			lockObservers.append(
				distributedCenter.addObserver(
					forName: Notification.Name("com.apple.screenIsUnlocked"),
					object: nil,
					queue: .main
				) { [weak self] _ in
					MainActor.assumeIsolated {
						guard let self else { return }
						self.isLockedByNotification = false
						self.cancelUnlockRetry()
						self.syncTimerState()
					}
				}
			)
		}
	}

	private func attachMonitoringObserversIfNeeded() {
		if activationObserver == nil {
			activationObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didActivateApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				let bundleID = app?.bundleIdentifier
				let pid = app?.processIdentifier
				MainActor.assumeIsolated {
					guard let self, self.isMonitoringActive else { return }
					if let pid, bundleID != Self.agentIdentifier {
						Self.frontmostBundleID = bundleID
						Self.frontmostPID = pid
					} else if bundleID == Self.agentIdentifier {
						self.syncTimerState()
					}
				}
			}
		}
		if launchObserver == nil {
			launchObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didLaunchApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				guard app?.bundleIdentifier == Self.agentIdentifier else { return }
				MainActor.assumeIsolated {
					self?.syncTimerState()
				}
			}
		}
		if terminateObserver == nil {
			terminateObserver = workspaceCenter.addObserver(
				forName: NSWorkspace.didTerminateApplicationNotification,
				object: nil,
				queue: .main
			) { [weak self] note in
				let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
				guard app?.bundleIdentifier == Self.agentIdentifier else { return }
				let pid = app?.processIdentifier
				MainActor.assumeIsolated {
					guard let self else { return }
					if let pid, let observer = self.axObservers.removeValue(forKey: pid) {
						observer.invalidate()
					}
					self.handled.removeAll { !Self.isOpen($0) }
					self.syncTimerState()
				}
			}
		}
	}

	private func tearDownActiveMonitoring() {
		wasMonitoringActive = false
		Self.frontmostBundleID = nil
		Self.frontmostPID = nil
		timer?.invalidate()
		timer = nil
		approveGeneration &+= 1
		approveTask?.cancel()
		approveTask = nil
		busy = false
		for observer in axObservers.values {
			observer.invalidate()
		}
		axObservers.removeAll()
		handled.removeAll()
		if let activationObserver {
			workspaceCenter.removeObserver(activationObserver)
			self.activationObserver = nil
		}
		if let launchObserver {
			workspaceCenter.removeObserver(launchObserver)
			self.launchObserver = nil
		}
		if let terminateObserver {
			workspaceCenter.removeObserver(terminateObserver)
			self.terminateObserver = nil
		}
	}

	private func tearDownPowerAndLockObservers() {
		cancelUnlockRetry()
		isSleeping = false
		isLockedByNotification = false
		for observer in powerObservers {
			workspaceCenter.removeObserver(observer)
		}
		powerObservers.removeAll()
		for observer in lockObservers {
			distributedCenter.removeObserver(observer)
		}
		lockObservers.removeAll()
	}

	private func tearDownTimersAndObservers() {
		resumeTimer?.invalidate()
		resumeTimer = nil
		cancelUnlockRetry()
		tearDownActiveMonitoring()
		tearDownPowerAndLockObservers()
		if let preferenceObserver {
			NotificationCenter.default.removeObserver(preferenceObserver)
			self.preferenceObserver = nil
		}
		if let passwordReplayObserver {
			NotificationCenter.default.removeObserver(passwordReplayObserver)
			self.passwordReplayObserver = nil
		}
	}

	private func cancelUnlockRetry() {
		unlockRetryGeneration &+= 1
		unlockRetryTask?.cancel()
		unlockRetryTask = nil
	}

	private func scheduleUnlockRetryIfNeeded() {
		guard unlockRetryTask == nil else { return }
		unlockRetryGeneration &+= 1
		let generation = unlockRetryGeneration
		let interval = unlockRetryInterval
		unlockRetryTask = Task { [weak self] in
			for _ in 0..<Self.maxUnlockLagRetries {
				try? await Task.sleep(for: interval)
				guard !Task.isCancelled, let self, self.unlockRetryGeneration == generation else { return }
				self.syncTimerState()
				if self.isMonitoringActive
					|| !self.isStarted
					|| !self.basePolicyEnabled
					|| self.isPausedNow
					|| self.isSleeping
					|| self.isLockedByNotification {
					break
				}
			}
			guard let self, self.unlockRetryGeneration == generation else { return }
			self.unlockRetryTask = nil
		}
	}

	package func syncTimerState() {
		resumeTimer?.invalidate()
		resumeTimer = nil

		if let internalPausedUntil = pausedUntil, ContinuousClock.now >= internalPausedUntil {
			pausedUntil = nil
		}

		guard isStarted, basePolicyEnabled else {
			tearDownPowerAndLockObservers()
			tearDownActiveMonitoring()
			return
		}

		var resumeDelay: TimeInterval?
		if let prefPausedUntil = preferences.pausedUntil {
			let remaining = prefPausedUntil.timeIntervalSinceNow
			if remaining > 0 {
				resumeDelay = max(resumeDelay ?? 0, remaining)
			}
		}
		if let internalPausedUntil = pausedUntil {
			let remainingDuration = ContinuousClock.now.duration(to: internalPausedUntil)
			let seconds = Double(remainingDuration.components.seconds)
				+ Double(remainingDuration.components.attoseconds) / 1e18
			if seconds > 0 {
				resumeDelay = max(resumeDelay ?? 0, seconds)
			}
		}

		if let resumeDelay {
			tearDownPowerAndLockObservers()
			tearDownActiveMonitoring()
			// Fire slightly past the deadline so `preferences.isPaused` (`pausedUntil > Date()`) reads false.
			let oneShot = Timer(timeInterval: resumeDelay + 0.005, repeats: false) { [weak self] _ in
				MainActor.assumeIsolated { self?.syncTimerState() }
			}
			oneShot.tolerance = resumeDelay > 10 ? min(5.0, resumeDelay * 0.05) : 0
			RunLoop.main.add(oneShot, forMode: .common)
			resumeTimer = oneShot
			return
		}

		attachPowerAndLockObserversIfNeeded()

		guard isMonitoringActive else {
			tearDownActiveMonitoring()
			if isStarted, basePolicyEnabled, !isPausedNow, !isSleeping, !isLockedByNotification, isScreenLockedProvider() {
				scheduleUnlockRetryIfNeeded()
			} else {
				cancelUnlockRetry()
			}
			return
		}
		cancelUnlockRetry()

		let becomingActive = !wasMonitoringActive
		wasMonitoringActive = true

		if becomingActive {
			if let front = NSWorkspace.shared.frontmostApplication,
				front.bundleIdentifier != Self.agentIdentifier {
				Self.frontmostBundleID = front.bundleIdentifier
				Self.frontmostPID = front.processIdentifier
			}
		}

		attachMonitoringObserversIfNeeded()

		let agentPIDs = runningSecurityAgentsProvider()
		syncAXObservers(for: agentPIDs)
		syncSafetyTimer(hasAgents: !agentPIDs.isEmpty)

		if becomingActive || !agentPIDs.isEmpty {
			poll()
		}
	}

	private func syncAXObservers(for agentPIDs: [pid_t]) {
		let activeSet = Set(agentPIDs)
		for (pid, observer) in axObservers where !activeSet.contains(pid) {
			observer.invalidate()
			axObservers.removeValue(forKey: pid)
		}
		guard AXIsProcessTrusted() else { return }
		for pid in agentPIDs where axObservers[pid] == nil {
			if let observer = ManagedAXObserver.create(
				pid: pid,
				notifications: [
					kAXWindowCreatedNotification,
					kAXFocusedWindowChangedNotification,
					kAXUIElementDestroyedNotification,
				],
				onEvent: { [weak self] notification in
					guard let self else { return }
					if notification == kAXUIElementDestroyedNotification {
						self.handled.removeAll { !Self.isOpen($0) }
					}
					self.poll()
				}
			) {
				axObservers[pid] = observer
			}
		}
	}

	private func syncSafetyTimer(hasAgents: Bool) {
		if hasAgents {
			guard timer == nil else { return }
			let safetyTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
				MainActor.assumeIsolated { self?.safetyPollTick() }
			}
			safetyTimer.tolerance = 0.25
			RunLoop.main.add(safetyTimer, forMode: .common)
			self.timer = safetyTimer
		} else {
			timer?.invalidate()
			timer = nil
			handled.removeAll()
		}
	}

	private func safetyPollTick() {
		let agentPIDs = runningSecurityAgentsProvider()
		guard isMonitoringActive, !agentPIDs.isEmpty else {
			syncTimerState()
			return
		}
		syncAXObservers(for: agentPIDs)
		poll()
	}

	private var basePolicyEnabled: Bool {
		let replayEnabled = isPasswordReplayEnabled()
		return preferences.approveAdminPrompts
			&& replayEnabled
			&& executionPolicy.permitsAdminPromptApproval(passwordReplayEnabled: replayEnabled)
	}

	private var isPausedNow: Bool {
		if preferences.isPaused { return true }
		if let pausedUntil, ContinuousClock.now < pausedUntil { return true }
		return false
	}

	/// Declined checks in a row; two of them pause handling so a flood of prompts
	/// cannot wear the user down into nodding.
	private var declines = 0
	private var pausedUntil: ContinuousClock.Instant?

	// MARK: - Finding a prompt

	private struct Prompt {
		let pid: pid_t
		let window: AXUIElement
		let field: AXUIElement?
		let usePasswordButton: AXUIElement?
		/// Static texts in window order; the first is the title line.
		let texts: [String]
		/// Every other title, description and value the window exposes.
		let otherStrings: [String]
	}

	/// The requester as checked, for the consent panel.
	private struct Requester {
		let title: AdminPromptRules.Title
		let path: String
		let signer: String
	}

	private struct PrecheckedPrompt {
		let title: AdminPromptRules.Title
		let matchPID: pid_t
		let matchBundleID: String?
		let bundleURL: URL
		let requiresAppleOnly: Bool
	}

	private enum PrecheckResult {
		case matched(PrecheckedPrompt)
		case refused(String)
	}

	private func poll() {
		if let pausedUntil {
			guard ContinuousClock.now >= pausedUntil else { return }
			self.pausedUntil = nil
		}
		guard isMonitoringActive, !busy, let check, AXIsProcessTrusted(), AutofillConsoleSession.current() != nil else {
			if !busy { handled.removeAll() }
			return
		}
		guard !check.isBusy else { return }
		let agentPIDs = runningSecurityAgentsProvider()
		guard !agentPIDs.isEmpty else {
			handled.removeAll()
			return
		}
		for pid in agentPIDs {
			guard let prompt = Self.prompts(in: pid).first(where: { candidate in
				!handled.contains(where: { CFEqual($0, candidate.window) })
			}) else { continue }
			handled.append(prompt.window)
			guard Self.isAppleSecurityAgent(pid: prompt.pid) else {
				Self.logger.error("A password prompt came from a process that isn't Apple's SecurityAgent; ignoring it.")
				continue
			}
			// Re-read on every prompt rather than trusting the cached setting alone.
			guard Preferences.adminPromptApprovalIsStored() else {
				Self.logger.notice("Not handling the admin prompt: the setting is not confirmed in the keychain.")
				continue
			}
			let candidate: PrecheckedPrompt
			switch Self.precheck(prompt) {
			case .refused(let reason):
				Self.logger.notice("Not handling the admin prompt: \(reason, privacy: .public)")
				continue
			case .matched(let matched):
				candidate = matched
			}
			busy = true
			approveGeneration &+= 1
			let generation = approveGeneration
			approveTask = Task { [weak self] in
				guard let self else { return }
				defer {
					if self.approveGeneration == generation {
						self.busy = false
						self.approveTask = nil
					}
				}
				switch await Self.finishEvaluation(candidate) {
				case .refused(let reason):
					guard !Task.isCancelled else { return }
					Self.logger.notice("Not handling the admin prompt: \(reason, privacy: .public)")
				case .allowed(let requester):
					guard !Task.isCancelled, self.isMonitoringActive, self.approveGeneration == generation else { return }
					await self.approve(prompt, requester: requester)
				}
			}
			return
		}
	}

	private static func prompts(in pid: pid_t) -> [Prompt] {
		let app = AXUIElementCreateApplication(pid)
		var found: [Prompt] = []
		for window in elements(app, kAXWindowsAttribute) {
			var secure: AXUIElement?
			var usePasswordButton: AXUIElement?
			var userName: String?
			var texts: [String] = []
			var others: [String] = []
			walk(window, depth: 0) { element in
				let role = string(element, kAXRoleAttribute)
				for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
					if let text = string(element, attribute), !text.isEmpty { others.append(text) }
				}
				switch role {
				case kAXTextFieldRole:
					if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { secure = element }
					else if userName == nil { userName = string(element, kAXValueAttribute) }
				case kAXStaticTextRole:
					if let text = string(element, kAXValueAttribute) { texts.append(text) }
				case kAXButtonRole:
					if usePasswordButton == nil {
						let title = string(element, kAXTitleAttribute) ?? string(element, kAXDescriptionAttribute)
						if title == "Use Password…" || title == "Use Password..." { usePasswordButton = element }
					}
				default: break
				}
			}
			// Gaze's own Touch ID prompts guard its settings; approving them with the
			// face they protect would make them pointless.
			guard !(texts + others).contains(where: { $0.contains("Gaze") }) else { continue }
			if let secure {
				guard let userName,
					userName == NSUserName() || userName == NSFullUserName() else { continue }
				found.append(Prompt(pid: pid, window: window, field: secure, usePasswordButton: usePasswordButton,
					texts: texts, otherStrings: others))
				continue
			}
			// Touch ID layout: no password field yet, so no user name to check; the
			// name check runs again once the button reveals the password field.
			guard let button = usePasswordButton else { continue }
			found.append(Prompt(pid: pid, window: window, field: nil, usePasswordButton: button,
				texts: texts, otherStrings: others))
		}
		return found
	}

	/// Apple-signed and identified as SecurityAgent: a lookalike window from any other
	/// process never gets the password.
	private static func isAppleSecurityAgent(pid: pid_t) -> Bool {
		var code: SecCode?
		let attributes = [kSecGuestAttributePid: pid] as CFDictionary
		guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
			let code,
			let requirement = securityAgentRequirement.value else { return false }
		return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
	}

	private enum Evaluation {
		case allowed(Requester)
		case refused(String)
	}

	/// Fast synchronous checks on MainActor before off-main signature verification.
	private static func precheck(_ prompt: Prompt) -> PrecheckResult {
		let title: AdminPromptRules.Title
		switch AdminPromptRules.evaluate(staticTexts: prompt.texts, otherStrings: prompt.otherStrings) {
		case .refused(let reason): return .refused(reason)
		case .allowed(let parsed): title = parsed
		}
		let name = title.name
		if riskyRequesterNames.contains(name.lowercased()) {
			return .refused("scripting tools are never approved")
		}
		let matches = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
		guard !matches.isEmpty else { return .refused("no running app matches the requester") }
		guard matches.count == 1, let match = matches.first else {
			return .refused("more than one running app matches the requester")
		}
		guard let bundleURL = match.bundleURL else { return .refused("the requesting app has no bundle") }
		let url = bundleURL.resolvingSymlinksInPath().standardizedFileURL
		let requiresAppleOnly = appleRequesterNames.contains(name.lowercased())
		return .matched(PrecheckedPrompt(
			title: title,
			matchPID: match.processIdentifier,
			matchBundleID: match.bundleIdentifier,
			bundleURL: url,
			requiresAppleOnly: requiresAppleOnly
		))
	}

	/// Completes prompt evaluation with off-MainActor code-sign verification, path rules,
	/// volume check, and frontmost requester validation.
	private static func finishEvaluation(_ candidate: PrecheckedPrompt) async -> Evaluation {
		let url = candidate.bundleURL
		let requiresAppleOnly = candidate.requiresAppleOnly
		let signature = await Task.detached(priority: .userInitiated) {
			Self.verifyBundleSignature(url: url, requiresAppleOnly: requiresAppleOnly)
		}.value
		guard !Task.isCancelled else {
			return .refused("the admin prompt check was cancelled")
		}
		let signer: String
		switch signature {
		case .refused(let reason):
			return .refused(reason)
		case .valid(let verifiedSigner):
			signer = verifiedSigner
		}
		let path = url.path
		if requiresAppleOnly {
			guard path.hasPrefix("/System/") || path.hasPrefix("/Applications/") else {
				return .refused("the requesting app is outside the system and applications folders")
			}
		} else {
			if let reason = AdminPromptRules.pathRefusal(path, home: realHome) { return .refused(reason) }
			guard isOnApplicationsVolume(url) else {
				return .refused("the requesting app is on a different volume from its Applications folder")
			}
		}
		guard let frontPID = frontmostPID,
			candidate.matchPID == frontPID,
			candidate.matchBundleID == frontmostBundleID else {
			return .refused("requester was not the app in front")
		}
		return .allowed(Requester(title: candidate.title, path: path, signer: signer))
	}

	/// Whether Gaze may handle this prompt. Never filled: prompts whose title is
	/// not in Apple's wording or that carry any other text (an app can add its own
	/// through the authorization environment), scripts, shells and scripting tools,
	/// anything not currently running as a signed app, unsigned or tampered apps,
	/// duplicated names, Apple names claimed from outside /System/ or /Applications/
	/// or without an Apple signature, other apps outside an Applications folder, and
	/// requesters that were not the app in front.
	private static func evaluate(_ prompt: Prompt) async -> Evaluation {
		switch precheck(prompt) {
		case .refused(let reason):
			return .refused(reason)
		case .matched(let candidate):
			return await finishEvaluation(candidate)
		}
	}

	private static var realHome: String {
		FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
	}

	/// A disk image mounted inside an Applications folder sits on its own volume;
	/// the app must share the volume of the folder it claims to be in.
	private static func isOnApplicationsVolume(_ url: URL) -> Bool {
		let home = realHome
		let folder = url.path.hasPrefix("/Applications/")
			? URL(fileURLWithPath: "/Applications")
			: URL(fileURLWithPath: home).appendingPathComponent("Applications")
		guard let appVolume = try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
			let folderVolume = try? folder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else { return false }
		return appVolume.isEqual(folderVolume)
	}

	/// Verifies the requesting bundle's signature once off-MainActor using cached requirements.
	package nonisolated static func verifyBundleSignature(url: URL, requiresAppleOnly: Bool) -> SignatureResult {
		let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
		var code: SecStaticCode?
		guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
			return .refused(requiresAppleOnly ? "the requesting app is not Apple-signed" : "the requesting app is not signed and notarized")
		}
		if requiresAppleOnly {
			guard let requirement = appleRequirement.value,
				SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
				return .refused("the requesting app is not Apple-signed")
			}
			return .valid(signer: "Apple")
		}
		guard let requirement = appleOrNotarizedRequirement.value,
			SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
			return .refused("the requesting app is not signed and notarized")
		}
		if let appleOnly = appleRequirement.value,
			SecStaticCodeCheckValidity(code, flags, appleOnly) == errSecSuccess {
			return .valid(signer: "Apple")
		}
		return .valid(signer: signerName(from: code) ?? "Unknown developer")
	}

	/// The developer as the signature names it, e.g. "Example Inc (ABCDE12345)".
	private nonisolated static func signerName(from code: SecStaticCode) -> String? {
		var info: CFDictionary?
		guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
			let dict = info as? [String: Any] else { return nil }
		let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
		if let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
			let leaf = certificates.first,
			let summary = SecCertificateCopySubjectSummary(leaf) as String? {
			let prefix = "Developer ID Application: "
			let name = summary.hasPrefix(prefix) ? String(summary.dropFirst(prefix.count)) : summary
			if let team, !name.contains(team) { return "\(name) (\(team))" }
			return name
		}
		return team
	}

	// MARK: - Approving

	private func approve(_ prompt: Prompt, requester: Requester) async {
		guard let check, (try? PasswordVault.containsPassword()) == true, !PasswordVault.isStale else { return }
		let name = requester.title.name
		let subject = "\(name) \(requester.title.action)"
		let details = FaceApprovalCheck.Details(name: name, action: requester.title.action, rows: [
			(label: "Location", value: AdminPromptRules.abbreviated(requester.path, home: Self.realHome)),
			(label: "Signed by", value: requester.signer),
		])
		let outcome = await check.run(subject: subject, details: details,
			isStillWanted: { [weak self] in self?.isMonitoringActive == true && Self.isOpen(prompt.window) },
			onApproved: { [weak self] in
				guard let self else { return false }
				return await self.confirmAndFill(prompt, requester: requester)
			})
		guard !Task.isCancelled else { return }
		Self.logger.notice("Admin prompt check ended: \(String(describing: outcome), privacy: .public)")
		switch outcome {
		case .approved:
			declines = 0
		case .cancelled, .failed:
			declines += 1
			if declines >= 2 {
				declines = 0
				pausedUntil = ContinuousClock.now.advanced(by: .seconds(300))
				syncTimerState()
				Self.logger.notice("Two admin prompts in a row were declined; not handling admin prompts for 5 minutes.")
			}
		case .unavailable:
			break
		}
	}

	/// Runs only after the face and nod passed. Reveals the password field if the
	/// prompt is the Touch ID layout, then fills only if the window is the same one
	/// that was checked and still passes every check.
	private func confirmAndFill(_ prompt: Prompt, requester: Requester) async -> Bool {
		var current = Self.prompts(in: prompt.pid).first { CFEqual($0.window, prompt.window) }
		if current?.field == nil {
			guard let button = current?.usePasswordButton ?? prompt.usePasswordButton else { return false }
			current = await waitForPasswordField(in: prompt, pressing: button)
		}
		guard let current, current.field != nil, CFEqual(current.window, prompt.window) else {
			Self.logger.notice("The checked prompt did not show its password field; not filling.")
			return false
		}
		if !handled.contains(where: { CFEqual($0, current.window) }) { handled.append(current.window) }
		guard isMonitoringActive, Preferences.adminPromptApprovalIsStored(), Self.isAppleSecurityAgent(pid: current.pid) else {
			return false
		}
		switch await Self.evaluate(current) {
		case .refused(let reason):
			Self.logger.notice("The prompt changed after the face check (\(reason, privacy: .public)); not filling.")
			return false
		case .allowed(let again):
			guard again.title == requester.title, again.path == requester.path, again.signer == requester.signer else {
				Self.logger.notice("The prompt's requester changed after the face check; not filling.")
				return false
			}
		}
		return fill(current)
	}

	private static func passwordFieldPrompt(matching prompt: Prompt) -> Prompt? {
		prompts(in: prompt.pid).first {
			CFEqual($0.window, prompt.window) && $0.field != nil
		}
	}

	private func waitForPasswordField(in prompt: Prompt, pressing button: AXUIElement) async -> Prompt? {
		let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		let axObserver = ManagedAXObserver.create(
			pid: prompt.pid,
			notifications: [
				kAXFocusedUIElementChangedNotification,
				kAXLayoutChangedNotification,
				kAXWindowCreatedNotification,
			],
			onEvent: { _ in
				_ = continuation.yield(())
			}
		)
		var fallbackTicker: Task<Void, Never>?
		defer {
			fallbackTicker?.cancel()
			axObserver?.invalidate()
			continuation.finish()
		}

		AXUIElementPerformAction(button, kAXPressAction as CFString)

		if let ready = Self.passwordFieldPrompt(matching: prompt) {
			return ready
		}

		let deadline = ContinuousClock.now.advanced(by: .seconds(2))
		fallbackTicker = Task { @MainActor in
			while !Task.isCancelled {
				let remaining = ContinuousClock.now.duration(to: deadline)
				if remaining <= .zero {
					continuation.finish()
					return
				}
				try? await Task.sleep(for: min(.milliseconds(250), remaining))
				if Task.isCancelled { return }
				_ = continuation.yield(())
			}
		}

		for await _ in events {
			guard !Task.isCancelled, isMonitoringActive else { return nil }
			if let ready = Self.passwordFieldPrompt(matching: prompt) {
				return ready
			}
			if ContinuousClock.now >= deadline {
				return nil
			}
		}
		return nil
	}

	/// Sets the password via the accessibility value and presses the prompt's
	/// default button, falling back to keystrokes only if setting the value
	/// fails, with the system-wide focused element re-checked before each
	/// posted event so the password can never land in another app.
	@discardableResult
	private func fill(_ prompt: Prompt) -> Bool {
		guard let field = prompt.field else { return false }
		let systemWide = AXUIElementCreateSystemWide()
		var focused: CFTypeRef?
		guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
			let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
			CFEqual(focused as! AXUIElement, field) else {
			Self.logger.notice("The prompt's password field lost focus; not typing.")
			return false
		}
		do {
			guard let password = try PasswordVault.password() else { return false }
			if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, password as CFString) == .success {
				var readable = false
				var nonEmpty = false
				var countValue: CFTypeRef?
				if AXUIElementCopyAttributeValue(field, "AXNumberOfCharacters" as CFString, &countValue) == .success {
					readable = true
					if let n = countValue as? Int { nonEmpty = n > 0 }
					else if let n = countValue as? NSNumber { nonEmpty = n.intValue > 0 }
				} else {
					var value: CFTypeRef?
					if AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value) == .success,
						let s = value as? String {
						readable = true
						nonEmpty = !s.isEmpty
					}
				}
				guard !readable || nonEmpty else {
					Self.logger.notice("The prompt's password field did not take the value; not submitting.")
					return false
				}
				if let button = Self.defaultButton(in: prompt.window) {
					AXUIElementPerformAction(button, kAXPressAction as CFString)
				} else {
					Self.logger.notice("The prompt has no default button; leaving it for the user to submit.")
				}
				Self.logger.notice("Admin prompt filled after a face check.")
				return true
			}
			let events = try Keystrokes.clearFieldEvents() + Keystrokes.passwordEvents(password)
			guard CGPreflightPostEventAccess() else { return false }
			for event in events {
				var current: CFTypeRef?
				guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &current) == .success,
					let current, CFGetTypeID(current) == AXUIElementGetTypeID(),
					CFEqual(current as! AXUIElement, field) else {
					Self.logger.notice("The prompt's password field lost focus while typing; stopped.")
					return false
				}
				event.post(tap: .cghidEventTap)
			}
			Self.logger.notice("Admin prompt filled after a face check.")
			return true
		} catch {
			Self.logger.error("Could not fill the admin prompt: \(error.localizedDescription, privacy: .public)")
			return false
		}
	}

	/// The prompt's submit button: the window's default button, a button marked
	/// as the default, or a known submit title.
	private static func defaultButton(in window: AXUIElement) -> AXUIElement? {
		var def: CFTypeRef?
		if AXUIElementCopyAttributeValue(window, kAXDefaultButtonAttribute as CFString, &def) == .success,
			let def, CFGetTypeID(def) == AXUIElementGetTypeID() {
			return (def as! AXUIElement)
		}
		let titles: Set<String> = ["Allow Access", "OK", "Unlock", "Install Software", "Modify Configuration"]
		var titled: AXUIElement?
		var marked: AXUIElement?
		walk(window, depth: 0) { element in
			guard string(element, kAXRoleAttribute) == kAXButtonRole else { return }
			if marked == nil {
				if string(element, kAXSubroleAttribute) == "AXDefaultButton" {
					marked = element
				} else {
					var flag: CFTypeRef?
					if AXUIElementCopyAttributeValue(element, "AXDefaultButton" as CFString, &flag) == .success {
						if let b = flag as? Bool, b { marked = element }
						else if let n = flag as? NSNumber, n.boolValue { marked = element }
					}
				}
			}
			if titled == nil, let title = string(element, kAXTitleAttribute), titles.contains(title) {
				titled = element
			}
		}
		return marked ?? titled
	}

	// MARK: - Accessibility helpers

	/// Whether the window still exists: a closed window's element stops answering.
	private static func isOpen(_ window: AXUIElement) -> Bool {
		var value: CFTypeRef?
		return AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &value) == .success
	}

	private static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
		var value: CFTypeRef?
		guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
		return value as? [AXUIElement] ?? []
	}

	private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
		var value: CFTypeRef?
		guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
		return value as? String
	}

	private static func walk(_ element: AXUIElement, depth: Int, _ visit: (AXUIElement) -> Void) {
		guard depth < 12 else { return }
		visit(element)
		for child in elements(element, kAXChildrenAttribute) { walk(child, depth: depth + 1, visit) }
	}
}
