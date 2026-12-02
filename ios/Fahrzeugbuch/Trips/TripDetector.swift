import CoreLocation
import CoreMotion
import Foundation

/// Ort, um den eine CLMonitor-Region als Weck-Trigger gelegt wird.
struct MonitoredPlace: Codable, Equatable {
    var id: String
    var lat: Double
    var lon: Double
    var radius: Double
}

/// Momentaufnahme einer CoreMotion-Aktivität (wertbasiert, damit sie den Thread wechseln darf).
struct MotionSample {
    var automotive: Bool
    var stationary: Bool
    var onFoot: Bool
    /// 0 = tief, 1 = mittel, 2 = hoch
    var confidence: Int
    var date: Date

    init(_ a: CMMotionActivity) {
        automotive = a.automotive
        stationary = a.stationary
        onFoot = a.walking || a.running || a.cycling
        confidence = a.confidence.rawValue
        date = a.startDate
    }

    /// Wertbasiert (Tests, Auswertung von Lücken)
    init(automotive: Bool, stationary: Bool = false, onFoot: Bool = false, confidence: Int = 2, date: Date) {
        self.automotive = automotive
        self.stationary = stationary
        self.onFoot = onFoot
        self.confidence = confidence
        self.date = date
    }

    var isCar: Bool { automotive && confidence >= CMMotionActivityConfidence.medium.rawValue }
    var isOnFoot: Bool { onFoot && confidence >= CMMotionActivityConfidence.medium.rawValue }

    /// Kurzform fürs Erkennungsprotokoll, z. B. «Auto+Stand (hoch)».
    var label: String {
        var parts: [String] = []
        if automotive { parts.append("Auto") }
        if onFoot { parts.append("zu Fuss") }
        if stationary { parts.append("Stand") }
        if parts.isEmpty { parts.append("unbekannt") }
        let level = ["tief", "mittel", "hoch"][max(0, min(2, confidence))]
        return parts.joined(separator: "+") + " (\(level))"
    }
}

/// Auswertung der CoreMotion-Historie beim Wecken bzw. Prüfen (reine Logik).
struct WakeAssessment: Equatable {
    /// iOS meldet (kürzlich) «im Auto» → Fahrt starten (bzw. Verbindung zum Auto prüfen)
    var inCar: Bool
    /// Ende der letzten «im Auto»-Phase (mind. mittlere Sicherheit); `nil` = keine in der Historie
    var lastCarAt: Date?
    /// Letzte Aktivität ist «zu Fuss» (gehen, laufen, Velo)
    var onFoot: Bool
    /// Begründung fürs Protokoll
    var reason: String
}

enum MotionWake {
    /// «im Auto» muss in diesem Fenster vor jetzt liegen
    static let window: TimeInterval = 300
    /// Abfrage ab so lange vor jetzt: CoreMotion meldet nur Wechsel – eine Fahrt, die vor 20 min begann und
    /// andauert (z. B. Weck-Ereignis erst spät), liegt sonst nicht im Ergebnis
    static let lookBack: TimeInterval = 3600
    /// Nur «stillstehend» (ohne «automotive») seit so lange → parkiert, keine neue Fahrt
    static let parkedAfter: TimeInterval = 180

    /// Start, wenn in den letzten `window` Sekunden eine «im Auto»-Phase (≥ mittel) lag und die letzte Aktivität
    /// weder «zu Fuss» noch seit `parkedAfter` reines «stillstehend» ist. Eine einzelne unsichere letzte Meldung
    /// (Rotlicht, «unbekannt», tiefe Sicherheit) verhindert den Start nicht mehr.
    static func assess(_ samples: [MotionSample], now: Date) -> WakeAssessment {
        let sorted = samples.sorted { $0.date < $1.date }
        guard let last = sorted.last else {
            return WakeAssessment(inCar: false, lastCarAt: nil, onFoot: false, reason: "keine Bewegungsdaten")
        }
        var lastCarAt: Date?
        for (i, sample) in sorted.enumerated() where sample.isCar {
            // CoreMotion meldet Wechsel: die Phase dauert bis zur nächsten Meldung (die letzte bis jetzt)
            let end = i + 1 < sorted.count ? sorted[i + 1].date : now
            lastCarAt = min(max(end, sample.date), now)
        }
        if last.isOnFoot {
            return WakeAssessment(inCar: false, lastCarAt: lastCarAt, onFoot: true, reason: "zuletzt zu Fuss")
        }
        guard let carAt = lastCarAt else {
            return WakeAssessment(inCar: false, lastCarAt: nil, onFoot: false, reason: "kein «im Auto» in der Historie")
        }
        let ago = now.timeIntervalSince(carAt)
        guard ago <= window else {
            return WakeAssessment(inCar: false, lastCarAt: carAt, onFoot: false,
                                  reason: "«im Auto» zuletzt vor \(Int(ago / 60)) min")
        }
        if !last.automotive, last.stationary, last.confidence >= CMMotionActivityConfidence.medium.rawValue,
           now.timeIntervalSince(last.date) >= parkedAfter {
            return WakeAssessment(inCar: false, lastCarAt: carAt, onFoot: false,
                                  reason: "steht seit \(Int(now.timeIntervalSince(last.date) / 60)) min (parkiert)")
        }
        return WakeAssessment(inCar: true, lastCarAt: carAt, onFoot: false,
                              reason: last.isCar ? "im Auto" : "kürzlich im Auto (zuletzt \(last.label))")
    }

