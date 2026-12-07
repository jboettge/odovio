import Foundation

/// Umschläge verschlüsselter Fahrzeugbücher (Variante B; docs/KRYPTO-FELDER.md, docs/KRYPTO-SPEC.md Kap. 5).
///
/// Reine Funktionen: Inhalt (JSON-Objekt der Felder wie im Klartext-Sync, snake_case) → signierter Umschlag und
/// zurück. Teile, Stufen und Metadaten exakt wie der Server prüft (`server/app/vault_check.py` TYPES,
/// `vault.part_fields`, `e2e_migration.expect`):
/// - `trip`: `core` (Stufe `veh.{v}`) = alle Felder ausser `detail`; `detail` = `privacy.TRIP_FOREIGN_MASKED`
///   (Stufe `priv` bei Kategorie privat/Privatmodus, sonst `read`; dazu `shr.{v}.{driver_sub}`, falls gehalten).
/// - nur `core` (`veh.{v}`): vehicle, odometer, fuel, maintenance, maintenance_item, maintenance_material,
///   attachment, trip_period.
/// - nur `detail`: material_article (`read`, mit Fahrzeugbezug zusätzlich `veh.{v}`), customer, purpose_rule,
///   tax_param (`read`), place (`priv` wenn privat, sonst `read`).
/// Golden-Vektoren: `server/tools/gen_e2e_vectors.py` → `ios/Tests/FahrzeugbuchTests/vectors/e2e-records-v1.json`.
enum E2ERecords {
    typealias C = OdovioCryptoV1

    enum VehicleRule: Equatable { case required, optional, none }

    struct TypeRule: Equatable {
        let parts: [String]
        let vehicle: VehicleRule
        let period: Bool
    }

    /// Felder des Teils `detail` einer Fahrt (= privacy.TRIP_FOREIGN_MASKED).
    static let tripDetailFields: Set<String> = [
        "purpose", "customer_id", "customer_name", "start_label", "end_label", "start_place_id", "end_place_id",
        "note", "suggestion_category", "suggestion_purpose", "suggestion_customer_id", "suggestion_confidence",
        "suggestion_reason", "suggestion_source", "track_hash", "split_of", "storno_reason", "correction_reason",
    ]

    static let coreOnly = ["vehicle", "odometer", "fuel", "maintenance", "maintenance_item", "maintenance_material",
                           "attachment", "trip_period"]

    static func rule(_ type: String) -> TypeRule? {
        if type == "trip" { return TypeRule(parts: ["core", "detail"], vehicle: .required, period: true) }
        if coreOnly.contains(type) {
            return TypeRule(parts: ["core"], vehicle: .required, period: type == "trip_period")
        }
        if type == "material_article" { return TypeRule(parts: ["detail"], vehicle: .optional, period: false) }
        if ["customer", "purpose_rule", "tax_param", "place"].contains(type) {
            return TypeRule(parts: ["detail"], vehicle: .none, period: false)
        }
        return nil
    }

    /// Privat im Sinne von privacy.is_private (Fahrt: Kategorie privat oder Privatmodus; Ort: `private`).
    static func isPrivate(type: String, content: [String: Any]) -> Bool {
        switch type {
        case "trip":
            return (content["category"] as? String) == "private" || (content["private_mode"] as? Bool ?? false)
        case "place":
            return content["private"] as? Bool ?? false
        default:
            return false
        }
    }

    /// Inhalt auf die Teile verteilen (Fahrt: detail = TRIP_FOREIGN_MASKED, core = Rest).
    static func split(type: String, content: [String: Any]) throws -> [String: [String: Any]] {
        guard let r = rule(type) else { throw E2EError.unknownType(type) }
        if r.parts.count == 1 { return [r.parts[0]: content] }
        var core: [String: Any] = [:]
        var detail: [String: Any] = [:]
        for (k, v) in content {
            if tripDetailFields.contains(k) { detail[k] = v } else { core[k] = v }
        }
        return ["core": core, "detail": detail]
    }

