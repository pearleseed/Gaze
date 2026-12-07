import Foundation
import Synchronization

/// When a locked website locks again after a face or owner unlock.
public enum WebsiteLockRelockPolicy: String, CaseIterable, Codable, Sendable {
	/// Relock immediately whenever the user switches away from the tab or window.
	case everyTime
	/// Relock 5 minutes after unlocking.
	case afterFiveMinutes
	/// Relock 15 minutes after unlocking.
	case afterFifteenMinutes
	/// Stay unlocked until the last tab for the origin closes (or the Mac locks/sleeps).
	case onTabClose

	public var title: String {
		switch self {
		case .everyTime: "Every time you switch to it"
		case .afterFiveMinutes: "After 5 minutes"
		case .afterFifteenMinutes: "After 15 minutes"
		case .onTabClose: "When you close the tab"
		}
	}

	public var ttlSeconds: Int? {
		switch self {
		case .everyTime, .onTabClose: nil
		case .afterFiveMinutes: 300
		case .afterFifteenMinutes: 900
		}
	}

	public var strictnessRank: Int {
		switch self {
		case .everyTime: 3
		case .afterFiveMinutes: 2
		case .afterFifteenMinutes: 1
		case .onTabClose: 0
		}
	}
}

/// A per-host lock rule enforced by the browser companion and native host.
public struct WebsiteLockRule: Codable, Equatable, Identifiable, Sendable {
	public let id: UUID
	public var host: String
	/// `nil` allows any enabled face enrollment; non-nil restricts unlock to the listed faces.
	public var allowedFaceIDs: [UUID]?
	public var relockPolicy: WebsiteLockRelockPolicy

	public init(
		id: UUID = UUID(),
		host: String,
		allowedFaceIDs: [UUID]? = nil,
		relockPolicy: WebsiteLockRelockPolicy
	) {
		self.id = id
		self.host = host
		self.allowedFaceIDs = Self.normalizeFaceIDs(allowedFaceIDs)
		self.relockPolicy = relockPolicy
	}

	private enum CodingKeys: String, CodingKey {
		case id, host, allowedFaceIDs, relockPolicy
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decode(UUID.self, forKey: .id)
		host = try container.decode(String.self, forKey: .host)
		let rawFaces = try container.decodeIfPresent([UUID].self, forKey: .allowedFaceIDs)
		allowedFaceIDs = Self.normalizeFaceIDs(rawFaces)
		relockPolicy = try container.decode(WebsiteLockRelockPolicy.self, forKey: .relockPolicy)
	}

	static func normalizeFaceIDs(_ ids: [UUID]?) -> [UUID]? {
		guard let ids, !ids.isEmpty else { return nil }
		var seen = Set<UUID>()
		var deduplicated: [UUID] = []
		deduplicated.reserveCapacity(ids.count)
		for id in ids where seen.insert(id).inserted {
			deduplicated.append(id)
		}
		return deduplicated.isEmpty ? nil : deduplicated
	}
}

/// Persists Website Lock configuration, rules, and invalidation epochs in `UserDefaults`.
///
/// Both GazeApp and the native messaging host run under the same bundle ID, so storing in
/// `UserDefaults.standard` gives immediate cross-process visibility without touching `SecureVault`.
public final class WebsiteLockStore: @unchecked Sendable {
	private enum Key {
		static let isEnabled = "websiteLockEnabled"
		static let rules = "websiteLockRules"
		static let defaultRelockPolicy = "websiteLockDefaultRelockPolicy"
		static let lockEpoch = "websiteLockEpoch"
		static let rulesRevision = "websiteLockRulesRevision"
	}

	private struct RulesCache: Sendable {
		var revision: String?
		var rules: [WebsiteLockRule] = []
		var byHost: [String: WebsiteLockRule] = [:]
		var decodeCount = 0
	}

	private let defaults: UserDefaults
	private let cache = Mutex(RulesCache())

