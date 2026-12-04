import Foundation

// Reine Entscheidungslogik der Fahrterkennung (ohne CoreLocation/CoreMotion-Objekte, ohne Actor),
// damit sie in den Unit-Tests direkt geprüft werden kann. Aufrufer: `TripDetector`, `TripRecorder`,
// `TripCoordinator`.

/// Zeitpunkte einer Fahrt.
enum TripTiming {
    /// Ende einer Fahrt = Zeitstempel des letzten Bewegungspunkts (nicht der Moment der Auswertung):
    /// Wird die App beim Parkieren suspendiert, wertet iOS den Stopp oft erst Stunden später aus (Q2).
    /// Ohne Punkt (kein GPS) gilt `now`. Ergebnis liegt immer in `startedAt…now`.
    static func endDate(lastMovingTs: Double?, startedAt: Date, now: Date) -> Date {
        guard let lastMovingTs else { return max(now, startedAt) }
        let last = Date(timeIntervalSince1970: lastMovingTs)
        return min(max(last, startedAt), max(now, startedAt))
    }
}

/// Lücken in der Aufzeichnung (Q2): Nach mehr als 10 Minuten ohne Bewegungspunkt gehört die nächste
/// Bewegung zu einer neuen Fahrt – ausser CoreMotion meldete in der Lücke überwiegend «im Auto» (Stau, Q4).
enum RecordingGap {
    static let splitAfter: TimeInterval = 600
    /// So viel «gehend/laufend/Velo» in der Lücke genügt für eine neue Fahrt (ausgestiegen)
    static let onFootThreshold: TimeInterval = 60
    /// Mindestanteil «automotive» in der Lücke, damit sie als Stau (gleiche Fahrt) gilt
    static let automotiveShare = 0.5

    /// Liegt zwischen zwei Bewegungspunkten eine Lücke?
    static func isGap(previousTs: Double, nextTs: Double) -> Bool {
        nextTs - previousTs > splitAfter
    }

    /// Neue Fahrt nach der Lücke `gapStart…gapEnd`? `samples` = CoreMotion-Historie (auch Einträge, die vor
    /// der Lücke begonnen haben; der letzte davor gilt ab `gapStart`). `nil`/leer = unbekannt → aufteilen.
    static func shouldSplit(gapStart: Date, gapEnd: Date, samples: [MotionSample]?) -> Bool {
        let total = gapEnd.timeIntervalSince(gapStart)
        guard total > splitAfter else { return false }
        guard let samples, !samples.isEmpty else { return true }
        let sorted = samples.sorted { $0.date < $1.date }
        var automotive: TimeInterval = 0
        var onFoot: TimeInterval = 0
        for (i, s) in sorted.enumerated() {
            let next = i + 1 < sorted.count ? sorted[i + 1].date : gapEnd
            let from = max(s.date, gapStart)
            let to = min(next, gapEnd)
            guard to > from else { continue }
            let d = to.timeIntervalSince(from)
            if s.isOnFoot {
                onFoot += d
            } else if s.automotive {
                automotive += d
            }
        }
        if onFoot >= onFootThreshold { return true }
        return automotive < total * automotiveShare
    }

    /// Nach einem Neustart der App: automatisch gestartete Fahrt nicht fortsetzen, sondern am letzten
    /// Bewegungspunkt beenden, wenn dieser länger als `splitAfter` zurückliegt (sonst verschmelzen Fahrten).
    /// Manuelle Fahrten setzt die App fort (der Nutzer beendet sie selbst; Ende = letzter Bewegungspunkt).
    static func endsOnResume(source: String, lastMovingAt: Date, now: Date) -> Bool {
        source == "auto" && now.timeIntervalSince(lastMovingAt) > splitAfter
    }
}

/// Automatischer Stopp einer automatisch gestarteten Fahrt.
enum TripStopRule {
    /// Kein «automotive» und keine Bewegung seit … → Ende
    static let stopAfter: TimeInterval = 180
    /// iOS meldet Stillstand (`CLLocationUpdate.isStationary`) seit … und CoreMotion nicht mehr «automotive»
    static let stationaryStopAfter: TimeInterval = 60
    /// Manuelle Fahrt ohne GPS-Bewegung → Vorschlag «Fahrt beenden?»
    static let stopWithoutMovement: TimeInterval = 600
    /// Ab dieser Geschwindigkeit (m/s) zählt ein Fix als Bewegung (Kolonnenverkehr, Q4)
    static let movingSpeed = 1.0

