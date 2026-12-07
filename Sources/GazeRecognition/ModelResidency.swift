import Foundation
import Synchronization

/// Dropped after idleness so Gaze doesn't pin Core ML weights forever.
package protocol IdleUnloadable: AnyObject, Sendable {
	func unloadIfIdle(for interval: TimeInterval)
	func unloadNow()
}

/// One reloadable model. Two mutexes: `state` guards only the stored reference and is
/// never held for more than a pointer swap, so `ifLoaded` on the main thread can
/// never wait behind a load; `loadMutex` serialises loads, which can take seconds
/// while Core ML compiles for the Neural Engine. Predictions run unlocked against
/// a local strong reference.
package final class ModelSlot<Model>: IdleUnloadable, Sendable {
	/// `@unchecked Sendable` because `Model` wraps non-Sendable Core ML handles (`MLModel`);
	/// all reads/writes of `value` and `lastUse` are strictly serialized by `state`.
	private struct State: @unchecked Sendable {
		var value: Model?
		var lastUse = Date()
		var warmed = false
		var generation: UInt64 = 0
	}

	private let state: Mutex<State>
	private let loadMutex = Mutex<Void>(())
	private let load: @Sendable () -> Model?

	package init(
		load: @escaping @Sendable () -> Model?,
		initial: Model? = nil,
		registry: ModelResidencyRegistry? = nil
	) {
		self.load = load
		self.state = Mutex(State(value: initial))
		(registry ?? ModelResidency.sharedRegistry).register(self)
	}

	private func current(stamp: Bool) -> Model? {
		state.withLock { state in
			if stamp, state.value != nil { state.lastUse = Date() }
			return state.value
		}
	}

	/// The loaded model, loading it first if needed. Off the main thread only.
	private func loaded() -> Model? {
		if let model = current(stamp: true) { return model }
		return loadMutex.withLock { _ in
			// Someone else may have finished loading while this caller waited.
			let snapshot = state.withLock { state -> (model: Model?, generation: UInt64) in
				if state.value != nil { state.lastUse = Date() }
				return (state.value, state.generation)
			}
			if let model = snapshot.model { return model }
			guard let model = load() else { return nil }
			state.withLock { state in
				guard state.generation == snapshot.generation else { return }
				state.value = model
				state.lastUse = Date()
				state.warmed = false
				state.generation &+= 1
			}
			return model
		}
	}

	/// Loads if needed and runs `body` at most once per residency load cycle.
	/// Concurrent callers coalesce onto the same load/warm-up; returning `false`
	/// or a nil model load leaves the slot retryable on the next call.
	@discardableResult
	package func warmUpOnce(_ body: (Model) -> Bool) -> Bool {
		let alreadyWarmed = state.withLock { state -> Bool in
			guard state.value != nil, state.warmed else { return false }
			state.lastUse = Date()
			return true
		}
		if alreadyWarmed { return true }

		return loadMutex.withLock { _ in
			let snapshot = state.withLock { state -> (model: Model?, warmed: Bool, generation: UInt64) in
				if state.value != nil { state.lastUse = Date() }
				return (state.value, state.warmed, state.generation)
			}
			if snapshot.model != nil, snapshot.warmed {
				return true
			}
			let model: Model
			let expectedGeneration: UInt64
			if let existingModel = snapshot.model {
				model = existingModel
				expectedGeneration = snapshot.generation
			} else {
				guard let loadedModel = load() else { return false }
				guard
					let loadedGeneration = state.withLock({ state -> UInt64? in
						guard state.generation == snapshot.generation else { return nil }
						state.value = loadedModel
						state.lastUse = Date()
						state.warmed = false
						state.generation &+= 1
						return state.generation
					})
				else { return false }
				expectedGeneration = loadedGeneration
				model = loadedModel
			}
			guard body(model) else { return false }
			return state.withLock { state in
				guard state.value != nil, state.generation == expectedGeneration else { return false }
				state.warmed = true
				state.lastUse = Date()
				return true
			}
		}
	}

	/// Loads when needed, stamps use, runs the body unlocked. Nil when loading fails.
	package func withModel<R>(_ body: (Model) throws -> R) rethrows -> R? {
		guard let model = loaded() else { return nil }
		return try body(model)
	}

	/// Runs the body only if the model is already loaded; never loads and never waits
	/// for a load. For callers on the main thread.
	package func ifLoaded<R>(_ body: (Model) throws -> R) rethrows -> R? {
		guard let model = current(stamp: true) else { return nil }
		return try body(model)
	}

	/// Loads when unloaded (lock-screen path calls this at lock and wake).
	package func preload() {
		_ = loaded()
	}

	package func unloadIfIdle(for interval: TimeInterval) {
		state.withLock { state in
			guard state.value != nil, Date().timeIntervalSince(state.lastUse) >= interval else { return }
			state.value = nil
			state.warmed = false
			state.generation &+= 1
		}
	}

	package func unloadNow() {
		state.withLock { state in
			state.value = nil
			state.warmed = false
			state.generation &+= 1
		}
	}
}

