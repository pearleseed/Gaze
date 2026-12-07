import AppKit
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Observation
import Synchronization
import UniformTypeIdentifiers

@Observable
@MainActor
private final class RowPhotoSignal {
	var revision: UInt64 = 0
}

private final class GenerationBox: Sendable {
	private let value = Mutex<UInt64>(0)

	func set(_ newValue: UInt64) {
		value.withLock { $0 = newValue }
	}

	func matches(_ expected: UInt64) -> Bool {
		value.withLock { $0 == expected }
	}
}

/// A frame handed to the background writer.
/// `@unchecked Sendable` because `CVPixelBuffer` is a CoreVideo CF handle without `Sendable`
/// conformance; the retained buffer is read-only once passed to `CIImage` in the detached task.
private struct RetainedFrame: @unchecked Sendable {
	let buffer: CVPixelBuffer

	init(_ buffer: CVPixelBuffer) {
		self.buffer = buffer
	}
}

/// The recent history behind the Settings “Unlock Attempts” section.
///
/// Photos stay on this Mac: they are written with complete file protection next
/// to the log and are never uploaded anywhere.
@Observable
@MainActor
package final class UnlockAttemptLog {

	package static let shared = UnlockAttemptLog()
	nonisolated package static let thumbnailMaxPixelSize = 160

	/// When a look keeps its photo. Off by default.
	package enum PhotoPolicy: String, CaseIterable, Sendable {
		case off
		case whenNotGaze
		case always

		package var title: String {
			switch self {
			case .off: return "Off"
			case .whenNotGaze: return "When Gaze doesn't unlock"
			case .always: return "Every time"
			}
		}
	}

	private static let photoPolicyKey = "attemptPhotoPolicy"
	private static let capturesPhotosKey = "captureAttemptPhotos"
	private static let maxAttempts = 50
	private static let retentionDays = 30
	private static let photoCacheCountLimit = 50
	private static let photoCacheCostLimit = 8 * 1024 * 1024
	nonisolated private static let photoLongSide: CGFloat = 800
	nonisolated private static let photoQuality = 0.8
	nonisolated private static let jpegCIContext = CIContext(options: [.cacheIntermediates: false])

	package private(set) var attempts: [UnlockAttempt] = []
	// Not observed: filling it while a row draws must not make the list draw again.
	@ObservationIgnored private let photoCache = NSCache<NSString, NSImage>()
	@ObservationIgnored private var rowSignals: [String: RowPhotoSignal] = [:]
	@ObservationIgnored private var loadingPhotoTasks: [String: Task<Void, Never>] = [:]
	@ObservationIgnored private let directoryURL: URL
	@ObservationIgnored private let defaults: UserDefaults
	@ObservationIgnored private let storage: UnlockAttemptStorageActor
	@ObservationIgnored private let encodeJPEG: @Sendable (CVPixelBuffer) -> Data?
	@ObservationIgnored private var generation: UInt64 = 0
	@ObservationIgnored private let latestGeneration = GenerationBox()
	@ObservationIgnored private var cacheGeneration: UInt64 = 0
	@ObservationIgnored private let latestCacheGeneration = GenerationBox()
	@ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
	@ObservationIgnored private var pendingTail: Task<Void, Never>?
	@ObservationIgnored private var pendingTailID: UInt64 = 0
	@ObservationIgnored package private(set) var retainedPhotoCountForTesting = 0

	/// When a look keeps its photo. Off until the person asks for it.
	package var photoPolicy: PhotoPolicy {
		didSet { defaults.set(photoPolicy.rawValue, forKey: Self.photoPolicyKey) }
	}

	/// Whether any look keeps a photo.
	package var capturesPhotos: Bool { photoPolicy != .off }

	package init(
		directoryURL: URL? = nil,
		defaults: UserDefaults = .standard,
		encodeJPEG: (@Sendable (CVPixelBuffer) -> Data?)? = nil,
		enableMemoryPressureEviction: Bool = true
	) {
		let resolvedDirectory = directoryURL ?? Self.defaultDirectory()
		try? FileManager.default.createDirectory(at: resolvedDirectory, withIntermediateDirectories: true)
		self.directoryURL = resolvedDirectory
		self.defaults = defaults
		self.storage = UnlockAttemptStorageActor(directoryURL: resolvedDirectory)
		self.encodeJPEG = encodeJPEG ?? { Self.jpegData(from: $0) }
		photoCache.countLimit = Self.photoCacheCountLimit
		photoCache.totalCostLimit = Self.photoCacheCostLimit

		if let raw = defaults.string(forKey: Self.photoPolicyKey),
			let saved = PhotoPolicy(rawValue: raw)
		{
			photoPolicy = saved
		} else if defaults.bool(forKey: Self.capturesPhotosKey) {
			photoPolicy = .whenNotGaze
		} else {
			photoPolicy = .off
		}
		// A tiny JSON read, once, so the section never flashes empty on launch.
		// Everything heavier — photos, writes, pruning — happens off the main actor.
		let listURL = resolvedDirectory.appendingPathComponent("attempts.json")
		let loaded =
			(try? Data(contentsOf: listURL))
			.flatMap { try? JSONDecoder().decode([UnlockAttempt].self, from: $0) } ?? []
		let cutoff = Date().addingTimeInterval(TimeInterval(-Self.retentionDays * 24 * 60 * 60))
		let kept = loaded.filter { $0.date >= cutoff }.prefix(Self.maxAttempts)
		attempts = Array(kept)
		let stale = loaded.filter { $0.date < cutoff }
		if !stale.isEmpty {
			let files = stale.compactMap(\.photoFile)
			let storage = self.storage
			enqueueStorageWork {
				await storage.deletePhotoFiles(files)
			}
		}

		if enableMemoryPressureEviction {
			installMemoryPressureObserver()
		}
	}

	isolated deinit {
		memoryPressureSource?.cancel()
	}

	/// Records one attempt. Never throws, never blocks: the photo conversion and
	/// every write happen off the main actor through `UnlockAttemptStorageActor`.
	/// Safe to call on the unlock path.
	package func record(
		_ result: UnlockAttempt.Result, duration: TimeInterval? = nil, steps: UnlockAttempt.Steps? = nil,
		photo: CVPixelBuffer? = nil, reason: UnlockAttempt.Reason? = nil,
		bestScore: Float? = nil, threshold: Float? = nil, framesWithFace: Int? = nil,
		qualityRejects: Int? = nil, consecutiveFailures: Int? = nil, attemptsRemaining: Int? = nil,
		endReason: String? = nil
	) {
		let id = UUID()
		let keepsPhoto =
			photo != nil
			&& (photoPolicy == .always || (photoPolicy == .whenNotGaze && result != .unlocked))
		// Scores, counters and the end tag are filed on every look that did not
		// unlock. Unlocks keep the record they already had: duration and steps.
		let isUnlock = result == .unlocked
		let attempt = UnlockAttempt(
			id: id, date: Date(), result: result, reason: reason, duration: duration,
			photoFile: keepsPhoto ? "\(id.uuidString).jpg" : nil, steps: steps,
			bestScore: isUnlock ? nil : bestScore, threshold: isUnlock ? nil : threshold,
			framesWithFace: isUnlock ? nil : framesWithFace, qualityRejects: isUnlock ? nil : qualityRejects,
			consecutiveFailures: isUnlock ? nil : consecutiveFailures,
			attemptsRemaining: isUnlock ? nil : attemptsRemaining,
			endReason: isUnlock ? nil : endReason)
		attempts.insert(attempt, at: 0)
		if result == .unknownFace || result == .spoofRejected {
			IntruderNotice.shared.noteAttempt(
				at: attempt.date,
				photo: attempt.photoFile.map { directoryURL.appendingPathComponent($0) })
		}
		var trimmedFiles: [String] = []
		while attempts.count > Self.maxAttempts {
			let removed = attempts.removeLast()
			if let file = removed.photoFile {
				trimmedFiles.append(file)
				loadingPhotoTasks.removeValue(forKey: file)?.cancel()
				photoCache.removeObject(forKey: file as NSString)
				rowSignals.removeValue(forKey: file)
			}
		}
		let snapshot = attempts
		let recordGeneration = generation
		let generationCheck = makeGenerationCheck()

		// Only wrap/retain the pixel buffer when the active policy actually keeps a photo.
		let frame: RetainedFrame? = keepsPhoto ? photo.map(RetainedFrame.init) : nil
		if frame != nil {
			retainedPhotoCountForTesting &+= 1
		}
		let encoder = encodeJPEG
		let encodeTask: Task<Data?, Never>? = frame.map { retained in
			Task.detached(priority: .utility) {
				guard generationCheck(recordGeneration) else { return nil }
				let data = encoder(retained.buffer)
				guard generationCheck(recordGeneration) else { return nil }
				return data
			}
		}

		let filesToTrim = trimmedFiles
		let storage = self.storage
		enqueueStorageWork { [weak self] in
			let jpegData = await encodeTask?.value
			guard generationCheck(recordGeneration) else {
				if let file = attempt.photoFile {
					await storage.deleteSupersededFile(file)
				}
				return
			}
			let wrotePhoto = await storage.saveRecord(
				attempt: attempt,
				jpegData: jpegData,
				trimmedFiles: filesToTrim,
				snapshot: snapshot,
				generation: recordGeneration,
				isCurrentGeneration: generationCheck
			)
			if wrotePhoto {
				await MainActor.run { [weak self] in
					guard let self, self.generation == recordGeneration else { return }
					self.photoRevision &+= 1
					if let file = attempt.photoFile,
						self.attempts.contains(where: { $0.id == attempt.id && $0.photoFile == file })
					{
						self.signal(for: file).revision &+= 1
					}
				}
			}
		}
	}

	package func deleteAll() {
		generation &+= 1
		let deleteGeneration = generation
		latestGeneration.set(deleteGeneration)
		cacheGeneration &+= 1
		latestCacheGeneration.set(cacheGeneration)

		let files = attempts.compactMap(\.photoFile)
		attempts = []
		for task in loadingPhotoTasks.values {
			task.cancel()
		}
		loadingPhotoTasks.removeAll()
		photoCache.removeAllObjects()
		for signal in rowSignals.values {
			signal.revision &+= 1
		}
		rowSignals.removeAll()
		photoRevision &+= 1

		let storage = self.storage
		let generationBump = Task.detached(priority: .utility) {
			await storage.advanceGeneration(to: deleteGeneration)
		}
		enqueueStorageWork {
			await generationBump.value
			await storage.deleteAll(files: files, generation: deleteGeneration)
		}
	}

	/// Clears cached thumbnails and cancels in-flight decodes, e.g. on memory pressure or view disappear.
	package func evictPhotoCache() {
		cacheGeneration &+= 1
		latestCacheGeneration.set(cacheGeneration)
		for task in loadingPhotoTasks.values {
			task.cancel()
		}
		loadingPhotoTasks.removeAll()
		photoCache.removeAllObjects()
		for signal in rowSignals.values {
			signal.revision &+= 1
		}
	}

	/// Waits for all queued storage writes, in-flight encodes, and thumbnail loads to finish.
	package func flushForTesting() async {
		while let tail = pendingTail {
			let observedID = pendingTailID
			await tail.value
			if pendingTailID == observedID {
				break
			}
		}
		while !loadingPhotoTasks.isEmpty {
			let active = Array(loadingPhotoTasks.values)
			for task in active {
				await task.value
			}
		}
	}

	/// Safe to call from a view body: pure cache lookup with zero synchronous disk I/O.
	package func photo(for attempt: UnlockAttempt) -> NSImage? {
		guard let file = attempt.photoFile else { return nil }
		// Read only this row's signal so loading one thumbnail never invalidates other rows.
		_ = signal(for: file).revision
		return photoCache.object(forKey: file as NSString)
	}

	/// Per-file revision token observed by `UnlockAttemptsSection`'s `.task(id:)`.
	package func photoRevision(for attempt: UnlockAttempt) -> UInt64 {
		guard let file = attempt.photoFile else { return 0 }
		return signal(for: file).revision
	}

	/// Loads and decodes the attempt thumbnail off the main actor if not already cached or loading.
	package func loadPhotoIfNeeded(for attempt: UnlockAttempt) {
		guard let file = attempt.photoFile else { return }
		guard photoCache.object(forKey: file as NSString) == nil, loadingPhotoTasks[file] == nil else { return }
		guard attempts.contains(where: { $0.id == attempt.id && $0.photoFile == file }) else { return }

		let loadGeneration = generation
		let loadCacheGeneration = cacheGeneration
		let startSignalRevision = signal(for: file).revision
		let attemptID = attempt.id
		let url = directoryURL.appendingPathComponent(file)
		let generationCheck = makeGenerationCheck()
		let cacheGenerationCheck = makeCacheGenerationCheck()

		let task = Task { @MainActor [weak self] in
			let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
				guard
					!Task.isCancelled,
					generationCheck(loadGeneration),
					cacheGenerationCheck(loadCacheGeneration)
				else { return nil }
				return Self.decodeThumbnailCGImage(at: url)
			}.value

			guard let self else { return }
			if self.generation == loadGeneration, self.cacheGeneration == loadCacheGeneration {
				self.loadingPhotoTasks.removeValue(forKey: file)
			}
			guard
				!Task.isCancelled,
				self.generation == loadGeneration,
				self.cacheGeneration == loadCacheGeneration,
				self.attempts.contains(where: { $0.id == attemptID && $0.photoFile == file })
			else { return }

			guard let cgImage else {
				// If a background JPEG write finished while we were reading disk, try once more.
				if self.signal(for: file).revision != startSignalRevision {
					self.loadPhotoIfNeeded(for: attempt)
				}
				return
			}

			let cost =
				cgImage.bytesPerRow > 0
				? cgImage.bytesPerRow * cgImage.height
				: max(1, cgImage.width * cgImage.height * 4)
			let image = NSImage(
				cgImage: cgImage,
				size: NSSize(width: cgImage.width, height: cgImage.height)
			)
			self.photoCache.setObject(image, forKey: file as NSString, cost: cost)
			self.signal(for: file).revision &+= 1
			self.photoRevision &+= 1
		}
		loadingPhotoTasks[file] = task
	}

	/// Decodes the full on-disk JPEG off the main actor for the enlarged popover without touching the thumbnail cache.
	package func loadFullPhoto(for attempt: UnlockAttempt) async -> NSImage? {
		guard let file = attempt.photoFile else { return nil }
		guard attempts.contains(where: { $0.id == attempt.id && $0.photoFile == file }) else { return nil }
		guard !Task.isCancelled else { return nil }

		let loadGeneration = generation
		let attemptID = attempt.id
		let url = directoryURL.appendingPathComponent(file)
		let generationCheck = makeGenerationCheck()

		let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
			guard !Task.isCancelled, generationCheck(loadGeneration) else { return nil }
			return Self.decodeFullCGImage(at: url)
		}
		let cgImage = await withTaskCancellationHandler {
			await decodeTask.value
		} onCancel: {
			decodeTask.cancel()
		}

		guard
			!Task.isCancelled,
			generation == loadGeneration,
			attempts.contains(where: { $0.id == attemptID && $0.photoFile == file }),
			let cgImage
		else { return nil }

		return NSImage(
			cgImage: cgImage,
			size: NSSize(width: cgImage.width, height: cgImage.height)
		)
	}

	/// Bumped when a photo finishes writing or loading into cache.
	package private(set) var photoRevision = 0

	// MARK: - Helpers

	private func signal(for file: String) -> RowPhotoSignal {
		if let existing = rowSignals[file] {
			return existing
		}
		let created = RowPhotoSignal()
		rowSignals[file] = created
		return created
	}

	private func installMemoryPressureObserver() {
		let source = DispatchSource.makeMemoryPressureSource(
			eventMask: [.warning, .critical],
			queue: .main
		)
		source.setEventHandler { [weak self] in
			MainActor.assumeIsolated {
				self?.evictPhotoCache()
			}
		}
		source.resume()
		memoryPressureSource = source
	}

	private func makeGenerationCheck() -> @Sendable (UInt64) -> Bool {
		let box = latestGeneration
		return { expected in
			box.matches(expected)
		}
	}

	private func makeCacheGenerationCheck() -> @Sendable (UInt64) -> Bool {
		let box = latestCacheGeneration
		return { expected in
			box.matches(expected)
		}
	}

	private func enqueueStorageWork(_ operation: @escaping @Sendable () async -> Void) {
		let previous = pendingTail
		pendingTailID &+= 1
		pendingTail = Task.detached(priority: .utility) {
			_ = await previous?.value
			await operation()
		}
	}

	nonisolated private static func defaultDirectory() -> URL {
		let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
		return support.appendingPathComponent("Gaze/Attempts", isDirectory: true)
	}

	nonisolated private static func decodeThumbnailCGImage(at url: URL) -> CGImage? {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		let options: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceThumbnailMaxPixelSize: Self.thumbnailMaxPixelSize,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceShouldCacheImmediately: true,
		]
		return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
	}

	nonisolated private static func decodeFullCGImage(at url: URL) -> CGImage? {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		let options: [CFString: Any] = [
			kCGImageSourceShouldCacheImmediately: true,
		]
		return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
	}

	/// JPEG at 0.8 quality, scaled so the long side is at most 800 px.
	nonisolated private static func jpegData(from pixelBuffer: CVPixelBuffer) -> Data? {
		var image = CIImage(cvPixelBuffer: pixelBuffer)
		let longSide = max(image.extent.width, image.extent.height)
		if longSide > photoLongSide {
			let scale = photoLongSide / longSide
			image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
		}
		guard let cgImage = jpegCIContext.createCGImage(image, from: image.extent) else { return nil }
		let data = NSMutableData()
		guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
		else { return nil }
		CGImageDestinationAddImage(
			destination, cgImage,
			[kCGImageDestinationLossyCompressionQuality as String: photoQuality] as CFDictionary)
		guard CGImageDestinationFinalize(destination) else { return nil }
		return data as Data
	}
}
