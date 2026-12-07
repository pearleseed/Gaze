import AppKit
import Foundation

/// Caches `NSWorkspace` bundle lookups (display name, icon, installation state) and
/// candidate suggestion availability for `SettingsAppLockPane`.
@MainActor
package final class AppLockMetadataCache {
	package struct Entry {
		package let name: String
		package let icon: NSImage?
		package let isInstalled: Bool

		package init(name: String, icon: NSImage?, isInstalled: Bool) {
			self.name = name
			self.icon = icon
			self.isInstalled = isInstalled
		}
	}

	package static let defaultCandidateBundleIDs: [String] = [
		"com.apple.MobileSMS", "com.apple.Photos", "com.apple.Notes", "com.apple.mail",
		"net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.whispersystems.signal-desktop",
		"com.hnc.Discord", "com.apple.iCal", "com.apple.Passwords",
	]

	private var entries: [String: Entry] = [:]
	private var cachedInstalledCandidates: [String]?
	private let candidateIDs: [String]
	private let resolveEntry: (String) -> Entry

	package init(
		candidateIDs: [String] = AppLockMetadataCache.defaultCandidateBundleIDs,
		resolveEntry: ((String) -> Entry)? = nil
	) {
		self.candidateIDs = candidateIDs
		self.resolveEntry =
			resolveEntry ?? { bundleID in
				Self.workspaceEntry(for: bundleID)
			}
	}

	package func entry(for bundleID: String) -> Entry {
		if let cached = entries[bundleID] {
			return cached
		}
		let resolved = resolveEntry(bundleID)
		entries[bundleID] = resolved
		return resolved
	}

	package func appName(for bundleID: String) -> String {
		entry(for: bundleID).name
	}

	package func appIcon(for bundleID: String) -> NSImage? {
		entry(for: bundleID).icon
	}

	package func isInstalled(_ bundleID: String) -> Bool {
		entry(for: bundleID).isInstalled
	}

	package func suggestedApps(excluding lockedApps: [String], limit: Int = 5) -> [String] {
		let installed: [String]
		if let cachedInstalledCandidates {
			installed = cachedInstalledCandidates
		} else {
			let computed = candidateIDs.filter { entry(for: $0).isInstalled }
			cachedInstalledCandidates = computed
			installed = computed
		}
		let lockedSet = Set(lockedApps)
		return Array(installed.filter { !lockedSet.contains($0) }.prefix(limit))
	}

	package func invalidate() {
		entries.removeAll(keepingCapacity: true)
		cachedInstalledCandidates = nil
	}

	private static func workspaceEntry(for bundleID: String) -> Entry {
		guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
			return Entry(name: bundleID, icon: nil, isInstalled: false)
		}
		let stripped = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
		let name = stripped.isEmpty ? bundleID : stripped
		let icon = NSWorkspace.shared.icon(forFile: url.path)
		return Entry(name: name, icon: icon, isInstalled: true)
	}
}

/// Shares at most one local `.scrollWheel` event monitor across any number of
/// `TrackpadSwipeToRemove` rows, installing on 0->1 and removing on 1->0 or deinit.
@MainActor
package final class SwipeScrollMonitorPool {
	private struct HandlerEntry {
		let token: UUID
		let handler: (NSEvent) -> Bool
	}

	private var handlers: [HandlerEntry] = []
	private var monitor: Any?

	package var activeMonitorCountForTesting: Int {
		monitor == nil ? 0 : 1
	}

	package init() {}

	@discardableResult
	package func register(_ handler: @escaping (NSEvent) -> Bool) -> UUID {
		let token = UUID()
		handlers.append(HandlerEntry(token: token, handler: handler))
		installMonitorIfNeeded()
		return token
	}

	package func unregister(_ token: UUID) {
		handlers.removeAll { $0.token == token }
		if handlers.isEmpty {
			removeMonitor()
		}
	}

	package func dispatch(_ event: NSEvent) -> NSEvent? {
		for entry in handlers where entry.handler(event) {
			return nil
		}
		return event
	}

	private func installMonitorIfNeeded() {
		guard monitor == nil, !handlers.isEmpty else { return }
		monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
			guard let self else { return event }
			return self.dispatch(event)
		}
	}

	private func removeMonitor() {
		if let monitor {
			NSEvent.removeMonitor(monitor)
		}
		monitor = nil
	}

	isolated deinit {
		removeMonitor()
	}
}
