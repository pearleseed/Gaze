import Foundation

/// Limits camera checks during an uninterrupted period without input.
package struct PresenceCheckSchedule: Sendable {
	package static let idleRequired: TimeInterval = 20
	package static let retryInterval: Duration = .seconds(30)
	private var nextCheck: ContinuousClock.Instant?

	package init() {}

	package mutating func permits(idleSeconds: TimeInterval, at now: ContinuousClock.Instant) -> Bool {
		guard idleSeconds.isFinite, idleSeconds >= 0 else { return false }
		guard idleSeconds >= Self.idleRequired else {
			nextCheck = nil
			return false
		}
		return nextCheck.map { now >= $0 } ?? true
	}

	package func nextSleepDuration(
		idleSeconds: TimeInterval,
		at now: ContinuousClock.Instant,
		minimumFloor: Duration = .seconds(1)
	) -> Duration {
		guard idleSeconds.isFinite, idleSeconds >= 0 else {
			return .seconds(Self.idleRequired)
		}
		let idleRemaining: Duration =
			idleSeconds < Self.idleRequired
			? max(minimumFloor, .seconds(Self.idleRequired - idleSeconds))
			: .zero
		let cooldownRemaining: Duration
		if let nextCheck, now < nextCheck {
			cooldownRemaining = max(minimumFloor, now.duration(to: nextCheck))
		} else {
			cooldownRemaining = .zero
		}
		return max(idleRemaining, cooldownRemaining)
	}

	package mutating func finished(at now: ContinuousClock.Instant) {
		nextCheck = now.advanced(by: Self.retryInterval)
	}
}