    /// Inhalt eines Teils als UTF-8-JSON (sortierte Schlüssel, ohne `\/`).
    static func encodePart(_ dict: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(dict) else { throw E2EError.contentInvalid }
        return try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Stufen-Wraps je Teil mit den aktuell gehaltenen Generationen.
    /// - Fahrt `detail`: Hauptstufe (`priv`/`read`), falls gehalten, und `shr.{v}.{driverSub}`, falls gehalten;
    ///   mindestens eine. Private Fahrt ohne `priv` und ohne `shr` → Fehler (nie auf `read` ausweichen).
    static func wrapKeys(type: String, part: String, content: [String: Any], vehicle: String?, driverSub: String?,
                         keyring: E2EKeyring) throws -> [C.LevelKey] {
        func need(_ level: String) throws -> C.LevelKey {
            guard let k = keyring.current(level) else { throw E2EError.keyMissing(level: level) }
            return k
        }
        if part == "core" {
            guard let vehicle else { throw E2EError.vehicleMissing }
            return [try need("veh.\(vehicle)")]
        }
        let main = isPrivate(type: type, content: content) ? "priv" : "read"
        switch type {
        case "trip":
            guard let vehicle else { throw E2EError.vehicleMissing }
            var out: [C.LevelKey] = []
            if let k = keyring.current(main) { out.append(k) }
            if let driverSub, !driverSub.isEmpty, let k = keyring.current("shr.\(vehicle).\(driverSub)") {
                out.append(k)
            }
            if out.isEmpty { throw E2EError.keyMissing(level: main) }
            return out
        case "place":
            return [try need(main)]
        case "material_article":
            var out = [try need("read")]
            if let vehicle { out.append(try need("veh.\(vehicle)")) }
            return out
        default:
            return [try need("read")]
        }
    }

    /// Metadaten prüfen (wie vault_check._metadata, ohne Server-Zustand).
    static func checkMetadata(type: String, id: String, vehicle: String?, period: String?) throws {
        guard let r = rule(type) else { throw E2EError.unknownType(type) }
        switch r.vehicle {
        case .required: if vehicle == nil { throw E2EError.vehicleMissing }
        case .none: if vehicle != nil { throw E2EError.envelopeMismatch }
        case .optional: break
        }
        if type == "vehicle", vehicle != id { throw E2EError.envelopeMismatch }
        if r.period {
            guard let period, LogbookMonth.isValid(period) else { throw E2EError.periodMissing }
        } else if period != nil {
            throw E2EError.envelopeMismatch
        }
    }

    /// Eintrag versiegeln. `content`: Felder wie im Klartext-Sync (inkl. Begründung `storno_reason` bzw.
    /// `correction_reason`). `deks`/`nonces` nur für Testvektoren.
    static func seal(type: String, id: String, version: Int, deleted: Bool, content: [String: Any],
                     vehicle: String?, period: String?, driverSub: String?, tenant: String, author: String,
                     authorSeed: Data, keyring: E2EKeyring, deks: [String: Data] = [:],
                     nonces: [String: Data] = [:]) throws -> C.RecordEnvelope {
        try checkMetadata(type: type, id: id, vehicle: vehicle, period: period)
        let split = try split(type: type, content: content)
        var parts: [String: Data] = [:]
        var wraps: [String: [C.WrapRecipient]] = [:]
        for (name, fields) in split {
            parts[name] = try encodePart(fields)
            wraps[name] = try wrapKeys(type: type, part: name, content: content, vehicle: vehicle,
                                       driverSub: driverSub, keyring: keyring)
                .map { .levelKey(kid: $0.kid, key: $0.key) }
        }
        return try C.sealRecord(tenant: tenant, type: type, id: id, version: version, deleted: deleted,
                                vehicle: vehicle, period: period, parts: parts, wraps: wraps, author: author,
                                authorSeed: authorSeed, deks: deks, nonces: nonces)
    }

    struct Opened {
        /// Felder aller lesbaren Teile
        var fields: [String: Any]
        /// Teile, für die kein Wrap zu einem gehaltenen Schlüssel gehört
        var masked: Set<String>
    }

    /// Signatur prüfen und alle lesbaren Teile entschlüsseln. Teile ohne gehaltenen Schlüssel → `masked`.
    /// Ungültige Signatur, Entschlüsselungs- oder Inhaltsfehler → throw (kein Teilergebnis).
    static func open(_ env: C.RecordEnvelope, authorEd25519PublicKey: Data, keyring: E2EKeyring) throws -> Opened {
        guard let r = rule(env.type), Set(env.parts.keys) == Set(r.parts) else { throw E2EError.envelopeMismatch }
        guard env.tenant == keyring.tenant else { throw E2EError.envelopeMismatch }
        try C.verifyRecord(env, authorEd25519PublicKey: authorEd25519PublicKey)
        var fields: [String: Any] = [:]
        var masked = Set<String>()
        for name in r.parts.sorted() {
            guard let part = env.parts[name] else { throw E2EError.envelopeMismatch }
            let held = part.wraps.filter { keyring.keys[$0.kid] != nil }
            guard !held.isEmpty else {
                masked.insert(name)
                continue
            }
            let plain = try C.openPart(env, name: name, levelKeys: keyring.keys)
            guard let dict = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
                throw E2EError.contentInvalid
            }
            for (k, v) in dict { fields[k] = v }
        }
        return Opened(fields: fields, masked: masked)
    }

