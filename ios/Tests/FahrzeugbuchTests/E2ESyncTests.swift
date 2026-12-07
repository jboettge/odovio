import XCTest
@testable import Fahrzeugbuch

/// Variante B im Store: Push eines verschlüsselten Fahrzeugbuchs (Umschläge statt Klartext, Zuteilungen →
/// Schlüsselbund), Pull mit Entschlüsseln, gesperrt ohne Kontoschlüssel, 423 während der Umstellung.
final class E2ESyncTests: XCTestCase {
    private typealias C = OdovioCryptoV1
    private let me = "e2e-test-me"
    private let other = "e2e-test-other"
    private let slug = "krypto"

    private var directory: URL!
    private var server: MockServer!
    private var previousOwner: String?
    private var keys: C.AccountKeys!
    private var otherKeys: C.AccountKeys!
    private var levelKeys: [C.LevelKey] = []

    override func setUp() async throws {
        directory = Fixture.tempDirectory()
        server = MockServer()
    }

    /// Konto, Stufenschlüssel, Zuteilungen und Server-Attrappe (E2EService/KeyVault sind Hauptakteur-gebunden).
    @MainActor
    private func prepare() throws {
        previousOwner = UserDefaults.standard.string(forKey: "dataOwnerSub")
        UserDefaults.standard.set(me, forKey: "dataOwnerSub")
        E2EService.shared.wipe()
        keys = C.AccountKeys.generate()
        otherKeys = C.AccountKeys.generate()
        levelKeys = try ["read", "priv", "veh.\(Fixture.vehicleId)"].map {
            C.LevelKey(kid: try C.kid(tenant: slug, level: $0, gen: 1), key: C.randomBytes(32))
        }
        // Zuteilungen an mich (vom Verwalter «other» signiert) und die öffentlichen Schlüssel beider Konten
        let grants: [[String: Any]] = try levelKeys.enumerated().map { i, lk in
            let p = try E2EGrants.make(levelKey: lk, tenant: slug, recipientSub: me,
                                       recipientX25519PublicKey: keys.x25519PublicKey, granterSub: other,
                                       granterSeed: otherKeys.ed25519Seed)
            return ["id": "g\(i)", "kid": p.kid, "recipient_sub": me, "granter_sub": other, "hpke": p.hpke,
                    "sig": p.sig, "created_at": "2026-12-01T08:00:00+00:00"]
        }
        let grantBody = try JSONSerialization.data(withJSONObject: grants)
        server.on("/grants") { _ in (200, grantBody, [:]) }
        for (sub, k) in [(me, keys!), (other, otherKeys!)] {
            let body = try JSONSerialization.data(withJSONObject: [
                "sub": sub, "x25519_pk": C.b64(k.x25519PublicKey), "ed25519_pk": C.b64(k.ed25519PublicKey)])
            server.on("/users/\(sub)/keys") { _ in (200, body, [:]) }
        }
        server.onJSON("/changes", Fixture.changes(cursor: 10))
        server.on("/sync", Fixture.acceptAll)
        // Rückgabe nicht prüfen: CI-Simulator ohne Signierung hat ggf. keinen Schlüsselbund (-34018); der
        // KeyVault hält die Schlüssel zusätzlich im Speicher, das genügt hier.
        _ = KeyVault.shared.storeAccount(keys, sub: me)
        E2EService.shared.setMode(.encrypted, for: slug)
    }