    static func shouldStop(now: Date, lastAutomotiveAt: Date?, lastMovingAt: Date?, watchStartedAt: Date?,
                           stillInCar: Bool, stationarySince: Date?) -> Bool {
        let lastActive = [lastAutomotiveAt, lastMovingAt, watchStartedAt].compactMap { $0 }.max() ?? now
        let idle = now.timeIntervalSince(lastActive)
        func carWithin(_ window: TimeInterval) -> Bool {
            lastAutomotiveAt.map { now.timeIntervalSince($0) < window } ?? false
        }
        // (1) CoreMotion nicht mehr «im Auto» und weder Auto noch GPS-Bewegung seit 3 min
        if !stillInCar && idle > stopAfter { return true }
        // (2) iOS meldet Stillstand und CoreMotion widerspricht nicht → früh beenden (vor dem Suspendieren)
        if let s = stationarySince, now.timeIntervalSince(s) >= stationaryStopAfter,
           !stillInCar, !carWithin(stationaryStopAfter) {
            return true
        }
        // Früher zusätzlich: «10 min ohne GPS-Bewegung → Ende» auch bei «automotive». Das teilte Fahrten im
        // Stau (Q4). Jetzt endet eine Fahrt ohne GPS-Bewegung nur, wenn CoreMotion nicht mehr «automotive»
        // meldet – das deckt (1) ab. CoreMotion meldet nur Wechsel; die letzte Aktivität gilt bis zur nächsten.
        return false
    }
}

/// Fahrzeugwahl für Automatik, Siri/Kurzbefehle und CarPlay (Q3): nie stillschweigend «das erste».
enum DefaultVehicleChoice {
    /// - Parameters:
    ///   - preferredId: Zuordnung der Auto-Erkennung (Bluetooth-Gerät / CarPlay), falls vorhanden
    ///   - storedId: ausdrücklich gewähltes Standardfahrzeug (Einstellungen bzw. zuletzt gestartete Fahrt)
    ///   - activeIds: nicht stornierte Fahrzeuge des Mandanten
    /// - Returns: Fahrzeug-ID oder `nil` (dann klare Meldung statt Raten)
    static func automation(preferredId: String?, storedId: String?, activeIds: [String]) -> String? {
        if let preferredId, activeIds.contains(preferredId) { return preferredId }
        if let storedId, activeIds.contains(storedId) { return storedId }
        return activeIds.count == 1 ? activeIds.first : nil
    }

    static let missingText = "Kein Standardfahrzeug festgelegt – in odovio unter Einstellungen › Fahrtenbuch "
        + "› Standardfahrzeug wählen."
}

/// Fahrzeuge für die Automatik bei gesperrtem Fahrzeugbuch.
///
/// Die Mandantendatei hat den Dateischutz «completeUnlessOpen»: Weckt iOS die beendete App bei gesperrtem
/// iPhone (Standortänderung während der Fahrt), ist sie nicht lesbar – das Fahrzeugbuch hat dann keine
/// Fahrzeuge, und die Automatik fand früher kein Fahrzeug (kein Start, nur `lastError`). Deshalb merkt sich die
/// App Kennung und Name der Fahrzeuge sowie das Standardfahrzeug in den UserDefaults (nach der ersten
/// Entsperrung lesbar); die Fahrt selbst landet wie bisher als ausstehend im Fahrzeugbuch.
struct AutomationVehicleCache: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var id: String
        var name: String
    }

    var tenant: String
    var vehicles: [Entry]
    /// Ausdrücklich gewähltes Standardfahrzeug zum Zeitpunkt des Speicherns
    var defaultId: String?

    /// Gleiche Regel wie `DefaultVehicleChoice.automation`, auf den gespeicherten Fahrzeugen.
    func choose(preferredId: String?) -> Entry? {
        guard let id = DefaultVehicleChoice.automation(preferredId: preferredId, storedId: defaultId,
                                                       activeIds: vehicles.map(\.id)) else { return nil }
        return vehicles.first { $0.id == id }
    }
}

/// Behalten oder verwerfen einer beendeten Aufzeichnung (Fehlalarm der Automatik vs. echte Fahrt ohne GPS).
///
/// TestFlight 0.3.1: Im Hintergrund gestartete Aufzeichnungen erhielten keinen einzigen GPS-Fix und wurden nach
/// 24–30 min Fahrt als «zu kurz (0.00 km)» verworfen. Die Mindestwerte gelten deshalb nur noch für reine
/// Bewegungsstarts (CoreMotion «im Auto» ohne Verbindung zum Auto). Eine über CarPlay, ein gelerntes
/// Bluetooth-Gerät oder den Kurzbefehl «Auto verbunden» bestätigte Fahrt ab `carConfirmedMinDuration` wird nie
/// verworfen, sondern – auch ohne GPS – als Entwurf mit km aus der km-Kette (geschätzt) gespeichert.
enum TripKeepRule {
    /// Reine Bewegungsstarts darunter gelten als Fehlalarm (Bus, Umparkieren)
    static let minDistanceKm = 0.3
    static let minDuration: TimeInterval = 90
    /// Über eine Verbindung zum Auto gestartete Fahrt ab dieser Dauer immer behalten
    static let carConfirmedMinDuration: TimeInterval = 180

