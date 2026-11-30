import AVFoundation
import XCTest
@testable import Fahrzeugbuch

/// Robuste Auto-Erkennung: Auswertung der Bewegungs-Historie beim Wecken, Kurzbefehl «Auto verbunden» inkl.
/// Ablauf, Namensabgleich der Audio-Route, Fahrzeuge bei gesperrtem Fahrzeugbuch, Erkennungsprotokoll.
final class CarDetectionRobustnessTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func car(_ offset: TimeInterval, confidence: Int = 2, stationary: Bool = false) -> MotionSample {
        MotionSample(automotive: true, stationary: stationary, confidence: confidence, date: t0.addingTimeInterval(offset))
    }

    // MARK: Wecken (Historie statt nur letzte Meldung)

    func testWakeStartsOnOngoingCarPhaseOutsideFiveMinutes() {
        // Fahrt begann vor 10 min und dauert an: CoreMotion meldet nur Wechsel → einzige Meldung liegt vor dem
        // 5-min-Fenster (früher: Abfrage nur 5 min → leeres Ergebnis → kein Start)
        let a = MotionWake.assess([car(-600)], now: t0)
        XCTAssertTrue(a.inCar)
        XCTAssertEqual(a.lastCarAt, t0, "laufende Phase dauert bis jetzt")
    }

    func testWakeStartsWhenLastSampleIsUncertain() {
        // Letzte Meldung «automotive» mit tiefer Sicherheit bzw. «unbekannt» – früher kein Start
        let low = MotionWake.assess([car(-400), car(-200, confidence: 0)], now: t0)
        XCTAssertTrue(low.inCar)
        XCTAssertEqual(low.lastCarAt, t0.addingTimeInterval(-200))
        let unknown = MotionWake.assess([car(-400), MotionSample(automotive: false, confidence: 0,
                                                                  date: t0.addingTimeInterval(-100))], now: t0)
        XCTAssertTrue(unknown.inCar)
        // Rotlicht: automotive + stationary
        XCTAssertTrue(MotionWake.assess([car(-500), car(-240, confidence: 1, stationary: true)], now: t0).inCar)
        // Reihenfolge der Eingabe egal
        XCTAssertTrue(MotionWake.assess([car(-200, confidence: 0), car(-400)], now: t0).inCar)
    }

    func testWakeDoesNotStartOnFootParkedOrOld() {
        let walked = MotionWake.assess([car(-400), MotionSample(automotive: false, onFoot: true,
                                                                 date: t0.addingTimeInterval(-60))], now: t0)
        XCTAssertFalse(walked.inCar)
        XCTAssertTrue(walked.onFoot)
        // Fahrt endete vor 15 min
        XCTAssertFalse(MotionWake.assess([car(-1500), MotionSample(automotive: false, stationary: true,
                                                                    date: t0.addingTimeInterval(-900))], now: t0).inCar)
        // Fahrt endete vor 4 min, seither nur «stillstehend» → parkiert
        let parked = MotionWake.assess([car(-600), MotionSample(automotive: false, stationary: true,
                                                                 date: t0.addingTimeInterval(-240))], now: t0)
        XCTAssertFalse(parked.inCar)
        XCTAssertEqual(parked.lastCarAt, t0.addingTimeInterval(-240))
        // Eben angehalten (< 3 min): noch als Fahrt (kurze Fahrten verwirft der Coordinator)
        XCTAssertTrue(MotionWake.assess([car(-600), MotionSample(automotive: false, stationary: true,
                                                                  date: t0.addingTimeInterval(-60))], now: t0).inCar)
        // Nur unsicheres «automotive» bzw. keine Daten
        XCTAssertFalse(MotionWake.assess([car(-60, confidence: 0)], now: t0).inCar)
        XCTAssertFalse(MotionWake.assess([], now: t0).inCar)
    }

    // MARK: Kurzbefehl «Auto verbunden»

    func testShortcutConnectionExpiry() {
        let link = ShortcutCarConnection(connectedAt: t0, vehicleId: "v1", vehicleName: "Golf")
        XCTAssertTrue(ShortcutCarLink.isActive(link, now: t0.addingTimeInterval(3600), lastCarMotionAt: nil))
        XCTAssertFalse(ShortcutCarLink.isActive(link, now: t0.addingTimeInterval(2 * 3600 + 1), lastCarMotionAt: nil),
                       "2 h ohne Autofahrt")
        XCTAssertTrue(ShortcutCarLink.isActive(link, now: t0.addingTimeInterval(4 * 3600),
                                               lastCarMotionAt: t0.addingTimeInterval(3 * 3600)),
                      "lange Fahrt hält die Verbindung")
        XCTAssertFalse(ShortcutCarLink.isActive(link, now: t0.addingTimeInterval(12 * 3600 + 1),
                                                lastCarMotionAt: t0.addingTimeInterval(12 * 3600)), "höchstens 12 h")
        XCTAssertNotNil(ShortcutCarLink.expiryReason(link, now: t0.addingTimeInterval(13 * 3600), lastCarMotionAt: nil))
        let c = ShortcutCarLink.connection(link)
        XCTAssertEqual(c.kind, .shortcut)
        XCTAssertEqual(c.vehicleId, "v1")
        XCTAssertEqual(c.name, "Kurzbefehl (Golf)")
    }

    func testShortcutConnectionCountsAsCar() {
        let link = ShortcutCarConnection(connectedAt: t0, vehicleId: "v2", vehicleName: nil)
        let golf = CarDevice(uid: "00:11:22:AA:BB:CC-tacl", name: "Golf", vehicleId: "v1")
        let a2dp = AudioPortInfo(type: AVAudioSession.Port.bluetoothA2DP.rawValue, uid: "00:11:22:AA:BB:CC-tacl",
                                 name: "Golf")
        // Ohne Route: Kurzbefehl zählt (auch bei Auto-Erkennung «Aus»)
        let viaShortcut = CarRouteMatcher.connection(mode: .bluetooth, outputs: [], devices: [golf],
                                                     carPlaySceneConnected: false, carPlayVehicleId: nil, shortcut: link)
        XCTAssertEqual(viaShortcut?.kind, .shortcut)
        XCTAssertEqual(viaShortcut?.vehicleId, "v2")
        XCTAssertEqual(CarRouteMatcher.connection(mode: .off, outputs: [], devices: [], carPlaySceneConnected: false,
                                                  carPlayVehicleId: nil, shortcut: link)?.kind, .shortcut)
        // Gelerntes Gerät in der Route geht vor
        XCTAssertEqual(CarRouteMatcher.connection(mode: .bluetooth, outputs: [a2dp], devices: [golf],
                                                  carPlaySceneConnected: false, carPlayVehicleId: nil,
                                                  shortcut: link)?.kind, .bluetooth)
        // Start nur mit kürzlicher Fahrterkennung – auch ohne Auto-Erkennung
        let shortcut = ShortcutCarLink.connection(link)
        let now = t0.addingTimeInterval(120)
        XCTAssertTrue(CarRouteMatcher.connectStartAllowed(mode: .off, connection: shortcut,
                                                          lastCarMotionAt: now.addingTimeInterval(-30), now: now))
        XCTAssertFalse(CarRouteMatcher.connectStartAllowed(mode: .bluetooth, connection: shortcut,
                                                           lastCarMotionAt: nil, now: now),
                       "«Auto verbunden» allein startet keine Fahrt")
    }

    // MARK: Audio-Route

    func testRouteMatchFallsBackToUniqueName() {
        let golf = CarDevice(uid: "00:11:22:AA:BB:CC-tacl", name: "Golf", vehicleId: "v1")
        let otherUID = AudioPortInfo(type: AVAudioSession.Port.bluetoothA2DP.rawValue, uid: "BT-LE-1234", name: " golf ")
        XCTAssertEqual(CarRouteMatcher.matchingDevice([otherUID], devices: [golf])?.0.vehicleId, "v1")
        let twin = CarDevice(uid: "99:99:99:99:99:99-tacl", name: "Golf", vehicleId: "v2")
        XCTAssertNil(CarRouteMatcher.matchingDevice([otherUID], devices: [golf, twin]), "Name nicht eindeutig")
        let carPlay = AudioPortInfo(type: AVAudioSession.Port.carAudio.rawValue, uid: "CarPlay-9", name: "Golf")
        XCTAssertNil(CarRouteMatcher.matchingDevice([carPlay], devices: [golf]), "CarPlay-Audio nur über die Kennung")
        XCTAssertTrue(CarRouteMatcher.matchDiagnosis([otherUID], devices: [golf]).contains("über den Namen"))
        XCTAssertEqual(CarRouteMatcher.matchDiagnosis([], devices: [golf]), "kein Bluetooth-/CarPlay-Ausgang in der Route")
    }

    func testRouteDescriptionHasNoIdentifiers() {
        let a2dp = AudioPortInfo(type: AVAudioSession.Port.bluetoothA2DP.rawValue, uid: "00:11:22:AA:BB:CC-tacl",
                                 name: "Golf")
        let speaker = AudioPortInfo(type: AVAudioSession.Port.builtInSpeaker.rawValue, uid: "Speaker", name: "Speaker")
        let text = CarRouteMatcher.describe([a2dp, speaker])
        XCTAssertEqual(text, "Bluetooth-Audio (A2DP) «Golf», Lautsprecher «Speaker»")
        XCTAssertFalse(text.contains("00:11"))
        XCTAssertEqual(CarRouteMatcher.describe([]), "keine Ausgänge")
    }

    // MARK: Fahrzeuge bei gesperrtem Fahrzeugbuch

    func testAutomationVehicleCacheChoice() {
        let cache = AutomationVehicleCache(tenant: "t", vehicles: [.init(id: "a", name: "Audi"), .init(id: "b", name: "BMW")],
                                           defaultId: "b")
        XCTAssertEqual(cache.choose(preferredId: nil)?.name, "BMW")
        XCTAssertEqual(cache.choose(preferredId: "a")?.name, "Audi", "Zuordnung des Geräts vor Standardfahrzeug")
        XCTAssertEqual(cache.choose(preferredId: "x")?.name, "BMW")
        let noDefault = AutomationVehicleCache(tenant: "t", vehicles: cache.vehicles, defaultId: nil)
        XCTAssertNil(noDefault.choose(preferredId: nil), "mehrere ohne Wahl: nicht raten")
        let single = AutomationVehicleCache(tenant: "t", vehicles: [.init(id: "a", name: "Audi")], defaultId: nil)
        XCTAssertEqual(single.choose(preferredId: nil)?.id, "a")
    }

    // MARK: Erkennungsprotokoll

    func testDetectionLogRingBuffer() {
        var buffer = DetectionLogBuffer(capacity: 3)
        for i in 1...5 { buffer.append("Eintrag \(i)", at: t0.addingTimeInterval(Double(i))) }
        XCTAssertEqual(buffer.entries.map(\.text), ["Eintrag 3", "Eintrag 4", "Eintrag 5"])
        // Wiederholung innert 5 min nicht erneut
        XCTAssertFalse(buffer.append("Eintrag 5", at: t0.addingTimeInterval(100)))
        XCTAssertTrue(buffer.append("Eintrag 5", at: t0.addingTimeInterval(5 + DetectionLogBuffer.dedupeWindow)))
        XCTAssertEqual(buffer.entries.count, 3)
        // Einzeilig, gekürzt, leer ignoriert
        XCTAssertEqual(DetectionLogBuffer.sanitize("a\nb\nc "), "a b c")
        XCTAssertEqual(DetectionLogBuffer.sanitize(String(repeating: "x", count: 1000)).count,
                       DetectionLogBuffer.maxTextLength)
        XCTAssertFalse(buffer.append("   "))
    }

    func testDetectionLogMergeAndExport() {
        var buffer = DetectionLogBuffer(capacity: 3)
        buffer.append("neu", at: t0.addingTimeInterval(100))
        let older = [DetectionLogEntry(at: t0, text: "alt 1"), DetectionLogEntry(at: t0.addingTimeInterval(50), text: "alt 2"),
                     DetectionLogEntry(at: t0.addingTimeInterval(-50), text: "alt 0")]
        buffer.merge(older)
        XCTAssertEqual(buffer.entries.map(\.text), ["alt 1", "alt 2", "neu"], "zeitlich sortiert, Kapazität")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HH:mm:ss"
        let text = buffer.exportText(header: "Kopf", formatter: f)
        XCTAssertTrue(text.hasPrefix("Kopf\n\n"))
        XCTAssertTrue(text.contains("08:00:00  alt 1"))
        XCTAssertTrue(text.hasSuffix("08:01:40  neu\n"))
    }

    @MainActor
    func testDetectionLogPersistsInFile() {
        let dir = Fixture.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("log.json")
        let log = DetectionLog(fileURL: url, capacity: 5)
        log.add("Geweckt (Test)")
        log.add("Fahrt gestartet")
        let reopened = DetectionLog(fileURL: url, capacity: 5)
        XCTAssertEqual(reopened.entries.map(\.text), ["Geweckt (Test)", "Fahrt gestartet"])
        reopened.clear()
        XCTAssertTrue(reopened.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
