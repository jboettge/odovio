import CryptoKit
import Foundation

/// Fehler der Krypto-Suite odovio-v1 (docs/KRYPTO-SPEC.md, Kap. 7).
///
/// Jede fehlgeschlagene Prüfung ist ein harter Fehler ohne Teilergebnis. Die Texte nennen nie Schlüssel- oder
/// Klartext-Inhalte (bewusst ohne zugrunde liegende CryptoKit-Fehler).
enum CryptoV1Error: Error, Equatable, LocalizedError {
    case encoding
    case keyLength
    case nonceLength
    case length
    case encryptionFailed
    case decryptionFailed
    case signatureInvalid
    case accountKeyInvalid
    case recoveryCodeInvalid
    case envelopeInvalid
    case partMissing
    case noMatchingKey
    case serverKeyUnknown
    case expiryInvalid
    case invalidArgument

    var errorDescription: String? {
        switch self {
        case .encoding: return "Kodierung ungültig"
        case .keyLength: return "Schlüssellänge ungültig"
        case .nonceLength: return "Nonce-Länge ungültig"
        case .length: return "Länge ungültig"
        case .encryptionFailed: return "Verschlüsselung fehlgeschlagen"
        case .decryptionFailed: return "Entschlüsselung fehlgeschlagen"
        case .signatureInvalid: return "Signatur ungültig"
        case .accountKeyInvalid: return "Kontoschlüssel ungültig"
        case .recoveryCodeInvalid: return "Code falsch"
        case .envelopeInvalid: return "Umschlag ungültig"
        case .partMissing: return "Teil fehlt"
        case .noMatchingKey: return "Kein passender Schlüssel"
        case .serverKeyUnknown: return "Serverschlüssel unbekannt"
        case .expiryInvalid: return "Ablauf ungültig"
        case .invalidArgument: return "Parameter ungültig"
        }
    }
}

/// Krypto-Suite odovio-v1 – Swift-Implementierung von docs/KRYPTO-SPEC.md, Verhalten wie die Python-Referenz
/// `server/app/crypto_v1.py` (Testvektoren: docs/crypto/vectors-v1.json).
///
/// Reine Funktionen ohne Zustand und ohne I/O. Zufall aus dem System-CSPRNG über CryptoKit; für Testvektoren
/// lassen sich Nonce/Schlüssel explizit übergeben. Alle Fehler → `CryptoV1Error`.
enum OdovioCryptoV1 {
    static let nonceLength = 12
    static let keyLength = 32
    static let tagLength = 16
    static let hpkeEncLength = 32

    // MARK: - Kodierung (Kap. 2)

    private static let b64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    private static func b64Value(_ c: UInt8) -> UInt32? {
        switch c {
        case 65...90: return UInt32(c - 65)        // A–Z
        case 97...122: return UInt32(c - 71)       // a–z
        case 48...57: return UInt32(c) + 4         // 0–9
        case 45: return 62                         // -
        case 95: return 63                         // _
        default: return nil
        }
    }

