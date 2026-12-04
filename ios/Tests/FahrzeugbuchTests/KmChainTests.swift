import XCTest
@testable import Fahrzeugbuch

/// Kilometerkette rückwärts (TestFlight 0.3.2): Anker abgelesen/geschätzt, mehrere offene Fahrten, Konflikt,
/// Fahrten ohne Distanz, gesperrte/fremde Fahrten, km-Stände nur mit Tag, Bestätigen, Blättern im Review.
final class KmChainTests: XCTestCase {
    private func date(_ s: String) -> Date { ISODate.parse(s)! }

    /// Fahrt am 2. Dezember 2026, `hour` Uhr, 30 min
    private func leg(_ id: String, hour: Int, day: Int = 2, km: (Int?, Int?), distance: Double?,
                     estimated: Bool = true, editable: Bool = true) -> KmChain.Leg {
        let start = date(String(format: "2026-12-%02dT%02d:00:00+01:00", day, hour))
        return KmChain.Leg(id: id, start: start, end: start.addingTimeInterval(1800), kmStart: km.0, kmEnd: km.1,
                           estimated: estimated, editable: editable, distanceKm: distance)
    }

    /// Abgelesene Vorfahrt (bestätigt, Ende 1000)
    private var readBefore: KmChain.Leg {
        leg("P", hour: 7, km: (990, 1000), distance: 10, estimated: false, editable: false)
    }

    // MARK: Vorwärts / Anker

