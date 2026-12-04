import XCTest
@testable import Fahrzeugbuch

/// Abschluss beendeter Fahrten: Warteschlange (Reihenfolge, nie doppelt), deterministische Fahrt-ID,
/// Anreicherung nur unveränderter Entwürfe, km-Kette über unbestätigte Entwürfe.
final class TripFinishingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: Warteschlange

    func testQueueProcessesOldestTripFirst() {
        var queue = FinishQueue()
        XCTAssertTrue(queue.isIdle)
        XCTAssertTrue(queue.enqueue(key: "spaet", startedAt: t0.addingTimeInterval(3600)))
        XCTAssertTrue(queue.enqueue(key: "frueh", startedAt: t0))
        XCTAssertTrue(queue.enqueue(key: "mitte", startedAt: t0.addingTimeInterval(1800)))
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.next(), "frueh")
        // Während «frueh» läuft, kommt eine noch ältere Fahrt dazu (z. B. nach dem Entsperren): sie ist die nächste
        XCTAssertTrue(queue.enqueue(key: "aelter", startedAt: t0.addingTimeInterval(-600)))
        queue.finish("frueh")
        XCTAssertEqual(queue.next(), "aelter")
        queue.finish("aelter")
        XCTAssertEqual(queue.next(), "mitte")
        queue.finish("mitte")
        XCTAssertEqual(queue.next(), "spaet")
        queue.finish("spaet")
        XCTAssertNil(queue.next())
        XCTAssertTrue(queue.isIdle)
    }

    func testQueueNeverRunsSameTripTwice() {
        var queue = FinishQueue()
        XCTAssertTrue(queue.enqueue(key: "a", startedAt: t0))
        XCTAssertFalse(queue.enqueue(key: "a", startedAt: t0), "wartet schon")
        XCTAssertEqual(queue.next(), "a")
        XCTAssertTrue(queue.contains("a"))
        XCTAssertFalse(queue.enqueue(key: "a", startedAt: t0), "wird gerade abgeschlossen (in Bearbeitung)")
        XCTAssertNil(queue.next(), "seriell: nichts Weiteres, solange nur «a» eingereiht ist")
        queue.finish("a")
        XCTAssertFalse(queue.contains("a"))
        XCTAssertTrue(queue.enqueue(key: "a", startedAt: t0), "nach dem Abschluss wieder möglich (ID findet die Fahrt)")
    }

    func testQueueSameStartOrderedByKey() {
        var queue = FinishQueue()
        queue.enqueue(key: "b", startedAt: t0)
        queue.enqueue(key: "a", startedAt: t0)
        XCTAssertEqual(queue.next(), "a")
        XCTAssertEqual(queue.next(), "b")
        XCTAssertEqual(queue.count, 2)   // beide in Bearbeitung, bis `finish`
    }

    // MARK: Deterministische Fahrt-ID

    func testTripIdIsDeterministicCanonicalUUID() throws {
        let id = TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId, startedAt: t0)
        XCTAssertEqual(id, TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId, startedAt: t0))
        // Server normalisiert mit str(uuid.UUID(v)) → muss bereits kanonisch (klein, mit Bindestrichen) sein
        let uuid = try XCTUnwrap(UUID(uuidString: id))
        XCTAssertEqual(uuid.uuidString.lowercased(), id)
        XCTAssertEqual(id.count, 36)
        XCTAssertEqual(Array(id)[14], "5", "Version 5")
        XCTAssertTrue("89ab".contains(Array(id)[19]), "Variante RFC 4122")
    }

    func testTripIdStableAcrossFileRoundTripAndDistinct() {
        let id = TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId, startedAt: t0)
        // Gleiche Millisekunde (z. B. nach JSON-Speicherung der Aufzeichnung) → dieselbe ID
        XCTAssertEqual(id, TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId,
                                               startedAt: t0.addingTimeInterval(0.0002)))
        XCTAssertNotEqual(id, TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId,
                                                  startedAt: t0.addingTimeInterval(1)))
        XCTAssertNotEqual(id, TripIdentity.tripId(tenant: "andere", vehicleId: Fixture.vehicleId, startedAt: t0))
        XCTAssertNotEqual(id, TripIdentity.tripId(tenant: "firma", vehicleId: "22222222-2222-4222-8222-222222222222",
                                                  startedAt: t0))
    }

    @MainActor
    func testTripIdSurvivesActiveRecordingCoding() async throws {
        let a = TrackStore.ActiveRecording(tenant: "firma", vehicleId: Fixture.vehicleId,
                                           startedAt: Date(timeIntervalSince1970: 1_796_000_000.123456),
                                           privateMode: false, source: "auto", distanceMeters: 0, points: [],
                                           first: nil, last: nil, finished: nil)
        let decoded = try JSONDecoder().decode(TrackStore.ActiveRecording.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(TripIdentity.tripId(tenant: a.tenant, vehicleId: a.vehicleId, startedAt: a.startedAt),
                       TripIdentity.tripId(tenant: decoded.tenant, vehicleId: decoded.vehicleId,
                                           startedAt: decoded.startedAt))
    }

    // MARK: Anreicherung nur bei unverändertem Entwurf

    private func draft() -> Trip {
        var t = Trip(id: "d", version: 1, vehicleId: Fixture.vehicleId, startAt: "2026-12-01T08:00:00+01:00",
                     endAt: "2026-12-01T08:30:00+01:00", kmStart: 1000, kmEnd: 1018, kmEstimated: true,
                     status: "draft", source: "auto")
        t.distanceGps = 18
        return t
    }

    func testEnrichmentAllowedWhileUntouched() {
        let baseline = draft()
        var current = baseline
        current.version = 3                       // Sync
        current.status = "suggested"              // applySuggestions
        current.suggestionCategory = "business"
        current.suggestionSource = "llm"
        XCTAssertTrue(TripEnrichment.isUntouched(current, since: baseline))
        // Vorschlag inzwischen anderweitig gesetzt → nicht überschreiben, Orte aber schon
        XCTAssertFalse(TripEnrichment.maySuggest(current, since: baseline))
        XCTAssertTrue(TripEnrichment.maySuggest(baseline, since: baseline))
    }

    func testEnrichmentSkippedAfterUserChange() {
        let baseline = draft()
        var labeled = baseline
        labeled.endLabel = "Kunde"
        XCTAssertFalse(TripEnrichment.isUntouched(labeled, since: baseline))
        var odometer = baseline
        odometer.kmEnd = 1021
        odometer.kmEstimated = false
        XCTAssertFalse(TripEnrichment.isUntouched(odometer, since: baseline))
        var confirmed = baseline
        confirmed.status = "confirmed"
        confirmed.category = "business"
        XCTAssertFalse(TripEnrichment.isUntouched(confirmed, since: baseline))
        var deleted = baseline
        deleted.deleted = true
        XCTAssertFalse(TripEnrichment.isUntouched(deleted, since: baseline))
    }

    func testCatchUpOnlyForRecentDraftsWithoutPlaces() {
        let now = ISODate.parse("2026-12-02T08:00:00+01:00")!
        let t = draft()
        XCTAssertTrue(TripEnrichment.needsCatchUp(t, now: now))
        var labeled = t
        labeled.startLabel = "Wohnort"
        labeled.endLabel = "Zürich"
        XCTAssertFalse(TripEnrichment.needsCatchUp(labeled, now: now))
        var confirmed = t
        confirmed.status = "confirmed"
        XCTAssertFalse(TripEnrichment.needsCatchUp(confirmed, now: now))
        var privateTrip = t
        privateTrip.privateMode = true
        XCTAssertFalse(TripEnrichment.needsCatchUp(privateTrip, now: now))
        XCTAssertFalse(TripEnrichment.needsCatchUp(t, now: now.addingTimeInterval(TripEnrichment.catchUpWindow)))
    }

    // MARK: Stopp: beendete Aufzeichnung sofort zurückstellen

    @MainActor
    func testStoppedRecordingIsParkedAndActiveIsFree() async throws {
        let dir = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrackStore(directory: dir)
        var a = TrackStore.ActiveRecording(tenant: "t", vehicleId: "v", startedAt: t0, privateMode: false,
                                           source: "auto", distanceMeters: 0, points: [], first: nil, last: nil,
                                           finished: nil)
        store.saveActive(a)
        store.appendActivePoints([TrackPoint(lat: 47.37, lon: 8.54, ts: t0.timeIntervalSince1970 + 10, accuracy: 5)])
        a.finished = TripRecorder.makeTrack(points: [], distanceMeters: 4200, startAt: t0,
                                            endAt: t0.addingTimeInterval(900), first: nil, last: nil, privateMode: false)
        // Wie `stop()`: zuerst zurückstellen, dann die laufende Ablage leeren
        let parkedDir = try XCTUnwrap(store.park(a))
        store.clearActive()
        guard case .none = store.loadActiveState() else { return XCTFail("active.json frei für die nächste Fahrt") }
        let parked = store.parkedRecordings()
        XCTAssertEqual(parked.count, 1)
        XCTAssertEqual(parked.first?.directory.lastPathComponent, parkedDir.lastPathComponent)
        XCTAssertEqual(parked.first?.recording.finished?.distanceKm, 4.2)
        XCTAssertEqual(parked.first.map { TripIdentity.tripId(tenant: $0.recording.tenant,
                                                              vehicleId: $0.recording.vehicleId,
                                                              startedAt: $0.recording.startedAt) },
                       TripIdentity.tripId(tenant: "t", vehicleId: "v", startedAt: t0),
                       "Neustart: gleicher Schlüssel → nie doppelt")

        // Neue Aufzeichnung läuft, während eine beendete (Fallback in active.json) noch wartet → zurückstellen
        var b = a
        b.startedAt = t0.addingTimeInterval(3600)
        store.saveActive(b)
        XCTAssertNotNil(store.parkActive())
        XCTAssertEqual(store.parkedRecordings().count, 2)
    }

    // MARK: km-Kette über unbestätigte Entwürfe, Upsert mit gleicher ID

    @MainActor
    private func makeStore(_ directory: URL) -> TenantStore {
        let server = MockServer()
        let api = server.api()
        let store = TenantStore(tenant: TenantInfo(slug: "firma", role: "write"), api: { api }, directory: directory)
        store.autoSyncEnabled = false
        return store
    }

    @MainActor
    func testKmChainBuildsOnUnconfirmedDrafts() async {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))

        // Wie der Abschluss: km-Beginn = lastKnownKm, km-Ende = + GPS-Distanz, als Schätzung; nie bestätigt
        func record(_ id: String, start: String, km: Int) {
            let from = store.lastKnownKm(for: Fixture.vehicleId)
            var t = Trip(id: id, vehicleId: Fixture.vehicleId, startAt: start, kmStart: from, kmEnd: from + km,
                         kmEstimated: true, status: "draft", source: "auto")
            t.distanceGps = Double(km)
            store.save(t)
        }
        record("eins", start: "2026-12-01T07:30:00+01:00", km: 18)
        record("zwei", start: "2026-12-01T12:00:00+01:00", km: 7)
        record("drei", start: "2026-12-01T17:10:00+01:00", km: 25)

        XCTAssertEqual(store.trip(id: "zwei")?.kmStart, 1018)
        XCTAssertEqual(store.trip(id: "drei")?.kmStart, 1025)
        XCTAssertEqual(store.lastKnownKm(for: Fixture.vehicleId), 1050)
        XCTAssertTrue(store.gaps(for: Fixture.vehicleId, month: nil).isEmpty, "lückenlose Kette")
        // Alle drei zur Bestätigung, älteste zuerst
        XCTAssertEqual(store.reviewTrips(for: Fixture.vehicleId).map(\.id), ["eins", "zwei", "drei"])
    }

    @MainActor
    func testSavingSameDeterministicIdUpdatesInsteadOfDuplicating() async {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        let id = TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId, startedAt: t0)
        var t = Trip(id: id, vehicleId: Fixture.vehicleId, startAt: Trip.isoString(t0), kmStart: 1000, kmEnd: 1018,
                     kmEstimated: true, status: "draft", source: "auto")
        store.save(t)
        t.endLabel = "Zürich"   // Anreicherung bzw. wiederholter Abschluss
        t.distanceRoute = 18.4
        store.save(t)
        XCTAssertEqual(store.trips(for: Fixture.vehicleId).filter { $0.id == id }.count, 1)
        XCTAssertEqual(store.trip(id: id)?.endLabel, "Zürich")
        let ops = store.outbox.filter { $0.entityId == id }
        XCTAssertEqual(ops.count, 2)
        XCTAssertNil(ops[0].baseVersion, "erst anlegen")
        XCTAssertEqual(ops[1].baseVersion, 1, "dann Upsert derselben ID (Server: update statt zweiter Fahrt)")
    }
}