    /// Letzte Aktivitäten fürs Protokoll, z. B. «3 Meldungen, zuletzt: 14:01:10 zu Fuss (hoch), …».
    static func summary(_ samples: [MotionSample], limit: Int = 4) -> String {
        guard !samples.isEmpty else { return "keine Bewegungsdaten" }
        let sorted = samples.sorted { $0.date < $1.date }
        let shown = sorted.suffix(limit).map { "\($0.date.formatted(date: .omitted, time: .standard)) \($0.label)" }
        return "\(sorted.count) Meldungen, zuletzt: " + shown.joined(separator: ", ")
    }
}

/// Automatische Fahrterkennung (nur wenn eingeschaltet).
///
/// - Start: CoreMotion „automotive“ (Konfidenz ≥ mittel) seit ≥ 60 s. Bei Rotlicht meldet iOS oft
///   automotive + stationary gleichzeitig → das zählt weiter als Fahrt; nur Gehen/Laufen/Velo setzt zurück.
/// - Stopp (automatisch gestartete Fahrten, `TripStopRule`): > 3 min kein automotive und keine Bewegung im
///   GPS (stillstehend/gehend) bzw. iOS meldet Stillstand (`isStationary`) seit 1 min und CoreMotion nicht mehr
///   «automotive». Ohne GPS-Bewegung, aber «automotive» (Stau) läuft die Fahrt weiter (Q4). Wird die App
///   beim Parkieren suspendiert, gilt als Ende der letzte Bewegungspunkt (`TripTiming`), und eine Bewegung
///   nach > 10 min Lücke beginnt eine neue Fahrt (`RecordingGap`, im Coordinator).
/// - Manuell gestartete Fahrten (Knopf/Kurzbefehl): nach 10 min Stillstand nur ein Vorschlag
///   (`onIdleDetected` → Mitteilung „Fahrt beenden?“), kein automatisches Beenden.
/// - Weck-Trigger, wenn die App suspendiert oder beendet ist: wesentliche Standortänderungen,
///   `CLVisit`-Abfahrt und `CLMonitor`-Regionen (max. 20) um bekannte Orte. Danach wird die
///   Motion-Historie abgefragt (`MotionWake`: «im Auto» in den letzten 5 min, zuletzt nicht zu Fuss); ist man
///   im Auto, startet die Aufzeichnung sofort (zu kurze Auto-Fahrten verwirft der Coordinator).
/// - Force-Quit durch den Nutzer verhindert das Wecken (iOS-Verhalten) → Lückenerkennung/Kurzbefehl.
@MainActor
final class TripDetector: NSObject, CLLocationManagerDelegate {
    static let startAfter: TimeInterval = 60
    static let stopWithoutMovement = TripStopRule.stopWithoutMovement
    static let cooldown: TimeInterval = 120
    static let maxRegions = 20
    /// Nur Buchstaben/Ziffern: CoreLocation bricht bei anderen Zeichen (Punkt, Bindestrich) mit
    /// «Monitor name is not valid» ab (NSInternalInconsistencyException in `CLMonitor.init`).
    static let monitorName = "fahrzeugbuchOrte"

