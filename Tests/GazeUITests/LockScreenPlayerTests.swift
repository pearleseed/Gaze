import GazeCore
import SwiftUI
import Testing

@testable import GazeLockScreen

@MainActor
struct LockScreenPlayerTests {
	@Test(arguments: Preferences.AppTheme.allCases)
	func rendersInsideCompactFrame(appearance: Preferences.AppTheme) throws {
		let player = LockScreenPlayer(
			title: String(repeating: "Long track title ", count: 12),
			artist: String(repeating: "Long artist name ", count: 12),
			isPlaying: true, elapsed: 3_661, duration: 7_322,
			appearance: appearance, onSeek: { _ in })
		let renderer = ImageRenderer(content: player)
		renderer.scale = 1

		let image = try #require(renderer.cgImage)
		#expect(image.width == 296)
		#expect(image.height == 84)
	}

	@Test func outOfRangeElapsedTimeIsClampedToTrack() {
		let timing = LockScreenPlayer.Timing(elapsed: 260, duration: 234)

		#expect(timing.elapsed == 234)
		#expect(timing.duration == 234)
		#expect(timing.fraction == 1)
	}

	@Test func unknownDurationAndInvalidElapsedProduceAnEmptyTrack() {
		let timing = LockScreenPlayer.Timing(elapsed: .nan, duration: .infinity)

		#expect(timing.elapsed == 0)
		#expect(timing.duration == nil)
		#expect(timing.fraction == 0)
	}
}
