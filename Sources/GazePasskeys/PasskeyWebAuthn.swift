import CryptoKit
import Foundation

// WebAuthn Level 3 authenticator data, restricted to device-bound ES256 credentials.
enum PasskeyWebAuthn {
	enum Failure: Error, Equatable {
		case invalidRelyingParty, invalidCredentialID, invalidPublicKey, invalidClientHash
	}

	private static let userPresentAndVerified: UInt8 = 0x01 | 0x04
	private static let attestedCredentialData: UInt8 = 0x40

	static func assertionData(relyingParty: String) throws -> Data {
		try authenticatorData(relyingParty: relyingParty, flags: userPresentAndVerified)
	}

	static func signatureInput(authenticatorData: Data, clientDataHash: Data) throws -> Data {
		guard clientDataHash.count == 32 else { throw Failure.invalidClientHash }
		return authenticatorData + clientDataHash
	}

	static func attestation(relyingParty: String, credentialID: Data, publicKey: Data) throws -> Data {
		guard credentialID.count == 32 else { throw Failure.invalidCredentialID }
		guard publicKey.count == 65, publicKey.first == 0x04,
			(try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
		else { throw Failure.invalidPublicKey }
		var authData = try authenticatorData(
			relyingParty: relyingParty,
			flags: userPresentAndVerified | attestedCredentialData)
		// None attestation uses an all-zero AAGUID. This provider always mints 32-byte IDs.
		authData.append(Data(repeating: 0, count: 16))
		authData.append(contentsOf: [0, UInt8(credentialID.count)])
		authData.append(credentialID)
		// COSE_Key {1: EC2, 3: ES256, -1: P-256, -2: x, -3: y} in CTAP canonical order.
		authData.append(contentsOf: [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 32])
		authData.append(contentsOf: publicKey.dropFirst().prefix(32))
		authData.append(contentsOf: [0x22, 0x58, 32])
		authData.append(contentsOf: publicKey.suffix(32))

		var object = Data([0xa3, 0x63])
		object.append(contentsOf: "fmt".utf8)
		object.append(0x64)
		object.append(contentsOf: "none".utf8)
		object.append(0x67)
		object.append(contentsOf: "attStmt".utf8)
		object.append(contentsOf: [0xa0, 0x68])
		object.append(contentsOf: "authData".utf8)
		// The fixed authenticator data above is 164 bytes, encoded as a CBOR byte string.
		object.append(contentsOf: [0x58, UInt8(authData.count)])
		object.append(authData)
		return object
	}

	static func isValidRelyingParty(_ value: String) -> Bool {
		guard !value.isEmpty, value.utf8.count <= 253 else { return false }
		return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
			!label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
				&& label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
		}
	}

	private static func authenticatorData(relyingParty: String, flags: UInt8) throws -> Data {
		guard isValidRelyingParty(relyingParty) else { throw Failure.invalidRelyingParty }
		var data = Data(SHA256.hash(data: Data(relyingParty.utf8)))
		// BE/BS stay clear. WebAuthn permits a zero signCount for authenticators without a counter.
		data.append(contentsOf: [flags, 0, 0, 0, 0])
		return data
	}
}