    func testWithoutReadAnchorNothingChanges() {
        // Nur die Vorwärtskette (alle offen, geschätzt) → keine Vorschläge
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1010, 1030), distance: 20)]
        XCTAssertTrue(KmChain.backward(legs: legs, readings: []).isEmpty)
        // Ohne offene Fahrt ebenfalls nichts
        XCTAssertTrue(KmChain.backward(legs: [readBefore], readings: []).isEmpty)
    }

    func testBackwardFromLaterReadTripAcrossSeveralOpenTrips() throws {
        let later = leg("C", hour: 11, km: (1031, 1040), distance: 9, estimated: false, editable: false)
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10.4),
                    leg("B", hour: 9, km: (1010, 1030), distance: 19.6),
                    later]
        let result = KmChain.backward(legs: legs, readings: [])
        XCTAssertEqual(result.count, 2)
        let b = try XCTUnwrap(result["B"])
        XCTAssertEqual(b.kmEnd, 1031, "km-Ende = km-Beginn der abgelesenen Folgefahrt")
        XCTAssertEqual(b.kmStart, 1011, "km-Beginn = km-Ende − gerundete Distanz")
        XCTAssertEqual(b.anchor.kind, .trip(id: "C"))
        XCTAssertEqual(b.anchor.date, later.start)
        XCTAssertTrue(b.anchor.hasTime)
        XCTAssertNil(b.conflictKm)
        let a = try XCTUnwrap(result["A"])
        XCTAssertEqual(a.kmEnd, 1011)
        // rückwärts 1001, Stand davor 1000 → 1 km innerhalb der Toleranz → angeglichen (lückenlos)
        XCTAssertEqual(a.kmStart, 1000)
        XCTAssertTrue(a.startFromForward)
        XCTAssertNil(a.conflictKm)
        XCTAssertEqual(a.previousKm, 1000)
        XCTAssertEqual(a.anchor.kind, .trip(id: "C"), "Herkunft bleibt der ursprüngliche Anker")
        XCTAssertNil(result["P"], "Abgelesene Fahrten werden nie verändert")
        XCTAssertNil(result["C"])
    }

    func testEstimatedLaterTripIsNoAnchor() {
        // Spätere Fahrt bestätigt, aber nur geschätzt → kein abgelesener Stand, keine Rückwärtskette
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("C", hour: 11, km: (1050, 1060), distance: 10, estimated: true, editable: false)]
        XCTAssertTrue(KmChain.backward(legs: legs, readings: []).isEmpty)
    }

    func testChainContinuesOverConfirmedEstimateThatMatches() {
        // Ablauf im Review: letzte Fahrt C abgelesen, dann B mit dem Vorschlag bestätigt (weiterhin geschätzt,
        // nicht mehr veränderbar) → A erhält trotzdem den Rückwärtsvorschlag über den km-Beginn von B
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1011, 1031), distance: 20, estimated: true, editable: false),
                    leg("C", hour: 11, km: (1031, 1040), distance: 9, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [])
        XCTAssertNil(result["B"], "bestätigte Fahrt bleibt unverändert")
        XCTAssertEqual(result["A"]?.kmEnd, 1011)
        XCTAssertEqual(result["A"]?.kmStart, 1000)
        XCTAssertEqual(result["A"]?.anchor.kind, .trip(id: "C"))

        // Bestätigte Schätzung passt nicht zur Kette → unterbrochen
        var broken = legs
        broken[2].kmEnd = 1030
        XCTAssertNil(KmChain.backward(legs: broken, readings: [])["A"])
    }

    func testConflictBeyondToleranceIsReportedNotSmoothed() throws {
        // 30 km mehr als die Vorwärtskette (nicht erfasste Fahrt?) → Konflikt, km-Beginn nicht angeglichen
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1010, 1030), distance: 20),
                    leg("C", hour: 11, km: (1060, 1070), distance: 10, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [])
        let a = try XCTUnwrap(result["A"])
        XCTAssertEqual(a.kmStart, 1030)
        XCTAssertEqual(a.kmEnd, 1040)
        XCTAssertEqual(a.conflictKm, 30)
        XCTAssertEqual(a.previousKm, 1000)
        XCTAssertFalse(a.startFromForward)
        XCTAssertNil(result["B"]?.conflictKm, "Konflikt nur am Anfang der Kette")
        XCTAssertNotNil(KmChainText.conflict(a))

        // Umgekehrt: rückwärts unter dem Stand davor → Überschneidung
        let low = [readBefore,
                   leg("A", hour: 8, km: (1000, 1010), distance: 10),
                   leg("B", hour: 9, km: (1010, 1030), distance: 20),
                   leg("C", hour: 11, km: (1020, 1030), distance: 10, estimated: false, editable: false)]
        let r2 = KmChain.backward(legs: low, readings: [])
        XCTAssertEqual(r2["A"]?.kmStart, 990)
        XCTAssertEqual(r2["A"]?.conflictKm, -10)
    }

    func testToleranceGrowsWithDistance() {
        XCTAssertEqual(KmChain.tolerance(spanKm: 10), 3)
        XCTAssertEqual(KmChain.tolerance(spanKm: 200), 10)
        // 4 km Differenz auf 200 km → angeglichen
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1100), distance: 100),
                    leg("B", hour: 12, km: (1100, 1200), distance: 100),
                    leg("C", hour: 16, km: (1204, 1210), distance: 6, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [])
        XCTAssertEqual(result["A"]?.kmStart, 1000)
        XCTAssertEqual(result["A"]?.kmEnd, 1104)
        XCTAssertNil(result["A"]?.conflictKm)
    }

    // MARK: Nie überschreiben

    func testLockedClosedOrForeignTripsStayUntouched() {
        // A gehört zu einem abgeschlossenen Monat bzw. ist fremd (nicht editierbar, geschätzt) → unverändert;
        // B erhält den Vorschlag und wird mit dem (Vorwärts-)Ende von A verglichen
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10, estimated: true, editable: false),
                    leg("B", hour: 9, km: (1010, 1030), distance: 20),
                    leg("C", hour: 11, km: (1032, 1040), distance: 8, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [])
        XCTAssertNil(result["A"])
        XCTAssertEqual(result["B"]?.kmEnd, 1032)
        XCTAssertEqual(result["B"]?.kmStart, 1010, "2 km Differenz → an das Ende von A angeglichen")
        XCTAssertEqual(result["B"]?.previousKm, 1010)

        // Abgelesene fremde Fahrt (geteiltes Fahrzeug) dient als Anker, bleibt selbst unverändert
        let foreign = [leg("A", hour: 8, km: (1000, 1010), distance: 10),
                       leg("F", hour: 9, km: (1015, 1030), distance: 15, estimated: false, editable: false)]
        let r2 = KmChain.backward(legs: foreign, readings: [])
        XCTAssertEqual(r2["A"]?.kmEnd, 1015)
        XCTAssertNil(r2["F"])
    }

    func testTripWithoutDistanceGetsEndOnlyAndStopsChain() {
        // B ohne GPS: km-Beginn bleibt aus der Vorwärtskette, die Kette endet dort (A ohne Vorschlag)
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1010, 1010), distance: nil),
                    leg("C", hour: 11, km: (1035, 1045), distance: 10, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [])
        XCTAssertEqual(result["B"]?.kmStart, 1010)
        XCTAssertEqual(result["B"]?.kmEnd, 1035)
        XCTAssertEqual(result["B"]?.startFromForward, true)
        XCTAssertNil(result["A"])

        // Vorwärts-Beginn über dem Anker → kein (ungültiger) Vorschlag
        let bad = [leg("B", hour: 9, km: (1040, 1040), distance: nil),
                   leg("C", hour: 11, km: (1035, 1045), distance: 10, estimated: false, editable: false)]
        XCTAssertTrue(KmChain.backward(legs: bad, readings: []).isEmpty)
    }

    // MARK: km-Stand / Tankvorgang (nur Tag)

    func testDayReadingsOnlyWhenWholeDayBetweenTrips() {
        let day3 = date("2026-12-03T00:00:00+01:00")
        let day4 = date("2026-12-04T00:00:00+01:00")
        let reading = KmChain.Reading(from: day3, to: day4, km: 1033, kind: .fuel)
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1010, 1030), distance: 20),
                    leg("D", hour: 8, day: 5, km: (1030, 1040), distance: 10)]
        let result = KmChain.backward(legs: legs, readings: [reading])
        XCTAssertEqual(result["B"]?.kmEnd, 1033)
        XCTAssertEqual(result["B"]?.anchor.kind, .fuel)
        XCTAssertEqual(result["B"]?.anchor.hasTime, false)
        XCTAssertEqual(result["A"]?.kmStart, 1000, "3 km → angeglichen")
        XCTAssertNil(result["D"], "nach dem km-Stand kein späterer Anker")

        // km-Stand am selben Tag wie eine Fahrt: Reihenfolge unbekannt → ignoriert
        let sameDay = KmChain.Reading(from: date("2026-12-02T00:00:00+01:00"), to: day3, km: 1033, kind: .odometer)
        XCTAssertTrue(KmChain.backward(legs: Array(legs.prefix(3)), readings: [sameDay]).isEmpty)
    }

    func testReadingBetweenOpenTripsSplitsChain() {
        // km-Stand zwischen B und D: D aus der Folgefahrt, B aus dem km-Stand; D wird mit dem km-Stand verglichen
        let reading = KmChain.Reading(from: date("2026-12-03T00:00:00+01:00"),
                                      to: date("2026-12-04T00:00:00+01:00"), km: 1031, kind: .odometer)
        let legs = [leg("B", hour: 9, km: (1010, 1030), distance: 20),
                    leg("D", hour: 8, day: 5, km: (1030, 1040), distance: 10),
                    leg("E", hour: 8, day: 6, km: (1050, 1060), distance: 10, estimated: false, editable: false)]
        let result = KmChain.backward(legs: legs, readings: [reading])
        XCTAssertEqual(result["D"]?.kmEnd, 1050)
        XCTAssertEqual(result["D"]?.kmStart, 1040)
        XCTAssertEqual(result["D"]?.conflictKm, 9, "9 km nach dem km-Stand nicht erfasst")
        XCTAssertEqual(result["B"]?.kmEnd, 1031)
        XCTAssertEqual(result["B"]?.anchor.kind, .odometer)
    }

    // MARK: Bestätigen

    func testEnteredEndAndConfirmValues() throws {
        // Eingabe in der letzten offenen Fahrt C: km-Beginn rückwärts (Vorfahrt B offen)
        let c = leg("C", hour: 11, km: (1030, 1040), distance: 10)
        let legs = [readBefore,
                    leg("A", hour: 8, km: (1000, 1010), distance: 10),
                    leg("B", hour: 9, km: (1010, 1030), distance: 20),
                    c]
        let entered = KmChain.Reading(from: c.end, to: c.end, km: 1044, kind: .entered)
        let result = KmChain.backward(legs: legs, readings: [entered])
        let pc = try XCTUnwrap(result["C"])
        XCTAssertEqual(pc.kmStart, 1034)
        XCTAssertEqual(pc.kmEnd, 1044)
        XCTAssertEqual(pc.anchor.kind, .entered)
        let values = KmChain.confirmValues(kmStart: 1030, kmEnd: 1040, entered: 1044, proposal: nil,
                                           enteredProposal: pc, acceptConflict: false)
        XCTAssertEqual(values.kmStart, 1034)
        XCTAssertEqual(values.kmEnd, 1044)
        XCTAssertFalse(values.estimated)

        // Vorfahrt abgelesen: Eingabe 1012 nach 10 km → km-Beginn bleibt lückenlos 1000
        let single = [readBefore, leg("A", hour: 8, km: (1000, 1010), distance: 10)]
        let a = KmChain.backward(legs: single, readings: [KmChain.Reading(from: single[1].end, to: single[1].end,
                                                                           km: 1012, kind: .entered)])["A"]
        XCTAssertEqual(a?.kmStart, 1000)
        // Grosse Abweichung (Konflikt) → km-Beginn bleibt, ausser der Nutzer übernimmt die Rückwärtskette
        let far = KmChain.backward(legs: single, readings: [KmChain.Reading(from: single[1].end, to: single[1].end,
                                                                             km: 1100, kind: .entered)])["A"]
        XCTAssertEqual(far?.conflictKm, 90)
        let kept = KmChain.confirmValues(kmStart: 1000, kmEnd: 1010, entered: 1100, proposal: nil,
                                         enteredProposal: far, acceptConflict: false)
        XCTAssertEqual(kept.kmStart, 1000)
        XCTAssertEqual(kept.kmEnd, 1100)
        let accepted = KmChain.confirmValues(kmStart: 1000, kmEnd: 1010, entered: 1100, proposal: nil,
                                             enteredProposal: far, acceptConflict: true)
        XCTAssertEqual(accepted.kmStart, 1090)

        // Ohne Eingabe: Vorschlag übernehmen, weiterhin geschätzt; Konflikt → unverändert
        let b = try XCTUnwrap(result["B"])
        let noEntry = KmChain.confirmValues(kmStart: 1010, kmEnd: 1030, entered: nil, proposal: b,
                                            enteredProposal: nil, acceptConflict: false)
        XCTAssertEqual(noEntry.kmStart, b.kmStart)
        XCTAssertEqual(noEntry.kmEnd, 1034)
        XCTAssertTrue(noEntry.estimated)
        var conflicting = b
        conflicting.conflictKm = 12
        let unchanged = KmChain.confirmValues(kmStart: 1010, kmEnd: 1030, entered: nil, proposal: conflicting,
                                              enteredProposal: nil, acceptConflict: false)
        XCTAssertEqual(unchanged.kmStart, 1010)
        XCTAssertEqual(unchanged.kmEnd, 1030)
        XCTAssertTrue(unchanged.estimated)
    }

    // MARK: Store (Lokalmodus)

    @MainActor
    func testStoreProposalsSkipConfirmedAndUseFuelReading() throws {
        let store = TenantStore(localDirectory: Fixture.tempDirectory())
        store.save(Vehicle(id: Fixture.vehicleId, name: "Golf", plate: "ZH 1", initialKm: 1000))
        func trip(_ id: String, _ start: String, _ km: (Int, Int), gps: Double?, estimated: Bool,
                  status: String) -> Trip {
            var t = Fixture.trip(id, start: start, end: start.replacingOccurrences(of: "T08", with: "T09"),
                                 kmStart: km.0, kmEnd: km.1, category: status == "draft" ? "unknown" : "private",
                                 status: status)
            t.kmEstimated = estimated
            t.distanceGps = gps
            return t
        }
        store.save(trip("a", "2026-12-01T08:00:00+01:00", (1000, 1010), gps: 10, estimated: true, status: "draft"))
        store.save(trip("b", "2026-12-02T08:00:00+01:00", (1010, 1020), gps: 10, estimated: true, status: "draft"))
        // Tankvorgang am 3.12. (ganzer Tag zwischen b und c) mit abgelesenem Stand
        store.save(FuelEntry(vehicleId: Fixture.vehicleId, date: Fixture.day("2026-12-03"), km: 1022, liters: 40,
                             priceTotal: 70))
        // c bestätigt, aber geschätzt → nie verändert
        store.save(trip("c", "2026-12-05T08:00:00+01:00", (1020, 1030), gps: 10, estimated: true,
                        status: "confirmed"))
        let proposals = store.kmBackwardProposals(for: Fixture.vehicleId)
        XCTAssertEqual(proposals["b"]?.kmEnd, 1022)
        XCTAssertEqual(proposals["b"]?.kmStart, 1012)
        XCTAssertEqual(proposals["b"]?.anchor.kind, .fuel)
        XCTAssertEqual(proposals["a"]?.kmEnd, 1012)
        XCTAssertNil(proposals["c"])
        // Eingabe in der Bestätigung von b als Anker
        let entered = store.kmBackwardProposals(for: Fixture.vehicleId, enteredEnd: (tripId: "b", km: 1021))
        XCTAssertEqual(entered["b"]?.kmStart, 1011)
        XCTAssertEqual(entered["b"]?.anchor.kind, .entered)
    }

    // MARK: Blättern im Review

    func testReviewPagerNeighborAndStep() {
        let old = ["a", "b", "c", "d"]
        // sichtbare Fahrt bestätigt → nächste danach
        XCTAssertEqual(ReviewPager.neighbor(of: "b", old: old, new: ["a", "c", "d"]), "c")
        // letzte bestätigt → die davor
        XCTAssertEqual(ReviewPager.neighbor(of: "d", old: old, new: ["a", "b", "c"]), "c")
        // letzte bestätigt, gleichzeitig neue Fahrt angehängt → die neue
        XCTAssertEqual(ReviewPager.neighbor(of: "d", old: old, new: ["a", "b", "c", "e"]), "e")
        // noch offen → bleibt
        XCTAssertEqual(ReviewPager.neighbor(of: "b", old: old, new: ["b", "c"]), "b")
        XCTAssertNil(ReviewPager.neighbor(of: "b", old: old, new: []))
        XCTAssertEqual(ReviewPager.neighbor(of: nil, old: [], new: ["x"]), "x")

        XCTAssertEqual(ReviewPager.step(from: "b", by: 1, in: old), "c")
        XCTAssertEqual(ReviewPager.step(from: "a", by: -1, in: old), "a")
        XCTAssertEqual(ReviewPager.step(from: "d", by: 1, in: old), "d")
        XCTAssertEqual(ReviewPager.step(from: "zz", by: 1, in: old), "b")
        XCTAssertNil(ReviewPager.step(from: nil, by: 1, in: []))
    }
}
