import XCTest
@testable import Fahrzeugbuch

/// Variante B: Umschlag-Bau gegen die Golden-Vektoren des Servers (docs/crypto/e2e-records-v1.json, erzeugt von
/// server/tools/gen_e2e_vectors.py; Kopie in `vectors/`, Gleichheit prüft die CI), Entschlüsseln beim Pull,
/// Zuteilungen/Schlüsselbund und Wiederherstellung. Ohne UIKit – läuft auch mit swift-crypto unter Linux.
final class E2ERecordsTests: XCTestCase {
    private typealias C = OdovioCryptoV1

    // MARK: - Hilfen

    private static func vectors() throws -> [String: Any] {
        let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("vectors").appendingPathComponent("e2e-records-v1.json")
        var data = try? Data(contentsOf: local)
        if data == nil, let url = Bundle(for: E2ERecordsTests.self).url(forResource: "e2e-records-v1",
                                                                         withExtension: "json") {
            data = try? Data(contentsOf: url)
        }
        let d = try XCTUnwrap(data, "Testvektor e2e-records-v1.json fehlt")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: d) as? [String: Any])
    }

    private static func hex(_ s: String) -> Data {
        var out = Data()
        var it = s.utf8.makeIterator()
        func nib(_ c: UInt8) -> UInt8 { c <= 57 ? c - 48 : (c | 32) - 87 }
        while let a = it.next(), let b = it.next() { out.append(nib(a) << 4 | nib(b)) }
        return out
    }

    private static func hexMap(_ any: Any?) -> [String: Data] {
        (any as? [String: String] ?? [:]).mapValues(hex)
    }

    private static func envelope(_ obj: Any?) throws -> C.RecordEnvelope {
        try C.RecordEnvelope.decode(try JSONSerialization.data(withJSONObject: try XCTUnwrap(obj)))
    }

    /// Gleicher JSON-Inhalt (kanonisch serialisiert; unabhängig von Bool/NSNumber-Bridging der Plattform).
    private static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        func canon(_ d: [String: Any]) -> Data? { try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) }
        guard let x = canon(a), let y = canon(b) else { return false }
        return x == y
    }

    private struct Fixture {
        let tenant: String
        let author: String
        let seed: Data
        let pk: Data
        let keyring: E2EKeyring
        let cases: [[String: Any]]
    }

    private func fixture() throws -> Fixture {
        let v = try Self.vectors()
        let tenant = try XCTUnwrap(v["tenant"] as? String)
        return Fixture(tenant: tenant, author: try XCTUnwrap(v["author"] as? String),
                       seed: Self.hex(try XCTUnwrap(v["author_ed25519_seed"] as? String)),
                       pk: Self.hex(try XCTUnwrap(v["author_ed25519_pk"] as? String)),
                       keyring: E2EKeyring(tenant: tenant, keys: Self.hexMap(v["level_keys"])),
                       cases: try XCTUnwrap(v["cases"] as? [[String: Any]]))
    }

    // MARK: - Golden-Vektoren

    func testTripDetailFieldsMatchServer() throws {
        let v = try Self.vectors()
        XCTAssertEqual(Set(try XCTUnwrap(v["trip_detail_fields"] as? [String])), E2ERecords.tripDetailFields)
    }

    /// Umschläge des Servers (Python) prüfen und öffnen: Inhalt = Vektor-Inhalt, Teile/Felder wie erwartet.
    func testOpenServerEnvelopes() throws {
        let f = try fixture()
        XCTAssertEqual(f.cases.count, 11)
        for c in f.cases {
            let name = c["name"] as? String ?? "?"
            let env = try Self.envelope(c["envelope"])
            let opened = try E2ERecords.open(env, authorEd25519PublicKey: f.pk, keyring: f.keyring)
            XCTAssertTrue(opened.masked.isEmpty, name)
            XCTAssertTrue(Self.same(opened.fields, try XCTUnwrap(c["content"] as? [String: Any])), name)
            let parts = try XCTUnwrap(c["parts"] as? [String: [String: Any]])
            XCTAssertEqual(Set(parts.keys), Set(E2ERecords.rule(env.type)?.parts ?? []), name)
        }
    }

    /// Eigener Umschlag-Bau mit denselben DEKs/Nonces: Metadaten, Teile, Felder je Teil und Stufen (kids) wie der
    /// Server; Teil-Klartext byte-gleich → ganzer Umschlag (ohne Signatur) byte-gleich. Signatur gültig.
    func testSealMatchesServerVectors() throws {
        let f = try fixture()
        var identical = 0
        for c in f.cases {
            let name = c["name"] as? String ?? "?"
            let type = try XCTUnwrap(c["type"] as? String)
            let content = try XCTUnwrap(c["content"] as? [String: Any])
            let parts = try XCTUnwrap(c["parts"] as? [String: [String: Any]])
            let env = try E2ERecords.seal(
                type: type, id: try XCTUnwrap(c["id"] as? String), version: try XCTUnwrap(c["version"] as? Int),
                deleted: try XCTUnwrap(c["deleted"] as? Bool), content: content, vehicle: c["vehicle"] as? String,
                period: c["period"] as? String, driverSub: c["driver_sub"] as? String, tenant: f.tenant,
                author: f.author, authorSeed: f.seed, keyring: f.keyring, deks: Self.hexMap(c["deks"]),
                nonces: Self.hexMap(c["nonces"]))
            let py = try Self.envelope(c["envelope"])
            XCTAssertEqual(env.vehicle, py.vehicle, name)
            XCTAssertEqual(env.period, py.period, name)
            XCTAssertEqual(Set(env.parts.keys), Set(parts.keys), name)
            for (part, exp) in parts {
                let mine = try XCTUnwrap(env.parts[part], name)
                XCTAssertEqual(mine.wraps.map(\.kid), exp["kids"] as? [String], "\(name).\(part)")
                XCTAssertEqual(mine.wraps, py.parts[part]?.wraps, "\(name).\(part): Wraps")
                XCTAssertEqual(mine.n, py.parts[part]?.n, name)
                let plain = try C.openPart(env, name: part, levelKeys: f.keyring.keys)
                let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
                XCTAssertEqual(Set(dict.keys), Set(exp["fields"] as? [String] ?? []), "\(name).\(part): Felder")
                let expected = try XCTUnwrap(exp["plaintext"] as? String)
                let expectedDict = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? [String: Any])
                XCTAssertTrue(Self.same(dict, expectedDict), "\(name).\(part)")
                if plain == Data(expected.utf8) {
                    XCTAssertEqual(mine.ct, py.parts[part]?.ct, "\(name).\(part): Chiffrat")
                }
            }
            XCTAssertNoThrow(try C.verifyRecord(env, authorEd25519PublicKey: f.pk), name)
            var unsignedMine = env, unsignedPy = py
            unsignedMine.sig = ""
            unsignedPy.sig = ""
            if env.parts.keys.allSatisfy({ env.parts[$0]?.ct == py.parts[$0]?.ct }) {
                XCTAssertEqual(unsignedMine, unsignedPy, name)
                XCTAssertEqual(try C.recSigInput(env), try C.recSigInput(py), name)
                identical += 1
            }
        }
        // Mindestens die Fälle ohne Gleitkommazahlen serialisieren byte-gleich wie der Server-Generator
        XCTAssertGreaterThanOrEqual(identical, 4)
    }

    func testSealRejectsMissingKeysAndBadMetadata() throws {
        let f = try fixture()
        let trip = try XCTUnwrap(f.cases.first { $0["name"] as? String == "trip_private" })
        let content = try XCTUnwrap(trip["content"] as? [String: Any])
        let vehicle = try XCTUnwrap(trip["vehicle"] as? String)
        // Ohne priv (Leserolle) keine Privatfahrt – nie auf read ausweichen
        var ring = E2EKeyring(tenant: f.tenant)
        for k in f.keyring.levelKeys where !k.kid.contains("/priv/") { ring.insert(kid: k.kid, key: k.key) }
        XCTAssertThrowsError(try E2ERecords.seal(
            type: "trip", id: UUID().uuidString.lowercased(), version: 1, deleted: false, content: content,
            vehicle: vehicle, period: "2026-12", driverSub: nil, tenant: f.tenant, author: f.author,
            authorSeed: f.seed, keyring: ring)) { XCTAssertEqual($0 as? E2EError, .keyMissing(level: "priv")) }
        // Fahrt ohne Monat
        XCTAssertThrowsError(try E2ERecords.seal(
            type: "trip", id: UUID().uuidString.lowercased(), version: 1, deleted: false, content: content,
            vehicle: vehicle, period: nil, driverSub: nil, tenant: f.tenant, author: f.author,
            authorSeed: f.seed, keyring: f.keyring)) { XCTAssertEqual($0 as? E2EError, .periodMissing) }
        // Kunde mit Fahrzeug
        XCTAssertThrowsError(try E2ERecords.seal(
            type: "customer", id: UUID().uuidString.lowercased(), version: 1, deleted: false,
            content: ["name": "X"], vehicle: vehicle, period: nil, driverSub: nil, tenant: f.tenant,
            author: f.author, authorSeed: f.seed, keyring: f.keyring))
        // Fahrzeug: vehicle = eigene id
        XCTAssertThrowsError(try E2ERecords.seal(
            type: "vehicle", id: UUID().uuidString.lowercased(), version: 1, deleted: false,
            content: ["name": "X"], vehicle: vehicle, period: nil, driverSub: nil, tenant: f.tenant,
            author: f.author, authorSeed: f.seed, keyring: f.keyring))
    }

    /// Freigabe-Empfänger als Autor: detail nur mit shr (hält weder read noch priv).
    func testShareRecipientTripUsesOnlyShr() throws {
        let f = try fixture()
        let trip = try XCTUnwrap(f.cases.first { $0["name"] as? String == "trip_business" })
        let vehicle = try XCTUnwrap(trip["vehicle"] as? String)
        let driver = try XCTUnwrap(trip["driver_sub"] as? String)
        var ring = E2EKeyring(tenant: f.tenant)
        for k in f.keyring.levelKeys where k.kid.contains("/veh.") || k.kid.contains("/shr.") {
            ring.insert(kid: k.kid, key: k.key)
        }
        let env = try E2ERecords.seal(
            type: "trip", id: UUID().uuidString.lowercased(), version: 1, deleted: false,
            content: try XCTUnwrap(trip["content"] as? [String: Any]), vehicle: vehicle, period: "2026-11",
            driverSub: driver, tenant: f.tenant, author: f.author, authorSeed: f.seed, keyring: ring)
        XCTAssertEqual(env.parts["detail"]?.wraps.map(\.kid), ["\(f.tenant)/shr.\(vehicle).\(driver)/1"])
        XCTAssertEqual(env.parts["core"]?.wraps.map(\.kid), ["\(f.tenant)/veh.\(vehicle)/1"])
    }

    // MARK: - Pull

    private func changesPage(_ entries: [String: [[String: Any]]]) throws -> Data {
        var page: [String: Any] = ["cursor": 42, "has_more": false]
        for key in E2EPull.changeKeys.values { page[key] = entries[key] ?? [] }
        return try JSONSerialization.data(withJSONObject: page)
    }

    private func row(_ c: [String: Any], meta: [String: Any] = [:]) -> [String: Any] {
        var r: [String: Any] = ["id": c["id"]!, "version": c["version"]!, "deleted": c["deleted"]!,
                                "env": c["envelope"]!, "created_by": "Anna", "updated_by": "Anna"]
        for (k, v) in meta { r[k] = v }
        return r
    }

    func testPullDecryptsAndMasks() throws {
        let f = try fixture()
        func find(_ n: String) throws -> [String: Any] { try XCTUnwrap(f.cases.first { $0["name"] as? String == n }) }
        let trip = try find("trip_business"), place = try find("place_private"), att = try find("attachment")
        let vehicle = try XCTUnwrap(trip["vehicle"] as? String)
        let raw = try changesPage([
            "trips": [row(trip, meta: ["vehicle_id": vehicle, "period": "2026-11"])],
            "places": [row(place)],
            "attachments": [row(att, meta: ["vehicle_id": vehicle, "fuel_id": NSNull(), "maintenance_id": NSNull(),
                                            "blob_sha256": String(repeating: "a", count: 64), "blob_size": 99])],
            "customers": [["id": "x", "version": 1, "deleted": false, "name": "Klartext"]],
        ])
        XCTAssertTrue(E2EPull.containsEnvelopes(raw))
        XCTAssertEqual(E2EPull.authors(in: raw), [f.author])
        XCTAssertThrowsError(try E2EPull.decrypt(raw, keyring: nil, authorKeys: [:])) {
            XCTAssertEqual($0 as? E2EError, .locked)
        }

        // Alle Schlüssel: Klartext wie /changes eines Klartext-Mandanten
        let full = try E2EPull.decrypt(raw, keyring: f.keyring, authorKeys: [f.author: f.pk])
        XCTAssertTrue(full.encrypted)
        XCTAssertEqual(full.skipped + full.invalid, 0)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: full.data) as? [String: Any])
        let t = try XCTUnwrap((json["trips"] as? [[String: Any]])?.first)
        XCTAssertEqual(t["purpose"] as? String, "Kundentermin «Müller»")
        XCTAssertEqual(t["km_end"] as? Int, 12042)
        XCTAssertEqual(t["created_by"] as? String, "Anna")
        XCTAssertNil(t["env"])
        XCTAssertNil(t["period"])
        let a = try XCTUnwrap((json["attachments"] as? [[String: Any]])?.first)
        XCTAssertEqual(a["size"] as? Int, 4, "Grösse der Klartextdatei aus dem Inhalt, nicht blob_size")
        XCTAssertEqual(a["blob_sha256"] as? String, String(repeating: "a", count: 64), "Chiffrat-Metadaten bleiben")
        XCTAssertEqual(a["blob_size"] as? Int, 99)
        XCTAssertNotNil(a["file_key"] as? String)
        XCTAssertEqual((json["customers"] as? [[String: Any]])?.first?["name"] as? String, "Klartext")

        // Leserolle ohne priv: Privatort maskiert; ohne read: Fahrt ohne detail
        var reader = E2EKeyring(tenant: f.tenant)
        for k in f.keyring.levelKeys where k.kid.contains("/veh.") { reader.insert(kid: k.kid, key: k.key) }
        let masked = try E2EPull.decrypt(raw, keyring: reader, authorKeys: [f.author: f.pk])
        let mj = try XCTUnwrap(try JSONSerialization.jsonObject(with: masked.data) as? [String: Any])
        let mt = try XCTUnwrap((mj["trips"] as? [[String: Any]])?.first)
        XCTAssertTrue(mt["purpose"] is NSNull)
        XCTAssertEqual(mt["km_end"] as? Int, 12042)
        let mp = try XCTUnwrap((mj["places"] as? [[String: Any]])?.first)
        XCTAssertEqual(mp["name"] as? String, "Privater Ort")
        XCTAssertEqual(mp["private"] as? Bool, true)

        // Ohne Fahrzeugschlüssel: Fahrt/Beleg nicht übernehmen (nicht leer anzeigen); Privatort maskiert
        let none = try E2EPull.decrypt(raw, keyring: E2EKeyring(tenant: f.tenant), authorKeys: [f.author: f.pk])
        XCTAssertEqual(none.skipped, 2)
        let nj = try XCTUnwrap(try JSONSerialization.jsonObject(with: none.data) as? [String: Any])
        XCTAssertEqual((nj["trips"] as? [Any])?.count, 0)
        XCTAssertEqual((nj["places"] as? [[String: Any]])?.first?["name"] as? String, "Privater Ort")
    }

    func testPullRejectsTamperedOrMismatchedEnvelopes() throws {
        let f = try fixture()
        let trip = try XCTUnwrap(f.cases.first { $0["name"] as? String == "trip_business" })
        var env = try XCTUnwrap(trip["envelope"] as? [String: Any])
        env["period"] = "2026-10"                 // Signatur ungültig
        var tampered = row(trip)
        tampered["env"] = env
        var wrongVersion = row(trip)
        wrongVersion["version"] = 7               // Umschlag passt nicht zur Zeile
        let unknownAuthor = row(trip)
        let raw = try changesPage(["trips": [tampered, wrongVersion]])
        let r = try E2EPull.decrypt(raw, keyring: f.keyring, authorKeys: [f.author: f.pk])
        XCTAssertEqual(r.invalid, 2)
        let r2 = try E2EPull.decrypt(try changesPage(["trips": [unknownAuthor]]), keyring: f.keyring,
                                     authorKeys: [:])
        XCTAssertEqual(r2.invalid, 1)
        // Falscher Typ (Fahrt-Umschlag als Ort)
        let r3 = try E2EPull.decrypt(try changesPage(["places": [row(trip)]]), keyring: f.keyring,
                                     authorKeys: [f.author: f.pk])
        XCTAssertEqual(r3.invalid, 1)
    }

    // MARK: - Belege

    func testBlobRoundTripIsDeterministic() throws {
        let key = E2EBlob.newFileKey()
        let file = Data("jpeg-inhalt".utf8)
        let a = try E2EBlob.seal(file: file, fileKey: key, tenant: "privat", attachmentId: "a1")
        let b = try E2EBlob.seal(file: file, fileKey: key, tenant: "privat", attachmentId: "a1")
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, file.count + 28)
        XCTAssertEqual(try E2EBlob.open(blob: a, fileKey: key, tenant: "privat", attachmentId: "a1"), file)
        XCTAssertThrowsError(try E2EBlob.open(blob: a, fileKey: key, tenant: "privat", attachmentId: "a2"))
        let other = try E2EBlob.seal(file: Data("anders".utf8), fileKey: key, tenant: "privat", attachmentId: "a1")
        XCTAssertNotEqual(a.prefix(12), other.prefix(12), "andere Datei → andere Nonce")
    }

    // MARK: - Zuteilungen und Schlüsselbund

    func testGrantsOpenVerifyAndKeyring() throws {
        let admin = C.AccountKeys.generate(), member = C.AccountKeys.generate()
        let tenant = "firma", adminSub = "admin-1", memberSub = "member-2"
        let read1 = C.LevelKey(kid: "firma/read/1", key: C.randomBytes(32))
        let read2 = C.LevelKey(kid: "firma/read/2", key: C.randomBytes(32))
        func grant(_ lk: C.LevelKey, to sub: String = memberSub, pk: Data? = nil) throws -> E2EGrantRecord {
            let p = try E2EGrants.make(levelKey: lk, tenant: tenant, recipientSub: sub,
                                       recipientX25519PublicKey: pk ?? member.x25519PublicKey,
                                       granterSub: adminSub, granterSeed: admin.ed25519Seed)
            return E2EGrantRecord(id: UUID().uuidString, kid: p.kid, recipientSub: p.recipientSub,
                                  granterSub: adminSub, hpke: p.hpke, sig: p.sig, createdAt: nil)
        }
        var bad = try grant(read2)
        bad.sig = try grant(read1).sig                        // Signatur einer anderen Zuteilung
        var foreign = try grant(C.LevelKey(kid: "andere/read/1", key: C.randomBytes(32)))
        foreign.kid = "andere/read/1"
        var unknownGranter = try grant(read1)
        unknownGranter.granterSub = "someone"
        let grants = [try grant(read1), try grant(read2), bad, foreign, unknownGranter,
                      try grant(read1, to: "dritter", pk: C.AccountKeys.generate().x25519PublicKey)]
        let opened = E2EGrants.open(grants, tenant: tenant, me: memberSub, account: member,
                                    granterKeys: [adminSub: admin.ed25519PublicKey])
        XCTAssertEqual(opened.keyring.keys, [read1.kid: read1.key, read2.kid: read2.key])
        XCTAssertEqual(opened.rejected.count, 3)
        XCTAssertEqual(opened.keyring.current("read"), read2)
        XCTAssertNil(opened.keyring.current("priv"))
        XCTAssertEqual(opened.keyring.levels, ["read"])

        // Falscher Empfängerschlüssel: HPKE/Signatur passt nicht
        let mismatch = E2EGrants.open([try grant(read1, pk: admin.x25519PublicKey)], tenant: tenant, me: memberSub,
                                      account: member, granterKeys: [adminSub: admin.ed25519PublicKey])
        XCTAssertTrue(mismatch.keyring.isEmpty)
    }

    func testKidParsingAndPlanning() throws {
        XCTAssertEqual(E2EKeyring.parseKid("t/read/3"), .init(tenant: "t", level: "read", gen: 3))
        XCTAssertNil(E2EKeyring.parseKid("t/read/0"))
        XCTAssertNil(E2EKeyring.parseKid("t/read/01"))
        XCTAssertNil(E2EKeyring.parseKid("t/read"))
        var ring = E2EKeyring(tenant: "t")
        XCTAssertFalse(ring.insert(kid: "u/read/1", key: Data(count: 32)))
        XCTAssertFalse(ring.insert(kid: "t/read/1", key: Data(count: 16)))
        ring.insert(kid: "t/read/1", key: Data(count: 32))
        ring.insert(kid: "t/priv/1", key: Data(count: 32))
        ring.insert(kid: "t/veh.v1/2", key: Data(count: 32))
        let plan = E2EGrants.plan(keyring: ring, members: [("me", "admin"), ("w", "write"), ("r", "read"),
                                                           ("x", nil), ("nokeys", "write")],
                                  memberKeys: ["me": Data(), "w": Data(), "r": Data(), "x": Data()],
                                  existing: ["t/read/1\nw"], me: "me")
        let got = Set(plan.map { "\($0.levelKey.kid)>\($0.sub)" })
        XCTAssertEqual(got, ["t/priv/1>w", "t/veh.v1/2>w", "t/read/1>r", "t/veh.v1/2>r"])
    }

    // MARK: - Wiederherstellung

    func testRecoverySetupConfirmAndUnlock() throws {
        let sub = "8f1c2e4a-0000-4000-8000-000000000001"
        let setup = try E2EUnlock.makeSetup(sub: sub)
        XCTAssertEqual(setup.groups.count, 11)
        XCTAssertTrue(setup.groups.allSatisfy { $0.count == 5 })
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let ch = E2EUnlock.challenge(groupCount: 11, using: &rng)
            XCTAssertEqual(ch.count, 2)
            XCTAssertNotEqual(ch[0], ch[1])
            XCTAssertTrue(ch.allSatisfy { (0..<11).contains($0) })
        }
        let g = setup.groups[3]
        XCTAssertTrue(E2EUnlock.confirmGroup(code: setup.code, index: 3, input: " \(g.lowercased()) "))
        XCTAssertTrue(E2EUnlock.confirmGroup(code: setup.code, index: 3,
                                             input: g.replacingOccurrences(of: "1", with: "l")
                                                 .replacingOccurrences(of: "0", with: "o")))
        XCTAssertFalse(E2EUnlock.confirmGroup(code: setup.code, index: 4, input: g)
                       && setup.groups[4] != g)
        XCTAssertFalse(E2EUnlock.confirmGroup(code: setup.code, index: 11, input: g))

        let blob = E2EUnlock.UnlockBlob(method: "recovery", credId: "", blob: C.b64(setup.recoveryBlob))
        let keys = try E2EUnlock.unlock(recoveryCode: setup.code.lowercased(), blob: blob, sub: sub,
                                        account: setup.account)
        XCTAssertEqual(keys, setup.keys)
        // Tippfehler → Prüfsumme; anderer Benutzer → Entschlüsselung; andere Kontoschlüssel → abgelehnt
        var typo = Array(setup.code)
        typo[0] = typo[0] == "A" ? "B" : "A"
        XCTAssertThrowsError(try E2EUnlock.unlock(recoveryCode: String(typo), blob: blob, sub: sub,
                                                  account: setup.account)) {
            XCTAssertEqual($0 as? CryptoV1Error, .recoveryCodeInvalid)
        }
        XCTAssertThrowsError(try E2EUnlock.unlock(recoveryCode: setup.code, blob: blob, sub: "anderer",
                                                  account: setup.account))
        let other = E2EUnlock.AccountPublic(sub: sub, x25519Pk: C.b64(C.AccountKeys.generate().x25519PublicKey),
                                            ed25519Pk: setup.account.ed25519Pk)
        XCTAssertThrowsError(try E2EUnlock.unlock(recoveryCode: setup.code, blob: blob, sub: sub, account: other)) {
            XCTAssertEqual($0 as? CryptoV1Error, .accountKeyInvalid)
        }
    }

    func testPasskeyBlobRoundTrip() throws {
        let sub = "user-1"
        let keys = C.AccountKeys.generate()
        let prf = C.randomBytes(32), cred = C.randomBytes(16)
        let blob = try E2EUnlock.passkeyBlob(keys: keys, prfOutput: prf, credentialId: cred, sub: sub)
        XCTAssertEqual(blob.credId, C.b64(cred))
        let account = E2EUnlock.AccountPublic(sub: sub, x25519Pk: C.b64(keys.x25519PublicKey),
                                              ed25519Pk: C.b64(keys.ed25519PublicKey))
        XCTAssertEqual(try E2EUnlock.unlock(secret: prf, method: .passkey, credId: blob.credId, blob: blob,
                                            sub: sub, account: account), keys)
        XCTAssertThrowsError(try E2EUnlock.unlock(secret: C.randomBytes(32), method: .passkey,
                                                  credId: blob.credId, blob: blob, sub: sub, account: account))
        XCTAssertThrowsError(try E2EUnlock.passkeyBlob(keys: keys, prfOutput: Data(count: 16), credentialId: cred,
                                                       sub: sub))
    }
}
