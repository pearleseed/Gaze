import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreServices
import GazeCore
import Observation
import SwiftUI
import os

struct WallpaperLoadGate {
	struct Request: Equatable, Sendable {
		let url: URL
		let generation: UInt64
	}

	private var generation: UInt64 = 0
	private var loadedURL: URL?
	private(set) var pendingRequest: Request?
	private var retryAfter: [URL: Date] = [:]
	private var failureCounts: [URL: Int] = [:]

	/// Retry backoff for consecutive decode failures on the same URL:
	/// 10 s on the first failure (handles transient writes), then 30 s, 90 s, capped at 300 s
	/// so permanently unreadable dynamic/aerial wallpapers don't spin every 10 seconds forever.
	private static let backoffSchedule: [TimeInterval] = [10, 30, 90, 300]

	mutating func request(for url: URL, now: Date) -> Request? {
		guard pendingRequest?.url != url else { return nil }
		// Returning to the cached image must invalidate work for a different desktop.
		pendingRequest = nil
		guard loadedURL != url else { return nil }
		retryAfter = retryAfter.filter { $0.value > now }
		guard retryAfter[url] == nil else { return nil }
		generation &+= 1
		let request = Request(url: url, generation: generation)
		pendingRequest = request
		return request
	}

	mutating func complete(_ request: Request, succeeded: Bool, now: Date) -> Bool {
		guard pendingRequest == request else { return false }
		pendingRequest = nil
		if succeeded {
			loadedURL = request.url
			retryAfter.removeValue(forKey: request.url)
			failureCounts.removeValue(forKey: request.url)
		} else {
			loadedURL = nil
			let failures = (failureCounts[request.url] ?? 0) + 1
			failureCounts[request.url] = failures
			let delay = Self.backoffSchedule[min(failures - 1, Self.backoffSchedule.count - 1)]
			retryAfter[request.url] = now.addingTimeInterval(delay)
		}
		return true
	}

	mutating func reset() {
		generation &+= 1
		loadedURL = nil
		pendingRequest = nil
		retryAfter.removeAll()
		failureCounts.removeAll()
	}
}

/// Watches one directory with FSEvents and runs the handler on a serial queue. Owned by
/// `DesktopWallpaper`, so the stream stops and releases when the monitor deallocates.
private final class WallpaperStoreMonitor {
	private let stream: FSEventStreamRef
	private let contextInfo: UnsafeMutableRawPointer

	init?(directory: URL, onChange: @escaping @Sendable () -> Void) {
		let info = Unmanaged.passRetained(WallpaperStoreChangeBox(onChange)).toOpaque()
		var context = FSEventStreamContext(
			version: 0, info: info, retain: nil, release: nil, copyDescription: nil)
		let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
			guard let info else { return }
			Unmanaged<WallpaperStoreChangeBox>.fromOpaque(info).takeUnretainedValue().run()
		}
		guard
			let stream = FSEventStreamCreate(
				nil, callback, &context, [directory.path] as CFArray,
				FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
				UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
		else {
			Unmanaged<WallpaperStoreChangeBox>.fromOpaque(info).release()
			return nil
		}
		FSEventStreamSetDispatchQueue(
			stream, DispatchQueue(label: "\(AppIdentity.bundleIdentifier).wallpaperStoreWatcher"))
		guard FSEventStreamStart(stream) else {
			FSEventStreamStop(stream)
			FSEventStreamRelease(stream)
			Unmanaged<WallpaperStoreChangeBox>.fromOpaque(info).release()
			return nil
		}
		self.stream = stream
		self.contextInfo = info
	}

	deinit {
		FSEventStreamStop(stream)
		FSEventStreamRelease(stream)
		Unmanaged<WallpaperStoreChangeBox>.fromOpaque(contextInfo).release()
	}
}

private final class WallpaperStoreChangeBox: Sendable {
	let run: @Sendable () -> Void
	init(_ run: @escaping @Sendable () -> Void) { self.run = run }
}

