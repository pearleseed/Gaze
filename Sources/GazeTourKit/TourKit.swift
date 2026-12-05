import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct TourPage: Identifiable, Hashable, @unchecked Sendable {
	public let id: UUID
	public let imageName: String
	public let imageBundle: Bundle?
	public let title: LocalizedStringKey
	public let description: LocalizedStringKey
	/// Optional `.strings` / `.xcstrings` table name used to look up `title` and
	/// `description`. When `nil`, the default `Localizable` table is used.
	public let tableName: String?
	/// Bundle used to look up localized strings for `title` and `description`.
	/// When `nil`, falls back to `imageBundle`, which is typically the caller's
	/// module bundle (e.g. `.module`).
	public let stringsBundle: Bundle?

	public init(
		id: UUID = UUID(),
		imageName: String,
		imageBundle: Bundle? = nil,
		title: LocalizedStringKey,
		description: LocalizedStringKey,
		tableName: String? = nil,
		stringsBundle: Bundle? = nil
	) {
		self.id = id
		self.imageName = imageName
		self.imageBundle = imageBundle
		self.title = title
		self.description = description
		self.tableName = tableName
		self.stringsBundle = stringsBundle
	}

	/// Bundle used for localized string lookup. Prefers `stringsBundle`, then
	/// `imageBundle`, else `nil` (SwiftUI default).
	var resolvedStringsBundle: Bundle? {
		stringsBundle ?? imageBundle
	}

	public static func == (lhs: TourPage, rhs: TourPage) -> Bool {
		lhs.id == rhs.id
	}

	public func hash(into hasher: inout Hasher) {
		hasher.combine(id)
	}
}

public struct TourSlideshowView: View {
	let pages: [TourPage]
	/// Fixed content width of the slideshow card. The image region's height
	/// is `width / imageAspectRatio` and is locked once at init time, so
	/// every slide renders its artwork at exactly the same absolute size.
	let width: CGFloat
	let continueButtonTitle: LocalizedStringKey
	let finishButtonTitle: LocalizedStringKey
	let buttonTableName: String?
	let buttonBundle: Bundle?
	let onFinish: (() -> Void)?
	let onClose: (() -> Void)?
	/// Optional live content for the active page, inside the existing media region.
	let pageMedia: ((Int) -> AnyView?)?
	let mediaHeight: CGFloat?
	let pageAccessory: ((Int) -> AnyView?)?
	let primaryEnabled: Bool
	let showsPrimaryButton: Bool
	/// An SF Symbol the primary label blurs into on hover, like the website's buttons.
	let primaryHoverSymbol: String?
	@State private var isPrimaryHovered = false
	let secondaryButtonTitle: LocalizedStringKey?
	let onSecondary: (() -> Void)?
	let footer: AnyView?
	let onBack: (() -> Void)?
	@Environment(\.dismiss) private var dismiss
	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var currentIndex: Int

	public init(
		pages: [TourPage],
		width: CGFloat = 660,
		initialPageIndex: Int = 0,
		continueButtonTitle: LocalizedStringKey = "Continue",
		finishButtonTitle: LocalizedStringKey = "Done",
		buttonTableName: String? = nil,
		buttonBundle: Bundle? = nil,
		onFinish: (() -> Void)? = nil,
		onClose: (() -> Void)? = nil,
		pageMedia: ((Int) -> AnyView?)? = nil,
		mediaHeight: CGFloat? = nil,
		pageAccessory: ((Int) -> AnyView?)? = nil,
		primaryEnabled: Bool = true,
		showsPrimaryButton: Bool = true,
		primaryHoverSymbol: String? = nil,
		secondaryButtonTitle: LocalizedStringKey? = nil,
		onSecondary: (() -> Void)? = nil,
		footer: AnyView? = nil,
		onBack: (() -> Void)? = nil
	) {
		self.pages = pages
		self.width = width
		self.continueButtonTitle = continueButtonTitle
		self.finishButtonTitle = finishButtonTitle
		self.buttonTableName = buttonTableName
		self.buttonBundle = buttonBundle
		self.onFinish = onFinish
		self.onClose = onClose
		self.pageMedia = pageMedia
		self.mediaHeight = mediaHeight
		self.pageAccessory = pageAccessory
		self.primaryEnabled = primaryEnabled
		self.showsPrimaryButton = showsPrimaryButton
		self.primaryHoverSymbol = primaryHoverSymbol
		self.secondaryButtonTitle = secondaryButtonTitle
		self.onSecondary = onSecondary
		self.footer = footer
		self.onBack = onBack
		_currentIndex = State(initialValue: Self.clamped(initialPageIndex, pageCount: pages.count))
	}

