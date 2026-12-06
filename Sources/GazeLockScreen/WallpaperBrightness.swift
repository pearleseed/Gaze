import AppKit
import CoreImage
import ImageIO
import Synchronization

/// How light the wallpaper is directly behind the notch.
///
/// The panel sits against whatever the wallpaper happens to be. On a dark picture the
/// black body reads as the notch continuing; on a light one it becomes an obvious slab.
/// Sampling lets the material adapt instead of picking one and being wrong half the time.
package enum WallpaperBrightness {

	package struct CacheKey: Hashable, Sendable {
		package let url: String
		package let modificationTime: Date?
		package let screenWidth: Int
		package let notchWidth: Int

		package init(url: URL, modificationTime: Date?, screenWidth: CGFloat, notchWidth: CGFloat) {
			self.url = url.path
			self.modificationTime = modificationTime
			self.screenWidth = Int(screenWidth.rounded())
			self.notchWidth = Int(notchWidth.rounded())
		}
	}

	private static let maxCacheEntries = 4
	private static let sharedCIContext = CIContext(options: [
		.useSoftwareRenderer: false,
		.cacheIntermediates: false,
	])
	private static let cache = Mutex<[(key: CacheKey, luminance: Double)]>([])

	/// The top-centre of the desktop picture — the strip the notch actually sits over.
	///
	/// Style previews are unreadable against an invented gradient: all three look like
	/// grey blobs, and the whole point of the choice is how each one behaves over *your*
	/// wallpaper. Cropping the real one to the region the panel covers makes the
	/// comparison honest.
	package static func notchStripThumbnail(width: CGFloat = 220, height: CGFloat = 130) -> NSImage? {
		guard
			let screen = NSScreen.main,
			let url = NSWorkspace.shared.desktopImageURL(for: screen),
			let source = NSImage(contentsOf: url)
		else { return nil }

		let size = source.size
		guard size.width > 0, size.height > 0 else { return nil }

		// A wide strip across the top, matching the panel's own proportions.
		let cropHeight = size.height * 0.34
		let cropWidth = min(size.width, cropHeight * (width / height))
		let crop = CGRect(
			x: (size.width - cropWidth) / 2,
			y: size.height - cropHeight,
			width: cropWidth,
			height: cropHeight)

		let thumbnail = NSImage(size: CGSize(width: width, height: height))
		thumbnail.lockFocus()
		source.draw(
			in: CGRect(x: 0, y: 0, width: width, height: height),
			from: crop,
			operation: .copy,
			fraction: 1)
		thumbnail.unlockFocus()
		return thumbnail
	}

	package static func cachedLuminance(for url: URL, screenWidth: CGFloat, notchWidth: CGFloat) -> Double? {
		guard screenWidth > 0, notchWidth > 0, let mtime = modificationTime(for: url) else { return nil }
		let key = CacheKey(url: url, modificationTime: mtime, screenWidth: screenWidth, notchWidth: notchWidth)
		return cache.withLock { entries in
			guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
			let entry = entries.remove(at: index)
			entries.append(entry)
			return entry.luminance
		}
	}

	package static func luminance(of url: URL, screenWidth: CGFloat, notchWidth: CGFloat) -> Double? {
		guard screenWidth.isFinite, notchWidth.isFinite, screenWidth > 0, notchWidth > 0 else { return nil }
		let mtime = modificationTime(for: url)
		let key = mtime.map {
			CacheKey(url: url, modificationTime: $0, screenWidth: screenWidth, notchWidth: notchWidth)
		}
		if let key {
			let hit = cache.withLock { entries -> Double? in
				guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
				let entry = entries.remove(at: index)
				entries.append(entry)
				return entry.luminance
			}
			if let hit { return hit }
		}

		guard let cgImage = loadThumbnail(at: url) else { return nil }
		let image = CIImage(cgImage: cgImage)
		let extent = image.extent
		guard extent.width > 0, extent.height > 0 else { return nil }

		// Top-centre strip, proportional to the notch's share of the screen.
		let notchFraction = notchWidth / screenWidth
		let sampleWidth = min(extent.width, max(1, extent.width * notchFraction * 1.6))
		let sampleHeight = max(1, extent.height * 0.10)

		let region = CGRect(
			x: extent.midX - sampleWidth / 2,
			y: extent.maxY - sampleHeight,
			width: sampleWidth,
			height: sampleHeight)

		guard
			let average = CIFilter(
				name: "CIAreaAverage",
				parameters: [
					kCIInputImageKey: image,
					kCIInputExtentKey: CIVector(cgRect: region),
				])?.outputImage
		else { return nil }

		var pixel = [UInt8](repeating: 0, count: 4)
		sharedCIContext.render(
			average,
			toBitmap: &pixel,
			rowBytes: 4,
			bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
			format: .RGBA8,
			colorSpace: CGColorSpaceCreateDeviceRGB())

		// Rec. 709 luma — perceptual weighting, so yellow reads as light and blue as dark
		// the way an eye would judge it.
		let r = Double(pixel[0]) / 255
		let g = Double(pixel[1]) / 255
		let b = Double(pixel[2]) / 255
		let value = 0.2126 * r + 0.7152 * g + 0.0722 * b

		if let key {
			cache.withLock { entries in
				if let existing = entries.firstIndex(where: { $0.key == key }) {
					entries.remove(at: existing)
				}
				entries.append((key: key, luminance: value))
				while entries.count > maxCacheEntries {
					entries.removeFirst()
				}
			}
		}
		return value
	}

	/// Average luminance, 0 (black) to 1 (white), of the wallpaper region under the notch.
	///
	/// Only the strip the panel actually covers is sampled — a photo can be dark overall
	/// and bright exactly where the panel lands, and the average of the whole image would
	/// hide that.
	package static func underNotch(on screen: NSScreen) -> Double? {
		guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
		let notchWidth = NotchMetrics.width(on: screen) ?? 180
		return luminance(of: url, screenWidth: screen.frame.width, notchWidth: notchWidth)
	}

	/// True when the wallpaper behind the notch is light enough that a plain black panel
	/// would read as a slab rather than as part of the hardware.
	package static func isLight(on screen: NSScreen) -> Bool {
		guard let luminance = underNotch(on: screen) else { return false }
		return luminance > 0.5
	}

	package static func clearCacheForTesting() {
		cache.withLock { $0.removeAll() }
	}

	package static var cacheCountForTesting: Int {
		cache.withLock { $0.count }
	}

	private static func modificationTime(for url: URL) -> Date? {
		(try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
	}

	private static func loadThumbnail(at url: URL) -> CGImage? {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		let options: [CFString: Any] = [
			kCGImageSourceThumbnailMaxPixelSize: 512,
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
		]
		return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
			?? CGImageSourceCreateImageAtIndex(source, 0, nil)
	}
}