    /// CLMonitor öffnen? Bei aktiver Automatik mit Standortberechtigung immer (unabhängig von den Orten, Q7).
    nonisolated static func shouldOpenMonitor(enabled: Bool, authorized: Bool) -> Bool {
        enabled && authorized
    }

    /// Bedingungs-Identifier ebenfalls nur aus Buchstaben/Ziffern (Q13: Orts-IDs sind UUIDs mit Bindestrich).
    nonisolated static func monitorIdentifier(_ placeId: String) -> String {
        String(String.UnicodeScalarView(placeId.unicodeScalars.filter {
            $0.isASCII && CharacterSet.alphanumerics.contains($0)
        }))
    }

    var onStartDetected: (() -> Void)?
    var onStopDetected: (() -> Void)?
    /// Manuelle Fahrt steht seit `stopWithoutMovement` still (einmal je Stillstand)
    var onIdleDetected: (() -> Void)?

    private(set) var isEnabled = false

    private let motion = CMMotionActivityManager()
    private var motionRunning = false
    private var manager: CLLocationManager?
    private var monitor: CLMonitor?
    private var monitorTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var places: [MonitoredPlace] = []
    /// Regionsabgleich seriell: nie zwei gleichzeitig (sonst zwei `CLMonitor` gleichen Namens → Absturz)
    private var regionSyncTask: Task<Void, Never>?
    private var regionSyncPending = false

    private var lastActivity: MotionSample?
    private var automotiveSince: Date?
    private var lastAutomotiveAt: Date?
    private var lastMovingAt: Date?
    private var watchingStop = false
    /// Stopp-Erkennung beendet die Fahrt selbst (nur automatisch gestartete Fahrten)
    private var stopsAutomatically = false
    private var idleNotified = false
    private var watchStartedAt: Date?
    private var cooldownUntil = Date.distantPast
    /// Weck-Ereignis in der Pause nach einem Stopp → Prüfung nach der Pause nachholen
    private var deferredWakeTask: Task<Void, Never>?
    private var lastKnownLocation: CLLocation?
    /// iOS meldet Stillstand (`CLLocationUpdate.isStationary`) seit
    private var stationarySince: Date?

    /// Letzte CoreMotion-Aktivität
    var latestMotion: MotionSample? { lastActivity }
    /// Zuletzt «im Auto» (CoreMotion, mind. mittlere Sicherheit) – Startbedingung der Auto-Erkennung
    var lastCarMotionAt: Date? { lastAutomotiveAt }

    /// «im Auto» aus der Historie übernehmen (z. B. nach Kurzbefehl «Auto verbunden»), nie zurückdatieren.
    func noteCarMotion(at date: Date?) {
        guard let date else { return }
        if lastAutomotiveAt.map({ $0 < date }) ?? true { lastAutomotiveAt = date }
    }

    /// CoreMotion-Historie jetzt auswerten (`nil` ohne Berechtigung bzw. bei Fehler).
    func assessNow() async -> (assessment: WakeAssessment, summary: String)? {
        let now = Date()
        // motionHistory fragt zusätzlich 15 min früher ab
        guard let samples = await motionHistory(from: now.addingTimeInterval(-(MotionWake.lookBack - 900)), to: now)
        else { return nil }
        return (MotionWake.assess(samples, now: Date()), MotionWake.summary(samples))
    }

    override init() {
        super.init()
    }

    // MARK: Steuerung

    func enable(places: [MonitoredPlace]) {
        self.places = places
        if !isEnabled {
            isEnabled = true
            startMotionUpdates()
        }
        startLocationTriggers()
        scheduleRegionSync()
    }

    func disable() {
        let wasEnabled = isEnabled
        isEnabled = false
        automotiveSince = nil
        cancelDeferredWake()
        if !watchingStop { stopMotionUpdates() }
        manager?.stopMonitoringSignificantLocationChanges()
        manager?.stopMonitoringVisits()
        if wasEnabled || monitor != nil {
            scheduleRegionSync()
        }
    }

    /// Orte geändert (Regionen neu setzen).
    func updatePlaces(_ places: [MonitoredPlace]) {
        self.places = places
        guard isEnabled else { return }
        scheduleRegionSync()
    }