	/// Absolute pixel height of the image region, rounded to whole points
	/// so the artwork's edges never anti-alias against the card background.
	var imageHeight: CGFloat {
		if let mediaHeight { return mediaHeight }
		return (width / Self.imageAspectRatio).rounded()
	}

	public var body: some View {
		Group {
			if pages.isEmpty {
				emptyState
			} else {
				VStack(spacing: 0) {
					imageSection
					bottomPanel
				}
				// The page's picture fills the whole card; the text panel fades in over it.
				.background {
					ZStack {
						Color(white: 0.06)
						image(for: pages[currentIndex])
							.resizable()
							.scaledToFill()
							.id(currentIndex)
							.transition(.opacity)
					}
					.accessibilityHidden(true)
				}
				.clipped()
				.clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
				.overlay {
					RoundedRectangle(cornerRadius: 20, style: .continuous)
						.stroke(Color.white.opacity(0.10), lineWidth: 1)
				}
			}
		}
		.frame(width: width)
		// Purely visual animation: drives the slide cross-fade and the
		// page-indicator's active-dot slide. Layout size never changes
		// because the hosting window is locked to the tallest slide.
		.animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: currentIndex)
	}

	private var emptyState: some View {
		VStack(spacing: 12) {
			Image(systemName: "rectangle.stack")
				.font(.title)
				.foregroundStyle(.secondary)
			Text("No tour pages")
				.font(.headline)
				.foregroundStyle(.secondary)
		}
		.frame(maxWidth: .infinity, minHeight: 220)
	}

	// MARK: - Image section (top ~55%)

	/// Recommended tour artwork aspect ratio (width : height).
	///
	/// `imageHeight = width / imageAspectRatio` is locked at init time so
	/// the image is rendered at a stable absolute size on every slide.
	static let imageAspectRatio: CGFloat = 16.0 / 10.0

	private var imageSection: some View {
		// Only the active media cross-fades; navigation and page dots stay visible.
		ZStack(alignment: .top) {
			Group {
				if let media = pageMedia?(currentIndex) {
					// The page's image is the card's backdrop; live media draws over it.
					ZStack {
						media
							.environment(\.colorScheme, .dark)
							.padding(.horizontal, 48)
							.padding(.top, 36)
							.padding(.bottom, 40)
					}
				} else {
					Color.clear
				}
			}
			.frame(width: width, height: imageHeight)
			.clipped()
			.id(currentIndex)
			.transition(.opacity)

			// A caller's step counter takes the page dots' place, at the foot of the picture.
			if let footer {
				footer
					.padding(.bottom, 14)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
					.allowsHitTesting(false)
			} else if pages.count > 1 {
				PageIndicator(totalPages: pages.count, currentIndex: currentIndex)
					.padding(.bottom, 14)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
					.allowsHitTesting(false)
			}

			topControls
		}
		.frame(width: width, height: imageHeight)
	}

	// MARK: - Bottom panel (text + button)

	private var bottomPanel: some View {
		let currentPage = pages[currentIndex]

		return VStack(spacing: 0) {
			Spacer(minLength: 12)

			Text(currentPage.title, tableName: currentPage.tableName, bundle: currentPage.resolvedStringsBundle)
				.font(.system(size: 28, weight: .bold))
				.multilineTextAlignment(.center)
				.foregroundStyle(.white)
				.shadow(color: .black.opacity(0.35), radius: 8, y: 1)
				.fixedSize(horizontal: false, vertical: true)

			Text(currentPage.description, tableName: currentPage.tableName, bundle: currentPage.resolvedStringsBundle)
				.font(.body)
				.multilineTextAlignment(.center)
				.foregroundStyle(Color.white.opacity(0.78))
				.shadow(color: .black.opacity(0.35), radius: 6, y: 1)
				.fixedSize(horizontal: false, vertical: true)
				.padding(.top, 6)

			if let accessory = pageAccessory?(currentIndex) {
				accessory
					.padding(.top, 14)
			}

			Spacer(minLength: 12)

			if showsPrimaryButton {
				primaryActionButton
			} else {
				Color.clear.frame(height: 40)
			}

			if let secondaryButtonTitle, let onSecondary {
				Button(action: onSecondary) {
					Text(secondaryButtonTitle, tableName: buttonTableName, bundle: buttonBundle)
						.font(.system(size: 13, weight: .medium))
						.foregroundStyle(Color.white.opacity(0.72))
						.padding(6)
				}
				.buttonStyle(.plain)
				.padding(.top, 8)
			}

		}
		.padding(.horizontal, 32)
		.padding(.bottom, 24)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background {
			// The picture runs behind the text, only a little darker: a plain fade from
			// nothing, no blur and no edge, so it reads as one image.
			LinearGradient(
				stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.4), location: 1)],
				startPoint: .top, endPoint: .bottom
			)
			.padding(.top, -90)
			.allowsHitTesting(false)
		}
		// Per-slide identity so title, description, and button cross-fade
		// as one unit alongside the image above.
		.id(currentIndex)
		.transition(.opacity)
	}

	// MARK: - Top controls (back / close overlaying the image)

	private var topControls: some View {
		HStack(spacing: 12) {
			iconButton(systemName: "chevron.left", action: backAction)
				.opacity(onBack != nil || currentIndex > 0 ? 1 : 0)
				.disabled(onBack == nil && currentIndex == 0)
				.accessibilityHidden(onBack == nil && currentIndex == 0)
				.accessibilityLabel("Back")

			Spacer()

			iconButton(systemName: "xmark", action: performClose)
				.accessibilityLabel("Close tour")
				.accessibilityIdentifier("tour-close")
				.help("Close tour")
				.keyboardShortcut(.cancelAction)

			if isLastPage && pages.count > 1 {
				finishCircleButton
			}
		}
		.padding(.horizontal, 16)
		.padding(.top, 14)
	}

	/// Circular blue completion control on the final page. Calls `advance()`,
	/// so it runs exactly the same onFinish fallback chain as the bottom
	/// final action. Escape remains assigned to the separate Close button.
	private var finishCircleButton: some View {
		Button(action: advance) {
			Image(systemName: "checkmark")
				.font(.system(size: 14, weight: .medium))
				.foregroundStyle(.white)
				.frame(width: 24, height: 24)
		}
		.buttonStyle(.glassProminent)
		.buttonBorderShape(.circle)
		.controlSize(.regular)
		.tint(.blue)
		.accessibilityLabel(Text(finishButtonTitle, tableName: buttonTableName, bundle: buttonBundle))
		.accessibilityIdentifier("tour-finish")
		.help(Text(finishButtonTitle, tableName: buttonTableName, bundle: buttonBundle))
	}

	private func performClose() {
		if let onClose {
			onClose()
		} else {
			dismiss()
		}
	}

	// MARK: - Primary CTA

	/// The website's glass button, drawn here: a solid blue capsule, a thin light rim
	/// brighter at the top-left, and a soft top highlight. System glass tints don't render
	/// in this borderless window, and came out grey.
	private var primaryActionButton: some View {
		Button(action: advance) {
			ZStack {
				let morphed = isPrimaryHovered && primaryHoverSymbol != nil && !reduceMotion
				Text(
					isLastPage ? finishButtonTitle : continueButtonTitle,
					tableName: buttonTableName,
					bundle: buttonBundle
				)
				.font(.system(size: 15, weight: .semibold))
				.opacity(morphed ? 0 : 1)
				.blur(radius: morphed ? 8 : 0)
				if let primaryHoverSymbol {
					Image(systemName: primaryHoverSymbol)
						.font(.system(size: 17, weight: .semibold))
						.opacity(morphed ? 1 : 0)
						.blur(radius: morphed ? 0 : 8)
						.accessibilityHidden(true)
				}
			}
			.frame(width: 176, height: 28)
			.animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.34), value: isPrimaryHovered)
		}
		.onHover { isPrimaryHovered = $0 }
		// The system's blue Liquid Glass button. It rendered grey only while the host
		// window could not become key; the setup and tour windows can now.
		.buttonStyle(.glassProminent)
		.tint(.blue)
		.buttonBorderShape(.capsule)
		.controlSize(.large)
		.keyboardShortcut(.defaultAction)
		.disabled(!primaryEnabled)
	}

	private func backAction() {
		if currentIndex == 0 {
			onBack?()
		} else {
			goBack()
		}
	}

	// MARK: - Icon controls

	private func iconButton(systemName: String, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Image(systemName: systemName)
				.font(.system(size: 14, weight: .medium))
				.foregroundStyle(.white)
				.frame(width: 24, height: 24)
		}
		.buttonStyle(.glass(.clear))
		.buttonBorderShape(.circle)
		.controlSize(.regular)
	}

	var isLastPage: Bool {
		currentIndex == pages.count - 1
	}

	static func clamped(_ index: Int, pageCount: Int) -> Int {
		guard pageCount > 0 else { return 0 }
		return max(0, min(index, pageCount - 1))
	}

	func advance() {
		if isLastPage {
			if let onFinish {
				onFinish()
			} else if let onClose {
				onClose()
			} else {
				dismiss()
			}
		} else {
			currentIndex += 1
		}
	}

	func goBack() {
		let newIndex = max(0, currentIndex - 1)
		guard newIndex != currentIndex else { return }
		currentIndex = newIndex
	}

	private func image(for page: TourPage) -> Image {
		if let bundle = page.imageBundle,
			let image = platformImage(named: page.imageName, in: bundle)
		{
			#if canImport(AppKit)
			return Image(nsImage: image)
			#elseif canImport(UIKit)
			return Image(uiImage: image)
			#else
			return Image(page.imageName, bundle: page.imageBundle)
			#endif
		}

		return Image(page.imageName, bundle: page.imageBundle)
	}

	#if canImport(AppKit)
	private func platformImage(named name: String, in bundle: Bundle) -> NSImage? {
		if let direct = bundle.image(forResource: name) {
			return direct
		}

		let nsName = NSImage.Name((name as NSString).deletingPathExtension)
		if let catalogImage = bundle.image(forResource: nsName) {
			return catalogImage
		}

		return loadImageFromResourceFile(named: name, in: bundle)
	}
	#elseif canImport(UIKit)
	private func platformImage(named name: String, in bundle: Bundle) -> UIImage? {
		if let direct = UIImage(named: name, in: bundle, compatibleWith: nil) {
			return direct
		}

		return loadImageFromResourceFile(named: name, in: bundle)
	}
	#endif

	#if canImport(AppKit)
	private func loadImageFromResourceFile(named name: String, in bundle: Bundle) -> NSImage? {
		TourImageCache.image(named: name, in: bundle)
	}
	#elseif canImport(UIKit)
	private func loadImageFromResourceFile(named name: String, in bundle: Bundle) -> UIImage? {
		guard let resourceURL = TourResourceLookup.url(named: name, in: bundle),
			let data = try? Data(contentsOf: resourceURL)
		else {
			return nil
		}
		return UIImage(data: data)
	}
	#endif
}