/// The desktop picture, blurred, as a background for Gaze's own windows.
///
/// Settings sitting on the user's own wallpaper is what makes a window feel like part of
/// the machine rather than a rectangle dropped on top of it — it is why the Siri panel and
/// Notification Centre read as macOS. A fixed grey behind glass is glass over nothing.
///
/// Blurred with Core Image at a reduced size rather than SwiftUI's `.blur`. Three reasons,
/// all of which showed up in practice:
///
///   - a 6K wallpaper blurred live is a 6K image blurred on every frame the window draws;
///     downsampling to window size first makes it a rounding error, and a blur of a
///     downsample is visually identical to a downsample of a blur.
///   - `.blur` fades out at the edges of its own bounds, so the corners of the window go
///     pale. `CIAffineClamp` extends the image first, which is the fix.
///   - the result is cached, so switching panes does not re-blur anything.
@Observable
@MainActor
package final class DesktopWallpaper {

	/// RAII visibility token keeping the 2 s fallback wallpaper poll active while
	/// a wallpaper-consuming preview view is on screen.
	@MainActor
	package final class WallpaperVisibilityToken {
		private var releaseAction: (@MainActor () -> Void)?

		init(onRelease: @escaping @MainActor () -> Void) {
			self.releaseAction = onRelease
		}

		package func invalidate() {
			guard let action = releaseAction else { return }
			releaseAction = nil
			action()
		}

		isolated deinit {
			releaseAction?()
		}
	}

	package static let shared = DesktopWallpaper()

	package private(set) var image: NSImage?

	private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Wallpaper")
	@ObservationIgnored private let observeSystemEvents: Bool
	@ObservationIgnored private var loadGate = WallpaperLoadGate()
	@ObservationIgnored private var resolveTask: Task<Void, Never>?
	@ObservationIgnored private var loadTask: Task<Void, Never>?
	@ObservationIgnored private var reportedUnresolvedURL = false
	@ObservationIgnored private var lastReportedFailedURL: URL?
	@ObservationIgnored private var storeMonitor: WallpaperStoreMonitor?
	@ObservationIgnored private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
	@ObservationIgnored private var activeTokenIDs: Set<UUID> = []
	@ObservationIgnored private var fallbackPollTask: Task<Void, Never>?
	@ObservationIgnored private let pollInterval: Duration
	@ObservationIgnored private let onRefresh: (@MainActor () -> Void)?
	@ObservationIgnored private let wallpaperURLProvider: (@MainActor () -> URL?)?

	package var isFallbackPollingActive: Bool {
		fallbackPollTask != nil && !activeTokenIDs.isEmpty
	}

	package var isObservingSystemEventsForTesting: Bool {
		storeMonitor != nil || !observers.isEmpty
	}

	private convenience init() {
		self.init(observeSystemEvents: true)
	}

	package init(
		observeSystemEvents: Bool = true,
		pollInterval: Duration = .seconds(2),
		onRefresh: (@MainActor () -> Void)? = nil,
		wallpaperURLProvider: (@MainActor () -> URL?)? = nil
	) {
		self.observeSystemEvents = observeSystemEvents
		self.pollInterval = pollInterval
		self.onRefresh = onRefresh
		self.wallpaperURLProvider = wallpaperURLProvider
	}

	isolated deinit {
		fallbackPollTask?.cancel()
		resolveTask?.cancel()
		loadTask?.cancel()
		stopSystemObservers()
	}

	/// Acquires an active-observer token that enables wallpaper observation and the 2 s fallback
	/// poll while held. Transitions from 0 -> 1 active tokens start observers and refresh immediately;
	/// 1 -> 0 stops observers, cancels in-flight loads, and releases the cached bitmap.
	package func acquirePollingToken() -> WallpaperVisibilityToken {
		let id = UUID()
		let wasInactive = activeTokenIDs.isEmpty
		activeTokenIDs.insert(id)
		if wasInactive {
			startSystemObservers()
			startFallbackPolling()
			refresh()
		}
		return WallpaperVisibilityToken { [weak self] in
			self?.releasePollingToken(id)
		}
	}

	private func releasePollingToken(_ id: UUID) {
		guard activeTokenIDs.remove(id) != nil else { return }
		if activeTokenIDs.isEmpty {
			fallbackPollTask?.cancel()
			fallbackPollTask = nil
			stopSystemObservers()
			resolveTask?.cancel()
			resolveTask = nil
			loadTask?.cancel()
			loadTask = nil
			loadGate.reset()
			image = nil
		}
	}

	private func startSystemObservers() {
		guard observeSystemEvents, observers.isEmpty else { return }

		// The desktop picture changes when the user picks a new one, and — with per-space
		// wallpapers — when they switch spaces. Neither posts a "wallpaper changed"
		// notification, so this watches the two things that do happen alongside it.
		let workspaceCenter = NSWorkspace.shared.notificationCenter
		let spaceObserver = workspaceCenter.addObserver(
			forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated { self?.refresh() }
		}
		let appObserver = NotificationCenter.default.addObserver(
			forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated { self?.refresh() }
		}
		observers = [
			(workspaceCenter, spaceObserver),
			(NotificationCenter.default, appObserver),
		]

		// Event-driven invalidation for the wallpaper store. The slow 2s fallback poll
		// runs only while at least one wallpaper preview view holds a visibility token.
		startStoreMonitor()
	}

	private func stopSystemObservers() {
		storeMonitor = nil
		for (center, token) in observers {
			center.removeObserver(token)
		}
		observers.removeAll()
	}

	private func startFallbackPolling() {
		guard fallbackPollTask == nil else { return }
		let interval = pollInterval
		fallbackPollTask = Task { [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: interval)
				guard !Task.isCancelled, let self, !self.activeTokenIDs.isEmpty else { return }
				self.refresh()
			}
		}
	}

	private func refresh() {
		if let onRefresh {
			onRefresh()
		} else {
			load()
		}
	}

	/// Reload if the desktop picture has actually changed.
	func load() {
		guard !activeTokenIDs.isEmpty else { return }
		if let wallpaperURLProvider {
			resolveTask?.cancel()
			resolveTask = nil
			applyResolvedWallpaperURL(wallpaperURLProvider())
			return
		}
		resolveTask?.cancel()
		resolveTask = Task(priority: .utility) { [weak self] in
			let aerial = await Self.aerialThumbnailURL()
			guard !Task.isCancelled, let self, !self.activeTokenIDs.isEmpty else { return }
			let url = aerial ?? Self.fallbackDesktopImageURL()
			self.resolveTask = nil
			self.applyResolvedWallpaperURL(url)
		}
	}

	private func applyResolvedWallpaperURL(_ url: URL?) {
		guard !activeTokenIDs.isEmpty else { return }
		guard let url else {
			loadTask?.cancel()
			loadTask = nil
			loadGate.reset()
			image = nil
			if !reportedUnresolvedURL {
				logger.notice("Could not resolve the desktop picture; keeping the plain ground.")
				reportedUnresolvedURL = true
			}
			return
		}
		reportedUnresolvedURL = false
		guard let request = loadGate.request(for: url, now: .now) else {
			if loadGate.pendingRequest == nil {
				loadTask?.cancel()
				loadTask = nil
			}
			return
		}

		loadTask?.cancel()
		loadTask = Task(priority: .utility) { [weak self] in
			let cgImage = await Self.blurredCGImage(contentsOf: request.url)
			guard !Task.isCancelled, let self,
				!self.activeTokenIDs.isEmpty,
				self.loadGate.pendingRequest == request
			else { return }
			let blurred = cgImage.map {
				NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
			}
			guard self.loadGate.complete(request, succeeded: blurred != nil, now: .now)
			else { return }
			self.image = blurred
			self.loadTask = nil
			if blurred == nil {
				if self.lastReportedFailedURL != request.url {
					self.lastReportedFailedURL = request.url
					self.logger.notice("Could not decode the desktop picture; keeping the plain ground.")
				}
			} else {
				self.lastReportedFailedURL = nil
			}
		}
	}

	/// Watches the wallpaper store directory and reloads on any change. The event only
	/// drops the mtime cache and reloads — a failed parse leaves the statics alone so the
	/// next read retries, with the 2s poll as the backstop for events arriving mid-write.
	private func startStoreMonitor() {
		guard storeMonitor == nil, let directory = Self.wallpaperStoreDirectory() else { return }
		storeMonitor = WallpaperStoreMonitor(directory: directory) { [weak self] in
			Task { @MainActor [weak self] in
				self?.storeDidChange()
			}
		}
		if storeMonitor == nil {
			logger.notice("Wallpaper store watcher failed to start; relying on the poll.")
		}
	}

	private func storeDidChange() {
		Self.aerialCache.withLock {
			$0.generation &+= 1
			$0.lastIndexMtime = nil
			$0.lastAerialResult = nil
		}
		refresh()
	}

	nonisolated private static func wallpaperStoreDirectory() -> URL? {
		FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
			.first?.appendingPathComponent("Application Support/com.apple.wallpaper/Store")
	}

	// MARK: - Finding the wallpaper

	/// Where the desktop picture actually is.
	///
	/// `NSWorkspace.desktopImageURL` is the obvious answer and it is wrong for a large and
	/// growing share of Macs. It only knows about *image* wallpapers; set a dynamic aerial —
	/// which is what macOS offers first — and it quietly hands back Apple's stock default
	/// instead of saying it does not know. That is how this shipped showing a Golden Gate
	/// photograph to someone whose desktop was a completely different picture: not a bug in
	/// the drawing, a wrong answer accepted as a right one.
	///
	/// So the aerial case is resolved first, from the wallpaper store, and the image API is
	/// only trusted when the store says the wallpaper really is an image.
	private static func fallbackDesktopImageURL() -> URL? {
		guard let screen = NSScreen.main ?? NSScreen.screens.first
		else { return nil }
		return NSWorkspace.shared.desktopImageURL(for: screen)
	}

	/// The still that macOS keeps for the aerial currently set as the desktop.
	///
	/// It is small — a couple of hundred pixels — which would be useless for anything but
	/// this. Everything here is blurred to within an inch of its life before it is drawn, so
	/// the source resolution stops mattering: a heavy Gaussian of a 214px still and of a 6K
	/// frame are the same picture. The alternative was capturing the wallpaper window, which
	/// means asking for Screen Recording, and that is an outrageous thing to prompt for in
	/// order to draw a background.
	private struct AerialCacheState: Sendable {
		var generation: UInt64 = 0
		var lastIndexMtime: Date?
		var lastAerialResult: URL?
	}

	nonisolated private static let aerialCache = OSAllocatedUnfairLock(initialState: AerialCacheState())

	@concurrent private static func aerialThumbnailURL() async -> URL? {
		guard !Task.isCancelled else { return nil }
		let support = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
			.first?.appendingPathComponent("Application Support/com.apple.wallpaper")
		guard let support else { return nil }

		let store = support.appendingPathComponent("Store/Index.plist")
		// The 2s poll re-reads this plist from disk; skip the parse when it is unchanged.
		let mtime =
			(try? FileManager.default.attributesOfItem(atPath: store.path))?[
				.modificationDate] as? Date
		let snapshot = aerialCache.withLock { $0 }
		if let mtime, mtime == snapshot.lastIndexMtime {
			if let cached = snapshot.lastAerialResult,
				FileManager.default.fileExists(atPath: cached.path)
			{
				return cached
			}
			if snapshot.lastAerialResult == nil { return nil }
		}
		guard !Task.isCancelled,
			let data = try? Data(contentsOf: store),
			!Task.isCancelled,
			let root = try? PropertyListSerialization.propertyList(from: data, format: nil)
				as? [String: Any]
		else { return nil }

		// Per-display first, then the all-displays entry. A Mac with one screen writes both,
		// and they can disagree after an external monitor has been plugged in once.
		var choices: [[String: Any]] = []
		if let displays = root["Displays"] as? [String: Any] {
			for (_, value) in displays {
				if let desktop = (value as? [String: Any])?["Desktop"] as? [String: Any],
					let content = desktop["Content"] as? [String: Any],
					let list = content["Choices"] as? [[String: Any]]
				{
					choices += list
				}
			}
		}
		if let all = root["AllSpacesAndDisplays"] as? [String: Any],
			let idle = all["Idle"] as? [String: Any],
			let content = idle["Content"] as? [String: Any],
			let list = content["Choices"] as? [[String: Any]]
		{
			choices += list
		}

		var resolved: URL?
		for choice in choices {
			guard !Task.isCancelled else { return nil }
			guard choice["Provider"] as? String == "com.apple.wallpaper.choice.aerials",
				let configuration = choice["Configuration"] as? Data,
				let config = try? PropertyListSerialization.propertyList(
					from: configuration, format: nil) as? [String: Any],
				let assetID = config["assetID"] as? String
			else { continue }

			let thumbnail =
				support
				.appendingPathComponent("aerials/thumbnails")
				.appendingPathComponent("\(assetID).png")
			if FileManager.default.fileExists(atPath: thumbnail.path) {
				resolved = thumbnail
				break
			}
		}
		guard !Task.isCancelled else { return nil }
		let resolvedURL = resolved
		aerialCache.withLock { state in
			guard state.generation == snapshot.generation else { return }
			state.lastIndexMtime = mtime
			state.lastAerialResult = resolvedURL
		}
		return resolvedURL
	}

	// MARK: - Blur

	nonisolated private static let sharedCIContext = CIContext(options: [
		.useSoftwareRenderer: false,
		.cacheIntermediates: false,
	])

	/// Loads, downsamples and blurs. Returns nil for anything that isn't a readable image.
	///
	/// Not every desktop picture is a file this can open: a Sonoma-and-later dynamic
	/// wallpaper is a `.madesktop` bundle, and the aerials are video. `CIImage` simply
	/// fails on those, which is the right outcome — the caller keeps its flat ground rather
	/// than showing something wrong.
	@concurrent private static func blurredCGImage(contentsOf url: URL) async -> CGImage? {
		guard !Task.isCancelled, let source = CIImage(contentsOf: url),
			!Task.isCancelled, !source.extent.isEmpty, !source.extent.isInfinite
		else { return nil }

		// Cap width at 640 so downsampling and Gaussian blur stay cheap while preserving the
		// visual softness of a heavily blurred backdrop.
		let extent = source.extent
		let scale = min(1.0, 640.0 / extent.width)
		let scaled =
			scale < 1.0
			? source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
			: source

		let clamp = CIFilter.affineClamp()
		clamp.inputImage = scaled
		clamp.transform = .identity

		let blur = CIFilter.gaussianBlur()
		blur.inputImage = clamp.outputImage
		blur.radius = Float(34.0 * (640.0 / 1400.0))

		guard !Task.isCancelled,
			let output = blur.outputImage?.cropped(to: scaled.extent)
		else { return nil }
		guard !Task.isCancelled,
			let cgImage = sharedCIContext.createCGImage(output, from: scaled.extent)
		else { return nil }

		return Task.isCancelled ? nil : cgImage
	}
}