    /// Base64url ohne Padding (RFC 4648 §5).
    static func b64(_ data: Data) -> String {
        var out: [UInt8] = []
        out.reserveCapacity((data.count * 4 + 2) / 3)
        var acc: UInt32 = 0
        var bits = 0
        for byte in data {
            acc = (acc << 8) | UInt32(byte)
            bits += 8
            while bits >= 6 {
                bits -= 6
                out.append(b64Alphabet[Int((acc >> bits) & 63)])
            }
            acc &= (1 << bits) - 1
        }
        if bits > 0 {
            out.append(b64Alphabet[Int((acc << (6 - bits)) & 63)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strikt: nur Alphabet `A–Z a–z 0–9 - _`, kein Padding, keine unmögliche Länge, Endbits müssen null sein
    /// (nicht-kanonische Kodierung → Fehler).
    static func unb64(_ text: String) throws -> Data {
        let chars = Array(text.utf8)
        guard chars.count % 4 != 1 else { throw CryptoV1Error.encoding }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count * 3 / 4)
        var acc: UInt32 = 0
        var bits = 0
        for c in chars {
            guard let v = b64Value(c) else { throw CryptoV1Error.encoding }
            acc = (acc << 6) | v
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(truncatingIfNeeded: acc >> bits))
            }
            acc &= (1 << bits) - 1
        }
        guard acc == 0 else { throw CryptoV1Error.encoding }   // nicht-kanonische Endbits
        return Data(out)
    }

    /// Element einer Rahmung `T(…)`: Bytes, String (UTF-8, ohne Normalisierung) oder Zahl (Dezimalstring).
    enum TItem {
        case bytes(Data)
        case text(String)
        case number(UInt64)

        var data: Data {
            switch self {
            case .bytes(let d): return d
            case .text(let s): return Data(s.utf8)
            case .number(let n): return Data(String(n).utf8)
            }
        }
    }

    /// 4 Byte Big Endian.
    static func u32(_ n: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
              UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
    }

    /// `lp(x) = u32(len(x)) ‖ x`
    static func lp(_ item: TItem) -> Data {
        let b = item.data
        // Eingaben sind IDs und Schlüssel; > 4 GiB ist ein Programmierfehler, kein Eingabefehler.
        precondition(b.count <= Int(UInt32.max), "lp: Eingabe zu lang")
        var out = u32(UInt32(b.count))
        out.append(b)
        return out
    }

    /// `T(a, b, …) = lp(a) ‖ lp(b) ‖ …`
    static func T(_ items: TItem...) -> Data { frame(items) }

    static func frame(_ items: [TItem]) -> Data {
        var out = Data()
        for item in items { out.append(lp(item)) }
        return out
    }

    /// Nicht-negative Zahl für `T(…)`; negative Werte sind ein Fehler (wie in der Referenz).
    static func number(_ n: Int) throws -> TItem {
        guard let v = UInt64(exactly: n) else { throw CryptoV1Error.invalidArgument }
        return .number(v)
    }

    // MARK: - Bausteine (Kap. 1)

    /// `count` Byte aus dem System-CSPRNG (über CryptoKit).
    static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        return SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    /// HKDF-SHA256 (RFC 5869), Ausgabe 32 Byte; leeres Salz = Null-Salz der Hashlänge (gleichwertig).
    static func hkdf(ikm: Data, info: Data, salt: Data = Data()) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info,
                                         outputByteCount: keyLength)
        return key.withUnsafeBytes { Data($0) }
    }

    /// AES-256-GCM → `nonce ‖ ct ‖ tag`.
    static func seal(key: Data, plaintext: Data, aad: Data, nonce: Data? = nil) throws -> Data {
        guard key.count == keyLength else { throw CryptoV1Error.keyLength }
        let n = nonce ?? randomBytes(nonceLength)
        guard n.count == nonceLength else { throw CryptoV1Error.nonceLength }
        do {
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: n),
                                       authenticating: aad)
            var out = Data(n)
            out.append(box.ciphertext)
            out.append(box.tag)
            return out
        } catch {
            throw CryptoV1Error.encryptionFailed
        }
    }

    /// Gegenstück zu `seal`: `nonce ‖ ct ‖ tag` prüfen und entschlüsseln.
    static func open(key: Data, blob: Data, aad: Data) throws -> Data {
        guard key.count == keyLength, blob.count >= nonceLength + tagLength else { throw CryptoV1Error.length }
        let b = [UInt8](blob)
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: b[0..<nonceLength]),
                                            ciphertext: b[nonceLength..<(b.count - tagLength)],
                                            tag: b[(b.count - tagLength)...])
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw CryptoV1Error.decryptionFailed
        }
    }

    /// HPKE RFC 9180: Base, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM.
    /// (CryptoKit hat dafür keine vordefinierte Konstante – nur `Curve25519_SHA256_ChachaPoly`.)
    static var hpkeSuite: HPKE.Ciphersuite {
        HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
    }

    /// HPKE Base, Single-Shot, `aad` leer → `enc (32) ‖ ct`.
    static func hpkeSeal(publicKey: Data, info: Data, plaintext: Data) throws -> Data {
        let pk: Curve25519.KeyAgreement.PublicKey
        do {
            pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        } catch {
            throw CryptoV1Error.keyLength
        }
        do {
            var sender = try HPKE.Sender(recipientKey: pk, ciphersuite: hpkeSuite, info: info)
            let ct = try sender.seal(plaintext)
            var out = Data(sender.encapsulatedKey)
            out.append(ct)
            return out
        } catch {
            throw CryptoV1Error.encryptionFailed
        }
    }

    static func hpkeOpen(privateKey: Data, info: Data, blob: Data) throws -> Data {
        guard blob.count >= hpkeEncLength + tagLength else { throw CryptoV1Error.length }
        let b = [UInt8](blob)
        do {
            let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            var recipient = try HPKE.Recipient(privateKey: sk, ciphersuite: hpkeSuite, info: info,
                                               encapsulatedKey: Data(b[0..<hpkeEncLength]))
            return try recipient.open(Data(b[hpkeEncLength...]))
        } catch {
            throw CryptoV1Error.decryptionFailed   // bewusst ohne Details
        }
    }

    /// Ed25519 (RFC 8032). Hinweis: CryptoKit signiert auf Apple-Plattformen randomisiert – die Signatur ist
    /// gültig, aber nicht byte-gleich mit anderen Implementierungen.
    static func sign(seed: Data, message: Data) throws -> Data {
        let sk: Curve25519.Signing.PrivateKey
        do {
            sk = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        } catch {
            throw CryptoV1Error.keyLength
        }
        do {
            return try sk.signature(for: message)
        } catch {
            throw CryptoV1Error.invalidArgument
        }
    }

    static func verify(publicKey: Data, message: Data, signature: Data) throws {
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              pk.isValidSignature(signature, for: message)
        else { throw CryptoV1Error.signatureInvalid }
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    // MARK: - Konto (Kap. 3)

    /// Kontoschlüssel; `bundle` (AKB, 64 Byte) = `x25519_sk (32) ‖ ed25519_seed (32)`.
    struct AccountKeys: Equatable, CustomStringConvertible {
        let x25519PrivateKey: Data
        let ed25519Seed: Data
        let x25519PublicKey: Data
        let ed25519PublicKey: Data

        private init(agreement: Curve25519.KeyAgreement.PrivateKey, signing: Curve25519.Signing.PrivateKey) {
            x25519PrivateKey = agreement.rawRepresentation
            ed25519Seed = signing.rawRepresentation
            x25519PublicKey = agreement.publicKey.rawRepresentation
            ed25519PublicKey = signing.publicKey.rawRepresentation
        }

        init(x25519PrivateKey: Data, ed25519Seed: Data) throws {
            guard x25519PrivateKey.count == 32, ed25519Seed.count == 32 else {
                throw CryptoV1Error.accountKeyInvalid
            }
            do {
                self.init(agreement: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x25519PrivateKey),
                          signing: try Curve25519.Signing.PrivateKey(rawRepresentation: ed25519Seed))
            } catch {
                throw CryptoV1Error.accountKeyInvalid
            }
        }

        init(bundle: Data) throws {
            guard bundle.count == 64 else { throw CryptoV1Error.accountKeyInvalid }
            let b = [UInt8](bundle)
            try self.init(x25519PrivateKey: Data(b[0..<32]), ed25519Seed: Data(b[32..<64]))
        }

        static func generate() -> AccountKeys {
            AccountKeys(agreement: Curve25519.KeyAgreement.PrivateKey(), signing: Curve25519.Signing.PrivateKey())
        }

        var bundle: Data { x25519PrivateKey + ed25519Seed }

        /// Nur öffentliche Teile – private Schlüssel nie in Logs.
        var description: String { "AccountKeys(x25519_pk: \(OdovioCryptoV1.b64(x25519PublicKey)))" }
    }

    static let crockford = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    private static func crockfordValue(_ c: UInt8) -> UInt32? {
        switch c {
        case UInt8(ascii: "I"), UInt8(ascii: "L"): return 1
        case UInt8(ascii: "O"): return 0
        default:
            guard let i = crockford.firstIndex(of: c) else { return nil }
            return UInt32(i)
        }
    }

    /// Wiederherstellungscode: Crockford-Base32 von `RK ‖ SHA256(RK)[0:2]` (55 Zeichen, Gruppen zu 5 mit `-`).
    static func recoveryEncode(_ rk: Data) throws -> String {
        guard rk.count == 32 else { throw CryptoV1Error.keyLength }
        let data = [UInt8](rk) + [UInt8](sha256(rk)).prefix(2)
        var chars: [UInt8] = []
        var acc: UInt32 = 0
        var bits = 0
        for byte in data {
            acc = (acc << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                chars.append(crockford[Int((acc >> bits) & 31)])
            }
            acc &= (1 << bits) - 1
        }
        if bits > 0 {   // 272 Bit → 275 Bit, Null-Bits angehängt
            chars.append(crockford[Int((acc << (5 - bits)) & 31)])
        }
        var out = ""
        for (i, c) in chars.enumerated() {
            if i > 0 && i % 5 == 0 { out.append("-") }
            out.append(Character(Unicode.Scalar(c)))
        }
        return out
    }

    /// Eingabe: Gross/klein egal, `I`/`L` → 1, `O` → 0, `-` und Leerraum ignorieren; sonst «Code falsch».
    static func recoveryDecode(_ text: String) throws -> Data {
        let cleaned = text.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
        var values: [UInt32] = []
        for scalar in cleaned.unicodeScalars {
            guard scalar.isASCII, let v = crockfordValue(UInt8(scalar.value)) else {
                throw CryptoV1Error.recoveryCodeInvalid
            }
            values.append(v)
        }
        guard values.count == 55 else { throw CryptoV1Error.recoveryCodeInvalid }
        var out: [UInt8] = []
        var acc: UInt32 = 0
        var bits = 0
        for v in values {
            acc = (acc << 5) | v
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(truncatingIfNeeded: acc >> bits))
            }
            acc &= (1 << bits) - 1
        }
        guard acc == 0, out.count == 34 else { throw CryptoV1Error.recoveryCodeInvalid }   // Füllbits null
        let rk = Data(out[0..<32])
        guard [UInt8](sha256(rk)).prefix(2).elementsEqual(out[32..<34]) else {
            throw CryptoV1Error.recoveryCodeInvalid
        }
        return rk
    }

    /// Entsperr-Methode (Kap. 3.3).
    enum UnlockMethod: String, CaseIterable {
        case recovery
        case passkey
        case device
    }

    /// `UWK = HKDF(secret, info = T("odovio-v1 unlock", method, sub))`
    static func unlockKey(secret: Data, method: UnlockMethod, sub: String) -> Data {
        hkdf(ikm: secret, info: T(.text("odovio-v1 unlock"), .text(method.rawValue), .text(sub)))
    }

    private static func akbAAD(sub: String, method: UnlockMethod, credId: String) -> Data {
        T(.text("odovio-v1 akb"), .text(sub), .text(method.rawValue), .text(credId))
    }

    /// AKB einpacken → `nonce ‖ ct ‖ tag`. `credId`: "" (recovery), Credential-ID als b64 (passkey), Kopplungs-ID (device).
    static func wrapAccount(akb: Data, secret: Data, method: UnlockMethod, sub: String, credId: String = "",
                            nonce: Data? = nil) throws -> Data {
        try seal(key: unlockKey(secret: secret, method: method, sub: sub), plaintext: akb,
                 aad: akbAAD(sub: sub, method: method, credId: credId), nonce: nonce)
    }

    static func unwrapAccount(blob: Data, secret: Data, method: UnlockMethod, sub: String,
                              credId: String = "") throws -> Data {
        let akb = try open(key: unlockKey(secret: secret, method: method, sub: sub), blob: blob,
                           aad: akbAAD(sub: sub, method: method, credId: credId))
        guard akb.count == 64 else { throw CryptoV1Error.accountKeyInvalid }
        return akb
    }

    /// PRF-Salz für Passkeys: `eval.first = SHA256("odovio-v1 prf salt")`.
    static let prfSalt: Data = sha256(Data("odovio-v1 prf salt".utf8))

    // MARK: - Stufenschlüssel (Kap. 4)

    /// Kennung und Stufenschlüssel (`kid`, `LK`).
    struct LevelKey: Equatable {
        let kid: String
        let key: Data
    }

    /// `kid = "{tenant}/{level}/{gen}"`, `gen` ≥ 1.
    static func kid(tenant: String, level: String, gen: Int) throws -> String {
        guard gen >= 1 else { throw CryptoV1Error.invalidArgument }
        return "\(tenant)/\(level)/\(gen)"
    }

    /// `KEYS = lp(kid) ‖ lp(LK)` je Schlüssel, Reihenfolge wie übergeben.
    static func keysEncode(_ keys: [LevelKey]) throws -> Data {
        var out = Data()
        for k in keys {
            guard k.key.count == keyLength else { throw CryptoV1Error.keyLength }
            out.append(lp(.text(k.kid)))
            out.append(lp(.bytes(k.key)))
        }
        return out
    }

    static func keysDecode(_ data: Data) throws -> [LevelKey] {
        let b = [UInt8](data)
        var items: [LevelKey] = []
        var i = 0
        while i < b.count {
            var parts: [[UInt8]] = []
            for _ in 0..<2 {
                guard i + 4 <= b.count else { throw CryptoV1Error.length }
                let n = Int(readU32(b, at: i))
                i += 4
                guard n <= b.count - i else { throw CryptoV1Error.length }
                parts.append(Array(b[i..<(i + n)]))
                i += n
            }
            guard parts[1].count == keyLength else { throw CryptoV1Error.keyLength }
            items.append(LevelKey(kid: try utf8String(parts[0]), key: Data(parts[1])))
        }
        return items
    }

    static func readU32(_ b: [UInt8], at i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    /// Striktes UTF-8 (ungültige Folgen → Fehler statt Ersatzzeichen).
    static func utf8String(_ bytes: [UInt8]) throws -> String {
        let s = String(decoding: bytes, as: UTF8.self)
        guard Array(s.utf8) == bytes else { throw CryptoV1Error.encoding }
        return s
    }

    private static func grantInfo(tenant: String, kid: String, recipientSub: String) -> Data {
        T(.text("odovio-v1 grant"), .text(tenant), .text(kid), .text(recipientSub))
    }

    /// Zuteilung (4.1): `HPKE.Seal(recipient_x25519_pk, T("odovio-v1 grant", tenant, kid, recipient_sub), LK)`.
    static func grantSeal(recipientX25519PublicKey: Data, tenant: String, kid: String, recipientSub: String,
                          levelKey: Data) throws -> Data {
        guard levelKey.count == keyLength else { throw CryptoV1Error.keyLength }
        return try hpkeSeal(publicKey: recipientX25519PublicKey,
                            info: grantInfo(tenant: tenant, kid: kid, recipientSub: recipientSub), plaintext: levelKey)
    }

    static func grantOpen(recipientX25519PrivateKey: Data, tenant: String, kid: String, recipientSub: String,
                          blob: Data) throws -> Data {
        let lk = try hpkeOpen(privateKey: recipientX25519PrivateKey,
                              info: grantInfo(tenant: tenant, kid: kid, recipientSub: recipientSub), blob: blob)
        guard lk.count == keyLength else { throw CryptoV1Error.keyLength }
        return lk
    }

    /// Signatur-Eingabe der Zuteilung (signiert mit dem Ed25519-Schlüssel des Zuteilenden).
    static func grantSigInput(tenant: String, kid: String, recipientSub: String, recipientX25519PublicKey: Data,
                              granterSub: String, hpkeBlob: Data) -> Data {
        T(.text("odovio-v1 grant-sig"), .text(tenant), .text(kid), .text(recipientSub),
          .bytes(recipientX25519PublicKey), .text(granterSub), .bytes(hpkeBlob))
    }

    private static func inviteAAD(tenant: String, inviteId: String) -> Data {
        T(.text("odovio-v1 invite"), .text(tenant), .text(inviteId))
    }

    /// Einladung (4.2): `IK = HKDF(IS, T("odovio-v1 invite", tenant, invite_id))`, `blob = nonce ‖ AEAD(IK, KEYS, …)`.
    static func inviteSeal(secret: Data, tenant: String, inviteId: String, keys: [LevelKey],
                           nonce: Data? = nil) throws -> Data {
        let aad = inviteAAD(tenant: tenant, inviteId: inviteId)
        return try seal(key: hkdf(ikm: secret, info: aad), plaintext: keysEncode(keys), aad: aad, nonce: nonce)
    }

    static func inviteOpen(secret: Data, tenant: String, inviteId: String, blob: Data) throws -> [LevelKey] {
        let aad = inviteAAD(tenant: tenant, inviteId: inviteId)
        return try keysDecode(open(key: hkdf(ikm: secret, info: aad), blob: blob, aad: aad))
    }
}
