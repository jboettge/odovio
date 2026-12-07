import XCTest
@testable import Fahrzeugbuch

/// Variante B, Pull bis in die App-Modelle: die Golden-Vektoren des Servers (Inhalte nach dessen Schemas) als
/// `/changes`-Seite eines verschlüsselten Fahrzeugbuchs → `E2EPull.decrypt` → `APIClient.decoder` → `ChangesResponse`.
/// Prüft, dass jedes Feld, das der Server im Umschlag erwartet, in den Modellen ankommt (und zurück im `payload()`).
final class E2EModelDecodeTests: XCTestCase {
    private typealias C = OdovioCryptoV1

    private struct Fixture {
        let tenant: String
        let author: String
        let pk: Data
        let keyring: E2EKeyring
        let cases: [[String: Any]]
    }

    private static func hex(_ s: String) -> Data {
        var out = Data()
        var it = s.utf8.makeIterator()
        func nib(_ c: UInt8) -> UInt8 { c <= 57 ? c - 48 : (c | 32) - 87 }
        while let a = it.next(), let b = it.next() { out.append(nib(a) << 4 | nib(b)) }
        return out
    }

    private func fixture() throws -> Fixture {
        let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("vectors").appendingPathComponent("e2e-records-v1.json")
        var data = try? Data(contentsOf: local)
        if data == nil, let url = Bundle(for: E2EModelDecodeTests.self).url(forResource: "e2e-records-v1",
                                                                           withExtension: "json") {
            data = try? Data(contentsOf: url)
        }
        let v = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(data)) as? [String: Any])
        let tenant = try XCTUnwrap(v["tenant"] as? String)
        var ring = E2EKeyring(tenant: tenant)
        for (kid, key) in try XCTUnwrap(v["level_keys"] as? [String: String]) {
            ring.insert(kid: kid, key: Self.hex(key))
        }
        return Fixture(tenant: tenant, author: try XCTUnwrap(v["author"] as? String),
                       pk: Self.hex(try XCTUnwrap(v["author_ed25519_pk"] as? String)), keyring: ring,
                       cases: try XCTUnwrap(v["cases"] as? [[String: Any]]))
    }

    /// Zeile wie `/changes` eines verschlüsselten Mandanten (vault: Umschlag + unverschlüsselte Metadaten).
    private func page(_ f: Fixture) throws -> Data {
        var page: [String: Any] = ["cursor": 7, "has_more": false]
        for key in E2EPull.changeKeys.values { page[key] = [[String: Any]]() }
        for c in f.cases {
            let type = try XCTUnwrap(c["type"] as? String)
            let key = try XCTUnwrap(E2EPull.changeKeys[type])
            var row: [String: Any] = ["id": c["id"]!, "version": c["version"]!, "deleted": c["deleted"]!,
                                      "env": c["envelope"]!, "created_by": "Anna Muster", "updated_by": "Anna Muster"]
            let content = c["content"] as? [String: Any] ?? [:]
            if let vehicle = c["vehicle"] as? String { row["vehicle_id"] = vehicle }
            if let period = c["period"] as? String { row["period"] = period }
            if type == "attachment" {
                row["fuel_id"] = content["fuel_id"] ?? NSNull()
                row["maintenance_id"] = NSNull()
                row["blob_sha256"] = String(repeating: "b", count: 64)
                row["blob_size"] = 32
            }
            if type == "trip_period" { row["month"] = content["month"] }
            page[key] = (page[key] as? [[String: Any]] ?? []) + [row]
        }
        return try JSONSerialization.data(withJSONObject: page)
    }

    private func decode(_ f: Fixture, keyring: E2EKeyring) throws -> (ChangesResponse, E2EPull.Result) {
        let r = try E2EPull.decrypt(try page(f), keyring: keyring, authorKeys: [f.author: f.pk])
        return (try APIClient.decoder.decode(ChangesResponse.self, from: r.data), r)
    }

    func testAllVectorTypesDecodeIntoModels() throws {
        let f = try fixture()
        let (ch, r) = try decode(f, keyring: f.keyring)
        XCTAssertEqual(r.invalid, 0)
        XCTAssertEqual(r.skipped, 0)
        XCTAssertEqual(ch.cursor, 7)

        let trips = try XCTUnwrap(ch.trips)
        XCTAssertEqual(trips.count, 3)
        let business = try XCTUnwrap(trips.first { $0.category == "business" })
        XCTAssertEqual(business.purpose, "Kundentermin «Müller»")
        XCTAssertEqual(business.kmStart, 12000)
        XCTAssertEqual(business.kmEnd, 12042)
        XCTAssertEqual(business.driverSub, "8f1c2e4a-0000-4000-8000-0000000000d2")
        XCTAssertEqual(business.version, 3)
        let storno = try XCTUnwrap(trips.first { $0.category == "commute" })
        XCTAssertEqual(storno.status, "locked")   // storno_reason gehört zur Op (Begründung), nicht ins Modell

        XCTAssertEqual(ch.vehicles.first?.name, "Škoda Octavia")
        XCTAssertEqual(ch.fuel.first?.liters, 42.5)
        let att = try XCTUnwrap(ch.attachments?.first)
        XCTAssertEqual(att.size, 4, "Klartext-Grösse aus dem Inhalt")
        XCTAssertNotNil(att.fileKey)
        XCTAssertEqual(att.blobSha256, String(repeating: "b", count: 64), "Chiffrat-Metadaten der Zeile")
        XCTAssertEqual(att.blobSize, 32)
        XCTAssertEqual(ch.tripPeriods?.first?.month, "2026-11")
        XCTAssertEqual(ch.places?.count, 2)
        XCTAssertEqual(ch.places?.first { $0.isPrivate }?.name, "Zuhause")
        XCTAssertEqual(ch.materialArticles?.first?.name, "Motoröl 5W-30")
        XCTAssertEqual(ch.customers?.first?.name, "Müller AG")
    }

    /// Was die App beim nächsten Push in den Umschlag legt (`payload()`), muss der Server kennen: jede Inhalts-
    /// Eigenschaft der Vektoren (Server-Schema) kommt im Modell an und geht wieder hinaus.
    func testModelPayloadKeepsServerFields() throws {
        let f = try fixture()
        let (ch, _) = try decode(f, keyring: f.keyring)
        func keys(_ data: Data) throws -> Set<String> {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return Set(obj.filter { !($0.value is NSNull) }.keys)
        }
        func vectorKeys(_ name: String) throws -> Set<String> {
            let c = try XCTUnwrap(f.cases.first { $0["name"] as? String == name })
            let content = try XCTUnwrap(c["content"] as? [String: Any])
            return Set(content.filter { !($0.value is NSNull) }.keys)
        }
        // Begründungen (storno_/correction_reason) setzt die Op, nicht das Modell
        let reasons: Set<String> = ["storno_reason", "correction_reason"]
        for (name, payload) in [
            ("trip_business", try XCTUnwrap(ch.trips?.first { $0.category == "business" }).payload()),
            ("trip_private", try XCTUnwrap(ch.trips?.first { $0.category == "private" }).payload()),
            ("vehicle", try XCTUnwrap(ch.vehicles.first).payload()),
            ("fuel", try XCTUnwrap(ch.fuel.first).payload()),
            ("place", try XCTUnwrap(ch.places?.first { !$0.isPrivate }).payload()),
            ("material_article", try XCTUnwrap(ch.materialArticles?.first).payload()),
            ("customer", try XCTUnwrap(ch.customers?.first).payload()),
        ] {
            let missing = try vectorKeys(name).subtracting(reasons).subtracting(try keys(payload))
            XCTAssertTrue(missing.isEmpty, "\(name): Modell verliert \(missing.sorted())")
        }
        let attKeys = try keys(try XCTUnwrap(ch.attachments?.first).payload())
        let attMissing = try vectorKeys("attachment").subtracting(attKeys)
        XCTAssertTrue(attMissing.isEmpty, "attachment: Modell verliert \(attMissing.sorted())")
        XCTAssertFalse(attKeys.contains("blob_sha256"), "Chiffrat-Metadaten nie im Inhalt")
    }

    func testReaderWithoutReadLevelSeesMaskedTrip() throws {
        let f = try fixture()
        var veh = E2EKeyring(tenant: f.tenant)
        for k in f.keyring.levelKeys where k.kid.contains("/veh.") { veh.insert(kid: k.kid, key: k.key) }
        let (ch, r) = try decode(f, keyring: veh)
        XCTAssertEqual(r.invalid, 0)
        let business = try XCTUnwrap(ch.trips?.first { $0.category == "business" })
        XCTAssertNil(business.purpose, "detail ohne Stufe → maskiert (null)")
        XCTAssertEqual(business.kmEnd, 12042)
        XCTAssertEqual(ch.places?.first { $0.isPrivate }?.name, "Privater Ort")
        XCTAssertNil(ch.customers?.first, "Kunde ohne read: nicht übernommen")
    }
}

