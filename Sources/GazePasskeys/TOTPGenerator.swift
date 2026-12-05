import CryptoKit
import Foundation

package enum TOTPAlgorithm: String, Codable, Equatable, Sendable {
	case sha1
	case sha256
	case sha512
}

package struct TOTPCode: Equatable, Sendable {
	package let code: String
	package let secondsRemaining: Int
	package let period: Int
}

package enum TOTPError: LocalizedError, Equatable {
	case invalidSecret
	case unsupportedAlgorithm
	case invalidDigits
	case invalidPeriod

	package var errorDescription: String? {
		switch self {
		case .invalidSecret:
			"Enter a valid Base32 TOTP secret or otpauth:// URI."
		case .unsupportedAlgorithm:
			"Only SHA-1, SHA-256, and SHA-512 TOTP algorithms are supported."
		case .invalidDigits:
			"TOTP code length must be 6 or 8 digits."
		case .invalidPeriod:
			"TOTP period must be between 15 and 120 seconds."
		}
	}
}

package struct TOTPConfiguration: Codable, Equatable, Sendable {
	private static let minimumSecretBytes = 10
	private static let allowedDigits: Set<Int> = [6, 8]
	private static let allowedPeriodRange = 15...120

	package let algorithm: TOTPAlgorithm
	package let digits: Int
	package let period: Int
	private let secret: Data

	private enum CodingKeys: String, CodingKey {
		case algorithm
		case digits
		case period
		case secret
	}

	package init(
		secret: Data,
		algorithm: TOTPAlgorithm = .sha1,
		digits: Int = 6,
		period: Int = 30
	) throws {
		guard secret.count >= Self.minimumSecretBytes else {
			throw TOTPError.invalidSecret
		}
		guard Self.allowedDigits.contains(digits) else {
			throw TOTPError.invalidDigits
		}
		guard Self.allowedPeriodRange.contains(period) else {
			throw TOTPError.invalidPeriod
		}
		self.secret = secret
		self.algorithm = algorithm
		self.digits = digits
		self.period = period
	}

	package init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		let secret = try container.decode(Data.self, forKey: .secret)
		let algorithm = try container.decode(TOTPAlgorithm.self, forKey: .algorithm)
		let digits = try container.decode(Int.self, forKey: .digits)
		let period = try container.decode(Int.self, forKey: .period)
		try self.init(secret: secret, algorithm: algorithm, digits: digits, period: period)
	}

	package static func parse(_ input: String) throws -> Self {
		let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else {
			throw TOTPError.invalidSecret
		}
		if trimmed.lowercased().hasPrefix("otpauth://") {
			return try parseURI(trimmed)
		}
		let secret = try decodeBase32(trimmed)
		return try Self(secret: secret)
	}

	package func code(at date: Date = Date()) -> TOTPCode {
		let unixSeconds = Int64(floor(date.timeIntervalSince1970))
		let period64 = Int64(period)
		let remainder = ((unixSeconds % period64) + period64) % period64
		let counter = UInt64(bitPattern: (unixSeconds - remainder) / period64)
		let secondsRemaining = period - Int(remainder)

		var bigEndianCounter = counter.bigEndian
		let counterData = withUnsafeBytes(of: &bigEndianCounter) { Data($0) }
		let digest = hmacBytes(for: counterData)
		let offset = Int(digest[digest.count - 1] & 0x0F)
		let truncated =
			(UInt32(digest[offset] & 0x7F) << 24)
			| (UInt32(digest[offset + 1]) << 16)
			| (UInt32(digest[offset + 2]) << 8)
			| UInt32(digest[offset + 3])

		let modulus: UInt32 = digits == 8 ? 100_000_000 : 1_000_000
		let raw = String(truncated % modulus)
		let formatted = String(repeating: "0", count: max(0, digits - raw.count)) + raw
		return TOTPCode(code: formatted, secondsRemaining: secondsRemaining, period: period)
	}

	private func hmacBytes(for message: Data) -> [UInt8] {
		let key = SymmetricKey(data: secret)
		switch algorithm {
		case .sha1:
			return Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
		case .sha256:
			return Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
		case .sha512:
			return Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
		}
	}

	private static func parseURI(_ rawURI: String) throws -> Self {
		guard let components = URLComponents(string: rawURI),
			components.scheme?.lowercased() == "otpauth",
			components.host?.lowercased() == "totp",
			let queryItems = components.queryItems
		else {
			throw TOTPError.invalidSecret
		}

		var rawSecret: String?
		var algorithm: TOTPAlgorithm = .sha1
		var digits = 6
		var period = 30

		for item in queryItems {
			switch item.name.lowercased() {
			case "secret":
				rawSecret = item.value
			case "algorithm":
				guard let value = item.value?.lowercased(),
					let parsed = TOTPAlgorithm(rawValue: value)
				else {
					throw TOTPError.unsupportedAlgorithm
				}
				algorithm = parsed
			case "digits":
				guard let value = item.value,
					let parsed = Int(value),
					allowedDigits.contains(parsed)
				else {
					throw TOTPError.invalidDigits
				}
				digits = parsed
			case "period":
				guard let value = item.value,
					let parsed = Int(value),
					allowedPeriodRange.contains(parsed)
				else {
					throw TOTPError.invalidPeriod
				}
				period = parsed
			default:
				break
			}
		}

		guard let rawSecret else {
			throw TOTPError.invalidSecret
		}
		let secret = try decodeBase32(rawSecret)
		return try Self(secret: secret, algorithm: algorithm, digits: digits, period: period)
	}

	private static func decodeBase32(_ input: String) throws -> Data {
		let stripped = input.filter { !$0.isWhitespace && $0 != "-" }
		guard !stripped.isEmpty else {
			throw TOTPError.invalidSecret
		}

		let dataPart: Substring
		if let padStart = stripped.firstIndex(of: "=") {
			let padding = stripped[padStart...]
			guard padding.allSatisfy({ $0 == "=" }) else {
				throw TOTPError.invalidSecret
			}
			dataPart = stripped[..<padStart]
			let expectedPadding: Int? =
				switch dataPart.count % 8 {
				case 2: 6
				case 4: 4
				case 5: 3
				case 7: 1
				default: nil
				}
			guard padding.count == expectedPadding else {
				throw TOTPError.invalidSecret
			}
		} else {
			dataPart = stripped[...]
			let mod = dataPart.count % 8
			guard mod == 0 || mod == 2 || mod == 4 || mod == 5 || mod == 7 else {
				throw TOTPError.invalidSecret
			}
		}

		var buffer: UInt32 = 0
		var bitsLeft = 0
		var output = Data()
		output.reserveCapacity((dataPart.count * 5) / 8)

		for scalar in dataPart.uppercased().unicodeScalars {
			let symbol: UInt32
			switch scalar.value {
			case 65...90:  // 'A'...'Z'
				symbol = scalar.value - 65
			case 50...55:  // '2'...'7'
				symbol = scalar.value - 50 + 26
			default:
				throw TOTPError.invalidSecret
			}

			buffer = (buffer << 5) | symbol
			bitsLeft += 5
			if bitsLeft >= 8 {
				bitsLeft -= 8
				output.append(UInt8((buffer >> bitsLeft) & 0xFF))
			}
		}

		guard output.count >= minimumSecretBytes else {
			throw TOTPError.invalidSecret
		}
		return output
	}
}
