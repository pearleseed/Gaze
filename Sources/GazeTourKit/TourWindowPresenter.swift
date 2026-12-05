import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

internal enum TourResourceLookup {
	static func url(named name: String, in bundle: Bundle) -> URL? {
		let base = (name as NSString).deletingPathExtension
		let ext = (name as NSString).pathExtension
		if !ext.isEmpty, let url = bundle.url(forResource: base, withExtension: ext) {
			return url
		}

		for candidateExt in ["png", "jpg", "jpeg", "heic", "tiff", "gif", "webp"] {
			if let url = bundle.url(forResource: name, withExtension: candidateExt) {
				return url
			}
		}

		return nil
	}
}

#if canImport(AppKit)
/// Process-wide cache of file-backed `TourKit` images, avoiding repeated disk reads and PNG
/// decoding on every tour page switch or SwiftUI body evaluation.
@MainActor
package enum TourImageCache {
	private static let cache: NSCache<NSString, NSImage> = {
		let cache = NSCache<NSString, NSImage>()
		cache.countLimit = 32
		return cache
	}()
	private static var missingKeys: Set<String> = []

	package static func image(named name: String, in bundle: Bundle) -> NSImage? {
		let key = "\(bundle.bundleURL.path)|\(name)"
		if let cached = cache.object(forKey: key as NSString) {
			return cached
		}
		if missingKeys.contains(key) {
			return nil
		}
		guard let url = TourResourceLookup.url(named: name, in: bundle),
			let image = NSImage(contentsOf: url)
		else {
			missingKeys.insert(key)
			return nil
		}
		cache.setObject(image, forKey: key as NSString)
		return image
	}

	package static func clearForTesting() {
		cache.removeAllObjects()
		missingKeys.removeAll()
	}
}

/// Presents a `TourSlideshowView` inside a transparent, card-sized, draggable macOS window.
///
/// The window has no title bar, no visible chrome, a transparent background, and is sized
/// to match the tour card. It can be dragged around by its background and participates in
/// Mission Control / App Exposé like a normal window.
@MainActor
public final class TourKitWindowController {
	private final class HostWindow: NSWindow {
		override var canBecomeKey: Bool { true }
		override var canBecomeMain: Bool { true }
	}

	private var window: NSWindow?
	private var windowDelegate: WindowDelegate?

	public init() {}

	/// Presents the tour window. If a window is already visible, it is brought to the front.
	///
	/// The window automatically closes when the user taps the checkmark or finishes the tour.
	/// `onClose` and `onFinish` are invoked *before* the window is dismissed.
	@discardableResult
	public func present(
		pages: [TourPage],
		width: CGFloat = 660,
		continueButtonTitle: LocalizedStringKey = "Continue",
		finishButtonTitle: LocalizedStringKey = "Done",
		buttonTableName: String? = nil,
		buttonBundle: Bundle? = nil,
		onFinish: (() -> Void)? = nil,
		onClose: (() -> Void)? = nil
	) -> NSWindow {
		if let existing = window {
			existing.orderFrontRegardless()
			existing.makeKey()
			NSApp.activate(ignoringOtherApps: true)
			return existing
		}

		let dismiss: () -> Void = { [weak self] in
			self?.close()
		}

		// Lock the window to the tallest slide's natural content height so
		// every slide renders in the same card size: the absolute image
		// region up top, and a bottom panel whose title, description, and
		// button pin to the top, centre, and bottom of the remaining space
		// respectively. Shorter slides simply get more breathing room.
		let imageHeight = width / TourSlideshowView.imageAspectRatio
		let maxPanelHeight = Self.maxBottomPanelHeight(
			pages: pages,
			width: width,
			continueButtonTitle: continueButtonTitle,
			finishButtonTitle: finishButtonTitle,
			buttonTableName: buttonTableName,
			buttonBundle: buttonBundle
		)
		let totalHeight = max(imageHeight + maxPanelHeight, 1)

		let rootView = TourSlideshowView(
			pages: pages,
			width: width,
			continueButtonTitle: continueButtonTitle,
			finishButtonTitle: finishButtonTitle,
			buttonTableName: buttonTableName,
			buttonBundle: buttonBundle,
			onFinish: {
				if let onFinish {
					onFinish()
				} else {
					onClose?()
				}
				dismiss()
			},
			onClose: {
				onClose?()
				dismiss()
			}
		)

		let contentSize = CGSize(width: width, height: totalHeight)
		let hosting = NSHostingView(rootView: rootView)
		hosting.sizingOptions = []
		hosting.frame = NSRect(origin: .zero, size: contentSize)

		let window = HostWindow(
			contentRect: NSRect(origin: .zero, size: contentSize),
			styleMask: [.borderless, .fullSizeContentView],
			backing: .buffered,
			defer: false
		)
		window.isOpaque = false
		window.backgroundColor = .clear
		window.hasShadow = true
		window.isMovableByWindowBackground = true
		window.isReleasedWhenClosed = false
		// Above every app's windows, Settings included, so the tour is never opened behind them.
		window.level = .modalPanel
		window.collectionBehavior = [.managed, .participatesInCycle, .fullScreenAuxiliary, .moveToActiveSpace]
		window.contentView = hosting
		window.center()

		let delegate = WindowDelegate { [weak self] in
			self?.window = nil
			self?.windowDelegate = nil
		}
		window.delegate = delegate
		self.windowDelegate = delegate

		window.orderFrontRegardless()
		window.makeKey()
		NSApp.activate(ignoringOtherApps: true)

		self.window = window
		return window
	}