/// Isolated residency registry backing `ModelResidency` (injectable for deterministic tests).
package final class ModelResidencyRegistry: Sendable {
	private struct WeakSlot {
		weak var value: (any IdleUnloadable)?
	}

	/// `@unchecked Sendable` for the `DispatchSourceTimer` handle and `WeakSlot` array;
	/// all mutations are serialized by `state`.
	private struct State: @unchecked Sendable {
		var slots: [WeakSlot] = []
		var timer: DispatchSourceTimer?
	}

	private let state = Mutex(State())
	private let startsTimer: Bool

	package init(startsTimer: Bool = true) {
		self.startsTimer = startsTimer
	}

	deinit {
		let timer = state.withLock { state -> DispatchSourceTimer? in
			let current = state.timer
			state.timer = nil
			return current
		}
		timer?.cancel()
	}

	package func register(_ slot: any IdleUnloadable) {
		state.withLock { state in
			state.slots.removeAll { $0.value == nil }
			state.slots.append(WeakSlot(value: slot))
			guard startsTimer, state.timer == nil else { return }
			let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
			t.schedule(deadline: .now() + 300, repeating: 300, leeway: .seconds(30))
			t.setEventHandler { [weak self] in self?.reap() }
			t.resume()
			state.timer = t
		}
	}

	private func liveSlots() -> [any IdleUnloadable] {
		state.withLock { state in
			var live: [any IdleUnloadable] = []
			live.reserveCapacity(state.slots.count)
			state.slots.removeAll { entry in
				guard let slot = entry.value else { return true }
				live.append(slot)
				return false
			}
			return live
		}
	}

	package func reap() {
		for slot in liveSlots() { slot.unloadIfIdle(for: ModelResidency.idleLimit) }
	}

	package func unloadAllNow() {
		for slot in liveSlots() { slot.unloadNow() }
	}

	package var storedSlotCountForTesting: Int {
		state.withLock { $0.slots.count }
	}

	package var liveSlotCountForTesting: Int {
		state.withLock { state in
			state.slots.count { $0.value != nil }
		}
	}
}

/// One background sweep unloads every registered slot idle past the limit.
package enum ModelResidency {
	/// 30 minutes. Shorter reloaded the models on nearly every lock, and each reload
	/// can make Core ML rebuild them for the Neural Engine and write to disk; longer
	/// kept about 80 MB of weights in memory for hours of not locking.
	package static let idleLimit: TimeInterval = 30 * 60

	package static let sharedRegistry = ModelResidencyRegistry(startsTimer: true)

	package static func register(_ slot: any IdleUnloadable) {
		sharedRegistry.register(slot)
	}

	package static func reapNowForTesting() {
		sharedRegistry.reap()
	}

	package static func unloadAllNow() {
		sharedRegistry.unloadAllNow()
	}

	package static var liveSlotCountForTesting: Int {
		sharedRegistry.liveSlotCountForTesting
	}
}
