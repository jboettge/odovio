import XCTest
@testable import Fahrzeugbuch

/// Krypto-Suite odovio-v1 gegen die Testvektoren (docs/crypto/vectors-v1.json, Kopie in
/// `vectors/crypto-vectors-v1.json`, Gleichheit prüft die CI) und Negativfälle – wie server/tests/test_crypto_v1.py.
///
/// Ausnahme: Ed25519-Signaturen werden nicht byte-genau verglichen (CryptoKit signiert randomisiert), sondern die
/// Vektor-Signatur und die eigene Signatur werden geprüft. Die Signatur-Eingaben müssen byte-genau stimmen.
final class CryptoV1Tests: XCTestCase {
    private typealias C = OdovioCryptoV1

    // MARK: - Hilfen

    /// Vektoren laden: neben dieser Datei (Simulator), sonst aus dem Test-Bundle.
    private static func vectors() throws -> [String: Any] {
        let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("vectors").appendingPathComponent("crypto-vectors-v1.json")
        var data = try? Data(contentsOf: local)
        if data == nil, let url = Bundle(for: CryptoV1Tests.self).url(forResource: "crypto-vectors-v1",
                                                                       withExtension: "json") {
            data = try? Data(contentsOf: url)
        }
        let d = try XCTUnwrap(data, "Testvektor crypto-vectors-v1.json fehlt")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: d) as? [String: Any])
        XCTAssertEqual(json["suite"] as? String, "odovio-v1")
        return json
    }

    private static func hex(_ s: String) throws -> Data {
        let chars = Array(s.utf8)
        guard chars.count % 2 == 0 else { throw CryptoV1Error.encoding }
        func nibble(_ c: UInt8) throws -> UInt8 {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: throw CryptoV1Error.encoding
            }
        }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            out.append(try nibble(chars[i]) << 4 | nibble(chars[i + 1]))
            i += 2
        }
        return out
    }

    private static func hexString(_ d: Data) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    private func obj(_ d: [String: Any], _ k: String) throws -> [String: Any] {
        try XCTUnwrap(d[k] as? [String: Any], "\(k) fehlt")
    }

    private func str(_ d: [String: Any], _ k: String) throws -> String {
        try XCTUnwrap(d[k] as? String, "\(k) fehlt")
    }

    private func hx(_ d: [String: Any], _ k: String) throws -> Data {
        try Self.hex(str(d, k))
    }

    private func int(_ d: [String: Any], _ k: String) throws -> Int {
        try XCTUnwrap((d[k] as? NSNumber)?.intValue, "\(k) fehlt")
    }

    private func method(_ d: [String: Any]) throws -> C.UnlockMethod {
        try XCTUnwrap(C.UnlockMethod(rawValue: str(d, "method")))
    }

    private func levelKeys(_ list: Any?) throws -> [C.LevelKey] {
        try XCTUnwrap(list as? [[String: Any]]).map { C.LevelKey(kid: try str($0, "kid"), key: try hx($0, "lk")) }
    }

    private func envelope(_ any: Any?) throws -> C.RecordEnvelope {
        let o = try XCTUnwrap(any as? [String: Any])
        return try C.RecordEnvelope.decode(JSONSerialization.data(withJSONObject: o))
    }

    private func assertFails(_ expected: CryptoV1Error? = nil, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("Fehler erwartet \(message)", file: file, line: line)
        } catch let e as CryptoV1Error {
            if let expected { XCTAssertEqual(e, expected, message, file: file, line: line) }
        } catch {
            XCTFail("Falscher Fehlertyp \(type(of: error)) \(message)", file: file, line: line)
        }
    }

    // MARK: - Vektoren

    func testFramingAndB64() throws {
        let v = try Self.vectors()
        let t = try XCTUnwrap(v["T"] as? [[String: Any]])
        let items0: [C.TItem] = try XCTUnwrap(t[0]["items"] as? [Any]).map { item in
            if let s = item as? String { return .text(s) }
            return .number(UInt64(try XCTUnwrap((item as? NSNumber)?.intValue)))
        }
        XCTAssertEqual(Self.hexString(C.frame(items0)), try str(t[0], "hex"))
        let items1: [C.TItem] = try XCTUnwrap(t[1]["items_hex"] as? [String]).map { .bytes(try Self.hex($0)) }
        XCTAssertEqual(Self.hexString(C.frame(items1)), try str(t[1], "hex"))
        XCTAssertEqual(Self.hexString(C.T(.text("odovio-v1 rec"), .text("t"), .text("trip"), .number(0), .number(17),
                                          .text(""))), try str(t[0], "hex"))

        let b = try obj(v, "b64")
        for c in try XCTUnwrap(b["valid"] as? [[String: Any]]) {
            XCTAssertEqual(C.b64(try hx(c, "hex")), try str(c, "b64"))
            XCTAssertEqual(try C.unb64(str(c, "b64")), try hx(c, "hex"))
        }
        for bad in try XCTUnwrap(b["invalid"] as? [String]) {
            assertFails(.encoding, bad) { _ = try C.unb64(bad) }
        }
        assertFails(.encoding) { _ = try C.unb64("Zm9v\n") }
        assertFails(.encoding) { _ = try C.unb64("Zm9vä") }
        assertFails(.invalidArgument) { _ = try C.number(-1) }
    }

    func testPrimitives() throws {
        let v = try Self.vectors()
        let k = try XCTUnwrap((v["hkdf"] as? [[String: Any]])?.first)
        XCTAssertEqual(C.hkdf(ikm: try hx(k, "ikm"), info: try hx(k, "info"), salt: try hx(k, "salt")),
                       try hx(k, "okm"))
        XCTAssertEqual(C.hkdf(ikm: try hx(k, "ikm"), info: try hx(k, "info")), try hx(k, "okm"))

        for a in try XCTUnwrap(v["aead"] as? [[String: Any]]) {
            let key = try hx(a, "key"), aad = try hx(a, "aad"), pt = try hx(a, "pt")
            let blob = try C.seal(key: key, plaintext: pt, aad: aad, nonce: hx(a, "nonce"))
            XCTAssertEqual(blob, try hx(a, "blob"))
            XCTAssertEqual(try C.open(key: key, blob: blob, aad: aad), pt)
            var tampered = [UInt8](blob)
            tampered[tampered.count - 1] ^= 1
            assertFails(.decryptionFailed) { _ = try C.open(key: key, blob: Data(tampered), aad: aad) }
            assertFails(.decryptionFailed) { _ = try C.open(key: key, blob: blob, aad: aad + Data([0])) }
            assertFails(.length) { _ = try C.open(key: key, blob: Data(blob.prefix(27)), aad: aad) }
            assertFails(.keyLength) { _ = try C.seal(key: Data(key.prefix(16)), plaintext: pt, aad: aad) }
            assertFails(.nonceLength) { _ = try C.seal(key: key, plaintext: pt, aad: aad, nonce: Data(count: 11)) }
        }

        let acct = try obj(v, "account")
        let ak = try C.AccountKeys(bundle: hx(acct, "akb"))
        XCTAssertEqual(ak.x25519PrivateKey, try hx(acct, "x25519_sk"))
        XCTAssertEqual(ak.ed25519Seed, try hx(acct, "ed25519_seed"))
        XCTAssertEqual(ak.x25519PublicKey, try hx(acct, "x25519_pk"))
        XCTAssertEqual(ak.ed25519PublicKey, try hx(acct, "ed25519_pk"))
        XCTAssertEqual(ak.bundle, try hx(acct, "akb"))
        let msg = try hx(acct, "msg")
        // Vektor-Signatur prüfen; eigene Signatur prüfen (nicht byte-gleich, CryptoKit signiert randomisiert)
        try C.verify(publicKey: ak.ed25519PublicKey, message: msg, signature: hx(acct, "sig"))
        let own = try C.sign(seed: ak.ed25519Seed, message: msg)
        XCTAssertEqual(own.count, 64)
        try C.verify(publicKey: ak.ed25519PublicKey, message: msg, signature: own)
        assertFails(.signatureInvalid) {
            try C.verify(publicKey: ak.ed25519PublicKey, message: msg + Data("!".utf8), signature: hx(acct, "sig"))
        }
        assertFails(.signatureInvalid) {
            try C.verify(publicKey: ak.ed25519PublicKey, message: msg + Data("!".utf8), signature: own)
        }
        assertFails(.signatureInvalid) {
            try C.verify(publicKey: Data(count: 31), message: msg, signature: own)
        }
        assertFails(.accountKeyInvalid) { _ = try C.AccountKeys(bundle: Data(count: 63)) }
        XCTAssertFalse(ak.description.contains(C.b64(ak.x25519PrivateKey)))
    }

    func testRecoveryAndUnlock() throws {
        let v = try Self.vectors()
        let r = try obj(v, "recovery")
        let rk = try hx(r, "rk")
        XCTAssertEqual(try C.recoveryEncode(rk), try str(r, "code"))
        for s in try XCTUnwrap(r["decode_ok"] as? [String]) {
            XCTAssertEqual(try C.recoveryDecode(s), rk, s)
        }
        for s in try XCTUnwrap(r["decode_fail"] as? [String]) {
            assertFails(.recoveryCodeInvalid, s) { _ = try C.recoveryDecode(s) }
        }
        assertFails(.recoveryCodeInvalid) { _ = try C.recoveryDecode("") }
        assertFails(.recoveryCodeInvalid) { _ = try C.recoveryDecode(String(try str(r, "code").dropLast()) + "Ä") }

        for u in try XCTUnwrap(v["unlock"] as? [[String: Any]]) {
            let secret = try hx(u, "secret"), m = try method(u), sub = try str(u, "sub")
            let credId = try str(u, "cred_id"), blob = try hx(u, "blob"), akb = try hx(u, "akb")
            XCTAssertEqual(C.unlockKey(secret: secret, method: m, sub: sub), try hx(u, "uwk"))
            XCTAssertEqual(try C.wrapAccount(akb: akb, secret: secret, method: m, sub: sub, credId: credId,
                                             nonce: hx(u, "nonce")), blob)
            XCTAssertEqual(try C.unwrapAccount(blob: blob, secret: secret, method: m, sub: sub, credId: credId), akb)
            assertFails(.decryptionFailed, "anderes Konto") {
                _ = try C.unwrapAccount(blob: blob, secret: secret, method: m, sub: sub + "x", credId: credId)
            }
            assertFails(.decryptionFailed, "andere Credential-ID") {
                _ = try C.unwrapAccount(blob: blob, secret: secret, method: m, sub: sub, credId: credId + "x")
            }
        }
        XCTAssertEqual(C.prfSalt, try hx(v, "prf_salt"))
    }

    func testGrantAndInvite() throws {
        let v = try Self.vectors()
        let g = try obj(v, "grant")
        let tenant = try str(g, "tenant"), kid = try str(g, "kid"), rsub = try str(g, "recipient_sub")
        let rsk = try hx(g, "recipient_x25519_sk"), rpk = try hx(g, "recipient_x25519_pk"), blob = try hx(g, "hpke")
        let lk = try C.grantOpen(recipientX25519PrivateKey: rsk, tenant: tenant, kid: kid, recipientSub: rsub,
                                 blob: blob)
        XCTAssertEqual(lk, try hx(g, "lk"))
        assertFails(.decryptionFailed) {
            _ = try C.grantOpen(recipientX25519PrivateKey: rsk, tenant: tenant, kid: kid + "x", recipientSub: rsub,
                                blob: blob)
        }
        let si = C.grantSigInput(tenant: tenant, kid: kid, recipientSub: rsub, recipientX25519PublicKey: rpk,
                                 granterSub: try str(g, "granter_sub"), hpkeBlob: blob)
        XCTAssertEqual(Self.hexString(si), try str(g, "sig_input"))
        try C.verify(publicKey: hx(g, "granter_ed25519_pk"), message: si, signature: hx(g, "sig"))

        // Eigene Zuteilung (HPKE randomisiert): öffnen, signieren, prüfen
        let mine = try C.grantSeal(recipientX25519PublicKey: rpk, tenant: tenant, kid: kid, recipientSub: rsub,
                                   levelKey: lk)
        XCTAssertEqual(mine.count, 32 + 32 + 16)
        XCTAssertEqual(try C.grantOpen(recipientX25519PrivateKey: rsk, tenant: tenant, kid: kid, recipientSub: rsub,
                                       blob: mine), lk)
        let granter = C.AccountKeys.generate()
        let mySi = C.grantSigInput(tenant: tenant, kid: kid, recipientSub: rsub, recipientX25519PublicKey: rpk,
                                   granterSub: "g", hpkeBlob: mine)
        try C.verify(publicKey: granter.ed25519PublicKey, message: mySi,
                     signature: C.sign(seed: granter.ed25519Seed, message: mySi))
        assertFails(.decryptionFailed) {   // falscher Empfänger
            _ = try C.grantOpen(recipientX25519PrivateKey: C.AccountKeys.generate().x25519PrivateKey, tenant: tenant,
                                kid: kid, recipientSub: rsub, blob: mine)
        }
        assertFails(.length) {
            _ = try C.grantOpen(recipientX25519PrivateKey: rsk, tenant: tenant, kid: kid, recipientSub: rsub,
                                blob: Data(mine.prefix(47)))
        }
        assertFails(.keyLength) {
            _ = try C.grantSeal(recipientX25519PublicKey: rpk, tenant: tenant, kid: kid, recipientSub: rsub,
                                levelKey: Data(count: 31))
        }

        let i = try obj(v, "invite")
        let pairs = try levelKeys(i["keys"])
        let itenant = try str(i, "tenant"), inviteId = try str(i, "invite_id"), iblob = try hx(i, "blob")
        XCTAssertEqual(try C.inviteSeal(secret: hx(i, "secret"), tenant: itenant, inviteId: inviteId, keys: pairs,
                                        nonce: hx(i, "nonce")), iblob)
        XCTAssertEqual(try C.inviteOpen(secret: C.unb64(str(i, "secret_b64")), tenant: itenant, inviteId: inviteId,
                                        blob: iblob), pairs)
        assertFails(.decryptionFailed) {
            _ = try C.inviteOpen(secret: hx(i, "secret"), tenant: itenant, inviteId: "inv-0002", blob: iblob)
        }
    }

    func testRecord() throws {
        let v = try Self.vectors()
        let r = try obj(v, "record")
        let env = try envelope(r["envelope"])
        let pk = try hx(r, "author_ed25519_pk")
        XCTAssertEqual(Self.hexString(try C.recSigInput(env)), try str(r, "sig_input"))
        try C.verifyRecord(env, authorEd25519PublicKey: pk)

        let lksRaw = try XCTUnwrap(r["level_keys"] as? [String: String])
        var lks: [String: Data] = [:]
        for (k, val) in lksRaw { lks[k] = try Self.hex(val) }
        let expect = try obj(r, "expect")
        let core = try str(expect, "core"), detail = try str(expect, "detail")
        XCTAssertEqual(String(decoding: try C.openPart(env, name: "core", levelKeys: lks), as: UTF8.self), core)
        XCTAssertEqual(String(decoding: try C.openPart(env, name: "detail", levelKeys: lks), as: UTF8.self), detail)
        let acct = (sub: try str(r, "account_sub"), x25519PrivateKey: try hx(r, "account_x25519_sk"))
        XCTAssertEqual(String(decoding: try C.openPart(env, name: "detail", account: acct), as: UTF8.self), detail)
        assertFails(.noMatchingKey, "Freigabe-Empfänger ohne Stufe: core nur mit veh-Schlüssel") {
            _ = try C.openPart(env, name: "core", account: acct)
        }
        assertFails(.signatureInvalid) { try C.verifyRecord(self.envelope(r["fail_signature"]), authorEd25519PublicKey: pk) }
        assertFails(.decryptionFailed) {
            _ = try C.openPart(self.envelope(r["fail_open_core"]), name: "core", levelKeys: lks)
        }
        assertFails(.partMissing) { _ = try C.openPart(env, name: "nix", levelKeys: lks) }
        assertFails(.noMatchingKey) { _ = try C.openPart(env, name: "core") }
        var badVersion = env
        badVersion.v = 2
        assertFails(.envelopeInvalid) { try C.verifyRecord(badVersion, authorEd25519PublicKey: pk) }
        assertFails(.envelopeInvalid) { _ = try C.RecordEnvelope.decode(Data("{\"v\":1}".utf8)) }

        // Deterministisch nachbauen (ohne HPKE-Wrap): gleiche Chiffrate
        let kidVeh = try XCTUnwrap(lks.keys.first { $0.contains("/veh.") })
        let deks = try obj(r, "deks")
        let envCore = try XCTUnwrap(env.parts["core"])
        let again = try C.sealRecord(
            tenant: env.tenant, type: "trip", id: env.id, version: 3, deleted: false, vehicle: env.vehicle,
            period: "2026-12", parts: ["core": Data(core.utf8)],
            wraps: ["core": [.levelKey(kid: kidVeh, key: try XCTUnwrap(lks[kidVeh]))]], author: env.author,
            authorSeed: Data(count: 32), deks: ["core": try hx(deks, "core")],
            nonces: ["core": try C.unb64(envCore.n), "core:\(kidVeh)": try C.unb64(XCTUnwrap(envCore.wraps.first?.n))])
        XCTAssertEqual(again.parts["core"], envCore)
    }

    func testRequestKeys() throws {
        let v = try Self.vectors()
        let q = try obj(v, "request_keys")
        let srvKid = try str(q, "srv_kid"), tenant = try str(q, "tenant"), sub = try str(q, "sub")
        let header = try str(q, "header"), now = try int(q, "now")
        let keys = [srvKid: try hx(q, "server_sk")]
        let expected = Dictionary(uniqueKeysWithValues: try levelKeys(q["keys"]).map { ($0.kid, $0.key) })
        XCTAssertEqual(try C.requestKeysOpen(header: header, serverKeys: keys, tenant: tenant, sub: sub, now: now),
                       expected)
        for failNow in try XCTUnwrap(q["fail_now"] as? [NSNumber]) {
            assertFails(.expiryInvalid, "now \(failNow)") {
                _ = try C.requestKeysOpen(header: header, serverKeys: keys, tenant: tenant, sub: sub,
                                          now: failNow.intValue)
            }
        }
        assertFails(.decryptionFailed) {
            _ = try C.requestKeysOpen(header: header, serverKeys: keys, tenant: tenant, sub: self.str(q, "fail_sub"),
                                      now: now)
        }
        let rest = try XCTUnwrap(header.split(separator: ".", maxSplits: 1).last)
        assertFails(.serverKeyUnknown) {
            _ = try C.requestKeysOpen(header: "srv-unbekannt." + rest, serverKeys: keys, tenant: tenant, sub: sub,
                                      now: now)
        }
        assertFails(.serverKeyUnknown) {
            _ = try C.requestKeysOpen(header: String(rest), serverKeys: keys, tenant: tenant, sub: sub, now: now)
        }

        // Eigener Header an den Vektor-Serverschlüssel
        let pairs = try levelKeys(q["keys"])
        let mine = try C.requestKeysSeal(serverPublicKey: hx(q, "server_pk"), srvKid: srvKid, tenant: tenant,
                                         sub: sub, exp: now + 120, keys: pairs)
        XCTAssertTrue(mine.hasPrefix(srvKid + "."))
        XCTAssertEqual(try C.requestKeysOpen(header: mine, serverKeys: keys, tenant: tenant, sub: sub, now: now),
                       expected)
        assertFails(.expiryInvalid) {
            _ = try C.requestKeysOpen(header: mine, serverKeys: keys, tenant: tenant, sub: sub, now: now + 121)
        }
        let tooLate = try C.requestKeysSeal(serverPublicKey: hx(q, "server_pk"), srvKid: srvKid, tenant: tenant,
                                            sub: sub, exp: now + 301, keys: pairs)
        assertFails(.expiryInvalid) {
            _ = try C.requestKeysOpen(header: tooLate, serverKeys: keys, tenant: tenant, sub: sub, now: now)
        }
    }

    // MARK: - Zufällige Rundläufe

    func testRoundtripRandom() throws {
        let a = C.AccountKeys.generate()
        XCTAssertEqual(try C.AccountKeys(bundle: a.bundle), a)
        let rk = try C.unb64(C.b64(Data(0..<32)))
        let blob = try C.wrapAccount(akb: a.bundle, secret: rk, method: .recovery, sub: "s")
        XCTAssertEqual(try C.AccountKeys(bundle: C.unwrapAccount(blob: blob, secret: rk, method: .recovery, sub: "s")), a)
        XCTAssertEqual(try C.recoveryDecode(C.recoveryEncode(rk)), rk)

        for _ in 0..<20 {
            let r = C.randomBytes(32)
            let code = try C.recoveryEncode(r)
            XCTAssertEqual(code.count, 55 + 10)
            XCTAssertEqual(try C.recoveryDecode(code.lowercased()), r)
        }
        for n in 0..<70 {
            let d = C.randomBytes(n)
            XCTAssertEqual(d.count, n)
            let s = C.b64(d)
            XCTAssertFalse(s.contains("="))
            XCTAssertEqual(try C.unb64(s), d)
        }
        XCTAssertNotEqual(C.randomBytes(32), C.randomBytes(32))

        let pairs = [C.LevelKey(kid: try C.kid(tenant: "t", level: "read", gen: 1), key: C.randomBytes(32)),
                     C.LevelKey(kid: try C.kid(tenant: "t", level: "veh.ü", gen: 7), key: C.randomBytes(32))]
        XCTAssertEqual(pairs[1].kid, "t/veh.ü/7")
        assertFails(.invalidArgument) { _ = try C.kid(tenant: "t", level: "read", gen: 0) }
        let enc = try C.keysEncode(pairs)
        XCTAssertEqual(try C.keysDecode(enc), pairs)
        XCTAssertEqual(try C.keysDecode(Data()), [])
        assertFails(.length) { _ = try C.keysDecode(Data(enc.dropLast())) }
        assertFails(.keyLength) { _ = try C.keysEncode([C.LevelKey(kid: "x", key: Data(count: 16))]) }
        assertFails(.encoding) {
            _ = try C.keysDecode(C.T(.bytes(Data([0xff, 0xfe])), .bytes(Data(count: 32))))
        }

        let secret = C.randomBytes(32)
        let inv = try C.inviteSeal(secret: secret, tenant: "t", inviteId: "inv", keys: pairs)
        XCTAssertEqual(try C.inviteOpen(secret: secret, tenant: "t", inviteId: "inv", blob: inv), pairs)

        // Eintrag mit Stufen- und Konto-Wrap, JSON hin und zurück
        let author = C.AccountKeys.generate()
        let reader = C.AccountKeys.generate()
        let lk = C.randomBytes(32)
        let env = try C.sealRecord(
            tenant: "t", type: "fuel", id: "f-1", version: 0, deleted: true, vehicle: nil, period: nil,
            parts: ["core": Data("{\"km\":1}".utf8), "detail": Data("{}".utf8)],
            wraps: ["core": [.levelKey(kid: "t/veh.x/1", key: lk)],
                    "detail": [.account(sub: "r", x25519PublicKey: reader.x25519PublicKey)]],
            author: "a", authorSeed: author.ed25519Seed)
        let json = try JSONEncoder().encode(env)
        let text = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(text.contains("\"vehicle\":null"), text)
        XCTAssertTrue(text.contains("\"period\":null"), text)
        let back = try C.RecordEnvelope.decode(json)
        XCTAssertEqual(back, env)
        try C.verifyRecord(back, authorEd25519PublicKey: author.ed25519PublicKey)
        assertFails(.signatureInvalid) { try C.verifyRecord(back, authorEd25519PublicKey: reader.ed25519PublicKey) }
        XCTAssertEqual(try C.openPart(back, name: "core", levelKeys: ["t/veh.x/1": lk]), Data("{\"km\":1}".utf8))
        XCTAssertEqual(try C.openPart(back, name: "detail", account: (sub: "r", x25519PrivateKey: reader.x25519PrivateKey)),
                       Data("{}".utf8))
        assertFails(.noMatchingKey) {
            _ = try C.openPart(back, name: "detail", account: (sub: "x", x25519PrivateKey: reader.x25519PrivateKey))
        }
        var tampered = back
        tampered.deleted = false
        assertFails(.signatureInvalid) { try C.verifyRecord(tampered, authorEd25519PublicKey: author.ed25519PublicKey) }
        assertFails(.invalidArgument) {
            _ = try C.sealRecord(tenant: "t", type: "fuel", id: "f", version: -1, deleted: false, vehicle: nil,
                                 period: nil, parts: [:], wraps: [:], author: "a", authorSeed: author.ed25519Seed)
        }
    }

    func testErrorTextsWithoutSecrets() {
        let all: [CryptoV1Error] = [.encoding, .keyLength, .nonceLength, .length, .encryptionFailed, .decryptionFailed,
                                    .signatureInvalid, .accountKeyInvalid, .recoveryCodeInvalid, .envelopeInvalid,
                                    .partMissing, .noMatchingKey, .serverKeyUnknown, .expiryInvalid, .invalidArgument]
        for e in all {
            XCTAssertFalse((e.errorDescription ?? "").isEmpty)
        }
        XCTAssertEqual(CryptoV1Error.recoveryCodeInvalid.errorDescription, "Code falsch")
    }
}