	/// Returns the tallest bottom-panel natural height across all pages.
	private static func maxBottomPanelHeight(
		pages: [TourPage],
		width: CGFloat,
		continueButtonTitle: LocalizedStringKey,
		finishButtonTitle: LocalizedStringKey,
		buttonTableName: String?,
		buttonBundle: Bundle?
	) -> CGFloat {
		guard !pages.isEmpty else { return 0 }

		return pages.enumerated().map { index, page in
			let isLast = (index == pages.count - 1)
			let sizingView = TourBottomPanelSizingView(
				page: page,
				buttonTitle: isLast ? finishButtonTitle : continueButtonTitle,
				buttonTableName: buttonTableName,
				buttonBundle: buttonBundle
			)
			.frame(width: width)

			let hosting = NSHostingView(rootView: sizingView)
			hosting.layoutSubtreeIfNeeded()
			return hosting.fittingSize.height
		}.max() ?? 0
	}

	/// Closes the tour window if it is currently presented.
	public func close() {
		window?.close()
		window = nil
		windowDelegate = nil
	}

	private final class WindowDelegate: NSObject, NSWindowDelegate {
		let onClose: () -> Void
		init(onClose: @escaping () -> Void) { self.onClose = onClose }
		func windowWillClose(_ notification: Notification) { onClose() }
	}
}

/// A layout-equivalent stand-in for `TourSlideshowView`'s bottom panel used
/// purely to pre-measure its intrinsic height. Mirrors the real panel's
/// modifier chain so `NSHostingView.fittingSize` matches what the actual
/// slideshow will render at runtime.
private struct TourBottomPanelSizingView: View {
	let page: TourPage
	let buttonTitle: LocalizedStringKey
	let buttonTableName: String?
	let buttonBundle: Bundle?

	var body: some View {
		VStack(spacing: 0) {
			Spacer(minLength: 12)

			Text(page.title, tableName: page.tableName, bundle: page.resolvedStringsBundle)
				.font(.system(size: 28, weight: .bold))
				.multilineTextAlignment(.center)
				.foregroundStyle(.white)
				.fixedSize(horizontal: false, vertical: true)

			Text(page.description, tableName: page.tableName, bundle: page.resolvedStringsBundle)
				.font(.body)
				.multilineTextAlignment(.center)
				.foregroundStyle(Color.white.opacity(0.70))
				.fixedSize(horizontal: false, vertical: true)
				.padding(.top, 6)

			Spacer(minLength: 12)

			Text(buttonTitle, tableName: buttonTableName, bundle: buttonBundle)
				.font(.system(size: 15, weight: .semibold))
				.frame(width: 220, height: 42)
		}
		.padding(.horizontal, 32)
		.padding(.bottom, 24)
	}
}

#endif

public struct PageIndicator: View {
	let totalPages: Int
	let currentIndex: Int

	public init(totalPages: Int, currentIndex: Int) {
		self.totalPages = totalPages
		self.currentIndex = currentIndex
	}

	public var body: some View {
		HStack(spacing: 7) {
			ForEach(0..<totalPages, id: \.self) { index in
				Capsule(style: .continuous)
					.fill(index == currentIndex ? Color.white.opacity(0.95) : Color.white.opacity(0.32))
					.frame(width: index == currentIndex ? 24 : 8, height: 8)
			}
		}
		.accessibilityElement(children: .ignore)
		.accessibilityLabel("Page \(currentIndex + 1) of \(max(totalPages, 1))")
	}
}
