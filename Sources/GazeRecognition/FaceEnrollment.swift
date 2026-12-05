import AppKit
import Foundation
import GazeCamera
import GazeCore
import Observation
import os

/// One enrolled face: a set of faceprints captured across head angles, plus the
/// camera they were captured on.
package struct FaceEnrollment: Codable, Sendable, Identifiable {
	package var id: UUID
	/// What to call it in settings. Never shown on the lock screen.
	package var name: String
	/// Several prints, not one. A single frontal print fails the moment the user tilts
	/// their head or the light changes. Matching requires two supporting prints from
	/// this spread, so an isolated outlier cannot decide identity.
	package var prints: [Faceprint]
	/// Prints learned from confirmed unlocks, so matching improves with use. Guarded
	/// by `learn(_:for:)`; never the anchor for further learning.
	package var learnedPrints: [Faceprint]
	/// Upper-face prints, for unlocking with a mask. Empty on faces enrolled before
	/// this existed, which is what the Settings gate reads.
	package var upperPrints: [Faceprint]
	/// Which embedder produced these. Changing models invalidates the enrolment.
	package var embedder: String
	/// `uniqueID` of the camera used at enrolment, re-checked at every unlock.
	package var cameraID: String
	package var enrolledAt: Date
	/// Switched off in Settings. Kept on disk, never matched against.
	package var isEnabled: Bool

	package init(
		id: UUID = UUID(),
		name: String,
		prints: [Faceprint],
		learnedPrints: [Faceprint] = [],
		upperPrints: [Faceprint] = [],
		embedder: String,
		cameraID: String,
		enrolledAt: Date = Date(),
		isEnabled: Bool = true
	) {
		self.id = id
		self.name = name
		self.prints = prints
		self.learnedPrints = learnedPrints
		self.upperPrints = upperPrints
		self.embedder = embedder
		self.cameraID = cameraID
		self.enrolledAt = enrolledAt
		self.isEnabled = isEnabled
	}

	/// Decoded with `id` and `name` optional.
	///
	/// Records written before this app held more than one face have neither. The
	/// synthesised decoder would throw on them, and a throw here reads as a corrupt
	/// vault — so an upgrade would tell the user their enrolment was damaged and
	/// offer to enrol again, having thrown away a perfectly good face.
	package init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
		name = try container.decodeIfPresent(String.self, forKey: .name) ?? FaceEnrollment.defaultName(ordinal: 1)
		prints = try container.decode([Faceprint].self, forKey: .prints)
		embedder = try container.decode(String.self, forKey: .embedder)
		cameraID = try container.decode(String.self, forKey: .cameraID)
		enrolledAt = try container.decode(Date.self, forKey: .enrolledAt)
		// Absent on records written before the switch existed. Defaulting to
		// true keeps those faces working with no migration, the same way a
		// missing `id` or `name` above falls back instead of throwing.
		isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
		// Absent on records written before learning and masks existed.
		learnedPrints = try container.decodeIfPresent([Faceprint].self, forKey: .learnedPrints) ?? []
		upperPrints = try container.decodeIfPresent([Faceprint].self, forKey: .upperPrints) ?? []
	}

	/// The name a newly enrolled face gets.
	///
	/// The first one takes the account's own name, because on most Macs the first
	/// face is the owner's and "Owen" beats "Face 1". Later ones are numbered,
	/// since the app has no way to know whose they are.
	package static func defaultName(ordinal: Int) -> String {
		guard ordinal > 1 else {
			let full = NSFullUserName().trimmingCharacters(in: .whitespaces)
			return full.isEmpty ? "Face 1" : full
		}
		return "Face \(ordinal)"
	}

}

/// The vault payload in either of its historical shapes.
///
/// Current writes are `[FaceEnrollment]`. Records written before the app held more
/// than one face are a single `FaceEnrollment`. Decoding both shapes from one
/// decrypted blob keeps startup to a single Keychain read and a single Secure
/// Enclave decryption, instead of retrying the vault once per shape.
package struct StoredFaceEnrollments: Decodable, Sendable {
	package var records: [FaceEnrollment]
	package var wasSingleRecord: Bool

	package init(from decoder: Decoder) throws {
		let container = try decoder.singleValueContainer()
		if let list = try? container.decode([FaceEnrollment].self) {
			records = list
			wasSingleRecord = false
			return
		}
		records = [try container.decode(FaceEnrollment.self)]
		wasSingleRecord = true
	}
}