    /// Aufzeichnung läuft; `auto == true` → automatischer Stopp, sonst nur Stillstands-Vorschlag.
    func recordingStarted(auto: Bool) {
        automotiveSince = nil
        cancelDeferredWake()
        watchingStop = true
        stopsAutomatically = auto
        idleNotified = false
        let now = Date()
        watchStartedAt = now
        lastMovingAt = now
        stationarySince = nil
        if auto || CMMotionActivityManager.authorizationStatus() == .authorized {
            startMotionUpdates()   // manuell: keine unvermittelte Abfrage „Bewegung & Fitness“
        }
        ensureTicking()
    }

    func recordingEnded() {
        watchingStop = false
        stopsAutomatically = false
        idleNotified = false
        automotiveSince = nil
        stationarySince = nil
        cooldownUntil = Date().addingTimeInterval(Self.cooldown)
        if !isEnabled { stopMotionUpdates() }
    }

    /// GPS-Fix während der Aufzeichnung (Bewegung zählt als „fährt noch“).
    func noteLocation(_ location: CLLocation) {
        lastKnownLocation = location
        if location.speed >= TripStopRule.movingSpeed {
            lastMovingAt = Date()
            stationarySince = nil
            idleNotified = false   // fährt wieder → nächster Stillstand meldet erneut
        }
    }

    /// `CLLocationUpdate.isStationary` der laufenden Aufzeichnung (Stopp-Signal, Q2).
    func noteStationary(_ stationary: Bool) {
        if stationary {
            if stationarySince == nil { stationarySince = Date() }
            guard watchingStop else { return }
            if evaluate() { ensureTicking() }
        } else {
            stationarySince = nil
        }
    }

    /// Bewegte sich das Fahrzeug in den letzten `seconds` (GPS ≥ 1 m/s)?
    func movedRecently(within seconds: TimeInterval) -> Bool {
        lastMovingAt.map { Date().timeIntervalSince($0) < seconds } ?? false
    }

    /// CoreMotion-Historie (inkl. der Aktivität, die vor `from` begann: Abfrage ab 15 min früher).
    /// `nil` ohne Berechtigung/Verfügbarkeit oder bei Fehler.
    func motionHistory(from: Date, to: Date) async -> [MotionSample]? {
        guard CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() == .authorized, to > from else { return nil }
        let manager = motion
        return await withCheckedContinuation { (continuation: CheckedContinuation<[MotionSample]?, Never>) in
            manager.queryActivityStarting(from: from.addingTimeInterval(-900), to: to,
                                          to: OperationQueue.main) { activities, error in
                continuation.resume(returning: error == nil ? (activities ?? []).map { MotionSample($0) } : nil)
            }
        }
    }

    // MARK: Motion

    private func startMotionUpdates() {
        guard !motionRunning, CMMotionActivityManager.isActivityAvailable() else { return }
        let status = CMMotionActivityManager.authorizationStatus()
        guard status == .authorized || status == .notDetermined else { return }
        motionRunning = true
        motion.startActivityUpdates(to: OperationQueue.main) { [weak self] activity in
            guard let self, let activity else { return }
            let sample = MotionSample(activity)
            Task { @MainActor in self.handle(sample) }
        }
    }

    private func stopMotionUpdates() {
        guard motionRunning else { return }
        motion.stopActivityUpdates()
        motionRunning = false
    }

    private func handle(_ sample: MotionSample) {
        lastActivity = sample
        let now = Date()
        if sample.isCar {
            lastAutomotiveAt = now
            if automotiveSince == nil { automotiveSince = min(sample.date, now) }
        } else if sample.isOnFoot {
            automotiveSince = nil
        }
        // nur „stationary“ (Rotlicht, Stau): Kandidat bleibt bestehen
        if evaluate() { ensureTicking() }
    }