    /// Wraps eines Teils, deren Stufe der Leser grundsätzlich nach Rolle bekommen könnte – für die Anzeige,
    /// warum ein Teil fehlt (Privatfahrt vs. fehlende Zuteilung).
    static func levels(of part: C.RecordPart) -> [String] {
        part.wraps.compactMap { E2EKeyring.parseKid($0.kid)?.level }
    }
}

/// "YYYY-MM" wie der Server (PERIOD_RE).
enum LogbookMonth {
    static func isValid(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 7, b[4] == 45 else { return false }
        let digits = b[0..<4] + b[5..<7]
        guard digits.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return false }
        let m = Int(String(decoding: b[5..<7], as: UTF8.self)) ?? 0
        return (1...12).contains(m)
    }
}

/// Pull eines verschlüsselten Fahrzeugbuchs: `/changes` mit `env` je Eintrag → Klartext-Antwort wie bisher
/// (gleiche Schlüssel, Felder wie der Klartext-Sync), damit der bestehende Merge unverändert bleibt.
enum E2EPull {
    typealias C = OdovioCryptoV1

    /// sync.CHANGE_KEYS
    static let changeKeys: [String: String] = [
        "vehicle": "vehicles", "odometer": "odometer", "fuel": "fuel", "maintenance": "maintenance",
        "maintenance_item": "maintenance_items", "maintenance_material": "maintenance_materials",
        "material_article": "material_articles", "customer": "customers", "place": "places", "trip": "trips",
        "purpose_rule": "purpose_rules", "tax_param": "tax_params", "trip_period": "trip_periods",
        "attachment": "attachments",
    ]

    /// privacy.PRIVATE_PLACE_NAME
    static let privatePlaceName = "Privater Ort"

    struct Result {
        /// Klartext-JSON wie `/changes` eines Klartext-Mandanten
        var data: Data
        /// Enthielt die Seite Umschläge?
        var encrypted: Bool
        /// Einträge ohne lesbaren Pflichtteil (Schlüssel fehlen) – nicht übernommen
        var skipped: Int
        /// Einträge mit ungültiger Signatur/ungültigem Umschlag – nicht übernommen
        var invalid: Int
    }

