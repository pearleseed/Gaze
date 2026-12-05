import CryptoKit
import Foundation
import Testing

@testable import GazePasskeys

struct PasskeyWebAuthnTests {
	private let rp = "login.example.com"

	@Test func assertionContainsBoundRPAndVerificationFlags() throws {
		let data = try PasskeyWebAuthn.assertionData(relyingParty: rp)
		#expect(data.prefix(32) == Data(SHA256.hash(data: Data(rp.utf8))))
		#expect(Array(data.dropFirst(32)) == [0x05, 0, 0, 0, 0])
	}

	@Test func signatureInputBindsBothAuthenticatorDataAndClientHash() throws {
		let hash = Data(repeating: 0x51, count: 32)
		let assertion = try PasskeyWebAuthn.assertionData(relyingParty: rp)
		let input = try PasskeyWebAuthn.signatureInput(authenticatorData: assertion, clientDataHash: hash)
		let key = P256.Signing.PrivateKey()
		let sig = try P256.Signing.ECDSASignature(derRepresentation: key.signature(for: input).derRepresentation)
		#expect(key.publicKey.isValidSignature(sig, for: assertion + hash))
		#expect(!key.publicKey.isValidSignature(sig, for: assertion + Data(repeating: 0x52, count: 32)))
		#expect(throws: PasskeyWebAuthn.Failure.invalidClientHash) {
			try PasskeyWebAuthn.signatureInput(authenticatorData: assertion, clientDataHash: Data())
		}
	}

	@Test func minimumAttestationHasNoneFormatAndES256COSEKey() throws {
		let credentialID = Data(repeating: 0x42, count: 32)
		let key = P256.Signing.PrivateKey().publicKey.x963Representation
		let attestation = try PasskeyWebAuthn.attestation(relyingParty: rp, credentialID: credentialID, publicKey: key)
		var authData = Data(SHA256.hash(data: Data(rp.utf8)))
		authData.append(contentsOf: [0x45, 0, 0, 0, 0])
		authData.append(Data(repeating: 0, count: 16))
		authData.append(contentsOf: [0, 32])
		authData.append(credentialID)
		authData.append(contentsOf: [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20])
		authData.append(contentsOf: key.dropFirst().prefix(32))
		authData.append(contentsOf: [0x22, 0x58, 0x20])
		authData.append(contentsOf: key.suffix(32))
		let header = Data([
			0xa3, 0x63, 0x66, 0x6d, 0x74, 0x64, 0x6e, 0x6f, 0x6e, 0x65,
			0x67, 0x61, 0x74, 0x74, 0x53, 0x74, 0x6d, 0x74, 0xa0,
			0x68, 0x61, 0x75, 0x74, 0x68, 0x44, 0x61, 0x74, 0x61, 0x58, 0xa4,
		])
		#expect(attestation == header + authData)
	}

	@Test func rejectsMalformedInputs() {
		#expect(throws: PasskeyWebAuthn.Failure.invalidRelyingParty) {
			try PasskeyWebAuthn.assertionData(relyingParty: "https://example.com")
		}
		#expect(throws: PasskeyWebAuthn.Failure.invalidCredentialID) {
			try PasskeyWebAuthn.attestation(
				relyingParty: rp, credentialID: Data(),
				publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
		}
		#expect(throws: PasskeyWebAuthn.Failure.invalidPublicKey) {
			try PasskeyWebAuthn.attestation(
				relyingParty: rp, credentialID: Data(repeating: 0, count: 32), publicKey: Data())
		}
	}
}
