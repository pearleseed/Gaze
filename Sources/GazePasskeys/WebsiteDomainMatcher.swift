import Foundation

package enum WebsiteDomainMatcher {
	private static let multiLabelPublicSuffixes: Set<String> = [
		"co.uk", "org.uk", "gov.uk", "ac.uk",
		"com.vn", "net.vn", "org.vn", "edu.vn", "gov.vn",
		"com.au", "net.au", "org.au",
		"co.jp", "ne.jp", "or.jp",
		"com.sg", "com.br", "com.cn", "com.tw", "com.hk",
		"co.kr", "co.in", "co.nz", "co.za",
		"com.mx", "com.tr", "co.id", "com.my", "com.ph", "co.th",
	]

	private static let sharedPlatformSuffixes: Set<String> = [
		"github.io",
		"pages.dev",
		"vercel.app",
		"netlify.app",
		"herokuapp.com",
		"appspot.com",
		"firebaseapp.com",
		"web.app",
		"azurewebsites.net",
		"cloudfront.net",
	]

	/// Returns the registrable domain (eTLD+1) for a valid HTTPS DNS host.
	/// Shared hosting suffixes treat each tenant subdomain (`<tenant>.<suffix>`)
	/// as its own registrable domain so unrelated tenants never match.
	package static func registrableDomain(for host: String) -> String? {
		guard let normalized = WebsitePasswordSite.host(fromInput: host) else {
			return nil
		}
		let labels = normalized.split(separator: ".")
		guard labels.count >= 2 else {
			return nil
		}
		let twoLabelSuffix = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
		if multiLabelPublicSuffixes.contains(twoLabelSuffix) || sharedPlatformSuffixes.contains(twoLabelSuffix) {
			guard labels.count >= 3 else {
				return nil
			}
			return labels.suffix(3).joined(separator: ".")
		}
		return twoLabelSuffix
	}

	package static func isSameRegistrableDomain(_ lhs: String, _ rhs: String) -> Bool {
		isSameRegistrableDomain(host: lhs, targetDomain: registrableDomain(for: rhs))
	}

	package static func isSameRegistrableDomain(host: String, targetDomain: String?) -> Bool {
		guard let targetDomain, let hostDomain = registrableDomain(for: host) else {
			return false
		}
		return hostDomain == targetDomain
	}
}