    override func tearDown() async throws {
        let owner = previousOwner
        await MainActor.run {
            E2EService.shared.wipe()
            UserDefaults.standard.set(owner, forKey: "dataOwnerSub")
        }
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor
    private func makeStore() -> TenantStore {
        let api = server.api()
        let store = TenantStore(tenant: TenantInfo(slug: slug, role: "write"), api: { api }, directory: directory)
        store.autoSyncEnabled = false
        return store
    }

    private var ring: E2EKeyring {
        var r = E2EKeyring(tenant: slug)
        for lk in levelKeys { r.insert(kid: lk.kid, key: lk.key) }
        return r
    }

    @MainActor
    func testPushSendsSignedEnvelopesInsteadOfPlaintext() async throws {
        try prepare()
        let store = makeStore()
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        var trip = Fixture.trip("t-1", start: "2026-11-20T08:00:00+01:00", end: "2026-11-20T09:00:00+01:00",
                                kmStart: 1000, kmEnd: 1042)
        trip.version = 0
        trip.purpose = "Kunde Meier"
        store.save(trip)
        await store.sync()
        XCTAssertNil(store.syncError)
        XCTAssertTrue(store.rejectedOps.isEmpty, "\(store.rejectedOps.map(\.error))")
        XCTAssertTrue(store.outbox.isEmpty)

        let ops = try XCTUnwrap(server.requests(path: "/sync").first?.json?["ops"] as? [[String: Any]])
        XCTAssertEqual(ops.map { $0["entity"] as? String }, ["vehicle", "trip"])
        for op in ops {
            XCTAssertNil(op["data"], "kein Klartext im Op")
            let env = try C.RecordEnvelope.decode(try JSONSerialization.data(withJSONObject: try XCTUnwrap(op["env"])))
            XCTAssertEqual(env.tenant, slug)
            XCTAssertEqual(env.author, me)
            XCTAssertEqual(env.version, 1)
            let opened = try E2ERecords.open(env, authorEd25519PublicKey: keys.ed25519PublicKey, keyring: ring)
            if env.type == "trip" {
                XCTAssertEqual(env.vehicle, Fixture.vehicleId)
                XCTAssertEqual(env.period, "2026-11")
                XCTAssertEqual(opened.fields["purpose"] as? String, "Kunde Meier")
                XCTAssertEqual(opened.fields["km_end"] as? Int, 1042)
                XCTAssertEqual(opened.fields["driver_sub"] as? String, me, "Fahrer im Umschlag (Server setzt ihn nicht)")
                XCTAssertEqual(E2ERecords.levels(of: try XCTUnwrap(env.parts["detail"])), ["read"])
            } else {
                XCTAssertEqual(opened.fields["name"] as? String, "Golf")
            }
        }
    }

    @MainActor
    func testPullDecryptsEnvelopesFromOtherAuthor() async throws {
        try prepare()
        let content: [String: Any] = ["vehicle_id": Fixture.vehicleId, "start_at": "2026-11-21T08:00:00+01:00",
                                      "end_at": "2026-11-21T08:30:00+01:00", "km_start": 1042, "km_end": 1060,
                                      "category": "business", "status": "confirmed", "source": "manual",
                                      "private_mode": false, "km_estimated": false, "driver_sub": other,
                                      "purpose": "Lieferung"]
        let env = try E2ERecords.seal(type: "trip", id: "t-2", version: 1, deleted: false, content: content,
                                      vehicle: Fixture.vehicleId, period: "2026-11", driverSub: other, tenant: slug,
                                      author: other, authorSeed: otherKeys.ed25519Seed, keyring: ring)
        let envObject = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(env))
        let row: [String: Any] = ["id": "t-2", "version": 1, "deleted": false, "env": envObject,
                                  "vehicle_id": Fixture.vehicleId, "period": "2026-11",
                                  "created_by": "Other", "updated_by": "Other"]
        let rowJSON = String(data: try JSONSerialization.data(withJSONObject: row), encoding: .utf8)!
        let page = Fixture.changes(cursor: 11).replacingOccurrences(of: "\"trips\": []", with: "\"trips\": [\(rowJSON)]")
        server.onJSON("/changes", page)
        let store = makeStore()
        await store.sync()
        XCTAssertNil(store.syncError)
        let t = try XCTUnwrap(store.trips["t-2"])
        XCTAssertEqual(t.purpose, "Lieferung")
        XCTAssertEqual(t.kmEnd, 1060)
        XCTAssertEqual(store.cursor, 11)
    }

    @MainActor
    func testLockedWithoutAccountKeysKeepsOutbox() async throws {
        try prepare()
        KeyVault.shared.wipe()
        let store = makeStore()
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        await store.sync()
        XCTAssertEqual(store.outbox.count, 1, "gesperrt: nichts senden, nichts verwerfen")
        XCTAssertTrue(server.requests(path: "/sync").isEmpty)
        XCTAssertTrue(store.rejectedOps.isEmpty)
    }

    @MainActor
    func testMigrationInProgressKeepsOutbox() async throws {
        try prepare()
        E2EService.shared.setMode(.plain, for: slug)
        server.onJSON("/sync", status: 423, #"{"detail": "Umstellung läuft"}"#)
        let store = makeStore()
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        await store.sync()
        XCTAssertEqual(store.outbox.count, 1)
        XCTAssertTrue(store.rejectedOps.isEmpty)
        XCTAssertEqual(E2EService.shared.mode(slug), .migrating)
    }
}
