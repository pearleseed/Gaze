import CryptoKit
import Foundation
import GazeCore
import GazePasskeys
import Security

enum BrowserHostErrorCode: String, Codable, Equatable, CaseIterable, Sendable {
	case gazePaused
	case lockedOut
	case noEnrolledFace
	case cameraUnauthorized
	case builtInCameraRequired
	case faceRevoked
	case hostUnregistered
	case invalidOrigin
	case noMatchingAccount
	case cancelled
	case temporarilyUnavailable
	case ownerAuthCancelled
	case validationFailed
	case internalError
}

struct BrowserHostFailure: Error, Codable, Equatable, Sendable {
	let error: String
	let errorCode: BrowserHostErrorCode
	let settingsTarget: SettingsDestinationTarget?
}

enum BrowserMatchKind: String, Codable, Equatable, Sendable {
	case exact
	case related

	init(_ kind: WebsiteMatchKind) {
		switch kind {
		case .exact: self = .exact
		case .related: self = .related
		}
	}
}

struct BrowserPasswordRequest: Decodable, Equatable, Sendable {
	enum Command: String, Decodable, Equatable, Sendable {
		case status
		case list
		case fill
		case totp
		case save
		case openSettings
		case hostIndex
		case lockEpoch
		case lockRules
		case mutateLockRule
		case unlockSite
	}

	enum MutateLockAction: String, Codable, Equatable, Sendable {
		case add
		case remove
		case update
	}

	enum UnlockSiteMode: String, Codable, Equatable, Sendable {
		case face
		case ownerAuth
	}

	let protocolVersion: Int?
	let command: Command
	let origin: String?
	let includeRelated: Bool
	let accountID: UUID?
	let targetHost: String?
	let username: String?
	let password: String?
	let totpSecret: String?
	let clearTOTP: Bool
	let faceID: UUID?
	let replaceAccountID: UUID?
	let pane: String?
	let section: String?
	let action: MutateLockAction?
	let allowedFaceIDs: [UUID]?
	let hasAllowedFaceIDs: Bool
	let relockPolicy: WebsiteLockRelockPolicy?
	let mode: UnlockSiteMode?

	private enum CodingKeys: String, CodingKey {
		case protocolVersion
		case command
		case origin
		case includeRelated
		case accountID
		case targetHost
		case username
		case password
		case totpSecret
		case clearTOTP
		case faceID
		case replaceAccountID
		case pane
		case section
		case action
		case allowedFaceIDs
		case relockPolicy
		case mode
	}

	init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		let protocolVersion = try container.decodeIfPresent(Int.self, forKey: .protocolVersion)
		if let protocolVersion, protocolVersion != 1 && protocolVersion != 2 {
			throw DecodingError.dataCorruptedError(
				forKey: .protocolVersion,
				in: container,
				debugDescription: "Unsupported browser protocol version: \(protocolVersion)"
			)
		}
		self.protocolVersion = protocolVersion
		self.command = try container.decode(Command.self, forKey: .command)
		self.origin = try container.decodeIfPresent(String.self, forKey: .origin)
		self.includeRelated = try container.decodeIfPresent(Bool.self, forKey: .includeRelated) ?? false
		self.accountID = try container.decodeIfPresent(UUID.self, forKey: .accountID)
		self.targetHost = try container.decodeIfPresent(String.self, forKey: .targetHost)
		self.username = try container.decodeIfPresent(String.self, forKey: .username)
		self.password = try container.decodeIfPresent(String.self, forKey: .password)
		self.totpSecret = try container.decodeIfPresent(String.self, forKey: .totpSecret)
		self.clearTOTP = try container.decodeIfPresent(Bool.self, forKey: .clearTOTP) ?? false
		self.faceID = try container.decodeIfPresent(UUID.self, forKey: .faceID)
		self.replaceAccountID = try container.decodeIfPresent(UUID.self, forKey: .replaceAccountID)
		self.pane = try container.decodeIfPresent(String.self, forKey: .pane)
		self.section = try container.decodeIfPresent(String.self, forKey: .section)
		self.action = try container.decodeIfPresent(MutateLockAction.self, forKey: .action)
		self.hasAllowedFaceIDs = container.contains(.allowedFaceIDs)
		self.allowedFaceIDs = try container.decodeIfPresent([UUID].self, forKey: .allowedFaceIDs)
		self.relockPolicy = try container.decodeIfPresent(WebsiteLockRelockPolicy.self, forKey: .relockPolicy)
		self.mode = try container.decodeIfPresent(UnlockSiteMode.self, forKey: .mode)
	}

	var exactHost: String? {
		guard let origin,
			let host = WebsitePasswordSite.httpsHost(origin),
			origin == "https://\(host)"
		else { return nil }
		return host
	}

	/// Validates `targetHost` against `requestHost`.
	/// Returns `requestHost` (normalized) when `targetHost` is `nil`, or normalized
	/// `targetHost` iff it matches `requestHost` or shares its registrable eTLD+1 domain.
	static func validateTargetHost(_ targetHost: String?, forRequestHost requestHost: String) -> String? {
		let normalizedRequest = requestHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		guard !normalizedRequest.isEmpty,
			WebsitePasswordSite.httpsHost("https://\(normalizedRequest)") == normalizedRequest
		else { return nil }

		guard let targetHost else { return normalizedRequest }
		let normalizedTarget = targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		guard !normalizedTarget.isEmpty,
			WebsitePasswordSite.httpsHost("https://\(normalizedTarget)") == normalizedTarget
		else { return nil }

		guard
			normalizedTarget == normalizedRequest
				|| WebsiteDomainMatcher.isSameRegistrableDomain(normalizedRequest, normalizedTarget)
		else { return nil }
		return normalizedTarget
	}
}