/// Kleine Bausteine der App-Anbindung: Einladungsgeheimnis `#k=`, Endpunkte mit `Odovio-Keys`, Modus aus 409.
final class E2EAppLogicTests: XCTestCase {
    func testInviteKeySecretFromFragment() {
        let secret = Data(repeating: 7, count: 32)
        let k = OdovioCryptoV1.b64(secret)
        let app = URL(string: "fahrzeugbuch://einladung/abcdefghijklmnopqrstuvwxyz#k=\(k)")!
        XCTAssertEqual(InviteLink.keySecret(fromURL: app), secret)
        XCTAssertEqual(InviteLink.token(fromURL: app), "abcdefghijklmnopqrstuvwxyz", "Token ohne Fragment")
        XCTAssertEqual(InviteLink.keySecret(from: "Hallo https://www.odovio.ch/einladung/abcdefghijklmnop#x=1&k=\(k) !"),
                       secret)
        XCTAssertNil(InviteLink.keySecret(from: "https://www.odovio.ch/einladung/abcdefghijklmnop#k=kurz"))
        XCTAssertNil(InviteLink.keySecret(fromURL: URL(string: "https://www.odovio.ch/einladung/abcdefghijklmnop")!))
    }

    func testKeysHeaderOnlyForContentReadingEndpoints() {
        XCTAssertEqual(E2EService.needsKeys(path: "api/t/privat/reports/vehicle/v1/pdf"), "privat")
        XCTAssertEqual(E2EService.needsKeys(path: "api/t/privat/trips/close"), "privat")
        for path in ["api/t/privat/sync", "api/t/privat/changes", "api/t/privat/members", "api/t/privat/shares",
                     "api/t/privat/attachments/a1/blob", "api/me", "api/v2/crypto/account", "api/t/privat"] {
            XCTAssertNil(E2EService.needsKeys(path: path), path)
        }
    }

    func testModeFromSyncConflict() {
        XCTAssertEqual(TenantStore.e2eModeConflict("Fahrzeugbuch ist verschlüsselt: Einträge nur als Umschlag"),
                       .encrypted)
        XCTAssertEqual(TenantStore.e2eModeConflict("Fahrzeugbuch ist nicht verschlüsselt: env nicht erlaubt"), .plain)
        XCTAssertNil(TenantStore.e2eModeConflict("Versionskonflikt"))
    }
}
