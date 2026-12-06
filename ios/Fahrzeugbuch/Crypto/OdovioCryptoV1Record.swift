import Foundation

// Einträge (Kap. 5) und Schlüssel an den Server (Kap. 6) der Krypto-Suite odovio-v1.
extension OdovioCryptoV1 {
    // MARK: - Umschlag

    /// Wrap eines Datenschlüssels: Stufenschlüssel (`kid`, `n`, `ct`) oder Konto (`kid = "acct:{sub}"`, `hpke`).
    struct RecordWrap: Codable, Equatable {
        var kid: String
        var n: String?
        var ct: String?
        var hpke: String?

        init(kid: String, n: String? = nil, ct: String? = nil, hpke: String? = nil) {
            self.kid = kid
            self.n = n
            self.ct = ct
            self.hpke = hpke
        }

        private enum CodingKeys: String, CodingKey { case kid, n, ct, hpke }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kid = try c.decodeIfPresent(String.self, forKey: .kid) ?? ""
            n = try c.decodeIfPresent(String.self, forKey: .n)
            ct = try c.decodeIfPresent(String.self, forKey: .ct)
            hpke = try c.decodeIfPresent(String.self, forKey: .hpke)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(kid, forKey: .kid)
            try c.encodeIfPresent(n, forKey: .n)
            try c.encodeIfPresent(ct, forKey: .ct)
            try c.encodeIfPresent(hpke, forKey: .hpke)
        }
    }

    /// Verschlüsselter Teil (`core`, `detail`, …): Nonce und `ct ‖ tag` als b64, dazu die Wraps des DEK.
    struct RecordPart: Codable, Equatable {
        var n: String
        var ct: String
        var wraps: [RecordWrap]

        init(n: String, ct: String, wraps: [RecordWrap]) {
            self.n = n
            self.ct = ct
            self.wraps = wraps
        }

        private enum CodingKeys: String, CodingKey { case n, ct, wraps }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            n = try c.decode(String.self, forKey: .n)
            ct = try c.decode(String.self, forKey: .ct)
            wraps = try c.decodeIfPresent([RecordWrap].self, forKey: .wraps) ?? []
        }
    }

    /// Umschlag eines Eintrags (je Version), JSON wie in docs/KRYPTO-SPEC.md Kap. 5.
    struct RecordEnvelope: Codable, Equatable {
        var v: Int
        var tenant: String
        var type: String
        var id: String
        var version: Int
        var deleted: Bool
        var vehicle: String?
        var period: String?
        var parts: [String: RecordPart]
        var author: String
        var sig: String

        private enum CodingKeys: String, CodingKey {
            case v, tenant, type, id, version, deleted, vehicle, period, parts, author, sig
        }

        init(v: Int = 1, tenant: String, type: String, id: String, version: Int, deleted: Bool, vehicle: String?,
             period: String?, parts: [String: RecordPart], author: String, sig: String) {
            self.v = v
            self.tenant = tenant
            self.type = type
            self.id = id
            self.version = version
            self.deleted = deleted
            self.vehicle = vehicle
            self.period = period
            self.parts = parts
            self.author = author
            self.sig = sig
        }

        /// `vehicle`/`period` werden wie in der Referenz immer geschrieben (`null`, falls leer).
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(v, forKey: .v)
            try c.encode(tenant, forKey: .tenant)
            try c.encode(type, forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(version, forKey: .version)
            try c.encode(deleted, forKey: .deleted)
            if let vehicle { try c.encode(vehicle, forKey: .vehicle) } else { try c.encodeNil(forKey: .vehicle) }
            if let period { try c.encode(period, forKey: .period) } else { try c.encodeNil(forKey: .period) }
            try c.encode(parts, forKey: .parts)
            try c.encode(author, forKey: .author)
            try c.encode(sig, forKey: .sig)
        }

        /// JSON → Umschlag; jedes Strukturproblem → `CryptoV1Error.envelopeInvalid`.
        static func decode(_ data: Data) throws -> RecordEnvelope {
            do {
                return try JSONDecoder().decode(RecordEnvelope.self, from: data)
            } catch {
                throw CryptoV1Error.envelopeInvalid
            }
        }
    }

    /// Empfänger eines DEK-Wraps beim Versiegeln.
    enum WrapRecipient {
        /// Stufenschlüssel (`kid`, `LK`).
        case levelKey(kid: String, key: Data)
        /// Konto ohne Stufenschlüssel (z. B. Freigabe-Empfänger, eigene Details): `sub` und X25519-Public-Key.
        case account(sub: String, x25519PublicKey: Data)
    }

    // MARK: - Rahmungen

    static func recordAAD(tenant: String, type: String, id: String, version: Int, part: String) throws -> Data {
        T(.text("odovio-v1 rec"), .text(tenant), .text(type), .text(id), try number(version), .text(part))
    }

    static func dekAAD(tenant: String, type: String, id: String, version: Int, part: String,
                       kid: String) throws -> Data {
        T(.text("odovio-v1 dek"), .text(tenant), .text(type), .text(id), try number(version), .text(part),
          .text(kid))
    }

    static func dekAccountInfo(tenant: String, type: String, id: String, version: Int, part: String,
                               sub: String) throws -> Data {
        T(.text("odovio-v1 dek-acct"), .text(tenant), .text(type), .text(id), try number(version), .text(part),
          .text(sub))
    }

    /// Teilnamen nach Codepunkten sortiert (wie Python `sorted`, unabhängig von Swifts String-Vergleich).
    private static func sortedPartNames(_ parts: [String: RecordPart]) -> [String] {
        parts.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
    }

    /// `T("odovio-v1 rec-sig", tenant, type, id, version, deleted ? "1" : "0", vehicle ?? "", period ?? "",
    ///    für jeden Teil nach Name sortiert: name, n, ct)` – `n`/`ct` als Bytes (dekodiert).
    static func recSigInput(_ env: RecordEnvelope) throws -> Data {
        var items: [TItem] = [.text("odovio-v1 rec-sig"), .text(env.tenant), .text(env.type), .text(env.id),
                              try number(env.version), .text(env.deleted ? "1" : "0"), .text(env.vehicle ?? ""),
                              .text(env.period ?? "")]
        for name in sortedPartNames(env.parts) {
            guard let p = env.parts[name] else { continue }
            items.append(.text(name))
            items.append(.bytes(try unb64(p.n)))
            items.append(.bytes(try unb64(p.ct)))
        }
        return frame(items)
    }

    private static func checkEnvelope(_ env: RecordEnvelope) throws {
        guard env.v == 1, env.version >= 0 else { throw CryptoV1Error.envelopeInvalid }
    }

    // MARK: - Versiegeln, Prüfen, Öffnen

    /// Eintrag versiegeln. `parts`: Name → Klartext (UTF-8-JSON des Teils). `wraps`: Name → Empfänger des DEK.
    /// `deks`/`nonces` nur für Testvektoren (Nonce-Schlüssel: Teilname bzw. "{teil}:{kid}" für Stufen-Wraps).
    static func sealRecord(tenant: String, type: String, id: String, version: Int, deleted: Bool, vehicle: String?,
                           period: String?, parts: [String: Data], wraps: [String: [WrapRecipient]], author: String,
                           authorSeed: Data, deks: [String: Data] = [:],
                           nonces: [String: Data] = [:]) throws -> RecordEnvelope {
        _ = try number(version)   // negative Version → invalidArgument (wie die Referenz)
        var env = RecordEnvelope(tenant: tenant, type: type, id: id, version: version, deleted: deleted,
                                 vehicle: vehicle, period: period, parts: [:], author: author, sig: "")
        for (name, plaintext) in parts {
            let dek = deks[name] ?? randomBytes(keyLength)
            let blob = [UInt8](try seal(key: dek, plaintext: plaintext,
                                        aad: recordAAD(tenant: tenant, type: type, id: id, version: version,
                                                       part: name),
                                        nonce: nonces[name]))
            var wl: [RecordWrap] = []
            for w in wraps[name] ?? [] {
                switch w {
                case .levelKey(let kid, let lk):
                    let wb = [UInt8](try seal(key: lk, plaintext: dek,
                                              aad: dekAAD(tenant: tenant, type: type, id: id, version: version,
                                                          part: name, kid: kid),
                                              nonce: nonces["\(name):\(kid)"]))
                    wl.append(RecordWrap(kid: kid, n: b64(Data(wb[0..<nonceLength])),
                                         ct: b64(Data(wb[nonceLength...]))))
                case .account(let sub, let pk):
                    let info = try dekAccountInfo(tenant: tenant, type: type, id: id, version: version, part: name,
                                                  sub: sub)
                    wl.append(RecordWrap(kid: "acct:\(sub)", hpke: b64(try hpkeSeal(publicKey: pk, info: info,
                                                                                     plaintext: dek))))
                }
            }
            env.parts[name] = RecordPart(n: b64(Data(blob[0..<nonceLength])), ct: b64(Data(blob[nonceLength...])),
                                         wraps: wl)
        }
        env.sig = b64(try sign(seed: authorSeed, message: recSigInput(env)))
        return env
    }

    /// Signatur des Autors prüfen (der Aufrufer stellt sicher, dass der Schlüssel zu `env.author` gehört).
    static func verifyRecord(_ env: RecordEnvelope, authorEd25519PublicKey: Data) throws {
        try checkEnvelope(env)
        try verify(publicKey: authorEd25519PublicKey, message: recSigInput(env), signature: unb64(env.sig))
    }

    /// Teil entschlüsseln mit einem passenden Stufenschlüssel (`kid` → `LK`) oder dem Kontoschlüssel
    /// (`sub`, X25519-Privatschlüssel). Der erste passende Wrap entscheidet. Die Signatur prüft der Aufrufer
    /// vorher (`verifyRecord`).
    static func openPart(_ env: RecordEnvelope, name: String, levelKeys: [String: Data] = [:],
                         account: (sub: String, x25519PrivateKey: Data)? = nil) throws -> Data {
        try checkEnvelope(env)
        guard let p = env.parts[name] else { throw CryptoV1Error.partMissing }
        let (t, typ, rid, ver) = (env.tenant, env.type, env.id, env.version)
        var dek: Data?
        for w in p.wraps {
            if let lk = levelKeys[w.kid], let ct = w.ct {
                guard let n = w.n else { throw CryptoV1Error.envelopeInvalid }
                dek = try open(key: lk, blob: unb64(n) + unb64(ct),
                               aad: dekAAD(tenant: t, type: typ, id: rid, version: ver, part: name, kid: w.kid))
                break
            }
            if let account, w.kid == "acct:\(account.sub)", let h = w.hpke {
                dek = try hpkeOpen(privateKey: account.x25519PrivateKey,
                                   info: dekAccountInfo(tenant: t, type: typ, id: rid, version: ver, part: name,
                                                        sub: account.sub),
                                   blob: unb64(h))
                break
            }
        }
        guard let dek, dek.count == keyLength else { throw CryptoV1Error.noMatchingKey }
        return try open(key: dek, blob: unb64(p.n) + unb64(p.ct),
                        aad: recordAAD(tenant: t, type: typ, id: rid, version: ver, part: name))
    }

    // MARK: - Schlüssel an den Server (Kap. 6)

    static let maxRequestKeyTTL = 300

    static func requestKeysInfo(tenant: String, sub: String, srvKid: String) -> Data {
        T(.text("odovio-v1 request-keys"), .text(tenant), .text(sub), .text(srvKid))
    }

    /// Header `Odovio-Keys: {srv_kid}.{b64(hpke)}` mit `pt = lp(exp) ‖ KEYS(…)`; `exp` = Unix-Sekunden,
    /// höchstens jetzt + 300.
    static func requestKeysSeal(serverPublicKey: Data, srvKid: String, tenant: String, sub: String, exp: Int,
                                keys: [LevelKey]) throws -> String {
        var pt = lp(try number(exp))
        pt.append(try keysEncode(keys))
        let blob = try hpkeSeal(publicKey: serverPublicKey,
                                info: requestKeysInfo(tenant: tenant, sub: sub, srvKid: srvKid), plaintext: pt)
        return "\(srvKid).\(b64(blob))"
    }

    /// Gegenstück (Server-Seite, für Tests und Vollständigkeit): Header → `[kid: LK]`.
    /// `serverKeys`: `srv_kid` → X25519-Privatschlüssel (aktuell und vorheriger).
    static func requestKeysOpen(header: String, serverKeys: [String: Data], tenant: String, sub: String,
                                now: Int) throws -> [String: Data] {
        guard let dot = header.firstIndex(of: ".") else { throw CryptoV1Error.serverKeyUnknown }
        let srvKid = String(header[..<dot])
        guard let sk = serverKeys[srvKid] else { throw CryptoV1Error.serverKeyUnknown }
        let blob = try unb64(String(header[header.index(after: dot)...]))
        let pt = [UInt8](try hpkeOpen(privateKey: sk, info: requestKeysInfo(tenant: tenant, sub: sub, srvKid: srvKid),
                                      blob: blob))
        guard pt.count >= 4 else { throw CryptoV1Error.length }
        let n = Int(readU32(pt, at: 0))
        guard n >= 1, n <= pt.count - 4 else { throw CryptoV1Error.expiryInvalid }
        let expBytes = pt[4..<(4 + n)]
        guard expBytes.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let exp = Int(String(decoding: expBytes, as: UTF8.self))
        else { throw CryptoV1Error.expiryInvalid }
        // exp ≥ 0 (nur Ziffern) → kein Überlauf bei exp - TTL
        guard exp >= now, exp - maxRequestKeyTTL <= now else { throw CryptoV1Error.expiryInvalid }
        var out: [String: Data] = [:]
        for k in try keysDecode(Data(pt[(4 + n)...])) { out[k.kid] = k.key }
        return out
    }
}