	public init(defaults: UserDefaults = .standard) {
		self.defaults = defaults
		if Self.nonEmptyString(defaults.string(forKey: Key.lockEpoch)) == nil {
			defaults.set(UUID().uuidString, forKey: Key.lockEpoch)
		}
		if Self.nonEmptyString(defaults.string(forKey: Key.rulesRevision)) == nil {
			defaults.set(UUID().uuidString, forKey: Key.rulesRevision)
		}
	}

	public var isEnabled: Bool {
		get { defaults.bool(forKey: Key.isEnabled) }
		set {
			let previous = defaults.bool(forKey: Key.isEnabled)
			defaults.set(newValue, forKey: Key.isEnabled)
			if newValue != previous {
				bumpRulesRevision()
			}
		}
	}

	public var defaultRelockPolicy: WebsiteLockRelockPolicy {
		get {
			defaults.string(forKey: Key.defaultRelockPolicy)
				.flatMap(WebsiteLockRelockPolicy.init(rawValue:)) ?? .afterFiveMinutes
		}
		set {
			defaults.set(newValue.rawValue, forKey: Key.defaultRelockPolicy)
		}
	}

	package var decodeCountForTesting: Int {
		cache.withLock { $0.decodeCount }
	}

	public private(set) var rules: [WebsiteLockRule] {
		get {
			withCachedState { $0.rules }
		}
		set {
			let encoded = try? JSONEncoder().encode(newValue)
			var byHost: [String: WebsiteLockRule] = [:]
			byHost.reserveCapacity(newValue.count)
			for rule in newValue where byHost[rule.host] == nil {
				byHost[rule.host] = rule
			}
			cache.withLock { state in
				defaults.set(encoded, forKey: Key.rules)
				let nextRevision = bumpRulesRevision()
				state.revision = nextRevision
				state.rules = newValue
				state.byHost = byHost
			}
		}
	}

	public var lockEpoch: String {
		if let existing = Self.nonEmptyString(defaults.string(forKey: Key.lockEpoch)) {
			return existing
		}
		return bumpLockEpoch()
	}

	public var rulesRevision: String {
		if let existing = Self.nonEmptyString(defaults.string(forKey: Key.rulesRevision)) {
			return existing
		}
		return bumpRulesRevision()
	}

	/// Normalizes an input host or HTTPS URL into a lowercase DNS host matching `WebsitePasswordSite` rules.
	public static func normalizeHost(_ input: String) -> String? {
		let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
		let address = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
		guard !address.contains("\\"),
			!address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
			let url = URLComponents(string: address),
			url.scheme?.lowercased() == "https",
			url.user == nil,
			url.password == nil,
			url.port == nil || url.port == 443,
			let original = url.host,
			let encodedHost = url.encodedHost,
			encodedHost == original
		else { return nil }

		let host = original.lowercased()
		guard isValidDNSHost(host),
			host.contains("."),
			host.split(separator: ".").last?.utf8.contains(where: { (97...122).contains($0) }) == true
		else { return nil }
		return host
	}

	@discardableResult
	public func add(
		host: String,
		allowedFaceIDs: [UUID]? = nil,
		relockPolicy: WebsiteLockRelockPolicy? = nil
	) -> WebsiteLockRule? {
		guard let normalizedHost = Self.normalizeHost(host) else { return nil }
		let effectivePolicy = relockPolicy ?? defaultRelockPolicy
		var current = rules
		if let index = current.firstIndex(where: { $0.host == normalizedHost }) {
			let updated = WebsiteLockRule(
				id: current[index].id,
				host: normalizedHost,
				allowedFaceIDs: allowedFaceIDs,
				relockPolicy: effectivePolicy
			)
			current[index] = updated
			rules = current
			return updated
		}
		let created = WebsiteLockRule(
			id: UUID(),
			host: normalizedHost,
			allowedFaceIDs: allowedFaceIDs,
			relockPolicy: effectivePolicy
		)
		current.append(created)
		rules = current
		return created
	}

