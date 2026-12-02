import AppKit
import Foundation

/// Process-wide cache of bundled `NSImage` assets so repeated SwiftUI view evaluations
/// and `TimelineView` redraws do not repeatedly decode PNGs or probe missing bundle paths.
@MainActor
package enum BundleImageCache {
	private struct ResourceKey: Hashable {
		let bundlePath: String
		let name: String
		let ext: String
		let subdirectory: String?
	}

	private static let urlCache: NSCache<NSURL, NSImage> = {
		let cache = NSCache<NSURL, NSImage>()
		cache.countLimit = 64
		return cache
	}()

	/// Maps `(bundle, resource, extension, subdirectory)` to its resolved URL, caching `nil`
	/// misses so missing optional art (e.g. `Credits/` portraits) does not re-stat the bundle.
	private static var resolvedURLs: [ResourceKey: URL?] = [:]

	package static func image(at url: URL) -> NSImage? {
		let key = url as NSURL
		if let cached = urlCache.object(forKey: key) {
			return cached
		}
		guard let image = NSImage(contentsOf: url) else {
			return nil
		}
		urlCache.setObject(image, forKey: key)
		return image
	}

	package static func image(
		forResource name: String,
		withExtension ext: String,
		subdirectory: String?,
		in bundle: Bundle = .main
	) -> NSImage? {
		let key = ResourceKey(
			bundlePath: bundle.bundleURL.path,
			name: name,
			ext: ext,
			subdirectory: subdirectory
		)
		let url: URL?
		if let cached = resolvedURLs[key] {
			url = cached
		} else {
			let resolved = bundle.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
			resolvedURLs.updateValue(resolved, forKey: key)
			url = resolved
		}
		guard let url else { return nil }
		return image(at: url)
	}

	package static func clearForTesting() {
		urlCache.removeAllObjects()
		resolvedURLs.removeAll()
	}
}