/// Loads, saves and matches against the enrolled faces.
///
/// More than one face may be enrolled, and any of them opens the Mac. That is not
/// a multi-user feature and must not be presented as one: unlocking types *this
/// account's* password, so enrolling somebody else's face gives that person this
/// account, not one of their own.
@Observable
@MainActor
package final class FaceEnrollmentStore {

	private static let account = "face-enrollment"
	private static let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "Enrollment")

	/// How many faces may be enrolled at once.
	///
	/// A limit rather than none. Every enrolled face is another way into the
	/// account and another set of prints to compare against on every frame, and a
	/// list that can grow without bound is a list nobody audits.
	package static let maximumFaces = 5

	package private(set) var faces: [FaceEnrollment] = [] {
		didSet { cachedMatcher = nil }
	}
	@ObservationIgnored private var cachedMatcher: FaceTemplateMatcher?
	// A dependent credential store can revoke authorization before the source face changes.
	@ObservationIgnored package var beforeDeactivatingFaces: ((Set<UUID>?) throws -> Void)?

	#if PRODUCT_CAPTURE
	/// Capture tool only: shows one enrolled face without touching the vault or the
	/// Secure Enclave. Never compiled into the shipping app.
	package func loadProductCaptureDemoFace() {
		faces = [FaceEnrollment(name: "You", prints: [], embedder: embedder.identifier, cameraID: "demo")]
	}
	#endif

	/// Bumped whenever a portrait is written or cleared.
	///
	/// Portraits live on disk rather than in `faces`, so changing one does not touch any
	/// observed property and the settings pane would keep drawing the old picture. This is
	/// the observable that says "look again".
	package private(set) var portraitRevision: UInt64 = 0

	/// Decoded portraits, kept in memory.
	///
	/// This used to read straight from disk on every call, on the reasoning that holding
	/// images in memory was not worth it for a list at most five long. That was the wrong
	/// comparison. `portrait(for:)` is called from inside the settings pane's `ForEach`
	/// body, and SwiftUI re-evaluates a body on every hover, every animation frame and
	/// every state change — so the real trade was not "a little memory versus none", it was
	/// "a little memory versus a `stat` and a full PNG decode per face, per frame, on the
	/// main thread". That is what made choosing a picture judder.
	///
	/// The value is `NSImage?` rather than `NSImage` so a face with no portrait is cached
	/// as a known absence instead of retrying the filesystem forever.
	///
	/// `@ObservationIgnored` matters: this is filled during body evaluation, and mutating
	/// an observed property there is what turns a redraw into a redraw loop.
	@ObservationIgnored private var avatarCache: [UUID: FaceAvatar] = [:]
	/// Set when a record exists but will not decrypt — enrolment is unusable and the UI
	/// should say so rather than silently offering to enrol again.
	package private(set) var isCorrupted = false
	private var isAddingFace = false

	private let baseEmbedder: any FaceEmbedder
	private let preferences: Preferences
	private let defaults: UserDefaults
	private let learnIntervalOverride: TimeInterval?
	private let portraitsDirectoryURL: URL?
	private let loadVault: (String) throws -> StoredFaceEnrollments?
	private let storeVault: ([FaceEnrollment], String) throws -> Void
	private let removeVault: (String) throws -> Void
	private let authorizeAdd: () async -> Bool

	/// Base embedder with the Settings sensitivity offset on its threshold.
	///
	/// Computed each access so a sensitivity change applies to the next scan.
	/// Prints stay in the base feature space (the wrapper forwards `identifier`),
	/// so enrolments recorded under the base identifier keep comparing.
	package var embedder: any FaceEmbedder {
		AdjustedThresholdEmbedder(
			base: baseEmbedder,
			// Far detection accepts smaller faces, whose prints are noisier, so it asks
			// for a slightly closer match.
			offset: preferences.recognitionSensitivity.thresholdOffset
				+ preferences.detectionDistance.thresholdOffset)
	}

	package var isEnrolled: Bool { !faces.isEmpty }
	package var canAddFace: Bool { faces.count < Self.maximumFaces }

	/// Whether any face is currently allowed to unlock.
	///
	/// The five-face limit counts disabled faces (`canAddFace` reads the whole
	/// list), so this is the check Settings uses to decide between "nothing
	/// enrolled" and "everything switched off".
	package var anyEnabled: Bool { faces.contains(where: \.isEnabled) }

	/// The sentence shown wherever a miss needs explaining because every face
	/// is switched off. One string shared by `matches(_:)` and Settings, so
	/// the two cannot drift apart.
	package static let allFacesOffMessage = "All faces are off, so Gaze won't unlock your Mac."

	/// The camera every enrolled face was taken on, when they agree.
	///
	/// Pinning the capture device is an anti-spoofing measure: a face enrolled on
	/// the built-in camera should not be matched against a stream from something
	/// plugged in afterwards. With several faces it only holds if they were all
	/// enrolled on the same camera — pinning to one of two would leave the other
	/// unable to unlock at all, which is a worse failure than not pinning.
	package var pinnedCameraID: String? {
		guard let first = faces.first else { return nil }
		return faces.allSatisfy { $0.cameraID == first.cameraID } ? first.cameraID : nil
	}

	/// Picks the camera to unlock against and the faces allowed on it.
	///
	/// With the USB option off this is the legacy pin: every enabled face belongs
	/// to `pinnedCameraID`, otherwise there is no choice. With it on, enabled
	/// faces stay grouped by their enrolment camera and the first available camera
	/// that owns any wins, so a face is only ever compared against its own camera.
	package func unlockCamera(allowExternal: Bool, available: [String]) -> (cameraID: String, faceIDs: [UUID])? {
		let enabled = faces.filter(\.isEnabled)
		guard !enabled.isEmpty else { return nil }
		guard allowExternal else {
			guard let pinned = pinnedCameraID, !pinned.isEmpty else { return nil }
			return (cameraID: pinned, faceIDs: enabled.map(\.id))
		}
		for cameraID in available where !cameraID.isEmpty {
			let ids = enabled.filter { $0.cameraID == cameraID }.map(\.id)
			if !ids.isEmpty { return (cameraID: cameraID, faceIDs: ids) }
		}
		return nil
	}

	package init(
		baseEmbedder: (any FaceEmbedder)? = nil,
		preferences: Preferences = .shared,
		defaults: UserDefaults = .standard,
		learnInterval: TimeInterval? = nil,
		portraitsDirectory: URL? = nil,
		loadVault: ((String) throws -> StoredFaceEnrollments?)? = nil,
		storeVault: (([FaceEnrollment], String) throws -> Void)? = nil,
		removeVault: ((String) throws -> Void)? = nil,
		authorizeAdd: (() async -> Bool)? = nil
	) {
		self.baseEmbedder = baseEmbedder ?? Embedders.best()
		self.preferences = preferences
		self.defaults = defaults
		self.learnIntervalOverride = learnInterval
		self.portraitsDirectoryURL = portraitsDirectory
		self.loadVault = loadVault ?? { try SecureVault.load(StoredFaceEnrollments.self, from: $0) }
		self.storeVault = storeVault ?? { try SecureVault.store($0, as: $1) }
		self.removeVault = removeVault ?? { try SecureVault.remove($0) }
		self.authorizeAdd = authorizeAdd ?? { await BiometricGate.require(.addEnrollment) }
		load()
	}

	private func load() {
		do {
			// One vault read. `StoredFaceEnrollments` accepts both the list shape
			// and the legacy single record, so a second read is never needed to
			// tell an upgrade apart from damage.
			guard let stored = try loadVault(Self.account) else {
				faces = []
				return
			}
			faces = usable(stored.records)
			if stored.wasSingleRecord, !faces.isEmpty {
				Self.logger.notice("Migrated a single enrolment into the face list.")
				try? persist()
			}
		} catch {
			Self.logger.error("Enrolment failed to open: \(error)")
			isCorrupted = true
		}
	}

	/// Drops records this build cannot compare against.
	///
	/// Prints from another embedder live in a different feature space; matching
	/// across them produces a number that means nothing.
	private func usable(_ records: [FaceEnrollment]) -> [FaceEnrollment] {
		let keep = records.filter { $0.embedder == embedder.identifier }
		if keep.count != records.count {
			Self.logger.notice("Ignored \(records.count - keep.count) enrolment(s) from another embedder.")
		}
		return keep
	}

	private func persist() throws {
		try storeVault(faces, Self.account)
		isCorrupted = false
	}

	/// Adds a newly captured face.
	@discardableResult
	package func add(prints: [Faceprint], upperPrints: [Faceprint] = [], cameraID: String, name: String? = nil)
		async throws -> FaceEnrollment
	{
		try Task.checkCancellation()
		guard !isAddingFace else { throw EnrollmentError.busy }
		guard canAddFace else { throw EnrollmentError.full }
		isAddingFace = true
		defer { isAddingFace = false }
		guard await authorizeAdd() else {
			throw EnrollmentError.notAuthorized
		}
		try Task.checkCancellation()
		guard canAddFace else { throw EnrollmentError.full }
		guard let first = prints.first, !cameraID.isEmpty,
			(try? FaceTemplateMatcher(templates: [prints], embedder: embedder).bestMatch(to: first)) != nil
		else { throw EnrollmentError.invalidCapture }
		let record = FaceEnrollment(
			name: name ?? FaceEnrollment.defaultName(ordinal: faces.count + 1),
			prints: prints,
			upperPrints: upperPrints,
			embedder: embedder.identifier,
			cameraID: cameraID)
		faces.append(record)
		do {
			try persist()
		} catch {
			// Put the list back rather than leaving the app showing a face that is not
			// on disk and will vanish at the next launch.
			faces.removeLast()
			throw error
		}
		Self.logger.notice("Enrolled \(prints.count) faceprint(s) as a new face.")
		return record
	}

	private enum EnrollmentError: LocalizedError {
		case notAuthorized
		case full
		case invalidCapture
		case busy

		var errorDescription: String? {
			switch self {
			case .notAuthorized: "Owner authentication is required to enroll a face."
			case .full: "Remove an enrolled face before adding another."
			case .invalidCapture: "The face capture is incomplete. Try again."
			case .busy: "An enrollment is already waiting for approval."
			}
		}
	}

	package func rename(_ id: UUID, to name: String) {
		guard let index = faces.firstIndex(where: { $0.id == id }) else { return }
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return }
		let previous = faces[index].name
		faces[index].name = trimmed
		do { try persist() } catch { faces[index].name = previous }
	}

	/// Switches one face on or off, keeping the record on disk either way.
	///
	/// Authorisation, if any, happens at the call site: switching off only
	/// reduces who can unlock so it needs none, while switching on goes through
	/// the same `BiometricGate.authorize` check Settings uses for removing a face.
	package func setEnabled(_ id: UUID, _ enabled: Bool) {
		guard let index = faces.firstIndex(where: { $0.id == id }) else { return }
		guard faces[index].isEnabled != enabled else { return }
		let previous = faces[index].isEnabled
		do {
			if !enabled { try beforeDeactivatingFaces?([id]) }
			faces[index].isEnabled = enabled
			try persist()
		} catch { faces[index].isEnabled = previous }
	}

	/// Learns a print from a confirmed unlock, so matching improves with use.
	///
	/// Three guards, in order. The print must genuinely be the enrolled face, scored
	/// against the *original* prints a little above the match threshold — never against
	/// the learned ones, so a chain of learned prints cannot drift onto another face.
	/// It must not be a near-duplicate of one already learned, which would fill the
	/// set with copies. And the set is capped, dropping the oldest, so it cannot grow
	/// without bound.
	/// Minimum time between learned prints for one face. A var so tests can lift it.
	package static var learnInterval: TimeInterval = 24 * 60 * 60

	package func learn(_ print: Faceprint, for faceID: UUID) {
		guard let index = faces.firstIndex(where: { $0.id == faceID }) else { return }
		guard print.source == faces[index].embedder else { return }
		// One print a day: enough to follow a new haircut or season, and an encrypted
		// vault write on every unlock was wasted work.
		let learnedKey = "lastLearned.\(faceID.uuidString)"
		let interval = learnIntervalOverride ?? Self.learnInterval
		if let last = defaults.object(forKey: learnedKey) as? Date,
			Date().timeIntervalSince(last) < interval
		{
			return
		}
		// Anchored to the standard threshold, not the sensitivity-adjusted one, so a
		// Relaxed setting can never teach Gaze a weaker print of the face.
		let anchor = max(baseEmbedder.matchThreshold, embedder.matchThreshold) + 0.05
		guard
			let original = try? FaceTemplateMatcher(templates: [faces[index].prints], embedder: baseEmbedder)
				.bestMatch(to: print), original.score >= anchor
		else { return }
		guard !faces[index].learnedPrints.contains(where: { embedder.similarity(print, $0) > 0.97 }) else { return }
		var updated = faces[index]
		updated.learnedPrints.append(print)
		if updated.learnedPrints.count > 8 { updated.learnedPrints.removeFirst() }
		let previous = faces[index]
		faces[index] = updated
		do {
			try persist()
			defaults.set(Date(), forKey: learnedKey)
		} catch { faces[index] = previous }
	}

	package func remove(_ id: UUID) {
		let previous = faces
		do {
			try beforeDeactivatingFaces?([id])
			faces.removeAll { $0.id == id }
			try persist()
			// The picture and any avatar preset go with the face. Leaving them behind
			// orphaned files in Application Support for every face ever deleted.
			removeAvatarFiles(for: id)
			avatarCache[id] = nil
		} catch {
			faces = previous
		}
	}

	package func removeAll() throws {
		try beforeDeactivatingFaces?(nil)
		try removeVault(Self.account)
		for face in faces {
			removeAvatarFiles(for: face.id)
		}
		avatarCache.removeAll()
		faces = []
		isCorrupted = false
	}

	/// Whether a live sample matches any enrolled face.
	///
	/// This is only half of an authentication decision — the caller must also clear
	/// liveness and the lockout counter before acting on it.
	///
	/// Only faces switched on are scored. When every face is off the result is a
	/// miss carrying `allFacesOffMessage`, so a caller with somewhere to show it
	/// (Settings, the recognition test) can say why instead of just failing.
	package func matches(
		_ sample: FaceSample
	) -> (matched: Bool, score: Float, face: FaceEnrollment?, reason: String?) {
		let enabled = faces.filter(\.isEnabled)
		guard !enabled.isEmpty else {
			return (false, 0, nil, faces.isEmpty ? nil : Self.allFacesOffMessage)
		}
		guard FrameQuality.isUsable(sample), let candidate = embedder.embed(sample) else {
			return (false, 0, nil, nil)
		}

		// Rebuilt whenever `faces` changes, which includes switching a face on or off
		// and learning a print. Built from the base embedder: the threshold is only
		// compared at match time below, so a sensitivity change applies to the next
		// scan with no cache to clear.
		if cachedMatcher == nil {
			cachedMatcher = FaceTemplateMatcher(
				templates: enabled.map { $0.prints + $0.learnedPrints },
				originalCounts: enabled.map(\.prints.count), embedder: baseEmbedder)
		}
		guard let best = try? cachedMatcher?.bestMatch(to: candidate) else { return (false, 0, nil, nil) }
		let matched = best.score >= embedder.matchThreshold
		return (matched, best.score, matched ? enabled[best.index] : nil, nil)
	}
}

