import AuthenticationServices
import CryptoKit
import Foundation

@MainActor
package struct PasskeyService {
	package enum Operation {
		case register(ASPasskeyCredentialRequest, ASPasskeyCredentialIdentity)
		case assert(GazePasskey, clientDataHash: Data)
		case password(WebsitePasswordAccount, host: String)
	}

	package enum Response {
		case registration(GazePasskey, ASPasskeyRegistrationCredential)
		case assertion(ASPasskeyAssertionCredential)
		case password(ASPasswordCredential)
	}

	private let store: PasskeyStore

	package init() throws { store = try PasskeyStore() }

	package func registration(from request: any ASCredentialRequest) throws -> Operation {
		guard let request = request as? ASPasskeyCredentialRequest,
			let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
			PasskeyWebAuthn.isValidRelyingParty(identity.relyingPartyIdentifier),
			(1...64).contains(identity.userHandle.count), request.clientDataHash.count == 32,
			request.supportedAlgorithms.contains(.ES256)
		else { throw PasskeyError.invalidRequest }
		return .register(request, identity)
	}

	package func assertion(from request: any ASCredentialRequest) throws -> Operation {
		guard let request = request as? ASPasskeyCredentialRequest,
			let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
			request.clientDataHash.count == 32
		else { throw PasskeyError.invalidRequest }
		let credential = try store.credential(
			id: identity.credentialID, relyingParty: identity.relyingPartyIdentifier,
			profileID: profile().id, userHandle: identity.userHandle)
		return .assert(credential, clientDataHash: request.clientDataHash)
	}

	package func matchingPasskeys(for request: ASPasskeyCredentialRequestParameters) throws -> [GazePasskey] {
		guard PasskeyWebAuthn.isValidRelyingParty(request.relyingPartyIdentifier), request.clientDataHash.count == 32
		else {
			throw PasskeyError.invalidRequest
		}
		let profileID = try profile().id
		let allowedIDs = Set(request.allowedCredentials)
		let candidates =
			request.allowedCredentials.isEmpty
			? try store.credentials()
			: try store.credentials(forIDs: request.allowedCredentials)
		return candidates.filter {
			$0.matches(relyingParty: request.relyingPartyIdentifier, profileID: profileID, allowedIDs: allowedIDs)
		}
	}

	func matchingPasswords(for identifiers: [ASCredentialServiceIdentifier]) throws -> [Operation] {
		guard let host = WebsitePasswordSite.requestedHost(identifiers) else {
			throw WebsitePasswordError.unavailableWebsite
		}
		return try WebsitePasswordStore(keychain: store).candidates(host: host).map { .password($0, host: host) }
	}

	package func perform(
		_ operation: Operation, isCurrent: () -> Bool,
		progress: (String) -> Void
	) async throws -> Response {
		if case .password(let account, let host) = operation {
			let passwords = WebsitePasswordStore(keychain: store)
			let face = try passwords.verifiedProfile(for: account, host: host)
			try store.reserveScan()
			return try await PasskeyFaceVerifier().run(profile: face, isCurrent: isCurrent, progress: progress) {
				.password(try passwords.credential(afterVerifying: account, host: host))
			}
		}
		let profile = try profile()
		guard SecureEnclave.isAvailable else { throw PasskeyError.keyUnavailable }
		if case .assert(let credential, _) = operation, credential.profileID != profile.id {
			throw PasskeyError.profileChanged
		}
		try store.reserveScan()
		return try await PasskeyFaceVerifier().run(profile: profile, isCurrent: isCurrent, progress: progress) {
			switch operation {
			case .register(let request, let identity):
				let (passkey, response) = try store.register(
					relyingParty: identity.relyingPartyIdentifier,
					username: identity.user, userHandle: identity.userHandle,
					excluded: request.excludedCredentials?.map(\.credentialID) ?? [],
					clientDataHash: request.clientDataHash, profileID: profile.id)
				return .registration(passkey, response)
			case .assert(let credential, let hash):
				return .assertion(try store.assert(credential, clientDataHash: hash))
			case .password:
				throw PasskeyError.invalidRequest
			}
		}
	}

	private func profile() throws -> PasskeyProfile {
		guard let profile = try store.profile() else { throw PasskeyError.noProfile }
		return profile
	}
}
