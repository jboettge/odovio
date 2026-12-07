import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// Passkey mit PRF-Erweiterung als Entsperrweg (docs/KRYPTO-SPEC.md Kap. 3.3): `eval.first = SHA256("odovio-v1 prf
/// salt")`, Relying Party `www.odovio.ch` (Associated Domains `webcredentials:www.odovio.ch`, AASA vom Server).
///
/// Die PRF-Erweiterung von `ASAuthorizationPlatformPublicKeyCredentialProvider` gibt es erst ab iOS 18 – unter
/// iOS 17 bleibt nur der Wiederherstellungscode (`PasskeyPRF.isAvailable == false`). Der Server prüft keine
/// WebAuthn-Assertion (die Sicherheit liegt im PRF-Geheimnis); die Challenge ist deshalb lokal zufällig.
enum PasskeyPRF {
    static let relyingParty = "www.odovio.ch"

    struct Output: Sendable {
        let credentialID: Data
        let prf: Data
    }

    enum Failure: LocalizedError {
        case unsupported
        case noPRF
        case cancelled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported: return "Passkeys mit PRF gibt es ab iOS 18."
            case .noPRF:
                return "Dieser Passkey unterstützt die nötige Erweiterung (PRF) nicht – bitte den "
                    + "Wiederherstellungscode verwenden."
            case .cancelled: return "Abgebrochen."
            case .failed(let text): return "Passkey fehlgeschlagen: \(text)"
            }
        }
    }

    static var isAvailable: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// Neuen Passkey anlegen und die PRF-Ausgabe holen (falls die Registrierung sie nicht liefert: direkt danach
    /// eine Anmeldung mit diesem Passkey).
    @MainActor
    static func register(userName: String, userID: Data) async throws -> Output {
        guard #available(iOS 18.0, *) else { throw Failure.unsupported }
        let runner = PasskeyRequestRunner()
        let out = try await runner.register(userName: userName, userID: userID)
        if let prf = out.prf { return Output(credentialID: out.credentialID, prf: prf) }
        guard out.prfSupported else { throw Failure.noPRF }
        return try await PasskeyRequestRunner().assert(allowed: [out.credentialID])
    }

    /// Anmelden mit einem der hinterlegten Passkeys (Credential-IDs aus den Entsperr-Blobs).
    @MainActor
    static func assert(allowed credentialIDs: [Data]) async throws -> Output {
        guard #available(iOS 18.0, *) else { throw Failure.unsupported }
        return try await PasskeyRequestRunner().assert(allowed: credentialIDs)
    }
}

@available(iOS 18.0, *)
@MainActor
private final class PasskeyRequestRunner: NSObject, ASAuthorizationControllerDelegate,
                                          ASAuthorizationControllerPresentationContextProviding {
    struct Registration: Sendable {
        let credentialID: Data
        let prf: Data?
        let prfSupported: Bool
    }

    private enum Outcome: Sendable {
        case registration(Registration)
        case assertion(PasskeyPRF.Output)
        case failure(PasskeyPRF.Failure)
    }

    private var continuation: CheckedContinuation<Outcome, Never>?
    private var controller: ASAuthorizationController?

    private var provider: ASAuthorizationPlatformPublicKeyCredentialProvider {
        ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: PasskeyPRF.relyingParty)
    }

    private static var salt: ASAuthorizationPublicKeyCredentialPRFAssertionInput.InputValues {
        ASAuthorizationPublicKeyCredentialPRFAssertionInput.InputValues(saltInput1: OdovioCryptoV1.prfSalt)
    }

    func register(userName: String, userID: Data) async throws -> Registration {
        let request = provider.createCredentialRegistrationRequest(challenge: OdovioCryptoV1.randomBytes(32),
                                                                   name: userName, userID: userID)
        request.prf = ASAuthorizationPublicKeyCredentialPRFRegistrationInput.inputValues(Self.salt)
        switch await perform(request) {
        case .registration(let r): return r
        case .failure(let f): throw f
        case .assertion: throw PasskeyPRF.Failure.failed("unerwartete Antwort")
        }
    }

    func assert(allowed: [Data]) async throws -> PasskeyPRF.Output {
        let request = provider.createCredentialAssertionRequest(challenge: OdovioCryptoV1.randomBytes(32))
        request.allowedCredentials = allowed.map {
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0)
        }
        request.prf = ASAuthorizationPublicKeyCredentialPRFAssertionInput(inputValues: Self.salt,
                                                                           perCredentialInputValues: nil)
        switch await perform(request) {
        case .assertion(let o): return o
        case .failure(let f): throw f
        case .registration: throw PasskeyPRF.Failure.failed("unerwartete Antwort")
        }
    }

    private func perform(_ request: ASAuthorizationRequest) async -> Outcome {
        await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
            continuation = c
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            controller.performRequests()
        }
    }

    private func finish(_ outcome: Outcome) {
        continuation?.resume(returning: outcome)
        continuation = nil
        controller = nil
    }

    nonisolated private static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    nonisolated func authorizationController(controller: ASAuthorizationController,
                                             didCompleteWithAuthorization authorization: ASAuthorization) {
        let outcome: Outcome
        if let reg = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration {
            let prf = reg.prf
            outcome = .registration(Registration(credentialID: reg.credentialID,
                                                 prf: prf?.first.map(Self.bytes),
                                                 prfSupported: prf?.isSupported ?? false))
        } else if let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            if let prf = assertion.prf {
                outcome = .assertion(PasskeyPRF.Output(credentialID: assertion.credentialID,
                                                       prf: Self.bytes(prf.first)))
            } else {
                outcome = .failure(.noPRF)
            }
        } else {
            outcome = .failure(.failed("unbekannter Anmeldetyp"))
        }
        Task { @MainActor in self.finish(outcome) }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController,
                                             didCompleteWithError error: Error) {
        let cancelled = (error as? ASAuthorizationError)?.code == .canceled
        let outcome = Outcome.failure(cancelled ? .cancelled : .failed(error.localizedDescription))
        Task { @MainActor in self.finish(outcome) }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
                ?? ASPresentationAnchor()
        }
    }
}