// Chrome Native Messaging uses a 32-bit native-endian length followed by UTF-8 JSON.
enum BrowserPasswordMessage {
	static let maximumRequestBytes = 32768
	static let maximumResponseBytes = 1024 * 1024

	static func length(_ header: Data) -> Int? {
		guard header.count == 4 else { return nil }
		let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
		return (1...maximumRequestBytes).contains(size) ? size : nil
	}

	static func decode(_ bytes: Data, length: Int) -> BrowserPasswordRequest? {
		guard (1...maximumRequestBytes).contains(length), bytes.count == length else { return nil }
		return try? JSONDecoder().decode(BrowserPasswordRequest.self, from: bytes)
	}

	static func frame<Body: Encodable>(_ body: Body) throws -> Data {
		let bytes = try JSONEncoder().encode(body)
		guard bytes.count <= maximumResponseBytes else { throw CocoaError(.fileWriteOutOfSpace) }
		var framed = Data(capacity: 4 + bytes.count)
		var count = UInt32(bytes.count).littleEndian
		withUnsafeBytes(of: &count) { raw in
			framed.append(raw.bindMemory(to: UInt8.self))
		}
		framed.append(bytes)
		return framed
	}
}

struct BrowserEnrolledFaceSummary: Codable, Equatable, Sendable {
	let id: UUID
	let name: String
	let builtInCamera: Bool
}

struct BrowserStatusResponse: Codable, Equatable, Sendable {
	let protocolVersion: Int
	let ready: Bool
	let readinessIssue: String?
	let readinessTarget: SettingsDestinationTarget?
	let appVersion: String
	let browserTitle: String
	let isPaused: Bool
	let isLockedOut: Bool
	let cameraAuthorized: Bool
	let enrolledFaces: [BrowserEnrolledFaceSummary]
	let websiteLockEnabled: Bool
	let lockedSiteCount: Int
	let lockEpoch: String?

	init(
		protocolVersion: Int,
		ready: Bool,
		readinessIssue: String?,
		readinessTarget: SettingsDestinationTarget? = nil,
		appVersion: String,
		browserTitle: String,
		isPaused: Bool,
		isLockedOut: Bool,
		cameraAuthorized: Bool,
		enrolledFaces: [BrowserEnrolledFaceSummary],
		websiteLockEnabled: Bool,
		lockedSiteCount: Int,
		lockEpoch: String?
	) {
		self.protocolVersion = protocolVersion
		self.ready = ready
		self.readinessIssue = readinessIssue
		self.readinessTarget = readinessTarget
		self.appVersion = appVersion
		self.browserTitle = browserTitle
		self.isPaused = isPaused
		self.isLockedOut = isLockedOut
		self.cameraAuthorized = cameraAuthorized
		self.enrolledFaces = enrolledFaces
		self.websiteLockEnabled = websiteLockEnabled
		self.lockedSiteCount = lockedSiteCount
		self.lockEpoch = lockEpoch
	}
}

struct BrowserLockRuleSummary: Codable, Equatable, Sendable {
	let id: UUID
	let host: String
	let allowedFaceIDs: [UUID]?
	let allowedFaceNames: [String]
	let relockPolicy: WebsiteLockRelockPolicy

	init(
		id: UUID,
		host: String,
		allowedFaceIDs: [UUID]?,
		allowedFaceNames: [String],
		relockPolicy: WebsiteLockRelockPolicy
	) {
		self.id = id
		self.host = host
		self.allowedFaceIDs = allowedFaceIDs
		self.allowedFaceNames = allowedFaceNames
		self.relockPolicy = relockPolicy
	}

	init(rule: WebsiteLockRule, faceNames: [UUID: String]) {
		self.init(
			id: rule.id,
			host: rule.host,
			allowedFaceIDs: rule.allowedFaceIDs,
			allowedFaceNames: (rule.allowedFaceIDs ?? []).map { faceNames[$0] ?? "Removed Face" },
			relockPolicy: rule.relockPolicy
		)
	}
}

struct BrowserSiteLockSummary: Codable, Equatable, Sendable {
	let enabled: Bool
	let locked: Bool
	let rule: BrowserLockRuleSummary?
	let lockEpoch: String?
}

struct BrowserLockEpochResponse: Codable, Equatable, Sendable {
	let enabled: Bool
	let lockEpoch: String
	let rulesRevision: String
}