    /// Prüft Start/Stopp; Rückgabe: weiter periodisch prüfen?
    @discardableResult
    private func evaluate() -> Bool {
        let now = Date()
        if watchingStop {
            let lastActive = [lastAutomotiveAt, lastMovingAt, watchStartedAt].compactMap { $0 }.max() ?? now
            let idle = now.timeIntervalSince(lastActive)
            guard stopsAutomatically else {
                // Manuelle Fahrt: 10 min Stillstand (kein GPS-Fortschritt, kein „im Auto“) → Vorschlag
                if idle > Self.stopWithoutMovement && !idleNotified {
                    idleNotified = true
                    onIdleDetected?()
                }
                return true
            }
            let stillInCar = lastActivity?.automotive ?? false
            if TripStopRule.shouldStop(now: now, lastAutomotiveAt: lastAutomotiveAt, lastMovingAt: lastMovingAt,
                                       watchStartedAt: watchStartedAt, stillInCar: stillInCar,
                                       stationarySince: stationarySince) {
                DetectionLog.shared.add("Stopp-Erkennung: kein «im Auto» und keine Bewegung mehr"
                                        + (stationarySince != nil ? " (iOS meldet Stillstand)" : ""))
                watchingStop = false
                stopsAutomatically = false
                onStopDetected?()
                return false
            }
            return true
        }
        guard isEnabled, let since = automotiveSince else { return false }
        if now < cooldownUntil { return true }
        if let lastCar = lastAutomotiveAt, now.timeIntervalSince(lastCar) > 120 {
            automotiveSince = nil   // Kandidat veraltet
            return false
        }
        if now.timeIntervalSince(since) >= Self.startAfter {
            automotiveSince = nil
            DetectionLog.shared.add("Bewegung: seit \(Int(Self.startAfter)) s «im Auto» (App aktiv)")
            onStartDetected?()
            return false
        }
        return true
    }

