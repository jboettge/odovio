import XCTest
@testable import Fahrzeugbuch

/// Fahrzeug teilen: Einladungslinks, Fahrzeugreferenz der Automatik, Scope-Regeln, Maskierung fremder Fahrten.
final class VehicleSharingTests: XCTestCase {
    private let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-abcde"   // 43 Zeichen base64url

    // MARK: Einladungslink

    func testTokenFromAppLink() throws {
        let url = try XCTUnwrap(URL(string: "fahrzeugbuch://einladung/\(token)"))
        XCTAssertTrue(InviteLink.isAppInviteLink(url))
        XCTAssertEqual(InviteLink.token(fromURL: url), token)
        XCTAssertEqual(InviteLink.token(from: url.absoluteString), token)
        // Einrichtungslink ist keine Einladung
        let setup = try XCTUnwrap(URL(string: "fahrzeugbuch://setup?server=https://fzb.example"))
        XCTAssertFalse(InviteLink.isAppInviteLink(setup))
        XCTAssertNil(InviteLink.token(fromURL: setup))
        // Zusätzliche Pfadteile bzw. zu kurzer Token
        XCTAssertNil(InviteLink.token(fromURL: URL(string: "fahrzeugbuch://einladung/\(token)/x")!))
        XCTAssertNil(InviteLink.token(fromURL: URL(string: "fahrzeugbuch://einladung/kurz")!))
    }

    func testTokenFromWebLinkAndText() {
        XCTAssertEqual(InviteLink.token(from: "https://www.odovio.ch/einladung/\(token)"), token)
        XCTAssertEqual(InviteLink.token(from: "https://fzb.example/app/einladung/\(token)?utm=x#y"), token)
        XCTAssertEqual(InviteLink.token(from: "  \(token)\n"), token, "blosser Token")
        XCTAssertEqual(InviteLink.token(from: "Hallo! Hier die Einladung: https://www.odovio.ch/einladung/\(token) – bis bald"),
                       token, "Link in einer Nachricht")
        XCTAssertNil(InviteLink.token(from: "https://www.odovio.ch/fahrzeuge/\(token)"), "anderer Pfad")
        XCTAssertNil(InviteLink.token(from: "https://www.odovio.ch/einladung/"))
        XCTAssertNil(InviteLink.token(from: "Golf"))
        XCTAssertNil(InviteLink.token(from: ""))
        XCTAssertNil(InviteLink.token(from: "https://www.odovio.ch/einladung/abc%20def"))
        XCTAssertEqual(InviteLink.webHost(in: "Link: https://WWW.odovio.ch/einladung/\(token)"), "www.odovio.ch")
        XCTAssertNil(InviteLink.webHost(in: "fahrzeugbuch://einladung/\(token)"))
    }

    // MARK: Fahrzeugreferenz (Automatik, CarPlay, Bluetooth)

