import CoreLocation
import Foundation
import UIKit

/// GPS-Aufzeichnung einer Fahrt (nur während der Fahrt aktiv).
///
/// - `CLLocationUpdate.liveUpdates(.automotiveNavigation)`: das System pausiert bei Stillstand selbst.
/// - `CLBackgroundActivitySession` hält die Updates im Hintergrund am Leben (blaue Statusanzeige).
///   Eine neue Session lässt sich nur im Vordergrund sicher starten.
/// - Start ausserhalb des Vordergrunds (Automatik nach Weck-Ereignis, Audio-Route, Kurzbefehl; Fortsetzen nach
///   einem Neustart im Hintergrund): `liveUpdates` lieferten dort in TestFlight 0.3.1 keinen einzigen Fix
///   (Fahrten mit 0.00 km verworfen). Deshalb zusätzlich klassische Updates (`ClassicLocationSource`:
///   `CLLocationManager.startUpdatingLocation`, `allowsBackgroundLocationUpdates`, Hintergrundmodus «location»,
///   mit «Immer» auch aus dem Hintergrund erlaubt). Beide Quellen laufen in dieselbe Verarbeitung (`ingest`);
///   doppelte Fixes filtert `FixDeduplicator`. Die klassischen Updates laufen bis zum Stopp weiter (auch wenn die
///   App inzwischen aktiv ist – ein Wechsel brächte nur ein Risiko für eine Lücke).
/// - Wächter (`FixWatchdog`): ohne Fix 60 s nach dem Start Meldung im Erkennungsprotokoll (Berechtigung,
///   genauer/ungefährer Standort, App-Zustand, zu ungenaue Fixes) und klassische Updates zuschalten.
/// - Genauigkeitsfilter (≤ 50 m), Sprung- und Zitterfilter, Distanzsumme; beim Stopp
///   Douglas-Peucker-Reduktion und SHA-256 über die kanonischen Punkte.
/// - Ende = letzter Bewegungspunkt (`TripTiming.endDate`), nicht der Zeitpunkt des Stopps (Q2).
/// - `splitsOnGap` (Automatik): Bewegung nach > 10 min ohne Bewegungspunkt wird als `pendingGap` vorgemerkt;
///   der Coordinator entscheidet (CoreMotion-Historie) über `splitAtGap()` bzw. `acceptGap()`.
@MainActor
final class TripRecorder {
    static let maxAccuracy: CLLocationAccuracy = 50
    /// > 250 km/h zwischen zwei Fixes = Ausreisser
    static let maxSpeed = 70.0
    /// Toleranz der Douglas-Peucker-Reduktion in Metern
    static let simplifyEpsilon = 8.0

    private(set) var isRunning = false
    private(set) var distanceMeters: Double = 0
    private(set) var startedAt: Date?
    private(set) var points: [TrackPoint] = []
    private(set) var firstPoint: TrackPoint?
    private(set) var lastPoint: TrackPoint?
    private(set) var lastError: String?
    private(set) var keepPoints = true

    /// Jeder Fix mit brauchbarer Genauigkeit (auch bei Stillstand) – für Live-Distanz und Stopp-Erkennung.
    var onLocation: ((CLLocation) -> Void)?
    /// `CLLocationUpdate.isStationary` hat gewechselt (iOS pausiert die Updates bei Stillstand).
    var onStationary: ((Bool) -> Void)?

    /// Lücke > `RecordingGap.splitAfter` zwischen zwei Bewegungspunkten (nur mit `splitsOnGap`).
    struct Gap {
        /// Anzahl gespeicherter Punkte vor der Lücke
        var index: Int
        /// Letzter Bewegungspunkt vor der Lücke
        var lastBefore: TrackPoint
        /// Distanz bis `lastBefore`
        var distanceBefore: Double
        /// Erster Bewegungspunkt nach der Lücke
        var firstAfter: TrackPoint
        /// Distanz `lastBefore` → `firstAfter` (gehört zu keiner der beiden Fahrten, falls geteilt)
        var jumpMeters: Double
    }

    /// Automatik: Lücken erkennen (manuelle Fahrten beendet der Nutzer selbst)
    var splitsOnGap = false
    private(set) var pendingGap: Gap?
    private var lastStationary = false

    private var session: CLBackgroundActivitySession?
    private var task: Task<Void, Never>?
    /// Klassische Updates (Start im Hintergrund bzw. nach dem Wächter)
    private let classic = ClassicLocationSource()
    private var dedup = FixDeduplicator()
    private var watchdogTask: Task<Void, Never>?
    /// Erster brauchbarer Fix seit dem (Wieder-)Start der Updates
    private(set) var firstFixAt: Date?
    /// Empfangene, aber zu ungenaue Fixes seit dem Start der Updates (Diagnose «ungefährer Standort»)
    private var rejectedFixes = 0
    private var bestRejectedAccuracy: CLLocationAccuracy?

