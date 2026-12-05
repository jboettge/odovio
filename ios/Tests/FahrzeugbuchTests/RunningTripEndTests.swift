import XCTest
@testable import Fahrzeugbuch

/// Laufende Fahrt mit Kilometerstand beenden (`RunningTripEnd`): Vorschlag Ende-km, Prüfung der Eingabe, Anwenden auf
/// genau den Entwurf (Fahrt-ID, idempotent, km-Beginn über die Kette), Rennen automatisches Ende gegen Eingabe,
/// Seiten im Review.
final class RunningTripEndTests: XCTestCase {

    // MARK: Kilometerstand Beginn / Vorschlag Ende

    func testSuggestedEndKmIsStartPlusRoundedLiveDistance() {
        XCTAssertEqual(RunningTripEnd.suggestedEndKm(start: 1000, liveKm: 12.4), 1012)
        XCTAssertEqual(RunningTripEnd.suggestedEndKm(start: 1000, liveKm: 12.6), 1013)
        XCTAssertEqual(RunningTripEnd.suggestedEndKm(start: 1000, liveKm: 0), 1000)
        XCTAssertEqual(RunningTripEnd.suggestedEndKm(start: 1000, liveKm: -3), 1000, "nie unter den Beginn")
        XCTAssertNil(RunningTripEnd.suggestedEndKm(start: nil, liveKm: 12))
        XCTAssertNil(RunningTripEnd.suggestedEndKm(start: 0, liveKm: 12), "Beginn unbekannt → kein Vorschlag")
    }

    func testStartKmMarksEstimatedOnlyWhenItComesFromAnEstimatedTrip() {
        let estimated = Trip(vehicleId: Fixture.vehicleId, startAt: "2026-12-02T08:00:00+01:00", kmStart: 990,
                             kmEnd: 1000, kmEstimated: true)
        XCTAssertEqual(RunningTripEnd.startKm(lastKnown: 1000, newestTrip: estimated),
                       RunningTripEnd.StartKm(km: 1000, estimated: true))
        var read = estimated
        read.kmEstimated = false
        XCTAssertEqual(RunningTripEnd.startKm(lastKnown: 1000, newestTrip: read),
                       RunningTripEnd.StartKm(km: 1000, estimated: false))
        // Später abgelesener km-Stand (1005) liegt über der geschätzten Fahrt → abgelesen
        XCTAssertEqual(RunningTripEnd.startKm(lastKnown: 1005, newestTrip: estimated),
                       RunningTripEnd.StartKm(km: 1005, estimated: false))
        XCTAssertEqual(RunningTripEnd.startKm(lastKnown: 1000, newestTrip: nil),
                       RunningTripEnd.StartKm(km: 1000, estimated: false))
        XCTAssertNil(RunningTripEnd.startKm(lastKnown: 0, newestTrip: nil))
    }

    // MARK: Prüfung

    func testCheckRejectsBelowStartAndWarnsOnImplausibleDistance() {
        let below = RunningTripEnd.check(endKm: 999, startKm: 1000, gpsKm: 12.4)
        XCTAssertFalse(below.isValid)
        XCTAssertNotNil(below.error)

        XCTAssertEqual(RunningTripEnd.check(endKm: 1000, startKm: 1000, gpsKm: 0), RunningTripEnd.Check())
        XCTAssertEqual(RunningTripEnd.check(endKm: 1013, startKm: 1000, gpsKm: 12.4), RunningTripEnd.Check(),
                       "Tacho leicht über GPS: plausibel")

        let tooFar = RunningTripEnd.check(endKm: 1040, startKm: 1000, gpsKm: 12.4)
        XCTAssertTrue(tooFar.isValid, "nur Hinweis, übernehmbar")
        XCTAssertNotNil(tooFar.warning)

        let tooShort = RunningTripEnd.check(endKm: 1005, startKm: 1000, gpsKm: 12.4)
        XCTAssertTrue(tooShort.isValid)
        XCTAssertNotNil(tooShort.warning)

        // Ohne brauchbare GPS-Distanz: nur sehr grosse Sprünge melden
        XCTAssertNil(RunningTripEnd.check(endKm: 1300, startKm: 1000, gpsKm: 0.1).warning)
        XCTAssertNotNil(RunningTripEnd.check(endKm: 2500, startKm: 1000, gpsKm: 0).warning)

        // Beginn unbekannt: nichts zu prüfen
        XCTAssertEqual(RunningTripEnd.check(endKm: 5, startKm: nil, gpsKm: 12), RunningTripEnd.Check())
    }

    // MARK: Werte für den Entwurf

    private func draft(kmStart: Int?, kmEnd: Int?) -> Trip {
        var t = Trip(id: "x", vehicleId: Fixture.vehicleId, startAt: "2026-12-02T08:00:00+01:00",
                     endAt: "2026-12-02T08:30:00+01:00", kmStart: kmStart, kmEnd: kmEnd, kmEstimated: true,
                     status: "draft", source: "auto")
        t.distanceGps = 12.4
        return t
    }