    private func ensureTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                if !self.evaluate() {
                    self.tickTask = nil
                    return
                }
            }
        }
    }

    /// Geweckt (SLC, Visit, Region): Motion-Historie prüfen (Abfrage der letzten 60 min, «im Auto» in den letzten 5 min).
    private func wake(source: String) {
        guard isEnabled else { return }
        guard !watchingStop else {
            // Gleicher Text wird im Protokoll höchstens alle 5 min wiederholt
            let since = watchStartedAt.map { " seit " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            DetectionLog.shared.add("Geweckt: Aufzeichnung läuft bereits\(since) – keine neue Fahrt")
            return
        }
        guard Date() >= cooldownUntil else {
            // Nicht verwerfen: nach der Pause mit der Bewegungshistorie erneut prüfen (Folgefahrt kurz nach dem Stopp)
            DetectionLog.shared.add("Geweckt (\(source)): Fahrt eben beendet (Pause \(Int(Self.cooldown)) s) – "
                                    + "Prüfung wird danach nachgeholt")
            scheduleDeferredWake(source: source)
            return
        }
        guard CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() == .authorized else {
            DetectionLog.shared.add("Geweckt (\(source)): kein Start – «Bewegung & Fitness» nicht erlaubt")
            return
        }
        startMotionUpdates()
        let now = Date()
        motion.queryActivityStarting(from: now.addingTimeInterval(-MotionWake.lookBack), to: now,
                                     to: OperationQueue.main) { [weak self] activities, error in
            guard let self else { return }
            let samples = (activities ?? []).map { MotionSample($0) }
            let failed = error != nil
            Task { @MainActor in self.handleWake(samples, source: source, failed: failed) }
        }
    }

    /// Weck-Ereignis während der Pause nach einem Stopp: nach der Pause einmal nachholen (die Bewegungshistorie
    /// der letzten 60 min entscheidet, `MotionWake`). Läuft die App dann nicht, beim nächsten Wecken.
    private func scheduleDeferredWake(source: String) {
        guard deferredWakeTask == nil else { return }
        let delay = max(1, cooldownUntil.timeIntervalSinceNow + 1)
        deferredWakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.deferredWakeTask = nil
            self.wake(source: "\(source), nachgeholt nach der Pause")
        }
    }

    private func cancelDeferredWake() {
        deferredWakeTask?.cancel()
        deferredWakeTask = nil
    }

    private func handleWake(_ samples: [MotionSample], source: String, failed: Bool) {
        guard isEnabled, !watchingStop else { return }
        let assessment = MotionWake.assess(samples, now: Date())
        DetectionLog.shared.add("Geweckt (\(source)): " + (failed ? "Bewegungsabfrage fehlgeschlagen – " : "")
                                + MotionWake.summary(samples) + " → "
                                + (assessment.inCar ? "im Auto" : "kein Start: \(assessment.reason)"))
        let latest = samples.max(by: { $0.date < $1.date })
        guard assessment.inCar else {
            if let latest { handle(latest) }
            return
        }
        // Im Hintergrund bleibt nach dem Wecken keine Zeit, die 60 s abzuwarten → sofort starten;
        // zu kurze Auto-Fahrten (Fehlalarm, Umparkieren) verwirft der Coordinator beim Stopp.
        lastActivity = latest
        noteCarMotion(at: assessment.lastCarAt ?? Date())
        automotiveSince = nil
        onStartDetected?()
    }

    // MARK: Standort-Trigger

    private func startLocationTriggers() {
        if manager == nil {
            let m = CLLocationManager()
            m.delegate = self
            manager = m
        }
        guard isEnabled, let m = manager else { return }
        let status = m.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            DetectionLog.shared.add("Weck-Auslöser nicht aktiv: kein Standortzugriff")
            return
        }
        let slc = CLLocationManager.significantLocationChangeMonitoringAvailable()
        if slc {
            m.startMonitoringSignificantLocationChanges()
        }
        m.startMonitoringVisits()
        DetectionLog.shared.add("Weck-Auslöser aktiv: " + (slc ? "wesentliche Standortänderungen, " : "")
                                + "Aufenthalte, \(places.count) bekannte Orte"
                                + (status == .authorizedAlways ? "" : " – Standort nur «Beim Verwenden»: iOS weckt "
                                   + "die App im Hintergrund nicht"))
    }

    private func authorizationChanged() {
        guard isEnabled else { return }
        startLocationTriggers()
        scheduleRegionSync()
    }

    /// Abgleich anstossen; läuft schon einer, wird danach genau einmal nachgezogen.
    private func scheduleRegionSync() {
        if regionSyncTask != nil {
            regionSyncPending = true
            return
        }
        regionSyncTask = Task { [weak self] in
            while let self {
                self.regionSyncPending = false
                await self.syncRegions()
                if !self.regionSyncPending {
                    self.regionSyncTask = nil
                    return
                }
            }
        }
    }

    /// Regionen auf die (max. 20 nächstgelegenen) Orte abgleichen; deaktiviert → alle entfernen.
    /// Nur über `scheduleRegionSync()` aufrufen.
    private func syncRegions() async {
        let status = manager?.authorizationStatus ?? .notDetermined
        let authorized = status == .authorizedAlways || status == .authorizedWhenInUse
        var wanted: [MonitoredPlace] = []
        if isEnabled && authorized {
            var list = places
            if let here = lastKnownLocation {
                list.sort {
                    GeoMath.distance(lat1: $0.lat, lon1: $0.lon, lat2: here.coordinate.latitude, lon2: here.coordinate.longitude)
                        < GeoMath.distance(lat1: $1.lat, lon1: $1.lon, lat2: here.coordinate.latitude, lon2: here.coordinate.longitude)
                }
            }
            wanted = Array(list.prefix(Self.maxRegions))
        }
        if monitor == nil {
            // Immer öffnen, sobald die Automatik aktiv ist – auch ohne (bekannte) Orte: iOS liefert ein
            // Weck-Ereignis nur an einen geöffneten Monitor gleichen Namens (Q7). Deaktiviert und noch nie
            // geöffnet: nichts zu tun.
            guard Self.shouldOpenMonitor(enabled: isEnabled, authorized: authorized) else { return }
            let m = await CLMonitor(Self.monitorName)
            monitor = m
            monitorTask = Task { [weak self] in
                do {
                    for try await event in await m.events {
                        // Ort verlassen → evtl. Fahrtbeginn
                        if event.state == .unsatisfied { self?.wake(source: "bekannten Ort verlassen") }
                    }
                } catch {
                    // Monitor beendet – beim nächsten Aktivieren neu
                }
            }
        }
        guard let monitor else { return }
        let wantedIds = Set(wanted.map { Self.monitorIdentifier($0.id) })
        let existing = await monitor.identifiers
        for id in existing where !wantedIds.contains(id) {
            await monitor.remove(id)
        }
        let existingIds = Set(existing)
        for p in wanted where !existingIds.contains(Self.monitorIdentifier(p.id)) {
            let condition = CLMonitor.CircularGeographicCondition(
                center: CLLocationCoordinate2D(latitude: p.lat, longitude: p.lon), radius: max(p.radius, 150))
            await monitor.add(condition, identifier: Self.monitorIdentifier(p.id))
        }
    }

    // MARK: CLLocationManagerDelegate (nicht isoliert → auf den MainActor wechseln)

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in
            self.lastKnownLocation = last
            self.wake(source: "wesentliche Standortänderung")
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let departed = visit.departureDate != Date.distantFuture
        Task { @MainActor in
            if departed { self.wake(source: "Aufenthalt beendet") }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.authorizationChanged() }
    }
}