struct BrowserLockRulesResponse: Codable, Equatable, Sendable {
	let enabled: Bool
	let lockEpoch: String
	let rulesRevision: String
	let defaultRelockPolicy: WebsiteLockRelockPolicy
	let rules: [BrowserLockRuleSummary]
}

struct BrowserMutateLockRuleResponse: Codable, Equatable, Sendable {
	let ok: Bool
	let action: BrowserPasswordRequest.MutateLockAction
	let origin: String
	let enabled: Bool
	let lockEpoch: String
	let rulesRevision: String
	let rule: BrowserLockRuleSummary?
}

struct BrowserUnlockSiteResponse: Codable, Equatable, Sendable {
	let unlocked: Bool
	let origin: String
	let lockEpoch: String
	let verifiedFaceName: String
	let relockPolicy: WebsiteLockRelockPolicy
	let ttlSeconds: Int?
}

struct BrowserAccountSummary: Codable, Equatable, Sendable {
	let id: UUID
	let host: String
	let username: String
	let faceID: UUID
	let faceName: String
	let matchKind: BrowserMatchKind
	let hasTOTP: Bool

	init(
		id: UUID,
		host: String,
		username: String,
		faceID: UUID,
		faceName: String,
		matchKind: BrowserMatchKind,
		hasTOTP: Bool
	) {
		self.id = id
		self.host = host
		self.username = username
		self.faceID = faceID
		self.faceName = faceName
		self.matchKind = matchKind
		self.hasTOTP = hasTOTP
	}

	init(account: WebsitePasswordAccount, faceName: String, matchKind: WebsiteMatchKind) {
		self.init(
			id: account.id,
			host: account.host,
			username: account.username,
			faceID: account.faceID,
			faceName: faceName,
			matchKind: BrowserMatchKind(matchKind),
			hasTOTP: account.hasTOTP
		)
	}
}

struct BrowserListResponse: Codable, Equatable, Sendable {
	let origin: String
	let accounts: [BrowserAccountSummary]
	let siteLock: BrowserSiteLockSummary?
}

struct BrowserTOTPCodePayload: Codable, Equatable, Sendable {
	let code: String
	let secondsRemaining: Int
	let period: Int

	init(code: String, secondsRemaining: Int, period: Int) {
		self.code = code
		self.secondsRemaining = secondsRemaining
		self.period = period
	}

	init(_ totp: TOTPCode) {
		self.init(code: totp.code, secondsRemaining: totp.secondsRemaining, period: totp.period)
	}
}

struct BrowserFilledResponse: Codable, Equatable, Sendable {
	let origin: String
	let username: String
	let password: String
	let totp: BrowserTOTPCodePayload?
}

struct BrowserTOTPResponse: Codable, Equatable, Sendable {
	let origin: String
	let code: String
	let secondsRemaining: Int
	let period: Int

	init(origin: String, code: String, secondsRemaining: Int, period: Int) {
		self.origin = origin
		self.code = code
		self.secondsRemaining = secondsRemaining
		self.period = period
	}

	init(origin: String, totp: TOTPCode) {
		self.init(origin: origin, code: totp.code, secondsRemaining: totp.secondsRemaining, period: totp.period)
	}
}

struct BrowserSaveResponse: Codable, Equatable, Sendable {
	let saved: Bool
	let account: BrowserAccountSummary
}

struct BrowserOpenSettingsResponse: Codable, Equatable, Sendable {
	let opened: Bool
}

struct BrowserHostIndexResponse: Codable, Equatable, Sendable {
	let salt: String
	let revision: String
	let counts: [String: Int]
}

enum BrowserHostIndexBuilder {
	private static let hexDigits = Array("0123456789abcdef".utf8)

	private static func lowercaseHex(_ bytes: some ContiguousBytes) -> String {
		bytes.withUnsafeBytes { raw in
			String(unsafeUninitializedCapacity: raw.count * 2) { buffer in
				hexDigits.withUnsafeBufferPointer { digits in
					var offset = 0
					for byte in raw {
						buffer[offset] = digits[Int(byte >> 4)]
						buffer[offset + 1] = digits[Int(byte & 0x0F)]
						offset += 2
					}
					return offset
				}
			}
		}
	}

	static func randomSalt() -> String {
		var bytes = [UInt8](repeating: 0, count: 16)
		let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		if status != errSecSuccess {
			var rng = SystemRandomNumberGenerator()
			for index in bytes.indices {
				bytes[index] = UInt8.random(in: 0...255, using: &rng)
			}
		}
		return lowercaseHex(bytes)
	}

	static func hashHost(_ host: String, salt: String) -> String {
		let digest = SHA256.hash(data: Data("\(salt):\(host)".utf8))
		return lowercaseHex(digest)
	}

	static func build(
		hosts: [String],
		salt: String = randomSalt(),
		revision: String = UUID().uuidString
	) -> BrowserHostIndexResponse {
		var counts: [String: Int] = [:]
		for host in hosts {
			guard let normalized = WebsitePasswordSite.host(fromInput: host) else { continue }
			let key = hashHost(normalized, salt: salt)
			counts[key, default: 0] += 1
		}
		return BrowserHostIndexResponse(salt: salt, revision: revision, counts: counts)
	}
}
