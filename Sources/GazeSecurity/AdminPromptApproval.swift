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
	internal final class ManagedAXObserver {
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
			let registered = notifications.filter {
				AXObserverAddNotification(observer, element, $0 as CFString, refcon) == .success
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

	internal let preferences: Preferences
	internal let isPasswordReplayEnabled: @MainActor () -> Bool
	internal let observesSharedPasswordReplaySafety: Bool
	internal let executionPolicy: UnlockExecutionPolicy
	internal let runningSecurityAgentsProvider: @MainActor () -> [pid_t]
	internal let isScreenLockedProvider: @MainActor () -> Bool
	internal let unlockRetryInterval: Duration
	internal let workspaceCenter: NotificationCenter
	internal let distributedCenter: NotificationCenter
	internal var isStarted = false
	internal var isSleeping = false
	internal var isLockedByNotification = false
	internal var wasMonitoringActive = false
	internal var timer: Timer?
	internal var resumeTimer: Timer?
	internal var unlockRetryTask: Task<Void, Never>?
	internal var unlockRetryGeneration: UInt64 = 0
	internal var busy = false
	internal var approveTask: Task<Void, Never>?
	internal var approveGeneration: UInt64 = 0
	internal let check: FaceApprovalCheck?
	/// Prompts already tried, so a refused or cancelled one is never retried.
	internal var handled: [AXUIElement] = []
	internal var axObservers: [pid_t: ManagedAXObserver] = [:]
	internal static let maxUnlockLagRetries = 8
	internal static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "AdminPrompt")
	nonisolated internal static let agentIdentifier = "com.apple.SecurityAgent"
	/// `SecRequirement` is an immutable compiled Security framework expression;
	/// instances are created once in static initializers and read concurrently without mutation.
	internal struct CompiledRequirement: @unchecked Sendable {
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

	nonisolated internal static let appleRequirement = CompiledRequirement("anchor apple")
	nonisolated internal static let appleOrNotarizedRequirement = CompiledRequirement(
		"(anchor apple) or (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and notarized)"
	)
	nonisolated internal static let securityAgentRequirement = CompiledRequirement(
		"anchor apple and identifier \"\(agentIdentifier)\""
	)
	/// Most recent frontmost app that is not SecurityAgent, for the requester check.
	internal static var frontmostBundleID: String?
	internal static var frontmostPID: pid_t?
	internal var activationObserver: NSObjectProtocol?
	internal var launchObserver: NSObjectProtocol?
	internal var terminateObserver: NSObjectProtocol?
	internal var powerObservers: [NSObjectProtocol] = []
	internal var lockObservers: [NSObjectProtocol] = []
	internal var preferenceObserver: NSObjectProtocol?
	internal var passwordReplayObserver: NSObjectProtocol?
	internal static let appleRequesterNames: Set<String> = [
		"installer", "system settings",
		"system preferences", "software update", "disk utility", "finder",
		"migration assistant", "directory utility", "keychain access",
	]
	internal static let riskyRequesterNames: Set<String> = [
		"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
		"osascript", "python", "python3", "perl", "ruby", "node", "swift",
		"sudo", "security", "curl", "launchctl",
		// Signed, but they run whatever code they're handed, so a signature says
		// nothing about what is asking.
		"terminal", "iterm2", "iterm", "warp", "ghostty", "script editor", "automator",
		"shortcuts", "shortcuts events",
	]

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
		runningSecurityAgentsProvider: @escaping @MainActor () -> [pid_t] = AdminPromptApproval
			.defaultRunningSecurityAgents,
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
		runningSecurityAgentsProvider: @escaping @MainActor () -> [pid_t] = AdminPromptApproval
			.defaultRunningSecurityAgents,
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

	internal var basePolicyEnabled: Bool {
		let replayEnabled = isPasswordReplayEnabled()
		return preferences.approveAdminPrompts
			&& replayEnabled
			&& executionPolicy.permitsAdminPromptApproval(passwordReplayEnabled: replayEnabled)
	}

	internal var isPausedNow: Bool {
		if preferences.isPaused { return true }
		if let pausedUntil, ContinuousClock.now < pausedUntil { return true }
		return false
	}

	/// Declined checks in a row; two of them pause handling so a flood of prompts
	/// cannot wear the user down into nodding.
	internal var declines = 0
	internal var pausedUntil: ContinuousClock.Instant?

	internal struct Prompt {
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
	internal struct Requester {
		let title: AdminPromptRules.Title
		let path: String
		let signer: String
	}

	internal struct PrecheckedPrompt {
		let title: AdminPromptRules.Title
		let matchPID: pid_t
		let matchBundleID: String?
		let bundleURL: URL
		let requiresAppleOnly: Bool
	}

	internal enum PrecheckResult {
		case matched(PrecheckedPrompt)
		case refused(String)
	}

	internal enum Evaluation {
		case allowed(Requester)
		case refused(String)
	}
}
