import AppKit
import GazeCore
import GazeDesign
import SwiftUI

@MainActor
package struct LockScreenPlayer: View {
	package static let size = CGSize(width: 296, height: 84)

	private let title: String
	private let artist: String
	private let artwork: NSImage?
	private let isPlaying: Bool
	private let timing: Timing
	private let appearance: Preferences.AppTheme
	private let onPrevious: (() -> Void)?
	private let onTogglePlayback: (() -> Void)?
	private let onNext: (() -> Void)?
	private let onSeek: ((TimeInterval) -> Void)?

	@Environment(\.accessibilityReduceTransparency) private var reduceTransparency
	@Environment(\.colorScheme) private var inheritedColorScheme
	@State private var scrubbedPosition: TimeInterval?

	package init(
		title: String, artist: String, artwork: NSImage? = nil, isPlaying: Bool,
		elapsed: TimeInterval, duration: TimeInterval?, appearance: Preferences.AppTheme,
		onPrevious: (() -> Void)? = nil, onTogglePlayback: (() -> Void)? = nil,
		onNext: (() -> Void)? = nil, onSeek: ((TimeInterval) -> Void)? = nil
	) {
		self.title = title
		self.artist = artist
		self.artwork = artwork
		self.isPlaying = isPlaying
		timing = Timing(elapsed: elapsed, duration: duration)
		self.appearance = appearance
		self.onPrevious = onPrevious
		self.onTogglePlayback = onTogglePlayback
		self.onNext = onNext
		self.onSeek = onSeek
	}

	package var body: some View {
		VStack(spacing: 6) {
			HStack(spacing: 9) {
				cover
				VStack(alignment: .leading, spacing: 2) {
					Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.label)
					Text(artist).font(.system(size: 11)).foregroundStyle(Theme.secondaryLabel)
				}
				.lineLimit(1)
				.truncationMode(.tail)
				.frame(maxWidth: .infinity, alignment: .leading)
				.accessibilityElement(children: .combine)

				HStack(spacing: 3) {
					transport("Previous track", symbol: "backward.end.fill", action: onPrevious)
					transport(
						isPlaying ? "Pause" : "Play", symbol: isPlaying ? "pause.fill" : "play.fill",
						prominent: true, action: onTogglePlayback)
					transport("Next track", symbol: "forward.end.fill", action: onNext)
				}
				.fixedSize()
			}
			.frame(height: 36)

			progress
				.frame(height: 22)
		}
		.padding(.horizontal, 12)
		.frame(width: Self.size.width, height: Self.size.height)
		.background { surface }
		.environment(\.colorScheme, appearance.colorScheme ?? inheritedColorScheme)
	}

	private var cover: some View {
		Group {
			if let artwork {
				Image(nsImage: artwork).resizable().scaledToFill()
			} else {
				Theme.surfaceRaised.overlay {
					Image(systemName: "music.note").font(.system(size: 15)).foregroundStyle(Theme.secondaryLabel)
				}
			}
		}
		.frame(width: 36, height: 36)
		.clipShape(.rect(cornerRadius: 8))
		.accessibilityHidden(true)
	}

	private var surface: some View {
		let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
		return ZStack {
			if reduceTransparency {
				shape.fill(Theme.setupGround)
				shape.fill(Theme.settingsGroupFill)
			} else if appearance == .glass {
				shape.fill(.ultraThinMaterial)
				shape.fill(
					LinearGradient(
						colors: [Theme.scrim(0.80), Theme.scrim(0.67)], startPoint: .top, endPoint: .bottom))
			} else {
				shape.fill(Theme.settingsGroupFill)
			}
			shape.strokeBorder(Theme.separator)
		}
		.accessibilityHidden(true)
	}

	private func transport(
		_ label: LocalizedStringKey, symbol: String, prominent: Bool = false, action: (() -> Void)?
	) -> some View {
		Button(action: action ?? {}) {
			Image(systemName: symbol)
				.font(.system(size: prominent ? 15 : 11, weight: .semibold))
				.frame(width: prominent ? 36 : 30, height: 36)
				.contentShape(Rectangle())
		}
		.buttonStyle(TransportStyle(prominent: prominent))
		.accessibilityLabel(Text(label))
		.disabled(action == nil)
	}

	private var progress: some View {
		let elapsed = Timing.display(scrubbedPosition ?? timing.elapsed)
		let total = Timing.display(timing.duration)
		return HStack(spacing: 6) {
			Text(elapsed).accessibilityHidden(true)
			if let duration = timing.duration, let onSeek {
				Slider(
					value: Binding(
						get: { min(scrubbedPosition ?? timing.elapsed, duration) },
						set: { position in
							if scrubbedPosition != nil { scrubbedPosition = position } else { onSeek(position) }
						}),
					in: 0...duration,
					onEditingChanged: { isEditing in
						if isEditing {
							scrubbedPosition = timing.elapsed
						} else if let position = scrubbedPosition {
							scrubbedPosition = nil
							onSeek(min(position, duration))
						}
					},
					label: { Text("Playback position") }
				)
				.labelsHidden()
				.controlSize(.mini)
				.tint(Theme.accent)
				.accessibilityValue(Text(elapsed))
			} else {
				GeometryReader { proxy in
					Capsule().fill(Theme.selection).overlay(alignment: .leading) {
						Capsule().fill(Theme.accent).frame(width: proxy.size.width * timing.fraction)
					}
				}
				.frame(height: 3)
				.accessibilityLabel(Text("Playback position"))
				.accessibilityValue(Text(elapsed))
			}
			Text(total).accessibilityHidden(true)
		}
		.font(.system(size: 10, weight: .medium).monospacedDigit())
		.foregroundStyle(Theme.secondaryLabel)
	}

	struct Timing {
		let elapsed: TimeInterval
		let duration: TimeInterval?

		init(elapsed: TimeInterval, duration: TimeInterval?) {
			self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
			let position = elapsed.isFinite ? max(0, elapsed) : 0
			self.elapsed = min(position, self.duration ?? position)
		}

		var fraction: Double { duration.map { elapsed / $0 } ?? 0 }

		static func display(_ seconds: TimeInterval?) -> String {
			guard let seconds, seconds < Double(Int64.max) else { return "–:––" }
			let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
			return Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: pattern))
		}
	}

	private struct TransportStyle: ButtonStyle {
		let prominent: Bool

		@Environment(\.isEnabled) private var isEnabled

		func makeBody(configuration: Configuration) -> some View {
			configuration.label
				.foregroundStyle(prominent ? Theme.onAccent : Theme.label)
				.background {
					if prominent {
						Circle().fill(Theme.accent).opacity(configuration.isPressed ? 0.72 : 1)
					} else if configuration.isPressed {
						Circle().fill(Theme.selection)
					}
				}
				.opacity(isEnabled ? 1 : 0.42)
		}
	}
}