    /// Laufen die klassischen `CLLocationManager`-Updates?
    var usesClassicUpdates: Bool { classic.isRunning }

    /// Neue Aufzeichnung. `keepPoints == false` (Privatmodus): nur Distanz, kein Track.
    func start(at date: Date = Date(), keepPoints: Bool) {
        stopUpdates()
        self.keepPoints = keepPoints
        distanceMeters = 0
        points = []
        firstPoint = nil
        lastPoint = nil
        startedAt = date
        pendingGap = nil
        startUpdates()
    }

    /// Nach Neustart der App fortsetzen (Zwischenstand aus `TrackStore.ActiveRecording`).
    func resume(_ a: TrackStore.ActiveRecording) {
        stopUpdates()
        keepPoints = !a.privateMode
        distanceMeters = a.distanceMeters
        points = keepPoints ? a.points : []
        firstPoint = keepPoints ? a.first : nil
        lastPoint = keepPoints ? a.last : nil
        startedAt = a.startedAt
        pendingGap = nil
        startUpdates()
    }

    /// Beendet die Aufzeichnung und liefert das Ergebnis. Ende = letzter Bewegungspunkt (sonst `date`).
    /// Mit offener Lücke endet die Fahrt davor (die Bewegung danach gehört zu einer neuen Fahrt).
    func stop(at date: Date = Date()) -> RecordedTrack {
        stopUpdates()
        let start = startedAt ?? date
        let track: RecordedTrack
        if let gap = pendingGap {
            track = Self.makeTrack(points: keepPoints ? Array(points.prefix(gap.index)) : [],
                                   distanceMeters: gap.distanceBefore, startAt: start,
                                   endAt: TripTiming.endDate(lastMovingTs: gap.lastBefore.ts, startedAt: start, now: date),
                                   first: firstPoint, last: gap.lastBefore, privateMode: !keepPoints)
        } else {
            track = Self.makeTrack(points: points, distanceMeters: distanceMeters, startAt: start,
                                   endAt: TripTiming.endDate(lastMovingTs: lastPoint?.ts, startedAt: start, now: date),
                                   first: firstPoint, last: lastPoint, privateMode: !keepPoints)
        }
        points = []
        firstPoint = nil
        lastPoint = nil
        distanceMeters = 0
        startedAt = nil
        pendingGap = nil
        return track
    }

    /// Lücke gehört zur selben Fahrt (z. B. Stau: CoreMotion meldete «automotive»).
    func acceptGap() {
        pendingGap = nil
    }

    /// Teilt an der offenen Lücke: liefert die Fahrt bis zum letzten Bewegungspunkt davor; die Aufzeichnung
    /// läuft ohne Unterbruch als neue Fahrt ab dem ersten Punkt nach der Lücke weiter.
    func splitAtGap(now: Date = Date()) -> (track: RecordedTrack, newStart: Date)? {
        guard let gap = pendingGap, let start = startedAt else { return nil }
        pendingGap = nil
        let before = keepPoints ? Array(points.prefix(gap.index)) : []
        let track = Self.makeTrack(points: before, distanceMeters: gap.distanceBefore, startAt: start,
                                   endAt: TripTiming.endDate(lastMovingTs: gap.lastBefore.ts, startedAt: start, now: now),
                                   first: firstPoint, last: gap.lastBefore, privateMode: !keepPoints)
        if keepPoints { points = Array(points.dropFirst(gap.index)) }
        firstPoint = gap.firstAfter
        distanceMeters = max(0, distanceMeters - gap.distanceBefore - gap.jumpMeters)
        let newStart = Date(timeIntervalSince1970: gap.firstAfter.ts)
        startedAt = newStart
        return (track, newStart)
    }

    /// Verwerfen ohne Ergebnis (z. B. Abmelden).
    func cancel() {
        stopUpdates()
        points = []
        firstPoint = nil
        lastPoint = nil
        distanceMeters = 0
        startedAt = nil
    }

