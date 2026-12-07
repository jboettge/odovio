import Foundation

/// Einrichtung und Entsperren des Kontos (docs/KRYPTO-SPEC.md Kap. 3) – reine Logik ohne I/O und ohne UI.
///
/// - Einrichtung: neue Kontoschlüssel + Wiederherstellungscode (RK, 32 Byte) → Entsperr-Blob `recovery`.
///   Vor dem Hochladen bestätigt die Person zwei zufällig gewählte Gruppen des Codes.
/// - Passkey (iOS 18+, PRF): Blob `passkey` mit der PRF-Ausgabe, `cred_id` = Credential-ID als b64.
/// - Entsperren: Blob + Geheimnis → AKB; die öffentlichen Schlüssel müssen zu den hinterlegten passen.
enum E2EUnlock {
    typealias C = OdovioCryptoV1

    /// Öffentliche Kontoschlüssel (GET/PUT /api/v2/crypto/account, snake_case).
    struct AccountPublic: Codable, Equatable {
        var sub: String?
        var x25519Pk: String
        var ed25519Pk: String
        var createdAt: String?
    }

    /// Entsperr-Blob (GET/PUT /api/v2/crypto/account/unlocks).
    struct UnlockBlob: Codable, Equatable {
        var method: String
        var credId: String
        var blob: String
        var createdAt: String?
    }

    struct Setup {
        let keys: C.AccountKeys
        let recoveryKey: Data
        let code: String
        /// Blob für PUT /account/unlocks (method recovery, cred_id "")
        let recoveryBlob: Data

        var account: AccountPublic {
            AccountPublic(sub: nil, x25519Pk: C.b64(keys.x25519PublicKey), ed25519Pk: C.b64(keys.ed25519PublicKey))
        }

        /// Gruppen des Codes (11 × 5 Zeichen)
        var groups: [String] { E2EUnlock.groups(code) }
    }

    /// Neue Kontoschlüssel und Wiederherstellungscode.
    static func makeSetup(sub: String, keys: C.AccountKeys = .generate(),
                          recoveryKey: Data = C.randomBytes(32)) throws -> Setup {
        let code = try C.recoveryEncode(recoveryKey)
        let blob = try C.wrapAccount(akb: keys.bundle, secret: recoveryKey, method: .recovery, sub: sub)
        return Setup(keys: keys, recoveryKey: recoveryKey, code: code, recoveryBlob: blob)
    }

    static func groups(_ code: String) -> [String] {
        code.split(separator: "-").map(String.init)
    }

    /// Zwei verschiedene Gruppen zur Bestätigung (0-basiert, aufsteigend).
    static func challenge<G: RandomNumberGenerator>(groupCount: Int, using rng: inout G) -> [Int] {
        guard groupCount >= 2 else { return Array(0..<max(groupCount, 0)) }
        let first = Int.random(in: 0..<groupCount, using: &rng)
        var second = Int.random(in: 0..<(groupCount - 1), using: &rng)
        if second >= first { second += 1 }
        return [first, second].sorted()
    }

    static func challenge(groupCount: Int) -> [Int] {
        var g = SystemRandomNumberGenerator()
        return challenge(groupCount: groupCount, using: &g)
    }

    /// Eingabe einer Gruppe prüfen (Gross/klein, Leerraum, Crockford-Verwechslungen I/L → 1, O → 0).
    static func confirmGroup(code: String, index: Int, input: String) -> Bool {
        let g = groups(code)
        guard g.indices.contains(index) else { return false }
        return normalize(input) == g[index]
    }

    static func normalize(_ s: String) -> String {
        String(s.uppercased().filter { !$0.isWhitespace && $0 != "-" }.map { c -> Character in
            switch c {
            case "I", "L": return "1"
            case "O": return "0"
            default: return c
            }
        })
    }

    /// Passen die entsperrten Schlüssel zu den hinterlegten öffentlichen Schlüsseln?
    static func matches(_ keys: C.AccountKeys, _ account: AccountPublic) -> Bool {
        C.b64(keys.x25519PublicKey) == account.x25519Pk && C.b64(keys.ed25519PublicKey) == account.ed25519Pk
    }

    /// Mit dem Wiederherstellungscode entsperren. Falscher Code → `CryptoV1Error.recoveryCodeInvalid`,
    /// Blob passt nicht → `decryptionFailed`, andere Schlüssel als hinterlegt → `accountKeyInvalid`.
    static func unlock(recoveryCode: String, blob: UnlockBlob, sub: String,
                       account: AccountPublic) throws -> C.AccountKeys {
        let rk = try C.recoveryDecode(recoveryCode)
        return try unlock(secret: rk, method: .recovery, credId: "", blob: blob, sub: sub, account: account)
    }

    static func unlock(secret: Data, method: C.UnlockMethod, credId: String, blob: UnlockBlob, sub: String,
                       account: AccountPublic) throws -> C.AccountKeys {
        guard blob.method == method.rawValue, blob.credId == credId else { throw CryptoV1Error.invalidArgument }
        let akb = try C.unwrapAccount(blob: try C.unb64(blob.blob), secret: secret, method: method, sub: sub,
                                      credId: credId)
        let keys = try C.AccountKeys(bundle: akb)
        guard matches(keys, account) else { throw CryptoV1Error.accountKeyInvalid }
        return keys
    }

    /// Passkey-Blob (PRF-Ausgabe 32 Byte, cred_id = Credential-ID als b64).
    static func passkeyBlob(keys: C.AccountKeys, prfOutput: Data, credentialId: Data, sub: String) throws -> UnlockBlob {
        guard prfOutput.count == 32, !credentialId.isEmpty else { throw CryptoV1Error.invalidArgument }
        let credId = C.b64(credentialId)
        let blob = try C.wrapAccount(akb: keys.bundle, secret: prfOutput, method: .passkey, sub: sub, credId: credId)
        return UnlockBlob(method: "passkey", credId: credId, blob: C.b64(blob))
    }
}
