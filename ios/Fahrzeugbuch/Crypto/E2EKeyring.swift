import Foundation

/// Fehler der Ende-zu-Ende-Verschlüsselung (Variante B) ausserhalb der reinen Krypto-Suite. Texte auf Deutsch,
/// nie mit Schlüssel- oder Klartext-Inhalten.
enum E2EError: Error, Equatable, LocalizedError {
    /// Kontoschlüssel nicht im Speicher (App noch nicht entsperrt)
    case locked
    /// Für die Stufe ist kein Schlüssel zugeteilt
    case keyMissing(level: String)
    case unknownType(String)
    case vehicleMissing
    case periodMissing
    case contentInvalid
    case authorUnknown
    case envelopeMismatch
    case noAccountKeys

    var errorDescription: String? {
        switch self {
        case .locked:
            return "Verschlüsselung gesperrt – bitte in den Einstellungen entsperren."
        case .keyMissing(let level):
            return "Schlüssel für «\(E2EKeyring.levelLabel(level))» nicht zugeteilt – bitte einen Verwalter um "
                + "die Freigabe bitten."
        case .unknownType(let t):
            return "Unbekannter Eintragstyp (\(t))."
        case .vehicleMissing:
            return "Fahrzeug des Eintrags fehlt."
        case .periodMissing:
            return "Monat des Eintrags fehlt."
        case .contentInvalid:
            return "Verschlüsselter Inhalt ungültig."
        case .authorUnknown:
            return "Autor des Eintrags ohne Kontoschlüssel."
        case .envelopeMismatch:
            return "Umschlag passt nicht zum Eintrag."
        case .noAccountKeys:
            return "Für dieses Konto sind noch keine Schlüssel eingerichtet."
        }
    }
}

/// Stufenschlüssel eines Mandanten (docs/KRYPTO-SPEC.md Kap. 4, docs/KRYPTO-FELDER.md Kap. 3).
/// `kid = "{tenant}/{level}/{gen}"`; die aktuelle Generation einer Stufe ist die höchste gehaltene.
struct E2EKeyring: Equatable {
    let tenant: String
    /// kid → Stufenschlüssel (32 Byte)
    private(set) var keys: [String: Data] = [:]

    init(tenant: String, keys: [String: Data] = [:]) {
        self.tenant = tenant
        for (kid, key) in keys { insert(kid: kid, key: key) }
    }

    struct KidParts: Equatable {
        let tenant: String
        let level: String
        let gen: Int
    }

    /// `"{tenant}/{level}/{gen}"` zerlegen (gen ≥ 1, Ziffern ohne führende Null).
    static func parseKid(_ kid: String) -> KidParts? {
        let parts = kid.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[2].allSatisfy({ $0.isASCII && $0.isNumber }), !parts[2].hasPrefix("0"),
              let gen = Int(parts[2]), gen >= 1 else { return nil }
        return KidParts(tenant: parts[0], level: parts[1], gen: gen)
    }

    /// Schlüssel aufnehmen (nur dieses Mandanten, 32 Byte).
    @discardableResult
    mutating func insert(kid: String, key: Data) -> Bool {
        guard let p = Self.parseKid(kid), p.tenant == tenant, key.count == OdovioCryptoV1.keyLength else {
            return false
        }
        keys[kid] = key
        return true
    }

    var isEmpty: Bool { keys.isEmpty }

    /// Höchste gehaltene Generation der Stufe.
    func current(_ level: String) -> OdovioCryptoV1.LevelKey? {
        var best: (gen: Int, kid: String)?
        for kid in keys.keys {
            guard let p = Self.parseKid(kid), p.level == level else { continue }
            if best == nil || p.gen > best!.gen { best = (p.gen, kid) }
        }
        guard let best, let key = keys[best.kid] else { return nil }
        return OdovioCryptoV1.LevelKey(kid: best.kid, key: key)
    }

    func holds(_ level: String) -> Bool { current(level) != nil }

    /// Alle Schlüssel (sortiert nach kid), z. B. für `Odovio-Keys`.
    var levelKeys: [OdovioCryptoV1.LevelKey] {
        keys.keys.sorted().compactMap { kid in keys[kid].map { OdovioCryptoV1.LevelKey(kid: kid, key: $0) } }
    }

    /// Gehaltene Stufen (ohne Generation)
    var levels: Set<String> { Set(keys.keys.compactMap { Self.parseKid($0)?.level }) }

    /// Kennung des Schlüsselbunds ohne Schlüsselinhalte (Änderung erkennen: neue Zuteilungen → Vollabgleich).
    var fingerprint: String {
        OdovioCryptoV1.b64(OdovioCryptoV1.sha256(Data(keys.keys.sorted().joined(separator: "\n").utf8)))
    }

    /// Anzeige einer Stufe („Lesen“, „Privat“, „Fahrzeug“, „Freigabe“).
    static func levelLabel(_ level: String) -> String {
        if level == "read" { return "Lesen" }
        if level == "priv" { return "Privat" }
        if level.hasPrefix("veh.") { return "Fahrzeug" }
        if level.hasPrefix("shr.") { return "Fahrzeugfreigabe" }
        return level
    }
}