    private func proposal(_ start: Int, _ end: Int, conflict: Int? = nil) -> KmChain.Proposal {
        KmChain.Proposal(tripId: "x", kmStart: start, kmEnd: end,
                         anchor: KmChain.Anchor(kind: .entered, date: Date(), km: end), conflictKm: conflict,
                         previousKm: conflict == nil ? nil : 990)
    }

    func testValuesFollowChainLikeReviewConfirm() {
        let t = draft(kmStart: 1000, kmEnd: 1012)
        // Eingabe als Anker: km-Beginn aus der Rückwärtskette
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: t, enteredProposal: proposal(1001, 1013),
                                             fallbackStartKm: nil),
                       .set(kmStart: 1001, kmEnd: 1013))
        // Konflikt: km-Beginn bleibt aus der Vorwärtskette
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: t, enteredProposal: proposal(1001, 1013, conflict: 11),
                                             fallbackStartKm: nil),
                       .set(kmStart: 1000, kmEnd: 1013))
        // Ohne Vorschlag: Vorwärtskette
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: t, enteredProposal: nil, fallbackStartKm: nil),
                       .set(kmStart: 1000, kmEnd: 1013))
        // Kleiner als der Beginn: nicht übernehmen
        XCTAssertEqual(RunningTripEnd.values(endKm: 990, trip: t, enteredProposal: nil, fallbackStartKm: nil),
                       .belowStart(1000))
    }

    func testValuesUseShownStartOnlyWhenDraftHasNone() {
        let t = draft(kmStart: nil, kmEnd: nil)   // Fahrzeugbuch beim Speichern gesperrt
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: t, enteredProposal: nil, fallbackStartKm: 1000),
                       .set(kmStart: 1000, kmEnd: 1013))
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: t, enteredProposal: nil, fallbackStartKm: 1020),
                       .set(kmStart: nil, kmEnd: 1013), "unpassender Rückfall wird ignoriert")
        XCTAssertEqual(RunningTripEnd.values(endKm: 1013, trip: draft(kmStart: 1005, kmEnd: 1017),
                                             enteredProposal: nil, fallbackStartKm: 1000),
                       .set(kmStart: 1005, kmEnd: 1013), "Entwurf hat km-Beginn → Rückfall ungenutzt")
    }

    // MARK: Anwenden auf genau diesen Entwurf (Store)

    @MainActor
    private func makeStore(_ directory: URL) -> TenantStore {
        let server = MockServer()
        let api = server.api()
        let store = TenantStore(tenant: TenantInfo(slug: "firma", role: "write"), api: { api }, directory: directory)
        store.autoSyncEnabled = false
        return store
    }

    /// Abgelesene Vorfahrt 1000 → 1010, danach die eben beendete Fahrt als Entwurf (Abschluss: 1010 → 1022 geschätzt)
    @MainActor
    private func seed(_ store: TenantStore) -> String {
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 990))
        store.save(Trip(id: "vorher", version: 1, vehicleId: Fixture.vehicleId, startAt: "2026-12-02T07:00:00+01:00",
                        endAt: "2026-12-02T07:30:00+01:00", kmStart: 1000, kmEnd: 1010, category: "business",
                        purpose: "Kunde", status: "confirmed"))
        let id = TripIdentity.tripId(tenant: "firma", vehicleId: Fixture.vehicleId,
                                     startedAt: ISODate.parse("2026-12-02T08:00:00+01:00")!)
        var t = Trip(id: id, vehicleId: Fixture.vehicleId, startAt: "2026-12-02T08:00:00+01:00",
                     endAt: "2026-12-02T08:30:00+01:00", kmStart: 1010, kmEnd: 1022, kmEstimated: true,
                     status: "draft", source: "auto")
        t.distanceGps = 12
        store.save(t)
        return id
    }

    @MainActor
    func testApplyStoresReadEndKmInExactlyThisDraftAndIsIdempotent() throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let id = seed(store)

        let result = RunningTripEnd.apply(.init(km: 1023, fallbackStartKm: 1010), tripId: id, store: store)
        // km-Beginn rückwärts (1023 − 12 = 1011), innerhalb der Toleranz an die abgelesene Vorfahrt angeglichen
        XCTAssertEqual(result, .applied(kmStart: 1010, kmEnd: 1023))
        let saved = try XCTUnwrap(store.trip(id: id))
        XCTAssertEqual(saved.kmStart, 1010)
        XCTAssertEqual(saved.kmEnd, 1023)
        XCTAssertFalse(saved.kmEstimated, "abgelesen")
        XCTAssertEqual(saved.status, "draft", "nur beendet, nicht bestätigt")
        XCTAssertEqual(store.trip(id: "vorher")?.kmEnd, 1010, "andere Fahrten unverändert")
        XCTAssertEqual(store.trips(for: Fixture.vehicleId).count, 2, "keine zweite Fahrt")

        // Zweites Anwenden (Abschluss und Ansicht gleichzeitig): gilt als übernommen, kein weiterer Sync-Op
        let ops = store.outbox.filter { $0.entityId == id }.count
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1023, fallbackStartKm: nil), tripId: id, store: store),
                       .applied(kmStart: 1010, kmEnd: 1023))
        XCTAssertEqual(store.outbox.filter { $0.entityId == id }.count, ops)
        // Ein anderer Wert überschreibt den abgelesenen Stand nie still
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1030, fallbackStartKm: nil), tripId: id, store: store),
                       .alreadyRead(1023))
        XCTAssertEqual(store.trip(id: id)?.kmEnd, 1023)
    }

    @MainActor
    func testApplyRejectsBelowStartAndKeepsDraftEstimated() throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let id = seed(store)
        let result = RunningTripEnd.apply(.init(km: 1005, fallbackStartKm: nil), tripId: id, store: store)
        XCTAssertEqual(result, .belowStart(1010))
        XCTAssertNotNil(result.message)
        let t = try XCTUnwrap(store.trip(id: id))
        XCTAssertTrue(t.kmEstimated)
        XCTAssertEqual(t.kmEnd, 1022)
    }

    @MainActor
    func testApplyNeverTouchesConfirmedOrMissingTrips() {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        _ = seed(store)
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1020, fallbackStartKm: nil), tripId: "vorher", store: store),
                       .notEditable)
        XCTAssertEqual(store.trip(id: "vorher")?.kmEnd, 1010)
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1020, fallbackStartKm: nil), tripId: "gibt-es-nicht",
                                            store: store), .missing)
    }

    @MainActor
    func testApplyFillsDraftWithoutKmUsingShownStart() throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        // Entwurf ohne km (Fahrzeugbuch beim Abschluss gesperrt, Fahrzeug nicht lesbar)
        store.save(Trip(id: "ohne", vehicleId: Fixture.vehicleId, startAt: "2026-12-02T08:00:00+01:00",
                        endAt: "2026-12-02T08:30:00+01:00", status: "draft", source: "manual"))
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1013, fallbackStartKm: 1000), tripId: "ohne", store: store),
                       .applied(kmStart: 1000, kmEnd: 1013))
        let t = try XCTUnwrap(store.trip(id: "ohne"))
        XCTAssertEqual(t.kmStart, 1000)
        XCTAssertEqual(t.kmEnd, 1013)
        XCTAssertFalse(t.kmEstimated)
    }

    @MainActor
    func testBackwardChainUsesAppliedTripAsAnchorForEarlierOpenTrips() throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", initialKm: 1000))
        // Zwei offene, geschätzte Fahrten (Vorwärtskette ab 1000), danach die laufende als Entwurf
        func record(_ id: String, _ start: String, _ end: String, km: Int) {
            let from = store.lastKnownKm(for: Fixture.vehicleId)
            var t = Trip(id: id, vehicleId: Fixture.vehicleId, startAt: start, endAt: end, kmStart: from,
                         kmEnd: from + km, kmEstimated: true, status: "draft", source: "auto")
            t.distanceGps = Double(km)
            store.save(t)
        }
        record("a", "2026-12-02T07:00:00+01:00", "2026-12-02T07:20:00+01:00", km: 10)
        record("b", "2026-12-02T09:00:00+01:00", "2026-12-02T09:20:00+01:00", km: 20)
        record("lauf", "2026-12-02T12:00:00+01:00", "2026-12-02T12:30:00+01:00", km: 15)
        XCTAssertEqual(store.trip(id: "lauf")?.kmStart, 1030)

        // Tacho beim Beenden: 1050 (GPS hat unterschätzt)
        XCTAssertEqual(RunningTripEnd.apply(.init(km: 1050, fallbackStartKm: nil), tripId: "lauf", store: store),
                       .applied(kmStart: 1035, kmEnd: 1050))
        // Danach greift die Rückwärtskette für die früheren offenen Fahrten automatisch
        let proposals = store.kmBackwardProposals(for: Fixture.vehicleId)
        let b = try XCTUnwrap(proposals["b"])
        XCTAssertEqual(b.kmEnd, 1035, "km-Ende = km-Beginn der abgelesenen Fahrt")
        XCTAssertEqual(b.anchor.kind, .trip(id: "lauf"))
    }

    // MARK: Rennen automatisches Ende gegen Eingabe

    func testRouteForFinishingWithInput() {
        // Fahrt läuft noch → jetzt stoppen
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: "a", finishing: false, outcome: nil), .stop)
        // Stopp-Erkennung war schneller, Abschluss läuft → auf genau diesen Entwurf warten
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: nil, finishing: true, outcome: nil),
                       .awaitDraft)
        // Inzwischen läuft schon die nächste Fahrt (z. B. an einer Lücke geteilt) → trotzdem nur «a»
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: "b", finishing: true, outcome: nil),
                       .awaitDraft)
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: nil, finishing: false, outcome: .saved),
                       .saved)
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: nil, finishing: false, outcome: .discarded),
                       .discarded)
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: nil, finishing: false, outcome: nil),
                       .unknown)
        XCTAssertEqual(RunningTripEnd.route(tripId: "a", recordingTripId: nil, finishing: false, outcome: .failed),
                       .unknown)
    }

    func testAfterAutoStopAppliesOnlyCompletePlausibleInput() {
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "1013", startKm: 1000, gpsKm: 12.4), .apply(1013))
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "1’013", startKm: 1000, gpsKm: 12.4), .apply(1013),
                       "Tausendertrenner")
        // Mitten im Tippen (unvollständig) → nur ins Feld übernehmen
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "101", startKm: 1000, gpsKm: 12.4), .prefill("101"))
        // Unplausibel gegenüber GPS → ins Feld, Nutzer prüft
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "1090", startKm: 1000, gpsKm: 12.4), .prefill("1090"))
        // km-Beginn unbekannt → nicht prüfbar, ins Feld
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "1013", startKm: nil, gpsKm: 12.4), .prefill("1013"))
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "  ", startKm: 1000, gpsKm: 12.4), .nothing)
        XCTAssertEqual(RunningTripEnd.afterAutoStop(input: "abc", startKm: 1000, gpsKm: 12.4), .nothing)
    }

    /// Auto-Stopp gewinnt: Entwurf ist schon gespeichert (geschätzt), die Eingabe wird danach auf genau ihn
    /// angewendet; kommt der Abschluss erneut (Wiederholung), bleibt der abgelesene Stand.
    @MainActor
    func testAutoStopFirstThenInputAppliesToSameDraft() throws {
        let directory = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let id = seed(store)   // Entwurf aus dem automatischen Abschluss
        let draft = try XCTUnwrap(store.trip(id: id))
        guard case .apply(let km) = RunningTripEnd.afterAutoStop(input: "1023", startKm: draft.kmStart,
                                                                 gpsKm: draft.distanceGps) else {
            return XCTFail("gültige Eingabe wird angewendet")
        }
        XCTAssertEqual(RunningTripEnd.apply(.init(km: km, fallbackStartKm: nil), tripId: id, store: store),
                       .applied(kmStart: 1010, kmEnd: 1023))
        XCTAssertEqual(RunningTripEnd.outcome(.applied(kmStart: 1010, kmEnd: 1023), tripId: id),
                       .applied(tripId: id, kmEnd: 1023))
        if case .notApplied(let tripId, _) = RunningTripEnd.outcome(.belowStart(1010), tripId: id) {
            XCTAssertEqual(tripId, id)
        } else {
            XCTFail("nicht übernommen → Hinweis mit Grund")
        }
        XCTAssertEqual(store.trips(for: Fixture.vehicleId).filter { $0.id == id }.count, 1)
    }

    // MARK: Seiten im Review

    func testPagesAppendLiveTripLastWithoutDuplicates() {
        XCTAssertEqual(ReviewPager.pages(open: ["a", "b"], live: ["lauf"], visible: { _ in true }), ["a", "b", "lauf"])
        // Entwurf der beendeten Fahrt ist schon in der Warteschlange: nicht doppelt, Position bleibt
        XCTAssertEqual(ReviewPager.pages(open: ["a", "lauf"], live: ["lauf"], visible: { _ in true }), ["a", "lauf"])
        XCTAssertEqual(ReviewPager.pages(open: ["a"], live: ["alt", "lauf", "lauf"], visible: { $0 != "alt" }),
                       ["a", "lauf"])
        XCTAssertEqual(ReviewPager.pages(open: [], live: ["lauf"], visible: { _ in true }), ["lauf"])
        // Seite verschwindet (bestätigt/geschlossen) → nächste danach bzw. letzte davor
        XCTAssertEqual(ReviewPager.neighbor(of: "lauf", old: ["a", "lauf"], new: ["a"]), "a")
    }

    func testDurationText() {
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        XCTAssertEqual(RunningTripText.duration(from: start, to: start.addingTimeInterval(23 * 60 + 30)), "23 min")
        XCTAssertEqual(RunningTripText.duration(from: start, to: start.addingTimeInterval(65 * 60)), "1 h 05 min")
        XCTAssertEqual(RunningTripText.duration(from: start, to: start.addingTimeInterval(-60)), "0 min")
    }
}
