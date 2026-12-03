import XCTest
@testable import Fahrzeugbuch

/// Korrektur nach TestFlight 0.3.1: Aufzeichnungen, die im Hintergrund starteten, erhielten keinen GPS-Fix und
/// wurden als «zu kurz (0.00 km)» verworfen. Geprüft werden die reine Logik der Verwerfen-Regel, der
/// Duplikatfilter für zwei Standortquellen, der Wächter «kein GPS-Fix» und der Tipp «Route ohne Auto».
final class RecordingFallbackTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Verwerfen-Regel

    func testCarConnectedTripWithoutGPSIsKept() {
        // Fall aus dem Protokoll: über Bluetooth gestartet, 1450 s, kein einziger Fix → früher verworfen
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 0, duration: 1450,
                                           hasFix: false), .keepWithoutGPS)
        XCTAssertEqual(TripKeepRule.Decision.keepWithoutGPS.note, "ohne GPS aufgezeichnet – km prüfen")
        // Grenze: genau 3 min gilt
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 0,
                                           duration: TripKeepRule.carConfirmedMinDuration, hasFix: false),
                       .keepWithoutGPS)
    }

    func testCarConnectedShortTripFallsBackToMinimums() {
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 0, duration: 179,
                                           hasFix: false), .discard, "unter 3 min: Mindestwerte")
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 1.2, duration: 150,
                                           hasFix: true), .keep, "kurze echte Fahrt erfüllt die Mindestwerte")
    }

    func testCarConnectedTripWithPartialGPSIsKeptForReview() {
        let d = TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 0.1, duration: 900, hasFix: true)
        XCTAssertEqual(d, .keepIncompleteGPS)
        XCTAssertNotNil(d.note)
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: true, distanceKm: 12.4, duration: 900,
                                           hasFix: true), .keep)
        XCTAssertNil(TripKeepRule.Decision.keep.note)
    }

    func testMotionOnlyStartKeepsMinimums() {
        // Reiner Bewegungsstart (keine Verbindung zum Auto): Bus, Umparkieren → verwerfen wie bisher
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: false, distanceKm: 0, duration: 1450,
                                           hasFix: false), .discard)
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: false, distanceKm: 0.29, duration: 600,
                                           hasFix: true), .discard)
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: false, distanceKm: 2, duration: 89,
                                           hasFix: true), .discard)
        XCTAssertEqual(TripKeepRule.decide(source: "auto", carConnected: false, distanceKm: 0.3, duration: 90,
                                           hasFix: true), .keep)
    }

    func testManualTripsAreNeverDiscarded() {
        XCTAssertEqual(TripKeepRule.decide(source: "manual", carConnected: false, distanceKm: 0, duration: 10,
                                           hasFix: true), .keep)
        XCTAssertEqual(TripKeepRule.decide(source: "manual", carConnected: false, distanceKm: 0, duration: 1200,
                                           hasFix: false), .keepWithoutGPS)
    }

    // MARK: Duplikatfilter (liveUpdates + CLLocationManager)

    func testDeduplicatorDropsSameAndOlderFixes() {
        var dedup = FixDeduplicator()
        XCTAssertTrue(dedup.accept(t0))
        XCTAssertFalse(dedup.accept(t0), "derselbe Fix aus der zweiten Quelle")
        XCTAssertFalse(dedup.accept(t0.addingTimeInterval(-3)), "älterer Fix")
        XCTAssertFalse(dedup.accept(t0.addingTimeInterval(0.2)), "praktisch derselbe Zeitpunkt")
        XCTAssertTrue(dedup.accept(t0.addingTimeInterval(1)))
        XCTAssertEqual(dedup.lastTimestamp, t0.addingTimeInterval(1))
        XCTAssertFalse(dedup.accept(t0.addingTimeInterval(1)), "1-Hz-Fix der anderen Quelle")
        XCTAssertTrue(dedup.accept(t0.addingTimeInterval(2)))
    }

    func testDeduplicatorResetAcceptsAgain() {
        var dedup = FixDeduplicator()
        XCTAssertTrue(dedup.accept(t0))
        dedup.reset()
        XCTAssertNil(dedup.lastTimestamp)
        XCTAssertTrue(dedup.accept(t0.addingTimeInterval(-10)), "nach dem Neustart der Updates")
    }

    // MARK: Wächter «kein GPS-Fix»

    func testWatchdogDecision() {
        XCTAssertEqual(FixWatchdog.decide(elapsed: 30, hasFix: false, classicRunning: false), .waiting)
        XCTAssertEqual(FixWatchdog.decide(elapsed: 60, hasFix: false, classicRunning: false), .startClassic)
        XCTAssertEqual(FixWatchdog.decide(elapsed: 61, hasFix: false, classicRunning: true), .classicRunning)
        XCTAssertEqual(FixWatchdog.decide(elapsed: 61, hasFix: true, classicRunning: false), .hasFix)
        XCTAssertEqual(FixWatchdog.decide(elapsed: 5, hasFix: true, classicRunning: true), .hasFix)
        XCTAssertEqual(FixWatchdog.checkpoints.first, 60)
    }

    func testClassicUpdatesStartOutsideForeground() {
        XCTAssertTrue(FixWatchdog.needsClassicAtStart(appActive: false), "Hintergrund bzw. inaktiv")
        XCTAssertFalse(FixWatchdog.needsClassicAtStart(appActive: true), "Vordergrund: liveUpdates genügen zuerst")
    }

    // MARK: Route ohne Auto im Hintergrund (Tipp Kurzbefehl)

    func testRouteWithoutCarCountsOncePerTrip() {
        var stats = RouteWithoutCarStats()
        XCTAssertTrue(stats.record(at: t0))
        XCTAssertFalse(stats.record(at: t0.addingTimeInterval(120)), "zweites Weck-Ereignis derselben Fahrt")
        XCTAssertEqual(stats.count(now: t0.addingTimeInterval(120)), 1)
        XCTAssertTrue(stats.record(at: t0.addingTimeInterval(RouteWithoutCarStats.minSpacing)))
        XCTAssertEqual(stats.count(now: t0.addingTimeInterval(RouteWithoutCarStats.minSpacing)), 2)
    }

    func testRouteWithoutCarTipAfterThreeTrips() {
        var stats = RouteWithoutCarStats()
        for day in 0..<2 { XCTAssertTrue(stats.record(at: t0.addingTimeInterval(Double(day) * 86400))) }
        let now = t0.addingTimeInterval(2 * 86400)
        XCTAssertFalse(stats.showsTip(now: now, shortcutUsedAt: nil))
        XCTAssertTrue(stats.record(at: now))
        XCTAssertTrue(stats.showsTip(now: now, shortcutUsedAt: nil))
        XCTAssertFalse(stats.showsTip(now: now, shortcutUsedAt: now.addingTimeInterval(-3600)),
                       "Kurzbefehl kürzlich genutzt → kein Tipp")
        // Im Protokoll höchstens einmal pro Tag
        XCTAssertTrue(stats.takeLogTip(now: now, shortcutUsedAt: nil))
        XCTAssertFalse(stats.takeLogTip(now: now.addingTimeInterval(3600), shortcutUsedAt: nil))
        XCTAssertTrue(stats.takeLogTip(now: now.addingTimeInterval(86400), shortcutUsedAt: nil))
    }

    func testRouteWithoutCarOldEventsExpire() {
        var stats = RouteWithoutCarStats()
        for day in 0..<3 { _ = stats.record(at: t0.addingTimeInterval(Double(day) * 86400)) }
        XCTAssertTrue(stats.showsTip(now: t0.addingTimeInterval(3 * 86400), shortcutUsedAt: nil))
        let later = t0.addingTimeInterval(RouteWithoutCarStats.window + 86400 + 1)
        XCTAssertEqual(stats.count(now: later), 1)
        XCTAssertFalse(stats.showsTip(now: later, shortcutUsedAt: nil))
        let decoded = try? JSONDecoder().decode(RouteWithoutCarStats.self, from: JSONEncoder().encode(stats))
        XCTAssertEqual(decoded, stats)
    }

    // MARK: Laufende Aufzeichnung merkt sich die Verbindung

    @MainActor
    func testActiveRecordingKeepsCarConnection() throws {
        var a = TrackStore.ActiveRecording(tenant: "t", vehicleId: "v", startedAt: t0, privateMode: false,
                                           source: "auto", distanceMeters: 0, points: [], first: nil, last: nil,
                                           finished: nil)
        XCTAssertNil(a.carConnection)
        a.carConnection = CarConnection.Kind.bluetooth.rawValue
        let decoded = try JSONDecoder().decode(TrackStore.ActiveRecording.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(decoded.carConnection, "bluetooth")
        // Ältere Datei ohne Feld: reiner Bewegungsstart
        let old = Data(#"{"tenant":"t","vehicleId":"v","startedAt":0,"privateMode":false,"source":"auto","distanceMeters":0,"points":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(TrackStore.ActiveRecording.self, from: old).carConnection)
        XCTAssertEqual(CarConnection.Kind.shortcut.label, "Kurzbefehl «Auto verbunden»")
    }
}