// MARK: - Portraits

extension FaceEnrollmentStore {

	/// Where a face's portrait lives.
	///
	/// A file beside the vault rather than a field on `FaceEnrollment`, for two reasons.
	/// The enrolment record is encrypted and rewritten whenever anything about a face
	/// changes, and a picture is the one part of it that is neither secret nor small —
	/// base64ing a portrait into that blob would triple the size of the thing the Secure
	/// Enclave has to unwrap on every launch, to protect a photograph the user chose.
	///
	/// And the file is disposable. A missing portrait is a face with no portrait, which is
	/// the normal state, so nothing here throws and nothing needs migrating.
	package static func portraitsDirectory() -> URL? {
		guard
			let support = FileManager.default.urls(
				for: .applicationSupportDirectory, in: .userDomainMask
			).first
		else { return nil }
		let dir = support.appendingPathComponent("Gaze/Portraits", isDirectory: true)
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	package static func portraitURL(for id: UUID) -> URL? {
		portraitsDirectory()?.appendingPathComponent("\(id.uuidString).png")
	}

	package static func avatarURL(for id: UUID) -> URL? {
		portraitsDirectory()?.appendingPathComponent("\(id.uuidString).avatar.json")
	}

	private func resolvedPortraitsDirectory() -> URL? {
		if let portraitsDirectoryURL {
			try? FileManager.default.createDirectory(at: portraitsDirectoryURL, withIntermediateDirectories: true)
			return portraitsDirectoryURL
		}
		return Self.portraitsDirectory()
	}

	private func portraitFileURL(for id: UUID) -> URL? {
		resolvedPortraitsDirectory()?.appendingPathComponent("\(id.uuidString).png")
	}

	private func avatarFileURL(for id: UUID) -> URL? {
		resolvedPortraitsDirectory()?.appendingPathComponent("\(id.uuidString).avatar.json")
	}

	private func removeAvatarFiles(for id: UUID) {
		if let url = portraitFileURL(for: id) {
			try? FileManager.default.removeItem(at: url)
		}
		if let url = avatarFileURL(for: id) {
			try? FileManager.default.removeItem(at: url)
		}
	}

	/// The resolved avatar for this face: a native Emoji/Monogram preset, a chosen
	/// custom photo, or `.initials` for the default neutral initials circle.
	///
	/// Safe to call from a view body: after the first call per face it is a dictionary
	/// lookup. Corrupt or unrecognized preset files fall back gracefully without throwing.
	package func avatar(for id: UUID) -> FaceAvatar {
		if let cached = avatarCache[id] { return cached }

		if let url = avatarFileURL(for: id),
			let data = try? Data(contentsOf: url),
			let rawPreset = try? JSONDecoder().decode(FaceAvatarPreset.self, from: data),
			let preset = rawPreset.normalized()
		{
			let resolved: FaceAvatar = .preset(preset)
			avatarCache[id] = resolved
			return resolved
		}

		if let url = portraitFileURL(for: id), let image = NSImage(contentsOf: url) {
			let resolved: FaceAvatar = .photo(image)
			avatarCache[id] = resolved
			return resolved
		}

		avatarCache[id] = .initials
		return .initials
	}

	/// The custom photo somebody chose for this face, if they chose one.
	package func portrait(for id: UUID) -> NSImage? {
		avatar(for: id).photo
	}

	/// Stores a native Emoji or Monogram preset, or clears the avatar when handed nil.
	///
	/// Mutually exclusive with a custom photo: writing a preset removes any previous
	/// `<id>.png` so disk state stays unambiguous. Invalid presets (such as blank or
	/// non-emoji symbols) are ignored without disturbing existing disk state.
	package func setAvatarPreset(_ preset: FaceAvatarPreset?, for id: UUID) {
		guard let preset else {
			removeAvatarFiles(for: id)
			avatarCache[id] = .initials
			portraitRevision &+= 1
			return
		}
		guard let normalized = preset.normalized(),
			let url = avatarFileURL(for: id),
			let data = try? JSONEncoder().encode(normalized)
		else { return }
		do {
			try data.write(to: url, options: .atomic)
		} catch {
			return
		}
		if let photoURL = portraitFileURL(for: id) {
			try? FileManager.default.removeItem(at: photoURL)
		}
		avatarCache[id] = .preset(normalized)
		portraitRevision &+= 1
	}

	/// Stores a portrait, or clears it when handed nil.
	///
	/// Downsampled to 256pt square before writing. The picker hands back whatever the user
	/// picked — frequently a 4000px photograph — and this is drawn at 68pt. Keeping the
	/// original would put megabytes on disk and decode them on every settings redraw for a
	/// picture that can never show the detail.
	package func setPortrait(_ image: NSImage?, for id: UUID) {
		guard let url = portraitFileURL(for: id) else { return }
		guard let image else {
			removeAvatarFiles(for: id)
			// Cached as a known absence, not simply dropped — dropping it would send the
			// next read back to the filesystem for a file we just deleted.
			avatarCache[id] = .initials
			portraitRevision &+= 1
			return
		}

		let side = 256.0
		let source = image.size
		guard source.width > 0, source.height > 0 else { return }
		let target = NSImage(size: NSSize(width: side, height: side))
		target.lockFocus()
		// Aspect-fill into a square: portraits are people, and letterboxing a face inside a
		// tile looks like a mistake rather than a choice.
		let scale = max(side / source.width, side / source.height)
		let drawn = NSSize(width: source.width * scale, height: source.height * scale)
		image.draw(
			in: NSRect(
				x: (side - drawn.width) / 2, y: (side - drawn.height) / 2,
				width: drawn.width, height: drawn.height),
			from: .zero, operation: .copy, fraction: 1)
		target.unlockFocus()

		guard let tiff = target.tiffRepresentation,
			let rep = NSBitmapImageRep(data: tiff),
			let png = rep.representation(using: .png, properties: [:])
		else { return }
		do {
			try png.write(to: url, options: .atomic)
		} catch {
			return
		}
		if let presetURL = avatarFileURL(for: id) {
			try? FileManager.default.removeItem(at: presetURL)
		}
		// The downsampled copy is exactly what the tile draws, so cache it here rather than
		// letting the next body evaluation read and decode the file we just wrote.
		avatarCache[id] = .photo(target)
		portraitRevision &+= 1
	}
}