    func testVehicleRefParsing() {
        let plain = VehicleRef("11111111-1111-4111-8111-111111111111")
        XCTAssertNil(plain?.tenant)
        XCTAssertEqual(plain?.vehicleId, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(plain?.vehicleId(in: "privat"), "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(plain?.isOtherTenant(than: "privat"), false)

        let shared = VehicleRef("firma/v-1")
        XCTAssertEqual(shared?.tenant, "firma")
        XCTAssertEqual(shared?.vehicleId, "v-1")
        XCTAssertEqual(shared?.stored, "firma/v-1")
        XCTAssertEqual(shared?.vehicleId(in: "firma"), "v-1")
        XCTAssertNil(shared?.vehicleId(in: "privat"))
        XCTAssertEqual(shared?.isOtherTenant(than: "privat"), true)
        XCTAssertEqual(shared?.isOtherTenant(than: "firma"), false)
        XCTAssertEqual(shared?.isOtherTenant(than: nil), true)

        XCTAssertNil(VehicleRef(nil))
        XCTAssertNil(VehicleRef(""))
        XCTAssertNil(VehicleRef("/v-1"))
        XCTAssertNil(VehicleRef("firma/"))
        XCTAssertNil(VehicleRef("a/b/c"))
        XCTAssertEqual(VehicleRef(tenant: "", vehicleId: "v").stored, "v", "leerer Mandant = geöffnetes Fahrzeugbuch")
        XCTAssertEqual(SharedVehicle(tenant: "firma", vehicleId: "v-1").ref, "firma/v-1")

        // Bisherige Auswahlregel bleibt für die (aufgelöste) Fahrzeug-ID gültig
        XCTAssertEqual(DefaultVehicleChoice.automation(preferredId: VehicleRef("firma/v-1")?.vehicleId(in: "firma"),
                                                       storedId: nil, activeIds: ["v-1", "v-2"]), "v-1")
    }

    // MARK: Scope-Regeln

    func testScopeRules() {
        for area in VehicleScope.Area.allCases {
            // Mitglied mit Verwalten: alles
            XCTAssertTrue(VehicleScope.allows(area, scoped: false, role: "admin"), "\(area)")
        }
        let hidden: [VehicleScope.Area] = [.masterData, .members, .activity, .monthClose, .taxReport, .integrity,
                                           .vehicleEdit, .sharing]
        for area in hidden {
            XCTAssertFalse(VehicleScope.allows(area, scoped: true, role: "write"), "\(area) im Fahrzeug-Scope")
        }
        XCTAssertTrue(VehicleScope.allows(.reports, scoped: true, role: "read"))
        XCTAssertTrue(VehicleScope.allows(.recordEntries, scoped: true, role: "write"))
        XCTAssertFalse(VehicleScope.allows(.recordEntries, scoped: true, role: "read"))
        XCTAssertFalse(VehicleScope.allows(.sharing, scoped: false, role: "write"), "nur Verwalter teilen")
        XCTAssertTrue(VehicleScope.allows(.vehicleEdit, scoped: false, role: "write"))

        let caps = ModeCapabilities.server.vehicleScoped
        XCTAssertFalse(caps.members)
        XCTAssertFalse(caps.activity)
        XCTAssertFalse(caps.integrityServer)
        XCTAssertTrue(caps.serverReports)
    }

    func testSharedTenantsGrouping() {
        let shared = [
            SharedVehicle(tenant: "firma", tenantName: "Firma AG", vehicleId: "v-2", vehicleName: "Polo", role: "read"),
            SharedVehicle(tenant: "privat", tenantName: "Privat", vehicleId: "v-5", vehicleName: "Zoe", role: "write"),
            SharedVehicle(tenant: "firma", tenantName: "Firma AG", vehicleId: "v-1", vehicleName: "Golf", role: "write"),
            SharedVehicle(tenant: "verein", vehicleId: "v-7", role: "read"),
        ]
        // «privat»: Mitglied → voller Zugriff, kein Scope
        let tenants = VehicleScope.tenants(shared, memberSlugs: ["privat"])
        XCTAssertEqual(tenants.map(\.slug), ["firma", "verein"])
        XCTAssertEqual(tenants[0].vehicleScope, ["v-1", "v-2"])
        XCTAssertEqual(tenants[0].role, "write", "Schreibrecht, sobald ein Fahrzeug bearbeitet werden darf")
        XCTAssertEqual(tenants[0].title, "Firma AG")
        XCTAssertTrue(tenants[0].isVehicleScoped)
        XCTAssertTrue(tenants[0].canWrite)
        XCTAssertFalse(tenants[0].isAdmin)
        XCTAssertEqual(tenants[0].readOnlyVehicles, ["v-2"], "gemischte Rollen: Polo nur lesen")
        XCTAssertEqual(tenants[1].role, "read")
        XCTAssertNil(tenants[1].readOnlyVehicles, "nur Leserolle: ganzer Mandant schreibgeschützt")
        XCTAssertEqual(tenants[1].title, "verein")
        XCTAssertFalse(TenantInfo(slug: "privat", role: "admin").isVehicleScoped)

        XCTAssertEqual(VehicleScope.switcherLabel(vehicleNames: ["Golf"], tenantName: "Firma AG"),
                       "Geteilt: Golf (Firma AG)")
        XCTAssertEqual(VehicleScope.switcherLabel(vehicleNames: ["Golf", "Polo"], tenantName: "Firma AG"),
                       "Geteilt: Golf, Polo (Firma AG)")
        XCTAssertEqual(VehicleScope.switcherLabel(vehicleNames: [], tenantName: "verein"), "Geteilt: Fahrzeug (verein)")

        XCTAssertEqual(VehicleScope.signature(tenants[0]), "v-1,v-2")
        XCTAssertNil(VehicleScope.signature(TenantInfo(slug: "privat", role: "admin")))

        // Gecachte Mandanten älterer Versionen (ohne neue Felder) bleiben lesbar
        let old = try? JSONDecoder().decode([TenantInfo].self, from: Data(#"[{"slug": "firma", "role": "write"}]"#.utf8))
        XCTAssertEqual(old?.first?.isVehicleScoped, false)
    }

    // MARK: Maskierung fremder Fahrten

    func testForeignTripRules() {
        XCTAssertFalse(VehicleScope.isForeignTrip(driverSub: "anna", mySub: "me", scoped: false), "Mitglied: nie fremd")
        XCTAssertTrue(VehicleScope.isForeignTrip(driverSub: "anna", mySub: "me", scoped: true))
        XCTAssertTrue(VehicleScope.isForeignTrip(driverSub: nil, mySub: "me", scoped: true), "maskiert ohne driver_sub")
        XCTAssertFalse(VehicleScope.isForeignTrip(driverSub: "me", mySub: "me", scoped: true))
        XCTAssertTrue(VehicleScope.isForeignTrip(driverSub: "me", mySub: nil, scoped: true), "eigene sub unbekannt")
        XCTAssertEqual(VehicleScope.foreignTripTitle(driverName: "Anna"), "Fahrt von Anna")
        XCTAssertEqual(VehicleScope.foreignTripTitle(driverName: "  "), "Fahrt einer anderen Person")
        XCTAssertEqual(VehicleScope.foreignTripTitle(driverName: nil), "Fahrt einer anderen Person")
    }

    /// Store im Fahrzeug-Scope: fremde (maskierte) Fahrten nur ansehen, nicht bestätigen; eigene normal.
    @MainActor
    func testScopedStoreMasksForeignTrips() async throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "dataOwnerSub"
        let previous = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("me", forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let server = MockServer()
        let vid = Fixture.vehicleId
        let trips = """
        , "vehicles": [{"id": "\(vid)", "version": 1, "deleted": false, "name": "Golf", "fuel_type": "benzin",
                        "initial_km": 1000}],
          "trips": [
            {"id": "t-foreign", "version": 1, "vehicle_id": "\(vid)", "start_at": "2026-11-20T08:00:00+01:00",
             "end_at": "2026-11-20T08:30:00+01:00", "km_start": 1000, "km_end": 1020, "category": "business",
             "status": "draft", "driver_name": "Anna", "driver_sub": null, "purpose": null, "start_label": null},
            {"id": "t-own", "version": 1, "vehicle_id": "\(vid)", "start_at": "2026-11-21T08:00:00+01:00",
             "end_at": "2026-11-21T08:30:00+01:00", "km_start": 1020, "km_end": 1040, "category": "unknown",
             "status": "draft", "driver_name": "Ich", "driver_sub": "me", "start_label": "Zürich",
             "end_label": "Bern"}]
        """
        // Eigene Antwort (Fixture.changes hätte doppelte Schlüssel); fehlende Listen gelten als leer
        server.onJSON("/changes", "{\"cursor\": 10, \"has_more\": false" + trips + "}")
        let api = server.api()
        let tenant = TenantInfo(slug: "firma", role: "write", vehicleScope: [vid], name: "Firma AG")
        let store = TenantStore(tenant: tenant, api: { api }, directory: directory)
        store.autoSyncEnabled = false
        await store.sync()

        XCTAssertTrue(store.isVehicleScoped)
        XCTAssertTrue(store.canWriteVehicle(vid))
        XCTAssertFalse(store.canEditVehicles)
        XCTAssertFalse(store.hasMasterData)
        let foreign = try XCTUnwrap(store.trip(id: "t-foreign"))
        let own = try XCTUnwrap(store.trip(id: "t-own"))
        XCTAssertTrue(store.isForeign(foreign))
        XCTAssertFalse(store.isForeign(own))
        XCTAssertFalse(store.canEdit(foreign))
        XCTAssertTrue(store.canEdit(own))
        XCTAssertEqual(store.routeLabel(foreign), "Fahrt von Anna")
        XCTAssertNotEqual(store.routeLabel(own), "Fahrt von Ich")
        XCTAssertEqual(store.reviewTrips(for: vid).map(\.id), ["t-own"], "fremde Fahrten bestätigt nur ihr Fahrer")
        XCTAssertEqual(store.trips(for: vid).count, 2, "km-Kette bleibt vollständig")

        // Geänderter Scope → nächster Abgleich ab 0
        store.requestFullPull()
        await store.sync()
        XCTAssertEqual(server.requests(path: "/changes").last?.query["since"], "0")
        await store.sync()
        XCTAssertEqual(server.requests(path: "/changes").last?.query["since"], "10")
    }

    /// Mitglied (ohne Scope): keine Fahrt gilt als fremd, Fahrzeuge und Stammdaten bleiben bearbeitbar.
    @MainActor
    func testMemberStoreIsUnchanged() {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TenantStore(tenant: TenantInfo(slug: "firma", role: "write"),
                                api: { MockServer().api() }, directory: directory)
        let trip = Fixture.trip("t-1", start: "2026-11-20T08:00:00+01:00")
        XCTAssertFalse(store.isVehicleScoped)
        XCTAssertFalse(store.isForeign(trip))
        XCTAssertTrue(store.canEdit(trip))
        XCTAssertTrue(store.canEditVehicles)
        XCTAssertTrue(store.hasMasterData)
    }
}