    enum Decision: Equatable {
        /// normal speichern
        case keep
        /// speichern, aber kein einziger GPS-Fix: km aus der km-Kette, als Schätzung markiert
        case keepWithoutGPS
        /// speichern, GPS nur lückenhaft (Distanz unter dem Minimum trotz langer Fahrt): km prüfen
        case keepIncompleteGPS
        /// Fehlalarm, nichts speichern
        case discard

        /// Notiz der Fahrt (nur bei unsicheren km)
        var note: String? {
            switch self {
            case .keepWithoutGPS: return "ohne GPS aufgezeichnet – km prüfen"
            case .keepIncompleteGPS: return "GPS unvollständig aufgezeichnet – km prüfen"
            case .keep, .discard: return nil
            }
        }
    }

    /// - Parameters:
    ///   - source: "auto" (Automatik) oder "manual" (Knopf, Kurzbefehl «Fahrt starten», CarPlay)
    ///   - carConnected: Start der Automatik über CarPlay, gelerntes Bluetooth-Gerät oder Kurzbefehl «Auto verbunden»
    ///   - hasFix: mindestens ein brauchbarer GPS-Fix während der Aufzeichnung
    static func decide(source: String, carConnected: Bool, distanceKm: Double, duration: TimeInterval,
                       hasFix: Bool) -> Decision {
        guard source == "auto" else {
            // Manuell gestartete Fahrten werden nie verworfen (der Nutzer hat sie ausdrücklich begonnen)
            return hasFix ? .keep : .keepWithoutGPS
        }
        if carConnected && duration >= carConfirmedMinDuration {
            if !hasFix { return .keepWithoutGPS }
            return distanceKm < minDistanceKm ? .keepIncompleteGPS : .keep
        }
        if distanceKm < minDistanceKm || duration < minDuration { return .discard }
        return .keep
    }
}

/// Doppelte Fixes ausfiltern: Laufen `CLLocationUpdate.liveUpdates` und klassische `CLLocationManager`-Updates
/// gleichzeitig, liefern beide oft denselben Fix (gleicher Zeitstempel). Verarbeitet wird nur ein Fix, der
/// mindestens `minSpacing` neuer ist als der zuletzt verarbeitete – ältere und gleiche fallen weg.
struct FixDeduplicator {
    static let minSpacing: TimeInterval = 0.5

    private(set) var lastTimestamp: Date?

    /// `true` = neuer Fix, verarbeiten (und als zuletzt verarbeitet merken)
    mutating func accept(_ timestamp: Date) -> Bool {
        if let last = lastTimestamp, timestamp.timeIntervalSince(last) < Self.minSpacing { return false }
        lastTimestamp = timestamp
        return true
    }

    mutating func reset() {
        lastTimestamp = nil
    }
}

/// Wächter «kein GPS-Fix nach dem Start» der Aufzeichnung.
///
/// `CLLocationUpdate.liveUpdates` und `CLBackgroundActivitySession` lassen sich nur im Vordergrund verlässlich
/// beginnen; startete die Automatik im Hintergrund (Weck-Ereignis, Audio-Route, Kurzbefehl), kam in TestFlight
/// 0.3.1 kein einziger Fix. Deshalb laufen ausserhalb des Vordergrunds sofort zusätzlich klassische Updates
/// (`CLLocationManager`, Hintergrundmodus «location»), und ohne Fix nach `checkpoints[0]` werden sie auch im
/// Vordergrund zugeschaltet.
enum FixWatchdog {
    /// Prüfzeitpunkte nach dem Start der Updates (s): erste Meldung + Ersatzquelle, dann «weiterhin kein Fix»
    static let checkpoints: [TimeInterval] = [60, 300]

    enum Decision: Equatable {
        /// noch zu früh
        case waiting
        /// Fix vorhanden – nichts zu tun
        case hasFix
        /// kein Fix: klassische Updates zuschalten und melden
        case startClassic
        /// kein Fix, klassische Updates laufen bereits: nur melden
        case classicRunning
    }

    static func decide(elapsed: TimeInterval, hasFix: Bool, classicRunning: Bool) -> Decision {
        if hasFix { return .hasFix }
        guard elapsed >= (checkpoints.first ?? 60) else { return .waiting }
        return classicRunning ? .classicRunning : .startClassic
    }

    /// Klassische Updates gleich beim Start zuschalten? Ja, sobald die App nicht im Vordergrund aktiv ist
    /// (Hintergrund oder inaktiv).
    static func needsClassicAtStart(appActive: Bool) -> Bool {
        !appActive
    }
}
