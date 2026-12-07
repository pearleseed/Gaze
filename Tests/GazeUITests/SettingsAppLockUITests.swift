import AppKit
import Foundation
import Testing

@testable import GazeApp

@Suite("Settings App Lock Metadata Cache & Swipe Monitor Pool")
@MainActor
struct SettingsAppLockUITests {
	@Test func swipeMonitorPoolInstallsAtMostOneMonitorAcrossMultipleRegistrations() {
		let pool = SwipeScrollMonitorPool()
		#expect(pool.activeMonitorCountForTesting == 0)

		let token1 = pool.register { _ in false }
		let token2 = pool.register { _ in false }
		let token3 = pool.register { _ in false }
		#expect(pool.activeMonitorCountForTesting == 1)

		pool.unregister(token1)
		pool.unregister(token2)
		#expect(pool.activeMonitorCountForTesting == 1)

		pool.unregister(token3)
		#expect(pool.activeMonitorCountForTesting == 0)

		// Re-unregistering an already removed token stays a safe no-op.
		pool.unregister(token3)
		#expect(pool.activeMonitorCountForTesting == 0)
	}

	@Test func swipeMonitorPoolDispatchesInOrderAndStopsWhenConsumed() throws {
		let cgEvent = try #require(
			CGEvent(
				scrollWheelEvent2Source: nil,
				units: .pixel,
				wheelCount: 2,
				wheel1: 0,
				wheel2: -12,
				wheel3: 0
			)
		)
		let event = try #require(NSEvent(cgEvent: cgEvent))

		let pool = SwipeScrollMonitorPool()
		var callOrder: [Int] = []

		_ = pool.register { _ in
			callOrder.append(1)
			return false
		}
		let token2 = pool.register { _ in
			callOrder.append(2)
			return true
		}
		_ = pool.register { _ in
			callOrder.append(3)
			return false
		}

		let consumedResult = pool.dispatch(event)
		#expect(consumedResult == nil)
		#expect(callOrder == [1, 2])

		callOrder.removeAll()
		pool.unregister(token2)

		let passthroughResult = pool.dispatch(event)
		#expect(passthroughResult === event)
		#expect(callOrder == [1, 3])
	}

	@Test func metadataCacheCachesLookupsAndRefreshesAfterInvalidate() {
		var probeCounts: [String: Int] = [:]
		var installedNames: [String: String] = [
			"com.example.one": "App One",
			"app.a": "App A",
			"app.c": "App C",
			"app.d": "App D",
			"app.e": "App E",
			"app.f": "App F",
			"app.g": "App G",
		]
		let candidates = ["app.a", "app.b", "app.c", "app.d", "app.e", "app.f", "app.g"]

		let cache = AppLockMetadataCache(candidateIDs: candidates) { bundleID in
			probeCounts[bundleID, default: 0] += 1
			if let name = installedNames[bundleID] {
				return AppLockMetadataCache.Entry(name: name, icon: NSImage(), isInstalled: true)
			}
			return AppLockMetadataCache.Entry(name: bundleID, icon: nil, isInstalled: false)
		}

		#expect(cache.appName(for: "com.example.one") == "App One")
		#expect(cache.appIcon(for: "com.example.one") != nil)
		#expect(cache.isInstalled("com.example.one"))
		#expect(probeCounts["com.example.one"] == 1)

		// Subsequent reads hit the cache without re-probing.
		#expect(cache.appName(for: "com.example.one") == "App One")
		#expect(probeCounts["com.example.one"] == 1)

		// Suggestions probe candidates once and filter against lockedApps without re-probing.
		let initialSuggestions = cache.suggestedApps(excluding: [])
		#expect(initialSuggestions == ["app.a", "app.c", "app.d", "app.e", "app.f"])
		for candidate in candidates {
			#expect(probeCounts[candidate] == 1)
		}

		let filteredSuggestions = cache.suggestedApps(excluding: ["app.a", "app.d"])
		#expect(filteredSuggestions == ["app.c", "app.e", "app.f", "app.g"])
		for candidate in candidates {
			#expect(probeCounts[candidate] == 1)
		}

		// Simulate app rename and new install, then invalidate.
		installedNames["com.example.one"] = "App One Updated"
		installedNames["app.b"] = "App B"
		cache.invalidate()

		#expect(cache.appName(for: "com.example.one") == "App One Updated")
		#expect(probeCounts["com.example.one"] == 2)

		let refreshedSuggestions = cache.suggestedApps(excluding: [])
		#expect(refreshedSuggestions == ["app.a", "app.b", "app.c", "app.d", "app.e"])
		#expect(probeCounts["app.b"] == 2)
	}

	@Test func appLockPaneSkipsFirstAppearCacheInvalidationAndKeepsActivationRefresh() throws {
		let root = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.deletingLastPathComponent()
		let paneURL = root.appendingPathComponent("Sources/GazeApp/Settings/SettingsAppLockPane.swift")
		let source = try String(contentsOf: paneURL, encoding: .utf8)
			.split(whereSeparator: \.isWhitespace)
			.joined(separator: " ")

		#expect(source.contains("@State private var hasAppeared = false"))
		#expect(source.contains(".onAppear { if !hasAppeared { hasAppeared = true } else { refreshMetadataCache() } }"))
		#expect(source.contains("NSApplication.didBecomeActiveNotification"))
	}
}