	public func update(_ rule: WebsiteLockRule) {
		guard let normalizedHost = Self.normalizeHost(rule.host) else { return }
		let normalizedRule = WebsiteLockRule(
			id: rule.id,
			host: normalizedHost,
			allowedFaceIDs: rule.allowedFaceIDs,
			relockPolicy: rule.relockPolicy
		)
		var current = rules
		if current.contains(where: { $0.id == normalizedRule.id }) {
			current.removeAll { $0.id != normalizedRule.id && $0.host == normalizedHost }
			if let index = current.firstIndex(where: { $0.id == normalizedRule.id }) {
				current[index] = normalizedRule
			}
			rules = current
		} else if let index = current.firstIndex(where: { $0.host == normalizedHost }) {
			current[index] = WebsiteLockRule(
				id: current[index].id,
				host: normalizedHost,
				allowedFaceIDs: normalizedRule.allowedFaceIDs,
				relockPolicy: normalizedRule.relockPolicy
			)
			rules = current
		}
	}

	public func remove(host: String) {
		let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		let target = Self.normalizeHost(host) ?? trimmed
		var current = rules
		let originalCount = current.count
		current.removeAll { $0.host == target }
		if current.count != originalCount {
			rules = current
		}
	}

	public func remove(id: UUID) {
		var current = rules
		let originalCount = current.count
		current.removeAll { $0.id == id }
		if current.count != originalCount {
			rules = current
		}
	}

	public func rule(forHost host: String) -> WebsiteLockRule? {
		guard let normalized = Self.normalizeHost(host) else { return nil }
		return withCachedState { $0.byHost[normalized] }
	}

	@discardableResult
	public func bumpLockEpoch() -> String {
		let next = UUID().uuidString
		defaults.set(next, forKey: Key.lockEpoch)
		return next
	}

	/// Returns `true` when changing from `old` to `new` loosens relock frequency or widens allowed faces.
	public static func isWeakening(from old: WebsiteLockRule, to new: WebsiteLockRule) -> Bool {
		if new.relockPolicy.strictnessRank < old.relockPolicy.strictnessRank {
			return true
		}

		let oldFaces = WebsiteLockRule.normalizeFaceIDs(old.allowedFaceIDs).map(Set.init)
		let newFaces = WebsiteLockRule.normalizeFaceIDs(new.allowedFaceIDs).map(Set.init)
		switch (oldFaces, newFaces) {
		case (.some, .none):
			// Restricted to specific faces -> unrestricted (any enabled face).
			return true
		case (.some(let oldSet), .some(let newSet)):
			// Any face added outside the previously allowed set widens access.
			return !newSet.isSubset(of: oldSet)
		case (.none, _):
			return false
		}
	}

	private func withCachedState<T>(_ body: (RulesCache) -> T) -> T {
		cache.withLock { state in
			let revision = rulesRevision
			if state.revision != revision {
				let decoded: [WebsiteLockRule]
				if let data = defaults.data(forKey: Key.rules) {
					state.decodeCount += 1
					decoded = (try? JSONDecoder().decode([WebsiteLockRule].self, from: data)) ?? []
				} else {
					decoded = []
				}
				var byHost: [String: WebsiteLockRule] = [:]
				byHost.reserveCapacity(decoded.count)
				for rule in decoded where byHost[rule.host] == nil {
					byHost[rule.host] = rule
				}
				state.revision = revision
				state.rules = decoded
				state.byHost = byHost
			}
			return body(state)
		}
	}

	@discardableResult
	private func bumpRulesRevision() -> String {
		let next = UUID().uuidString
		defaults.set(next, forKey: Key.rulesRevision)
		return next
	}

	private static func nonEmptyString(_ value: String?) -> String? {
		guard let value, !value.isEmpty else { return nil }
		return value
	}

	private static func isValidDNSHost(_ value: String) -> Bool {
		guard !value.isEmpty, value.utf8.count <= 253 else { return false }
		return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
			!label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
				&& label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
		}
	}
}