    /// Autoren aller Umschläge der Seite (für das Nachladen der öffentlichen Schlüssel).
    static func authors(in raw: Data) -> Set<String> {
        guard let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return [] }
        var out = Set<String>()
        for key in changeKeys.values {
            for entry in json[key] as? [[String: Any]] ?? [] {
                if let env = entry["env"] as? [String: Any], let a = env["author"] as? String { out.insert(a) }
            }
        }
        return out
    }

    /// Enthält die Seite Umschläge?
    static func containsEnvelopes(_ raw: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
        return changeKeys.values.contains { key in
            (json[key] as? [[String: Any]] ?? []).contains { $0["env"] != nil && !($0["env"] is NSNull) }
        }
    }

    /// Seite entschlüsseln. `keyring == nil` und Umschläge vorhanden → `E2EError.locked`.
    static func decrypt(_ raw: Data, keyring: E2EKeyring?, authorKeys: [String: Data]) throws -> Result {
        guard var json = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw E2EError.contentInvalid
        }
        var encrypted = false, skipped = 0, invalid = 0
        for (entity, key) in changeKeys {
            guard let list = json[key] as? [[String: Any]] else { continue }
            var out: [[String: Any]] = []
            for entry in list {
                guard let envObj = entry["env"] as? [String: Any] else {
                    out.append(entry)   // Klartext-Eintrag (unverschlüsselter Mandant)
                    continue
                }
                encrypted = true
                guard let keyring else { throw E2EError.locked }
                switch plaintext(entity: entity, entry: entry, envObj: envObj, keyring: keyring,
                                 authorKeys: authorKeys) {
                case .ok(let d): out.append(d)
                case .skipped: skipped += 1
                case .invalid: invalid += 1
                }
            }
            json[key] = out
        }
        return Result(data: try JSONSerialization.data(withJSONObject: json), encrypted: encrypted,
                      skipped: skipped, invalid: invalid)
    }

    enum EntryResult {
        case ok([String: Any])
        case skipped
        case invalid
    }

    /// Eintrag: Umschlag gegen Zeile (Typ, Mandant, id, Version, deleted), Signatur, Teile → Klartext-Objekt.
    static func plaintext(entity: String, entry: [String: Any], envObj: [String: Any], keyring: E2EKeyring,
                          authorKeys: [String: Data]) -> EntryResult {
        guard let envData = try? JSONSerialization.data(withJSONObject: envObj),
              let env = try? C.RecordEnvelope.decode(envData),
              E2ERecords.rule(entity) != nil else { return .invalid }
        let version = (entry["version"] as? NSNumber)?.intValue
        let deleted = entry["deleted"] as? Bool
        guard env.type == entity, env.tenant == keyring.tenant, env.id == entry["id"] as? String,
              env.version == version, env.deleted == deleted else { return .invalid }
        guard let pk = authorKeys[env.author] else { return .invalid }
        let opened: E2ERecords.Opened
        do {
            opened = try E2ERecords.open(env, authorEd25519PublicKey: pk, keyring: keyring)
        } catch {
            return .invalid
        }
        var fields = opened.fields
        if opened.masked.contains("core") { return .skipped }
        if opened.masked.contains("detail") {
            if entity == "trip" {
                for f in E2ERecords.tripDetailFields { fields[f] = NSNull() }   // wie privacy.mask_foreign
            } else if entity == "place",
                      env.parts["detail"].map({ E2ERecords.levels(of: $0).contains("priv") }) ?? false {
                // Privater Ort ohne priv-Schlüssel (Leserolle): wie privacy.mask
                fields = ["name": privatePlaceName, "private": true, "kind": "other", "lat": NSNull(),
                          "lon": NSNull()]
            } else {
                return .skipped
            }
        }
        var out = fields
        // id, version, deleted, created_by, updated_by, Elternverweise, Monat; Belege zusätzlich blob_sha256/blob_size
        // (Chiffrat, lokal in Attachment.blobSha256/blobSize – nötig für spätere Versionen ohne lokale Datei)
        for (k, v) in entry where !["env", "period"].contains(k) {
            out[k] = v
        }
        return .ok(out)
    }
}

/// Belegdateien verschlüsselter Fahrzeugbücher (KRYPTO-FELDER.md Kap. 4): eigener `file_key` (32 Byte, Feld in
/// `core` des Belegs), `n ‖ AEAD(file_key, n, datei, T("odovio-v1 blob", tenant, attachment_id))`.
///
/// Nonce deterministisch aus `file_key` und SHA-256 der Datei: gleiche Datei → gleiches Chiffrat, damit
/// `blob_sha256`/`blob_size` (Metadaten der Op) ohne zwischengespeichertes Chiffrat reproduzierbar bleiben
/// (der Server schreibt sie nach dem Upload fest). Sicher, weil jeder `file_key` zufällig und nur für diesen
/// einen Beleg ist; eine andere Datei ergibt eine andere Nonce.
enum E2EBlob {
    typealias C = OdovioCryptoV1

    static func aad(tenant: String, attachmentId: String) -> Data {
        C.T(.text("odovio-v1 blob"), .text(tenant), .text(attachmentId))
    }

    static func nonce(fileKey: Data, file: Data) -> Data {
        Data(C.hkdf(ikm: fileKey, info: C.T(.text("odovio-v1 blob nonce"), .bytes(C.sha256(file))))
            .prefix(C.nonceLength))
    }

    static func newFileKey() -> Data { C.randomBytes(C.keyLength) }

    static func seal(file: Data, fileKey: Data, tenant: String, attachmentId: String) throws -> Data {
        guard fileKey.count == C.keyLength else { throw CryptoV1Error.keyLength }
        return try C.seal(key: fileKey, plaintext: file, aad: aad(tenant: tenant, attachmentId: attachmentId),
                          nonce: nonce(fileKey: fileKey, file: file))
    }

    static func open(blob: Data, fileKey: Data, tenant: String, attachmentId: String) throws -> Data {
        try C.open(key: fileKey, blob: blob, aad: aad(tenant: tenant, attachmentId: attachmentId))
    }
}
