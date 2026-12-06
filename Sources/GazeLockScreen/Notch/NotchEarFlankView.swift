import GazeDesign
import SwiftUI

extension NotchCapsule {

	// MARK: - Ear flank (Connected + Beside the camera)

	/// Connected with the mark beside the camera: black flanking the housing on both
	/// sides, never over it. The middle of the row is the physical cutout, so nothing
	/// is drawn there.
	///
	/// Only Connected offers the choice, and only on a screen with a physical notch to
	/// flank — without one this falls back to the centred panel, as before.
	internal var isEarFlank: Bool {
		model.shape == .attached && model.glyphPlacement == .ear && hasNotch
	}
}

/// Connected + Beside the camera view, with surface observation isolated in `NotchStyledSurface`.
internal struct NotchEarFlankView: View {
	let model: NotchCapsuleModel
	let notchInset: CGFloat
	let cutoutWidth: CGFloat
	let expanded: Bool
	let isCompactPhase: Bool
	let reduceMotion: Bool
	let panelGlass: Namespace.ID

	private enum EarFlankMetrics {
		/// Black beside the cutout on each side. The resting silhouette is the cutout
		/// plus twice this, and grows only sideways from there.
		static let flank: CGFloat = 54
		/// The cutout's own height cannot change, so this is the visible black below it.
		static let heightBump: CGFloat = 8
		static let topRadius: CGFloat = 12
		static let lockSize: CGFloat = 15
		static let faceSize: CGFloat = 30
		/// Past this width the caption truncates with an ellipsis. The window controller
		/// sizes the ear window for this, so the two must change together.
		static let maxCaptionWidth: CGFloat = 170
	}

	private var earCaption: String? {
		guard model.showsCaptions else { return nil }
		switch model.phase {
		case .challenge(let prompt, _, _, _, _, _) where !prompt.isEmpty:
			let parts = prompt.components(separatedBy: " · ")
			return parts.count > 1 ? parts.dropLast().joined(separator: " · ") : prompt
		case .preparingCamera:
			return NotchCapsuleModel.Phase.preparingCameraCaption
		case .scanning:
			return "Looking for you"
		case .pending:
			return NotchCapsuleModel.Phase.pendingCaption
		case .notRecognised:
			return NotchCapsuleModel.Phase.notRecognisedCaption
		case .spoofRejected:
			return NotchCapsuleModel.Phase.spoofRejectedCaption
		case .unavailable(let message):
			return message
		case .success, .unlocked:
			return "Unlocked"
		default:
			return nil
		}
	}

	private var earMessageWidth: CGFloat {
		guard let caption = earCaption else { return 0 }
		return min(NotchCapsule.textWidth(caption, size: 12, weight: .semibold), EarFlankMetrics.maxCaptionWidth)
	}

	private var earFaceFlankWidth: CGFloat {
		guard earCaption != nil else { return EarFlankMetrics.flank }
		return EarFlankMetrics.flank + 6 + EarFlankMetrics.maxCaptionWidth
	}

	private var isEarUnlocked: Bool {
		model.phase == .success || model.phase == .unlocked
	}

	private var earNotchHeight: CGFloat { notchInset + EarFlankMetrics.heightBump }

	private var earLock: some View {
		Image(systemName: isEarUnlocked ? "lock.open.fill" : "lock.fill")
			.accessibilityLabel(model.phase.markAccessibilityLabel)
			.font(.system(size: EarFlankMetrics.lockSize, weight: .semibold))
			.foregroundStyle(.white)
			.contentTransition(.symbolEffect(.replace))
	}

	private var earShape: RoundedRectangle {
		RoundedRectangle(cornerRadius: EarFlankMetrics.topRadius, style: .continuous)
	}

	var body: some View {
		HStack(spacing: 0) {
			earLock
				.frame(width: EarFlankMetrics.flank, height: earNotchHeight)
			// The physical cutout itself: reserved space, never drawn over.
			Spacer(minLength: 0)
				.frame(width: cutoutWidth)
			if let caption = earCaption {
				HStack(spacing: 6) {
					NotchPhaseMarkView(
						model: model, side: EarFlankMetrics.faceSize, isCompactPhase: isCompactPhase
					)
					.padding(.leading, (EarFlankMetrics.flank - EarFlankMetrics.faceSize) / 2)
					Text(caption)
						.font(.system(size: 12, weight: .semibold))
						.foregroundStyle(.white)
						.lineLimit(1)
						.truncationMode(.tail)
						.frame(width: earMessageWidth)
						.accessibilityHidden(true)
				}
				.frame(width: earFaceFlankWidth, height: earNotchHeight, alignment: .leading)
				.transition(.opacity)
			} else {
				NotchPhaseMarkView(
					model: model, side: EarFlankMetrics.faceSize, isCompactPhase: isCompactPhase
				)
				.frame(width: EarFlankMetrics.flank, height: earNotchHeight)
			}
		}
		.padding(.horizontal, 4)
		.background {
			NotchStyledSurface(
				model: model, shape: earShape, outline: .rounded(EarFlankMetrics.topRadius)
			)
			.glassEffectID("ear", in: panelGlass)
			.glassEffectTransition(.identity)
		}
		// Only the face side grows, so matching clear space on the lock side keeps the
		// reserved gap centred on the camera instead of sliding left of it.
		.padding(.leading, earFaceFlankWidth - EarFlankMetrics.flank)
		.frame(height: earNotchHeight)
		.scaleEffect(expanded ? 1 : 0.94, anchor: .top)
		.opacity(expanded ? 1 : 0)
		.animation(reduceMotion ? nil : NotchAnimation.phase, value: earCaption ?? "")
		.animation(
			reduceMotion ? nil : (expanded ? NotchAnimation.expand : NotchAnimation.retract),
			value: "\(expanded)-\(earFaceFlankWidth)")
	}
}
