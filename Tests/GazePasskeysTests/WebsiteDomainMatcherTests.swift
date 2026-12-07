import Testing

@testable import GazePasskeys

struct WebsiteDomainMatcherTests {
	@Test func relatedDomainMatchesSubdomainsAndMultiLabelSuffixes() {
		#expect(WebsiteDomainMatcher.registrableDomain(for: "login.example.com") == "example.com")
		#expect(WebsiteDomainMatcher.registrableDomain(for: "auth.bank.co.uk") == "bank.co.uk")
		#expect(WebsiteDomainMatcher.registrableDomain(for: "sso.portal.com.vn") == "portal.com.vn")
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain("login.example.com", "example.com"))
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain("a.bank.co.uk", "b.bank.co.uk"))
		#expect(!WebsiteDomainMatcher.isSameRegistrableDomain("example.com", "other.com"))

		for suffix in [
			"co.uk", "org.uk", "gov.uk", "ac.uk",
			"com.vn", "net.vn", "org.vn", "edu.vn", "gov.vn",
			"com.au", "net.au", "org.au",
			"co.jp", "ne.jp", "or.jp",
			"com.sg", "com.br", "com.cn", "com.tw", "com.hk",
			"co.kr", "co.in", "co.nz", "co.za",
			"com.mx", "com.tr", "co.id", "com.my", "com.ph", "co.th",
		] {
			#expect(WebsiteDomainMatcher.registrableDomain(for: "sub.tenant.\(suffix)") == "tenant.\(suffix)")
			#expect(WebsiteDomainMatcher.registrableDomain(for: suffix) == nil)
			#expect(!WebsiteDomainMatcher.isSameRegistrableDomain("a.\(suffix)", "b.\(suffix)"))
		}
	}

	@Test func sharedHostingTenantsNeverMatchAsRelatedDomains() {
		for (a, b) in [
			("alice.github.io", "bob.github.io"),
			("app1.vercel.app", "app2.vercel.app"),
			("site1.pages.dev", "site2.pages.dev"),
			("one.netlify.app", "two.netlify.app"),
			("shop.herokuapp.com", "admin.herokuapp.com"),
			("a.firebaseapp.com", "b.firebaseapp.com"),
			("a.appspot.com", "b.appspot.com"),
			("a.web.app", "b.web.app"),
			("a.azurewebsites.net", "b.azurewebsites.net"),
			("a.cloudfront.net", "b.cloudfront.net"),
		] {
			#expect(!WebsiteDomainMatcher.isSameRegistrableDomain(a, b))
			#expect(WebsiteDomainMatcher.isSameRegistrableDomain(a, a))
			#expect(WebsiteDomainMatcher.isSameRegistrableDomain("sub.\(a)", a))
		}

		for sharedSuffix in [
			"github.io", "pages.dev", "vercel.app", "netlify.app", "herokuapp.com",
			"appspot.com", "firebaseapp.com", "web.app", "azurewebsites.net", "cloudfront.net",
		] {
			#expect(WebsiteDomainMatcher.registrableDomain(for: sharedSuffix) == nil)
			#expect(!WebsiteDomainMatcher.isSameRegistrableDomain("alice.\(sharedSuffix)", sharedSuffix))
		}
	}

	@Test func normalizesHostsConsistentlyAndRejectsInvalidInputs() {
		#expect(WebsiteDomainMatcher.registrableDomain(for: "LOGIN.example.com") == "example.com")
		#expect(WebsiteDomainMatcher.registrableDomain(for: "  Auth.Bank.Co.UK  ") == "bank.co.uk")
		#expect(WebsiteDomainMatcher.registrableDomain(for: "https://login.example.com:443/path") == "example.com")
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain("LOGIN.example.com", "api.example.com"))

		for invalid in [
			"",
			"   ",
			"local",
			"127.0.0.1",
			"http://example.com",
			"https://example.com:8443",
			"https://user@example.com",
			"example.com.",
			"https://example.com\\other.com",
		] {
			#expect(WebsiteDomainMatcher.registrableDomain(for: invalid) == nil)
			#expect(!WebsiteDomainMatcher.isSameRegistrableDomain(invalid, invalid))
			#expect(!WebsiteDomainMatcher.isSameRegistrableDomain(invalid, "example.com"))
		}
	}

	@Test func precomputedTargetDomainMatchesIsSameRegistrableDomain() {
		let target = WebsiteDomainMatcher.registrableDomain(for: "login.example.co.uk")
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain(host: "app.example.co.uk", targetDomain: target) == true)
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain(host: "evil.example.org", targetDomain: target) == false)
		#expect(
			WebsiteDomainMatcher.isSameRegistrableDomain(
				host: "tenant1.github.io",
				targetDomain: WebsiteDomainMatcher.registrableDomain(for: "tenant2.github.io")
			) == false
		)
		#expect(WebsiteDomainMatcher.isSameRegistrableDomain(host: "app.example.co.uk", targetDomain: nil) == false)
	}
}
