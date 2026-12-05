import Foundation
import Testing

@testable import GazePasskeys

struct TOTPGeneratorTests {
	private static let rfcSha1Base32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
	private static let rfcSha256Base32 = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA===="
	private static let rfcSha512Base32 =
		"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA="

	@Test func rfc6238AppendixBVectors() throws {
		let sha1 = try TOTPConfiguration.parse(
			"otpauth://totp/RFC6238:sha1?secret=\(Self.rfcSha1Base32)&algorithm=SHA1&digits=8&period=30")
		let sha1Six = try TOTPConfiguration.parse(Self.rfcSha1Base32)
		let sha256 = try TOTPConfiguration.parse(
			"otpauth://totp/RFC6238:sha256?secret=\(Self.rfcSha256Base32)&algorithm=SHA256&digits=8&period=30")
		let sha512 = try TOTPConfiguration.parse(
			"otpauth://totp/RFC6238:sha512?secret=\(Self.rfcSha512Base32)&algorithm=SHA512&digits=8&period=30")

		#expect(sha1Six.code(at: Date(timeIntervalSince1970: 59)).code == "287082")

		let vectors: [(TimeInterval, String, String, String)] = [
			(59, "94287082", "46119246", "90693936"),
			(1_111_111_109, "07081804", "68084774", "25091201"),
			(1_111_111_111, "14050471", "67062674", "99943326"),
			(1_234_567_890, "89005924", "91819424", "93441116"),
			(2_000_000_000, "69279037", "90698825", "38618901"),
			(20_000_000_000, "65353130", "77737706", "47863826"),
		]

		for (timestamp, expectedSHA1, expectedSHA256, expectedSHA512) in vectors {
			let date = Date(timeIntervalSince1970: timestamp)
			#expect(sha1.code(at: date).code == expectedSHA1)
			#expect(sha256.code(at: date).code == expectedSHA256)
			#expect(sha512.code(at: date).code == expectedSHA512)
		}
	}

	@Test func parsesOtpauthURIAndNormalizesBase32Secrets() throws {
		let uri = "otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&algorithm=SHA256&digits=6&period=30"
		let parsedURI = try TOTPConfiguration.parse(uri)
		let generated = parsedURI.code(at: Date(timeIntervalSince1970: 59))
		#expect(generated.code.count == 6)
		#expect(generated.period == 30)
		#expect(generated.secondsRemaining == 1)

		let canonical = try TOTPConfiguration.parse("JBSWY3DPEHPK3PXP")
		let normalized = try TOTPConfiguration.parse("  jbsw-y3dp ehpk\t3pxp  ")
		#expect(normalized == canonical)

		let padded = try TOTPConfiguration.parse(Self.rfcSha256Base32)
		let unpadded = try TOTPConfiguration.parse(Self.rfcSha256Base32.replacingOccurrences(of: "=", with: ""))
		#expect(padded == unpadded)
	}

	@Test func secondsRemainingBoundaries() throws {
		let config = try TOTPConfiguration.parse("JBSWY3DPEHPK3PXP")
		let at59 = config.code(at: Date(timeIntervalSince1970: 59))
		#expect(at59.secondsRemaining == 1)
		#expect(at59.period == 30)

		let at60 = config.code(at: Date(timeIntervalSince1970: 60))
		#expect(at60.secondsRemaining == 30)
		#expect(at60.period == 30)

		let at0 = config.code(at: Date(timeIntervalSince1970: 0))
		#expect(at0.secondsRemaining == 30)

		let sixtySecondConfig = try TOTPConfiguration.parse("otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP&period=60")
		#expect(sixtySecondConfig.code(at: Date(timeIntervalSince1970: 59)).secondsRemaining == 1)
		#expect(sixtySecondConfig.code(at: Date(timeIntervalSince1970: 60)).secondsRemaining == 60)
	}

	@Test func rejectsInvalidSecretsAlgorithmsDigitsAndPeriods() {
		for badSecret in [
			"",
			"   ",
			"MZXW6YTBOI======",  // 6 bytes (< 10 byte minimum)
			"JBSWY3DPEHPK3PX",  // invalid Base32 length (15 chars -> mod 8 == 7? Wait: 7 is valid mod 8, 9 bytes < 10!)
			"JBSWY3DPEHPK3PX1",  // '1' is not in Base32 alphabet
			"JBSWY3DP=EHPK3PX",  // '=' in middle
			"otpauth://hotp/Example?secret=JBSWY3DPEHPK3PXP",
			"otpauth://totp/Example?digits=6",
		] {
			#expect(throws: TOTPError.invalidSecret) {
				try TOTPConfiguration.parse(badSecret)
			}
		}

		#expect(throws: TOTPError.unsupportedAlgorithm) {
			try TOTPConfiguration.parse("otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP&algorithm=MD5")
		}
		#expect(throws: TOTPError.unsupportedAlgorithm) {
			try TOTPConfiguration.parse("otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP&algorithm=")
		}

		for badDigits in ["5", "7", "9", "six"] {
			#expect(throws: TOTPError.invalidDigits) {
				try TOTPConfiguration.parse("otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP&digits=\(badDigits)")
			}
		}

		for badPeriod in ["0", "14", "121", "thirty"] {
			#expect(throws: TOTPError.invalidPeriod) {
				try TOTPConfiguration.parse("otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP&period=\(badPeriod)")
			}
		}
	}

	@Test func codableRoundTripPreservesConfiguration() throws {
		let original = try TOTPConfiguration.parse(
			"otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&algorithm=SHA512&digits=8&period=45")
		let data = try JSONEncoder().encode(original)
		let decoded = try JSONDecoder().decode(TOTPConfiguration.self, from: data)
		#expect(decoded == original)
		#expect(
			decoded.code(at: Date(timeIntervalSince1970: 1_234_567_890))
				== original.code(at: Date(timeIntervalSince1970: 1_234_567_890)))
	}

	@Test func decodableRejectsCorruptedPeriodDigitsAndShortSecret() {
		let validSecretBase64 = Data(repeating: 0x42, count: 10).base64EncodedString()
		let shortSecretBase64 = Data(repeating: 0x42, count: 9).base64EncodedString()

		let zeroPeriodJSON = Data(#"{"algorithm":"sha1","digits":6,"period":0,"secret":"\#(validSecretBase64)"}"#.utf8)
		#expect(throws: TOTPError.invalidPeriod) {
			try JSONDecoder().decode(TOTPConfiguration.self, from: zeroPeriodJSON)
		}

		let oversizedPeriodJSON = Data(
			#"{"algorithm":"sha1","digits":6,"period":121,"secret":"\#(validSecretBase64)"}"#.utf8)
		#expect(throws: TOTPError.invalidPeriod) {
			try JSONDecoder().decode(TOTPConfiguration.self, from: oversizedPeriodJSON)
		}

		let invalidDigitsJSON = Data(
			#"{"algorithm":"sha1","digits":7,"period":30,"secret":"\#(validSecretBase64)"}"#.utf8)
		#expect(throws: TOTPError.invalidDigits) {
			try JSONDecoder().decode(TOTPConfiguration.self, from: invalidDigitsJSON)
		}

		let shortSecretJSON = Data(
			#"{"algorithm":"sha1","digits":6,"period":30,"secret":"\#(shortSecretBase64)"}"#.utf8)
		#expect(throws: TOTPError.invalidSecret) {
			try JSONDecoder().decode(TOTPConfiguration.self, from: shortSecretJSON)
		}
	}
}