/// Zuteilung eines Stufenschlüssels (GET /api/v2/crypto/tenants/{t}/grants, snake_case).
struct E2EGrantRecord: Codable, Equatable {
    var id: String
    var kid: String
    var recipientSub: String
    var granterSub: String
    var hpke: String
    var sig: String
    var createdAt: String?
}

/// Neue Zuteilung (POST …/grants, nur Verwalter).
struct E2EGrantPost: Codable, Equatable {
    var kid: String
    var recipientSub: String
    var hpke: String
    var sig: String
}

/// Zuteilungen öffnen und erzeugen (rein, ohne I/O).
enum E2EGrants {
    typealias C = OdovioCryptoV1

    struct Opened {
        var keyring: E2EKeyring
        /// Zuteilungen, die nicht geprüft/geöffnet werden konnten (kid, Grund) – nie Schlüsselinhalte
        var rejected: [(kid: String, reason: String)]
    }

    /// Eigene Zuteilungen eines Mandanten öffnen: Empfänger = ich, kid dieses Mandanten, Signatur des Zuteilenden
    /// (ed25519_pk aus `granterKeys`) über grant_sig_input mit meinem X25519-Schlüssel, dann HPKE öffnen.
    /// Zuteilungen ohne bekannten Zuteilenden bzw. mit ungültiger Signatur werden verworfen (nie ungeprüft übernommen).
    static func open(_ grants: [E2EGrantRecord], tenant: String, me: String, account: C.AccountKeys,
                     granterKeys: [String: Data]) -> Opened {
        var ring = E2EKeyring(tenant: tenant)
        var rejected: [(kid: String, reason: String)] = []
        for g in grants {
            guard g.recipientSub == me else { continue }
            guard let p = E2EKeyring.parseKid(g.kid), p.tenant == tenant else {
                rejected.append((g.kid, "kid ungültig"))
                continue
            }
            guard let granterPK = granterKeys[g.granterSub] else {
                rejected.append((g.kid, "Zuteilender unbekannt"))
                continue
            }
            do {
                let hpke = try C.unb64(g.hpke)
                let input = C.grantSigInput(tenant: tenant, kid: g.kid, recipientSub: me,
                                            recipientX25519PublicKey: account.x25519PublicKey,
                                            granterSub: g.granterSub, hpkeBlob: hpke)
                try C.verify(publicKey: granterPK, message: input, signature: try C.unb64(g.sig))
                let lk = try C.grantOpen(recipientX25519PrivateKey: account.x25519PrivateKey, tenant: tenant,
                                         kid: g.kid, recipientSub: me, blob: hpke)
                guard ring.insert(kid: g.kid, key: lk) else {
                    rejected.append((g.kid, "Schlüssel ungültig"))
                    continue
                }
            } catch {
                rejected.append((g.kid, (error as? CryptoV1Error)?.errorDescription ?? "ungültig"))
            }
        }
        return Opened(keyring: ring, rejected: rejected)
    }

    /// Zuteilung erzeugen (Verwalter): HPKE an den Empfänger, Signatur des Zuteilenden.
    static func make(levelKey: C.LevelKey, tenant: String, recipientSub: String, recipientX25519PublicKey: Data,
                     granterSub: String, granterSeed: Data) throws -> E2EGrantPost {
        let hpke = try C.grantSeal(recipientX25519PublicKey: recipientX25519PublicKey, tenant: tenant,
                                   kid: levelKey.kid, recipientSub: recipientSub, levelKey: levelKey.key)
        let input = C.grantSigInput(tenant: tenant, kid: levelKey.kid, recipientSub: recipientSub,
                                    recipientX25519PublicKey: recipientX25519PublicKey, granterSub: granterSub,
                                    hpkeBlob: hpke)
        return E2EGrantPost(kid: levelKey.kid, recipientSub: recipientSub, hpke: C.b64(hpke),
                            sig: C.b64(try C.sign(seed: granterSeed, message: input)))
    }

    /// Stufen, die einem Mitglied nach Rolle zustehen (wie app.e2e.entitled für Mitglieder; Freigabe-Empfänger
    /// kennt der Client nicht – ShareOut ohne sub).
    static func memberEntitled(level: String, role: String?) -> Bool {
        guard let role else { return false }
        let writes = role == "write" || role == "admin"
        if level == "read" || level.hasPrefix("veh.") { return true }
        if level == "priv" || level.hasPrefix("shr.") { return writes }
        return false
    }

    /// Fehlende Zuteilungen an Mitglieder planen: je gehaltene aktuelle Stufe und berechtigtes Mitglied mit
    /// Kontoschlüssel, das diese kid noch nicht hat. `existing`: aktive Zuteilungen (`?all=1`) als (kid, sub).
    static func plan(keyring: E2EKeyring, members: [(sub: String, role: String?)], memberKeys: [String: Data],
                     existing: Set<String>, me: String) -> [(levelKey: C.LevelKey, sub: String)] {
        var out: [(levelKey: C.LevelKey, sub: String)] = []
        for level in keyring.levels.sorted() {
            guard let lk = keyring.current(level) else { continue }
            for m in members where m.sub != me && memberKeys[m.sub] != nil {
                guard memberEntitled(level: level, role: m.role), !existing.contains("\(lk.kid)\n\(m.sub)") else {
                    continue
                }
                out.append((lk, m.sub))
            }
        }
        return out
    }
}