    static func makeTrack(points: [TrackPoint], distanceMeters: Double, startAt: Date, endAt: Date,
                          first: TrackPoint?, last: TrackPoint?, privateMode: Bool) -> RecordedTrack {
        let distanceKm = (distanceMeters / 10).rounded() / 100   // 10 m Auflösung
        if privateMode {
            // Kein Track, keine genauen Koordinaten – nur ~1 km für die optionale Gemeinde
            return RecordedTrack(points: [], distanceKm: distanceKm, startAt: startAt, endAt: max(endAt, startAt),
                                 start: first?.coarse(1000), end: last?.coarse(1000), hash: nil, privateMode: true)
        }
        var reduced = GeoMath.simplify(points, epsilon: simplifyEpsilon).map(\.canonical)
        if reduced.count == 1, let only = reduced.first, let l = last?.canonical, l != only {
            reduced.append(l)
        }
        let hash = reduced.count >= 2 ? GeoMath.sha256Hex(GeoMath.canonicalData(reduced)) : nil
        return RecordedTrack(points: reduced, distanceKm: distanceKm, startAt: startAt, endAt: max(endAt, startAt),
                             start: first?.canonical, end: last?.canonical, hash: hash, privateMode: false)
    }

    // MARK: Intern

    private func startUpdates() {
        isRunning = true
        lastError = nil
        dedup.reset()
        firstFixAt = nil
        rejectedFixes = 0
        bestRejectedAccuracy = nil
        let begun = Date()
        classic.onLocations = { [weak self] locations in
            guard let self, self.isRunning else { return }
            for location in locations { self.ingest(location) }
        }
        classic.onError = { [weak self] text in
            self?.lastError = text
        }
        let appActive = UIApplication.shared.applicationState == .active
        if FixWatchdog.needsClassicAtStart(appActive: appActive) {
            // Zuerst die klassischen Updates: sie halten die im Hintergrund geweckte App wach
            classic.start(accuracy: kCLLocationAccuracyBestForNavigation, distanceFilter: kCLDistanceFilterNone)
            DetectionLog.shared.add("Aufzeichnung: App \(LocationDiagnosis.appState) – zusätzlich klassische "
                                    + "Standort-Updates gestartet (" + LocationDiagnosis.summary(classic) + ")")
        }
        session = CLBackgroundActivitySession()
        watchdogTask = Task { [weak self] in
            for checkpoint in FixWatchdog.checkpoints {
                let wait = begun.addingTimeInterval(checkpoint).timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard !Task.isCancelled, let self, self.isRunning else { return }
                if !self.runWatchdog(begun: begun) { return }
            }
        }
        task = Task { [weak self] in
            do {
                let updates = CLLocationUpdate.liveUpdates(.automotiveNavigation)
                for try await update in updates {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    if update.isStationary != self.lastStationary {
                        self.lastStationary = update.isStationary
                        self.onStationary?(update.isStationary)
                    }
                    if let location = update.location { self.ingest(location) }
                }
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
    }

    private func stopUpdates() {
        watchdogTask?.cancel()
        watchdogTask = nil
        task?.cancel()
        task = nil
        session?.invalidate()
        session = nil
        classic.stop()
        isRunning = false
        lastStationary = false
    }

    /// Wächter: kein Fix seit `begun` → melden und klassische Updates zuschalten.
    /// Rückgabe: weiter prüfen (`false`, sobald ein Fix da ist).
    private func runWatchdog(begun: Date) -> Bool {
        let elapsed = Date().timeIntervalSince(begun)
        let decision = FixWatchdog.decide(elapsed: elapsed, hasFix: firstFixAt != nil,
                                          classicRunning: classic.isRunning)
        switch decision {
        case .hasFix:
            return false
        case .waiting:
            return true
        case .startClassic:
            classic.start(accuracy: kCLLocationAccuracyBestForNavigation, distanceFilter: kCLDistanceFilterNone)
            DetectionLog.shared.add(watchdogText(elapsed: elapsed) + "; klassische Standort-Updates zugeschaltet")
        case .classicRunning:
            DetectionLog.shared.add(watchdogText(elapsed: elapsed) + "; klassische Standort-Updates laufen bereits")
        }
        return true
    }

    private func watchdogText(elapsed: TimeInterval) -> String {
        let minutes = Int(elapsed / 60)
        let after = elapsed >= 120 ? "\(minutes) min" : "\(Int(elapsed)) s"
        var text = "Aufzeichnung: kein GPS-Fix \(after) nach dem Start – " + LocationDiagnosis.summary(classic)
            + ", App \(LocationDiagnosis.appState)"
        if rejectedFixes > 0 {
            let best = bestRejectedAccuracy.map { " (bester ± \(Int($0.rounded())) m)" } ?? ""
            text += "; \(rejectedFixes) Fix(es) zu ungenau\(best)"
        }
        if let lastError { text += "; Fehler: \(lastError)" }
        if classic.accuracyAuthorization == .reducedAccuracy {
            text += " – «Genauer Standort» ist aus (Einstellungen › odovio › Standort)"
        }
        return text
    }

    private func ingest(_ location: CLLocation) {
        let acc = location.horizontalAccuracy
        guard acc >= 0, acc <= Self.maxAccuracy else {
            if acc >= 0 {
                rejectedFixes += 1
                bestRejectedAccuracy = min(bestRejectedAccuracy ?? acc, acc)
            }
            return
        }
        if let start = startedAt, location.timestamp < start.addingTimeInterval(-5) { return } // alter Cache-Fix
        // Laufen beide Quellen, kommt derselbe Fix zweimal: nur einmal verarbeiten (Distanz, Protokoll, Stopp)
        guard dedup.accept(location.timestamp) else { return }
        if firstFixAt == nil { firstFixAt = Date() }
        let p = TrackPoint(lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                           ts: location.timestamp.timeIntervalSince1970, accuracy: acc)
        defer { onLocation?(location) }
        guard let last = lastPoint else {
            firstPoint = p
            lastPoint = p
            if keepPoints { points.append(p) }
            return
        }
        let dt = p.ts - last.ts
        guard dt > 0 else { return }
        let d = GeoMath.distance(last, p)
        if d / dt > Self.maxSpeed { return }              // Sprung
        if d < max(5, min(acc, 25)) { return }            // Zittern im Stand
        if splitsOnGap, pendingGap == nil, RecordingGap.isGap(previousTs: last.ts, nextTs: p.ts) {
            pendingGap = Gap(index: points.count, lastBefore: last, distanceBefore: distanceMeters,
                             firstAfter: p, jumpMeters: d)
        }
        distanceMeters += d
        lastPoint = p
        if keepPoints { points.append(p) }
    }
}

/// Klassische Standort-Updates (`CLLocationManager.startUpdatingLocation`) für Aufzeichnung und Bereitschaft.
///
/// Mit Berechtigung «Immer» und dem Hintergrundmodus «location» (`UIBackgroundModes` in `project.yml`) dürfen sie
/// auch aus dem Hintergrund beginnen und halten die App wach (blaue Statusanzeige). Die Updates pausieren nicht
/// selbst (`pausesLocationUpdatesAutomatically = false`) – beendet werden sie nur mit `stop()`.
@MainActor
final class ClassicLocationSource: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isRunning = false

    var onLocations: (([CLLocation]) -> Void)?
    /// Fehlertext (z. B. Standort momentan unbekannt, Zugriff verweigert)
    var onError: ((String) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }
    var accuracyAuthorization: CLAccuracyAuthorization { manager.accuracyAuthorization }

    /// - Parameters:
    ///   - accuracy: Aufzeichnung `kCLLocationAccuracyBestForNavigation`, Bereitschaft gröber
    ///   - distanceFilter: Aufzeichnung `kCLDistanceFilterNone` – die Stopp-Erkennung braucht auch Fixes im Stand
    ///     (Geschwindigkeit 0), Zittern filtert `TripRecorder`
    func start(accuracy: CLLocationAccuracy, distanceFilter: CLLocationDistance) {
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = accuracy
        manager.distanceFilter = distanceFilter
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        guard !isRunning else { return }
        isRunning = true
        manager.startUpdatingLocation()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    // MARK: CLLocationManagerDelegate (nicht isoliert → auf den MainActor wechseln)

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            guard self.isRunning else { return }
            self.onLocations?(locations)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let text = error.localizedDescription
        Task { @MainActor in
            guard self.isRunning else { return }
            self.onError?(text)
        }
    }
}

/// Texte fürs Erkennungsprotokoll: Standortberechtigung, genauer/ungefährer Standort, App-Zustand.
@MainActor
enum LocationDiagnosis {
    static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: return "im Vordergrund"
        case .inactive: return "inaktiv"
        case .background: return "im Hintergrund"
        @unknown default: return "unbekannt"
        }
    }

    static func authorization(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways: return "Immer"
        case .authorizedWhenInUse: return "Beim Verwenden"
        case .denied: return "abgelehnt"
        case .restricted: return "eingeschränkt"
        case .notDetermined: return "nicht gefragt"
        @unknown default: return "unbekannt"
        }
    }

    static func accuracy(_ accuracy: CLAccuracyAuthorization) -> String {
        switch accuracy {
        case .fullAccuracy: return "genau"
        case .reducedAccuracy: return "ungefähr"
        @unknown default: return "unbekannt"
        }
    }

    /// z. B. «Standort «Immer», genau»
    static func summary(_ source: ClassicLocationSource) -> String {
        "Standort «\(authorization(source.authorizationStatus))», \(accuracy(source.accuracyAuthorization))"
    }
}
