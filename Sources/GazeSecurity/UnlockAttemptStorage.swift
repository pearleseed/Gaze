import Foundation

/// What one look at the lock screen came to.
package struct UnlockAttempt: Codable, Identifiable, Sendable {
	package enum Result: String, Codable, Sendable {
		case unlocked
		case notRecognised
		case unknownFace
		case spoofRejected
		case openedAnotherWay
		case leftLocked
		/// Old logs only. Reads as openedAnotherWay in the UI.
		case closedWithoutUnlocking
	}

	package enum Reason: String, Codable, Sendable {
		case tooDark
		case tooFar
		case faceTurned
		case noFace
		case differentPerson
		case movementTimedOut
		case photoOrScreen
	}

	package var id: UUID
	package var date: Date
	package var result: Result
	/// Why a look failed. Optional so older logs still decode.
	package var reason: Reason?
	/// Seconds from wake/lock to unlock, for successes.
	package var duration: TimeInterval?
	/// Photo filename inside the attempts directory, when one was kept.
	package var photoFile: String?
	/// Where the time went on a successful unlock, in seconds: camera start, first
	/// recognition, the steady hold and movement, then macOS accepting the password.
	/// Optional so older logs still decode.
	package var steps: Steps?

	/// Best face-match score seen during the look, and the threshold it was
	/// judged against. Diagnostics only; never gates anything.
	/// Optional so older logs still decode.
	package var bestScore: Float?
	package var threshold: Float?
	/// Frames where a face was found, and frames rejected by the quality gate.
	/// Optional so older logs still decode.
	package var framesWithFace: Int?
	package var qualityRejects: Int?
	/// Lockout counter after this look, and attempts left. Diagnostics only.
	/// Optional so older logs still decode.
	package var consecutiveFailures: Int?
	package var attemptsRemaining: Int?
	/// Why the lock ended without Gaze unlocking: display-slept, saver-started
	/// or gave-up. Filed on looks that did not unlock.
	/// Optional so older logs still decode.
	package var endReason: String?

	package init(
		id: UUID,
		date: Date,
		result: Result,
		reason: Reason? = nil,
		duration: TimeInterval? = nil,
		photoFile: String? = nil,
		steps: Steps? = nil,
		bestScore: Float? = nil,
		threshold: Float? = nil,
		framesWithFace: Int? = nil,
		qualityRejects: Int? = nil,
		consecutiveFailures: Int? = nil,
		attemptsRemaining: Int? = nil,
		endReason: String? = nil
	) {
		self.id = id
		self.date = date
		self.result = result
		self.reason = reason
		self.duration = duration
		self.photoFile = photoFile
		self.steps = steps
		self.bestScore = bestScore
		self.threshold = threshold
		self.framesWithFace = framesWithFace
		self.qualityRejects = qualityRejects
		self.consecutiveFailures = consecutiveFailures
		self.attemptsRemaining = attemptsRemaining
		self.endReason = endReason
	}

	package struct Steps: Codable, Equatable, Sendable {
		package var camera: TimeInterval?
		package var recognise: TimeInterval?
		package var check: TimeInterval?
		package var macOS: TimeInterval?
		/// Seconds from the movement prompt appearing to it being completed.
		package var movement: TimeInterval?
		/// The prompt text shown for the movement challenge.
		package var movementPrompt: String?
		/// Per-pass Follow-the-light scores, oldest first. Optional so older logs still decode.
		package var lookPasses: [String]?

		package init(
			camera: TimeInterval? = nil,
			recognise: TimeInterval? = nil,
			check: TimeInterval? = nil,
			macOS: TimeInterval? = nil,
			movement: TimeInterval? = nil,
			movementPrompt: String? = nil,
			lookPasses: [String]? = nil
		) {
			self.camera = camera
			self.recognise = recognise
			self.check = check
			self.macOS = macOS
			self.movement = movement
			self.movementPrompt = movementPrompt
			self.lookPasses = lookPasses
		}
	}
}

/// Serializes all disk I/O for `UnlockAttemptLog` behind a monotonically increasing
/// generation counter so superseded writes never overwrite a `deleteAll()`.
package actor UnlockAttemptStorageActor {

	private let directoryURL: URL
	package private(set) var generation: UInt64 = 0

	package init(directoryURL: URL) {
		self.directoryURL = directoryURL
	}

	package func advanceGeneration(to target: UInt64) {
		if target > generation {
			generation = target
		}
	}

	package func saveRecord(
		attempt: UnlockAttempt,
		jpegData: Data?,
		trimmedFiles: [String],
		snapshot: [UnlockAttempt],
		generation recordGeneration: UInt64,
		isCurrentGeneration: @Sendable (UInt64) -> Bool
	) -> Bool {
		guard recordGeneration == generation, isCurrentGeneration(recordGeneration) else {
			if let file = attempt.photoFile {
				deleteFile(file)
			}
			return false
		}

		var wrotePhoto = false
		if let jpegData, let file = attempt.photoFile {
			let photoURL = directoryURL.appendingPathComponent(file)
			writeProtected(jpegData, to: photoURL)
			// If deleteAll() arrived during the write, remove the superseded file immediately.
			if !isCurrentGeneration(recordGeneration) {
				deleteFile(file)
				return false
			}
			wrotePhoto = true
		}

		guard recordGeneration == generation, isCurrentGeneration(recordGeneration) else {
			if let file = attempt.photoFile {
				deleteFile(file)
			}
			return false
		}

		deletePhotoFiles(trimmedFiles)
		save(snapshot)
		return wrotePhoto
	}

	package func deleteAll(files: [String], generation targetGeneration: UInt64) {
		if targetGeneration > generation {
			generation = targetGeneration
		}
		deletePhotoFiles(files)
		removeAllJPEGFilesInDirectory()
		if targetGeneration == generation {
			save([])
		}
	}

	package func deleteSupersededFile(_ file: String) {
		deleteFile(file)
	}

	package func deletePhotoFiles(_ files: [String]) {
		for file in files {
			deleteFile(file)
		}
	}

	private func deleteFile(_ file: String) {
		try? FileManager.default.removeItem(at: directoryURL.appendingPathComponent(file))
	}

	private func removeAllJPEGFilesInDirectory() {
		guard
			let contents = try? FileManager.default.contentsOfDirectory(
				at: directoryURL,
				includingPropertiesForKeys: nil
			)
		else { return }
		for url in contents where url.pathExtension.lowercased() == "jpg" {
			try? FileManager.default.removeItem(at: url)
		}
	}

	private func save(_ attempts: [UnlockAttempt]) {
		guard let data = try? JSONEncoder().encode(attempts) else { return }
		writeProtected(data, to: directoryURL.appendingPathComponent("attempts.json"))
	}

	private func writeProtected(_ data: Data, to url: URL) {
		try? FileManager.default.createDirectory(
			at: url.deletingLastPathComponent(),
			withIntermediateDirectories: true
		)
		try? data.write(to: url, options: [.atomic, .completeFileProtection])
	}
}
