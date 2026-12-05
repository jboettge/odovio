import CoreLocation
import Foundation
import Observation
import UIKit

/// Zentrale des intelligenten Fahrtenbuchs: Aufzeichnung (Knopf, Kurzbefehl, Automatik),
/// Entwurf anlegen, Orte zuordnen, Vorschläge (Regel → Kalender → Muster → LLM).
///
/// Einbindung: beim App-Start `TripCoordinator.shared.configure(settings:)` aufrufen (auch bei einem
/// Start im Hintergrund durch Standort-Ereignisse/Kurzbefehl, also z. B. im `init` der App) und nach
/// Mandantenwechsel erneut. Beim Abmelden `resetLocalData()` aufrufen.
///
/// Datenschutz: GPS-Rohdaten bleiben auf dem Gerät (`TrackStore`, 30 Tage nach Bestätigung);
/// der Server erhält Start/Ziel als Ortsbezeichnung (Reverse-Geocoding per POST mit auf ~50 m gerundeten
/// Koordinaten auf dem eigenen Server), die Distanzen und den SHA-256 des Tracks. Für die Strassendistanz
/// geht der reduzierte Track an den eigenen Server (`/api/geo/match`, dort nicht gespeichert) – ohne Punkte
/// im Wohnort-Radius und ohne die ersten/letzten 200 m. Start/Ziel im Wohnort-Radius heissen „Wohnort“
/// (keine Adresse); solange kein Wohnort erfasst ist, nur die Gemeinde (`needsHomePlace`).
/// Das LLM erhält nie Koordinaten. Privatmodus: kein Track, keine Adressen, keine Orte, kein LLM –
/// nur km, Zeit und optional die Gemeinde.
@MainActor
@Observable
final class TripCoordinator {
    static let shared = TripCoordinator()

    private(set) var isRecording = false
    private(set) var recordingVehicleId: String?
    private(set) var liveDistanceKm: Double = 0
    private(set) var recordingStartedAt: Date?
    /// Laufende Fahrt im Privatmodus
    private(set) var recordingPrivate = false
    /// "auto" (Automatik) oder "manual" (Knopf/Kurzbefehl)
    private(set) var recordingSource: String?
    /// Beendete Fahrt(en): Entwurf wird gerade gespeichert (nur Anzeige – blockiert nie eine neue Fahrt; die
    /// Anreicherung mit Geodiensten/Vorschlag läuft danach unabhängig davon)
    private(set) var isFinishing = false
    /// Manuelle Fahrt steht seit 10 min still → UI zeigt „Fahrt beenden?“ (zusätzlich Mitteilung)
    private(set) var stopSuggested = false
    /// Mandant (Fahrzeugbuch) der laufenden Aufzeichnung – beim geteilten Fahrzeug das des Eigentümers
    private(set) var recordingTenant: String?
    /// Abschluss je Fahrt-ID (gespeichert, verworfen …) – Seite der eben beendeten Fahrt in «Fahrten bestätigen»
    private(set) var finishOutcomes: [String: RunningTripEnd.FinishState] = [:]

    /// Fahrt-ID der laufenden Aufzeichnung = ID ihres späteren Entwurfs (`TripIdentity`)
    var recordingTripId: String? {
        guard isRecording, let tenant = recordingTenant, let vehicleId = recordingVehicleId,
              let startedAt = recordingStartedAt else { return nil }
        return TripIdentity.tripId(tenant: tenant, vehicleId: vehicleId, startedAt: startedAt)
    }

    /// Automatische Fahrterkennung (Default aus). Einschalten fragt fehlende Berechtigungen selbst an
    /// (Standort „Beim Verwenden“ → „Immer“, Bewegung & Fitness, Mitteilungen).
    var autoDetectEnabled: Bool {
        didSet {
            guard !restoringDefaults, oldValue != autoDetectEnabled else { return }
            UserDefaults.standard.set(autoDetectEnabled, forKey: Keys.autoDetect)
            refreshDetector()
            if autoDetectEnabled && configured {
                Task { await self.ensureAutomationPermissions() }
            }
        }
    }

    /// Automatisch erkannte Fahrten im Privatmodus aufzeichnen (Default aus)
    var autoPrivateMode: Bool {
        didSet { if !restoringDefaults { UserDefaults.standard.set(autoPrivateMode, forKey: Keys.autoPrivate) } }
    }

    /// Privatmodus: Gemeinde als Start/Ziel speichern (Default an; aus = nur km + Zeit)
    var privateMunicipalityEnabled: Bool {
        didSet {
            if !restoringDefaults { UserDefaults.standard.set(privateMunicipalityEnabled, forKey: Keys.privateMunicipality) }
        }
    }

    var lastError: String? {
        didSet { lastErrorOpensSettings = false }
    }
    /// `lastError` verweist auf die iOS-Einstellungen → UI zeigt «Einstellungen öffnen» (U2)
    private(set) var lastErrorOpensSettings = false

    /// Standortberechtigung „Immer“ erteilt (für Hinweise in der UI)
    var hasAlwaysLocationAccess: Bool { authorizer.status == .authorizedAlways }

    /// Der Dialog «Immer» wurde schon einmal gezeigt – iOS zeigt ihn nicht erneut, nur noch die
    /// iOS-Einstellungen helfen (U3).
    var alwaysPromptUsed: Bool { UserDefaults.standard.bool(forKey: Keys.askedAlways) }

    /// Ergebnis von Start/Stopp für CarPlay (kurz) bzw. Siri/Kurzbefehle und Mitteilung (ausführlich).
    struct ActionOutcome {
        var ok: Bool
        /// Kurz für CarPlay («Fahrt gestartet», «Kein Standardfahrzeug»)
        var short: String
        /// Ausführlich (Siri-Dialog, Mitteilung auf dem iPhone)
        var detail: String
        /// Details auch als Mitteilung aufs iPhone (z. B. Handlung nötig)
        var notify: Bool
    }

    private enum Keys {
        static let autoDetect = "tripAutoDetect"
        static let autoPrivate = "tripAutoPrivate"
        static let privateMunicipality = "tripPrivateMunicipality"
        static let askedAlways = "tripAskedAlwaysLocation"
        /// Orte der Weck-Regionen (Q7): im Hintergrund ohne geöffneten Mandanten aus diesem Cache
        static let monitoredPlaces = "tripMonitoredPlaces"
        /// Fahrzeuge der Automatik bei gesperrtem Fahrzeugbuch (`AutomationVehicleCache`)
        static let automationVehicles = "tripAutomationVehicles"
        /// Letzte Mitteilung «Automatik: kein Fahrzeug» (höchstens alle 6 h)
        static let vehicleWarningAt = "tripVehicleWarningAt"
    }

    /// Laufende Aufzeichnung, die älter ist, wird nach einem Neustart abgeschlossen statt fortgesetzt
    static let maxResumeAge: TimeInterval = 12 * 3600
    /// Begründung für automatisch erfasste Fahrten in bereits abgeschlossenen Monaten (Server verlangt ≥ 10 Zeichen)
    static let lateEntryReason = "Nachtrag nach Monatsabschluss (automatisch aufgezeichnet)"
    /// Auto-Erkennung getrennt (Bluetooth/CarPlay) → automatische Fahrt nach dieser Karenz beenden (Tankstopp)
    static let disconnectGrace: TimeInterval = 120

    @ObservationIgnored private weak var settings: AppSettings?
    @ObservationIgnored private let recorder = TripRecorder()
    @ObservationIgnored private let tracks = TrackStore()
    @ObservationIgnored private let detector = TripDetector()
    @ObservationIgnored private let calendarMatcher = CalendarMatcher()
    @ObservationIgnored private let authorizer = LocationAuthorizer()
    @ObservationIgnored private var active: TrackStore.ActiveRecording?
    @ObservationIgnored private var recordingStore: TenantStore?
    @ObservationIgnored private var lastCheckpoint = Date.distantPast
    /// Anzahl Punkte, die bereits als Segment gesichert sind (anhängendes Log)
    @ObservationIgnored private var checkpointedPoints = 0
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var lastHousekeeping: (slug: String, at: Date)?
    @ObservationIgnored private var isSuggesting = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Laufende Aufzeichnung gesperrt (Datei vorhanden, aber nicht lesbar) → beim Entsperren fortsetzen (Q1)
    @ObservationIgnored private var activeLocked = false
    @ObservationIgnored private var gapCheckRunning = false
    /// Abschluss beendeter Aufzeichnungen (Entwurf speichern): seriell, älteste Fahrt zuerst, nie doppelt
    @ObservationIgnored private var finishQueue = FinishQueue()
    @ObservationIgnored private var finishJobs: [String: FinishJob] = [:]
    @ObservationIgnored private var finishWaiters: [String: [CheckedContinuation<Trip?, Never>]] = [:]
    @ObservationIgnored private var finishRunner: Task<Void, Never>?
    /// Abgelesener Kilometerstand Ende je Fahrt-ID («Fahrt beenden» mit Eingabe), angewendet beim Speichern des Entwurfs
    @ObservationIgnored private var pendingEndKm: [String: RunningTripEnd.Pending] = [:]
    /// Ergebnis des Anwendens im Abschluss (abgeholt von `finishRunningTrip`)
    @ObservationIgnored private var endKmResults: [String: RunningTripEnd.Applied] = [:]
    /// Anreicherung gespeicherter Entwürfe (Strassendistanz, Adressen, Vorschlag): seriell, älteste zuerst
    @ObservationIgnored private var enrichQueue = FinishQueue()
    @ObservationIgnored private var enrichJobs: [String: EnrichJob] = [:]
    @ObservationIgnored private var enrichRunner: Task<Void, Never>?
    /// Letzter Versuch je Fahrt (Nachholen der Anreicherung, offline nicht im Minutentakt)
    @ObservationIgnored private var enrichAttempts: [String: Date] = [:]
    @ObservationIgnored private var lastActivationCatchUp = Date.distantPast
    @ObservationIgnored private var disconnectStopTask: Task<Void, Never>?
    /// Erster GPS-Fix der laufenden Aufzeichnung protokolliert
    @ObservationIgnored private var firstFixLogged = false
    /// Start der App einmal protokolliert
    @ObservationIgnored private var launchLogged = false
    /// Einstellungen werden nach der ersten Entsperrung nachgeladen (didSet schreibt nicht zurück, Q6)
    @ObservationIgnored private var restoringDefaults = false

    private init() {
        let defaults = UserDefaults.standard
        autoDetectEnabled = defaults.bool(forKey: Keys.autoDetect)
        autoPrivateMode = defaults.bool(forKey: Keys.autoPrivate)
        privateMunicipalityEnabled = defaults.object(forKey: Keys.privateMunicipality) as? Bool ?? true
        recorder.onLocation = { [weak self] location in self?.recorderDidUpdate(location) }
        detector.onStartDetected = { [weak self] in
            Task { await self?.autoStart() }
        }
        detector.onStopDetected = { [weak self] in
            Task { await self?.autoStop() }
        }
        detector.onIdleDetected = { [weak self] in
            Task { await self?.handleIdle() }
        }
        recorder.onStationary = { [weak self] stationary in
            self?.detector.noteStationary(stationary)
        }
        CarConnectionMonitor.shared.onEvent = { [weak self] event in
            Task { await self?.handleCarEvent(event) }
        }
        CarConnectionMonitor.shared.lastCarMotionProvider = { [weak self] in self?.detector.lastCarMotionAt }
        // Route-Änderungen, während die App suspendiert war, nachholen (sonst bleibt `current` veraltet und eine
        // neue Verbindung meldet kein `.connected`)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                CarConnectionMonitor.shared.refresh()
                TripCoordinator.shared.appBecameActive()
            }
        }
        // Gesperrte Aufzeichnung (Q1) bzw. zurückgestellte Fahrten nach dem Entsperren abschliessen
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in TripCoordinator.shared.protectedDataBecameAvailable() }
        }
    }

    // MARK: Öffentliche API

    func configure(settings: AppSettings) {
        self.settings = settings
        #if DEBUG
        if Demo.isActive {
            configured = true
            return
        }
        #endif
        if !settings.auth.isLoggedIn && !settings.isLocal && !isRecording && !settings.awaitingFirstUnlock
            && UIApplication.shared.isProtectedDataAvailable {
            tracks.deleteAll()   // keine Rohdaten ohne angemeldeten Benutzer
        }
        configured = true
        logLaunchOnce(settings)
        TripNotifications.shared.register()
        resumeIfNeeded()
        finalizeParked()
        housekeeping(force: true)
        refreshDetector()
        refreshReminders()
    }

    /// Start vor der ersten Entsperrung (Q6): Einstellungen (Automatik, Privatmodus) waren nicht lesbar und
    /// galten als «aus». Nach der Entsperrung laden und das Fahrtenbuch neu einrichten.
    func reloadAfterFirstUnlock(settings: AppSettings) {
        let defaults = UserDefaults.standard
        restoringDefaults = true
        autoDetectEnabled = defaults.bool(forKey: Keys.autoDetect)
        autoPrivateMode = defaults.bool(forKey: Keys.autoPrivate)
        privateMunicipalityEnabled = defaults.object(forKey: Keys.privateMunicipality) as? Bool ?? true
        restoringDefaults = false
        CarConnectionMonitor.shared.reloadAfterFirstUnlock()
        DetectionLog.shared.loadIfNeeded()
        DetectionLog.shared.add("Erste Entsperrung: Einstellungen geladen, Automatik \(autoDetectEnabled ? "an" : "aus"), "
                                + "Auto erkennen über \(CarConnectionMonitor.shared.mode.label)")
        configure(settings: settings)
    }

    func start(vehicle: Vehicle, privateMode: Bool) async {
        await startRecording(vehicle: vehicle, privateMode: privateMode, source: "manual")
    }

    /// Stoppt die Aufzeichnung, legt den Entwurf im Store an und gibt ihn zurück
    /// (`nil`, wenn nichts lief, eine Auto-Fahrt zu kurz war oder kein Mandant verfügbar ist).
    ///
    /// Die beendete Aufzeichnung wird sofort nach `Parked/` verschoben: `active.json` ist frei und eine neue
    /// Fahrt darf beginnen, während der Abschluss noch läuft. Der Entwurf wird nur mit lokal bekannten Daten
    /// gespeichert (rasch, auch im Hintergrund); Strassendistanz, Adressen und Vorschlag ergänzt danach die
    /// Anreicherung (`enrich`) als Aktualisierung desselben Entwurfs.
    func stop() async -> Trip? {
        guard isRecording, var a = active else { return nil }
        let track = recorder.stop()   // Ende = letzter Bewegungspunkt (Q2)
        detector.recordingEnded()
        disconnectStopTask?.cancel()
        disconnectStopTask = nil
        a.finished = track
        a.points = []
        a.distanceMeters = track.distanceKm * 1000
        // Zuerst sichern, dann die laufende Ablage freigeben (übersteht ein Beenden der App)
        let parked = tracks.park(a)
        if parked != nil {
            tracks.clearActive()
        } else {
            tracks.saveActive(a)   // Zurückstellen fehlgeschlagen: wie bisher in `active.json` (Neustart: resumeIfNeeded)
        }
        active = nil
        recordingStore = nil
        isRecording = false
        recordingVehicleId = nil
        recordingStartedAt = nil
        recordingTenant = nil
        recordingPrivate = false
        recordingSource = nil
        liveDistanceKm = 0
        stopSuggested = false
        TripNotifications.shared.clearIdle()
        DetectionLog.shared.add("Fahrt \(Self.span(track.startAt, track.endAt)) beendet ("
                                + String(format: "%.1f", track.distanceKm) + " km)"
                                + (parked != nil ? ", zurückgestellt – eine neue Fahrt ist sofort möglich" : ""))
        return await finishRecording(FinishJob(recording: a, track: track, directory: parked))
    }

    // MARK: Laufende Fahrt mit Kilometerstand beenden

    /// Laufende Fahrt `tripId` des Fahrzeugs (nur im Fahrzeugbuch `tenant`), sonst `nil`.
    func runningTripId(vehicleId: String, tenant: String) -> String? {
        guard recordingVehicleId == vehicleId, recordingTenant == tenant else { return nil }
        return recordingTripId
    }

    /// Abschluss einer eben beendeten Aufzeichnung (`nil` = unbekannt bzw. läuft noch).
    func finishState(tripId: String) -> RunningTripEnd.FinishState? {
        _ = isFinishing   // Beobachtung: ändert sich mit jedem Abschluss
        if finishQueue.contains(tripId) { return .finishing }
        return finishOutcomes[tripId]
    }

    /// Laufende Fahrt beenden und – falls eingegeben – den abgelesenen Kilometerstand Ende in genau ihrem Entwurf
    /// speichern (Fahrt-ID, `RunningTripEnd`). Wurde die Fahrt inzwischen automatisch beendet (Stopp-Erkennung,
    /// Trennen), wartet der Aufruf auf diesen Abschluss bzw. ergänzt den gespeicherten Entwurf – nie eine zweite Fahrt.
    /// - Parameters:
    ///   - tenant: Fahrzeugbuch der Fahrt (geteiltes Fahrzeug: das des Eigentümers)
    ///   - endKm: abgelesener Stand Ende; `nil` = nur beenden (km bleiben geschätzt)
    ///   - fallbackStartKm: angezeigter km-Beginn (nur, falls der Entwurf keinen hat)
    func finishRunningTrip(tripId: String, tenant: String, endKm: Int?,
                           fallbackStartKm: Int?) async -> RunningTripEnd.Outcome {
        #if DEBUG
        if Demo.isActive { return .failed("Im Demo-Modus nicht verfügbar.") }
        #endif
        let route = RunningTripEnd.route(tripId: tripId, recordingTripId: recordingTripId,
                                         finishing: finishQueue.contains(tripId), outcome: finishOutcomes[tripId])
        if let endKm {
            // Vor dem Stopp registrieren: der Abschluss wendet den Stand beim Speichern des Entwurfs an
            pendingEndKm[tripId] = RunningTripEnd.Pending(km: endKm, fallbackStartKm: fallbackStartKm)
        }
        var trip: Trip?
        switch route {
        case .stop:
            DetectionLog.shared.add("Fahrt beendet: «Fahrt beenden» in «Fahrten bestätigen»"
                                    + (endKm != nil ? " mit abgelesenem Kilometerstand" : ""))
            trip = await stop()
        case .awaitDraft:
            if finishQueue.contains(tripId) {
                // Gleiche Warteschlange wie `stop()`: fortgesetzt, sobald genau dieser Entwurf gespeichert ist
                trip = await withCheckedContinuation { (continuation: CheckedContinuation<Trip?, Never>) in
                    finishWaiters[tripId, default: []].append(continuation)
                }
            } else {
                trip = await resolveStore(tenant)?.trip(id: tripId)
            }
        case .saved, .unknown:
            trip = await resolveStore(tenant)?.trip(id: tripId)
        case .discarded:
            trip = nil
        }
        let appliedInFinish = endKmResults.removeValue(forKey: tripId)
        let pending = pendingEndKm.removeValue(forKey: tripId)
        guard let trip, !trip.deleted else {
            if route == .discarded || finishOutcomes[tripId] == .discarded { return .discarded }
            return .failed(lastError ?? "Die Fahrt wurde nicht gespeichert.")
        }
        if let appliedInFinish { return RunningTripEnd.outcome(appliedInFinish, tripId: tripId) }
        guard let pending else { return .ended(tripId: tripId) }
        // Entwurf ohne angewendeten Stand (Abschluss war schon über diesen Punkt hinaus bzw. früher gespeichert)
        guard let store = await resolveStore(tenant), store.trip(id: tripId) != nil, store.canWrite else {
            return .failed("Fahrt gespeichert – sie erscheint beim Öffnen ihres Fahrzeugbuchs. Den Kilometerstand "
                           + "(\(Fmt.km(pending.km))) dort beim Bestätigen eintragen.")
        }
        let result = RunningTripEnd.apply(pending, tripId: tripId, store: store)
        if result.isApplied {
            store.flush()
            if store.isPersistenceBlocked, let saved = store.trip(id: tripId) { tracks.addPending(saved, tenant: tenant) }
        }
        DetectionLog.shared.add("Kilometerstand Ende übernommen: " + (result.isApplied ? "ja" : "nein")
                                + " (Entwurf bereits gespeichert)")
        return RunningTripEnd.outcome(result, tripId: tripId)
    }

    /// Vorschlag für eine (bestehende) Fahrt, Stufen Regel → Kalender → Muster → LLM.
    func suggest(for trip: Trip) async -> TripSuggestion? {
        guard let store = settings?.store else { return nil }
        return await suggestion(for: trip, store: store, endPoint: tracks.meta(tripId: trip.id)?.end, allowLLM: true)
    }

    /// Füllt `suggestion_*` aller Entwürfe des aktuellen Mandanten (status "draft" → "suggested").
    func applySuggestions() async {
        guard !isSuggesting else { return }
        isSuggesting = true
        defer { isSuggesting = false }
        guard let store = await currentStore(), store.canWrite else { return }
        housekeeping(force: false)
        // Entwürfe ohne Orte (Anreicherung im Hintergrund bzw. offline ausgefallen): Anreicherung nachholen – sie
        // setzt auch den Vorschlag, diese Fahrten hier daher überspringen
        catchUpEnrichment(store)
        var llmBudget = 20   // Server/LLM nicht fluten
        // Fremde Fahrten eines geteilten Fahrzeugs (maskiert) nie anfassen
        for trip in allTrips(store) where trip.status == "draft" && !trip.deleted && !store.isForeign(trip)
            && !enrichQueue.contains(trip.id) {
            if let d = TripTime.parse(trip.startAt),
               store.isMonthClosed(vehicleId: trip.vehicleId, month: LogbookRules.month(d)) { continue }
            guard let s = await suggestion(for: trip, store: store, endPoint: tracks.meta(tripId: trip.id)?.end,
                                           allowLLM: llmBudget > 0) else { continue }
            if s.source == "llm" { llmBudget -= 1 }
            guard var current = store.trip(id: trip.id), !current.deleted, current.status == "draft" else { continue }
            RuleEngine.apply(s, to: &current)
            store.save(current)
        }
        refreshReminders()
    }

    // MARK: Berechtigungen (einzeln, mit Status – U8)

    /// Aktueller Stand aller Berechtigungen (für Einrichtung/Einstellungen).
    func permissionStatus() async -> PermissionStatus {
        await PermissionStatus.current(location: authorizer.status)
    }

    /// Standort „Beim Verwenden der App“ (nur wenn noch nicht entschieden).
    @discardableResult
    func requestLocationWhenInUse() async -> PermissionStatus {
        _ = await authorizer.requestWhenInUse()
        refreshDetector()
        return await permissionStatus()
    }

    /// Standort „Immer“ (iOS zeigt den Dialog höchstens einmal; danach nur über die Einstellungen).
    @discardableResult
    func requestLocationAlways() async -> PermissionStatus {
        if authorizer.status == .notDetermined { _ = await authorizer.requestWhenInUse() }
        UserDefaults.standard.set(true, forKey: Keys.askedAlways)
        _ = await authorizer.requestAlways()
        refreshDetector()
        return await permissionStatus()
    }

    /// Bewegung & Fitness (Fahrterkennung).
    @discardableResult
    func requestMotion() async -> PermissionStatus {
        await MotionPermission.request()
        refreshDetector()
        return await permissionStatus()
    }

    /// Kalender (Zweckvorschläge aus Terminen) – erst bei Nutzung anfragen.
    @discardableResult
    func requestCalendar() async -> PermissionStatus {
        await calendarMatcher.requestAccess()
        return await permissionStatus()
    }

    /// Mitteilungen (Fahrt beenden?, erkannte Fahrten, Wochenerinnerung, Fälligkeiten).
    @discardableResult
    func requestNotifications() async -> PermissionStatus {
        await NotificationPermission.request()
        refreshReminders()
        return await permissionStatus()
    }

    /// Kamera (Scan von Zapfsäule/Quittung/Tacho).
    @discardableResult
    func requestCamera() async -> PermissionStatus {
        _ = await CameraPermission.request()
        return await permissionStatus()
    }

    /// Beim Einschalten der Automatik: fehlende Berechtigungen der Reihe nach anfragen.
    private func ensureAutomationPermissions() async {
        #if DEBUG
        if Demo.isActive { return }
        #endif
        var status = authorizer.status
        if status == .notDetermined { status = await authorizer.requestWhenInUse() }
        if status == .authorizedWhenInUse && !UserDefaults.standard.bool(forKey: Keys.askedAlways) {
            UserDefaults.standard.set(true, forKey: Keys.askedAlways)
            status = await authorizer.requestAlways()
        }
        await MotionPermission.request()
        await NotificationPermission.request()
        switch status {
        case .authorizedAlways:
            if !MotionPermission.isAuthorized {
                setSettingsError("Für die automatische Erkennung «Bewegung & Fitness» erlauben (Einstellungen › odovio).")
            }
        case .denied, .restricted:
            setSettingsError("Standortzugriff ist nicht erlaubt – Einstellungen › odovio › Standort.")
        default:
            setSettingsError("Für die automatische Erkennung «Standort: Immer» erlauben (Einstellungen › odovio › Standort).")
        }
        refreshDetector()
        refreshReminders()
    }

    /// Standort (zuerst „Beim Verwenden“, dann „Immer“), Bewegung & Fitness, Mitteilungen.
    /// Der Kalender wird erst bei Nutzung angefragt (`requestCalendar()`).
    func requestPermissions() async {
        var status = authorizer.status
        if status == .notDetermined {
            status = await authorizer.requestWhenInUse()
        }
        if status == .authorizedWhenInUse && !UserDefaults.standard.bool(forKey: Keys.askedAlways) {
            UserDefaults.standard.set(true, forKey: Keys.askedAlways)
            status = await authorizer.requestAlways()
        }
        await MotionPermission.request()
        await NotificationPermission.request()
        switch status {
        case .denied, .restricted:
            setSettingsError("Standortzugriff ist nicht erlaubt – Einstellungen › odovio › Standort.")
        case .authorizedWhenInUse:
            if autoDetectEnabled {
                setSettingsError("Für die automatische Erkennung «Standort: Immer» erlauben (Einstellungen › odovio › Standort).")
            }
        default:
            break
        }
        refreshDetector()
        refreshReminders()
    }

    /// Fehlertext mit Verweis auf die iOS-Einstellungen (UI bietet «Einstellungen öffnen» an).
    private func setSettingsError(_ text: String) {
        lastError = text
        lastErrorOpensSettings = true
    }

    // MARK: Mitteilungen, Hinweise

    /// Wöchentliche Erinnerung an offene Bestätigungen neu planen (nach Review/Sync aufrufen).
    func refreshReminders() {
        #if DEBUG
        if Demo.isActive { return }
        #endif
        guard let store = settings?.store else { return }
        let open = store.reviewCount
        let slug = store.tenant.slug
        Task { await TripNotifications.shared.refreshWeeklyReminder(openCount: open, tenant: slug) }
    }

    /// Aktion „Geschäftlich“/„Privat“ aus der Mitteilung einer erkannten Fahrt: bestätigt mit der Kategorie
    /// (Zweck/Kunde aus dem Vorschlag, falls er dieselbe Kategorie hat); sonst Review öffnen.
    func classifyFromNotification(tripId: String, tenant: String?, as category: TripCategory) async {
        // Fahrt eines anderen geöffneten Fahrzeugbuchs (z. B. geteiltes Fahrzeug): dort bestätigen
        var target = await currentStore()
        if let tenant, let current = target, current.tenant.slug != tenant { target = await resolveStore(tenant) }
        guard let store = target, store.canWrite,
              tenant == nil || store.tenant.slug == tenant,
              let trip = store.trip(id: tripId), !trip.deleted, !trip.isLocked, !store.isForeign(trip) else {
            AppRouter.shared.pending = .review(vehicleId: nil)
            return
        }
        var purpose: String?
        var customerId: String?
        if trip.suggestionCategory == category.rawValue {
            purpose = trip.suggestionPurpose
            customerId = trip.suggestionCustomerId
        }
        let reason = store.requiresReason(for: trip) ? "Bestätigt über Mitteilung (Nachtrag nach Monatsabschluss)" : nil
        store.confirm(trip, as: category, purpose: purpose, customerId: customerId, reason: reason)
        store.flush()
        refreshReminders()
    }

    /// Kein Wohnort erfasst → Bezeichnungen nur als Gemeinde; UI fordert zur Erfassung des Wohnorts auf.
    var needsHomePlace: Bool { settings?.store?.needsHomePlace ?? false }

    /// Tachostand abfragen (letzte Fahrt des Fahrzeugs nur mit geschätzten km).
    func odometerPromptNeeded(vehicleId: String) -> Bool {
        settings?.store?.odometerPromptNeeded(vehicleId: vehicleId) ?? false
    }

    private func handleIdle() async {
        guard isRecording, recordingSource != "auto", !stopSuggested else { return }
        stopSuggested = true
        let name = recordingVehicleId.flatMap { settings?.store?.vehicle(id: $0)?.name }
        await TripNotifications.shared.notifyIdle(vehicleName: name)
    }

    /// Häufige Endpunkte ohne Ort (≥ 3 Besuche, 150 m).
    func placeCandidates() -> [PlaceCandidate] {
        guard let store = settings?.store else { return [] }
        housekeeping(force: false)
        var samples: [PlaceLearner.Sample] = []
        for meta in tracks.metas(tenant: store.tenant.slug) {
            let trip = store.trip(id: meta.tripId)
            if let trip, trip.deleted || trip.privateMode { continue }
            if let s = meta.start { samples.append(.init(lat: s.lat, lon: s.lon, label: trip?.startLabel)) }
            if let e = meta.end { samples.append(.init(lat: e.lat, lon: e.lon, label: trip?.endLabel)) }
        }
        return PlaceLearner.candidates(samples: samples, places: store.placeList)
    }

    /// Regelvorschläge aus Wiederholungen (nicht gespeichert; `origin` "learned", `autoConfirm` aus).
    func ruleCandidates() -> [PurposeRule] {
        guard let store = settings?.store else { return [] }
        return PlaceLearner.ruleCandidates(trips: allTrips(store), rules: store.ruleList)
    }

    /// Passender bekannter Ort zu einer Koordinate.
    func matchPlace(lat: Double, lon: Double) -> Place? {
        PlaceLearner.match(lat: lat, lon: lon, places: settings?.store?.placeList ?? [])
    }

    /// Lokal gespeicherter Track einer Fahrt (z. B. Kartenansicht); `nil` nach Ablauf/Privatmodus.
    func track(for tripId: String) -> RecordedTrack? { tracks.track(tripId: tripId) }

    /// Abmelden/Benutzerwechsel: laufende Aufzeichnung verwerfen, alle Rohdaten löschen.
    func resetLocalData() {
        recorder.cancel()
        detector.recordingEnded()
        disconnectStopTask?.cancel()
        disconnectStopTask = nil
        activeLocked = false
        active = nil
        recordingStore = nil
        isRecording = false
        recordingVehicleId = nil
        recordingStartedAt = nil
        recordingTenant = nil
        recordingPrivate = false
        recordingSource = nil
        liveDistanceKm = 0
        stopSuggested = false
        checkpointedPoints = 0
        pendingEndKm.removeAll()
        endKmResults.removeAll()
        finishOutcomes.removeAll()
        // Offene Abschlüsse/Anreicherungen verwerfen (die Läufer überspringen fehlende Aufträge)
        finishJobs.removeAll()
        enrichJobs.removeAll()
        enrichAttempts.removeAll()
        tracks.deleteAll()
        lastHousekeeping = nil
        refreshDetector()
        UserDefaults.standard.removeObject(forKey: Keys.monitoredPlaces)   // Orte des bisherigen Benutzers (Q7)
        UserDefaults.standard.removeObject(forKey: Keys.automationVehicles)
        BackgroundStandby.shared.stop(reason: "abgemeldet")
    }

    /// Für App-Intents: Fahrt mit dem Standardfahrzeug starten; Rückgabe = Text für Siri/Kurzbefehle.
    func startFromIntent(privateMode: Bool) async -> String {
        await startAction(privateMode: privateMode).detail
    }

    /// Für App-Intents: Fahrt beenden; Rückgabe = Text für Siri/Kurzbefehle.
    func stopFromIntent() async -> String {
        await stopAction().detail
    }

    /// Fahrt starten (Siri, Kurzbefehle, Quick Action, CarPlay). Fahrzeug: `preferredVehicleId` (z. B. «Fahrzeug
    /// für CarPlay»), sonst das ausdrücklich gewählte Standardfahrzeug bzw. das einzige Fahrzeug (Q3).
    func startAction(privateMode: Bool, preferredVehicleId: String? = nil) async -> ActionOutcome {
        guard configured, settings != nil else {
            return ActionOutcome(ok: false, short: "App öffnen", detail: "Bitte die odovio-App einmal öffnen.",
                                 notify: true)
        }
        if isRecording {
            return ActionOutcome(ok: false, short: "Fahrt läuft bereits", detail: "Es läuft bereits eine Fahrt.",
                                 notify: false)
        }
        guard let current = await currentStore() else {
            return ActionOutcome(ok: false, short: "Nicht angemeldet",
                                 detail: "Kein Fahrzeugbuch verfügbar – bitte in der odovio-App anmelden.", notify: true)
        }
        // «Fahrzeug für CarPlay» kann ein geteiltes Fahrzeug eines anderen Fahrzeugbuchs sein
        let target = await automationTarget(current, preferred: preferredVehicleId)
        guard let vehicle = automationVehicle(forStart: target.store, preferredId: target.preferredId) else {
            return ActionOutcome(ok: false, short: "Kein Standardfahrzeug", detail: DefaultVehicleChoice.missingText,
                                 notify: true)
        }
        await startRecording(vehicle: vehicle, privateMode: privateMode, source: "manual", in: target.store)
        if isRecording {
            let text = privateMode ? "Privatfahrt mit \(vehicle.name) gestartet." : "Fahrt mit \(vehicle.name) gestartet."
            return ActionOutcome(ok: true, short: privateMode ? "Privatfahrt gestartet" : "Fahrt gestartet",
                                 detail: text, notify: false)
        }
        return ActionOutcome(ok: false, short: "Start nicht möglich",
                             detail: lastError ?? "Die Fahrt konnte nicht gestartet werden.", notify: true)
    }

    /// Fahrt beenden (Siri, Kurzbefehle, CarPlay).
    func stopAction() async -> ActionOutcome {
        guard isRecording else {
            return ActionOutcome(ok: false, short: "Keine Fahrt aktiv", detail: "Es läuft keine Fahrt.", notify: false)
        }
        guard let trip = await stop() else {
            let detail = lastError ?? "Fahrt beendet – zu kurz, nichts gespeichert."
            return ActionOutcome(ok: false, short: "Fahrt beendet", detail: detail, notify: lastError != nil)
        }
        guard let gps = trip.distanceGps else {
            return ActionOutcome(ok: true, short: "Fahrt beendet · ohne GPS",
                                 detail: "Fahrt beendet, aber ohne GPS aufgezeichnet. Bitte im Fahrtenbuch den "
                                    + "Tachostand eintragen und bestätigen.",
                                 notify: true)
        }
        let km = TripNotifications.kmText(gps)
        return ActionOutcome(ok: true, short: "Fahrt beendet · \(km)",
                             detail: "Fahrt beendet (ca. \(km)). Bitte im Fahrtenbuch prüfen, Tachostand eintragen "
                                + "und bestätigen.",
                             notify: true)
    }

    #if DEBUG
    /// Nur Screenshots/Demo: Anzeige einer laufenden Fahrt ohne GPS.
    func demoSetRecording(vehicleId: String?, distanceKm: Double = 12.4, startedAt: Date = Date().addingTimeInterval(-1260)) {
        isRecording = vehicleId != nil
        recordingVehicleId = vehicleId
        liveDistanceKm = vehicleId == nil ? 0 : distanceKm
        recordingStartedAt = vehicleId == nil ? nil : startedAt
        recordingSource = vehicleId == nil ? nil : "manual"
        recordingTenant = vehicleId == nil ? nil : settings?.store?.tenant.slug
    }
    #endif

    // MARK: Aufzeichnung

    /// - Parameter explicitStore: Fahrzeugbuch der Fahrt (geteiltes Fahrzeug eines anderen Fahrzeugbuchs);
    ///   `nil` = geöffnetes Fahrzeugbuch.
    /// - Parameter carConnection: Automatik über CarPlay/Bluetooth/Kurzbefehl gestartet (`TripKeepRule`)
    private func startRecording(vehicle: Vehicle, privateMode: Bool, source: String,
                                in explicitStore: TenantStore? = nil,
                                carConnection: CarConnection.Kind? = nil) async {
        lastError = nil
        #if DEBUG
        if Demo.isActive {
            lastError = "Im Demo-Modus nicht verfügbar."
            return
        }
        #endif
        guard !isRecording else { return }
        var resolved = explicitStore
        if resolved == nil { resolved = await currentStore() }
        guard let store = resolved else {
            lastError = "Kein Mandant geladen."
            return
        }
        guard store.canWrite else {
            lastError = "Keine Schreibberechtigung für diesen Mandanten."
            return
        }
        guard store.canWriteVehicle(vehicle.id) else {
            lastError = "Nur Lesezugriff auf das Fahrzeug «\(vehicle.name)»."
            return
        }
        guard store.vehicle(id: vehicle.id) != nil || isCachedAutomationVehicle(vehicle.id, store: store) else {
            lastError = "Das Fahrzeug gehört nicht zum geöffneten Mandanten."
            return
        }
        var status = authorizer.status
        if status == .notDetermined { status = await authorizer.requestWhenInUse() }
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            setSettingsError("Standortzugriff fehlt – Einstellungen › odovio › Standort.")
            return
        }
        guard !isRecording else { return }   // während der Abfrage gestartet
        let now = Date()
        recorder.splitsOnGap = source == "auto"
        recorder.start(at: now, keepPoints: !privateMode)
        var a = TrackStore.ActiveRecording(tenant: store.tenant.slug, vehicleId: vehicle.id, startedAt: now,
                                           privateMode: privateMode, source: source, distanceMeters: 0,
                                           points: [], first: nil, last: nil, finished: nil)
        a.carConnection = carConnection?.rawValue
        active = a
        recordingStore = store
        var parkedPrevious = false
        switch tracks.loadActiveState() {
        case .unreadable:
            // Gesperrte frühere Aufzeichnung nicht löschen (Q1): zurückstellen, beim Entsperren abschliessen
            tracks.parkActive()
            activeLocked = false
        case .recording(let previous) where previous.finished != nil:
            // Beendete, noch nicht gespeicherte Fahrt (Zurückstellen beim Stopp fehlgeschlagen, ältere
            // App-Version) nie überschreiben: zurückstellen und abschliessen
            parkedPrevious = tracks.parkActive() != nil
        default:
            break
        }
        tracks.clearActive()   // alte Segmente entfernen
        tracks.saveActive(a)
        checkpointedPoints = 0
        stopSuggested = false
        lastCheckpoint = now
        isRecording = true
        recordingVehicleId = vehicle.id
        recordingStartedAt = now
        recordingTenant = store.tenant.slug
        recordingPrivate = privateMode
        recordingSource = source
        liveDistanceKm = 0
        firstFixLogged = false
        detector.recordingStarted(auto: source == "auto")
        BackgroundStandby.shared.stop(reason: "Fahrt gestartet")
        if parkedPrevious || !finishQueue.isIdle {
            DetectionLog.shared.add("Neue Aufzeichnung gestartet, während die vorherige Fahrt noch abgeschlossen wird")
        }
        if parkedPrevious { finalizeParked() }
    }

    private func recorderDidUpdate(_ location: CLLocation) {
        guard isRecording else { return }
        if !firstFixLogged {
            firstFixLogged = true
            let after = recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            DetectionLog.shared.add("Aufzeichnung: erster GPS-Fix nach \(after) s"
                                    + (recorder.usesClassicUpdates ? " (klassische Standort-Updates aktiv)" : ""))
        }
        liveDistanceKm = (recorder.distanceMeters / 10).rounded() / 100
        detector.noteLocation(location)
        if stopSuggested && location.speed >= 3 {
            stopSuggested = false   // fährt wieder
            TripNotifications.shared.clearIdle()
        }
        if recorder.pendingGap != nil { scheduleGapCheck() }
        checkpoint()
    }

    /// Zwischenstand sichern (alle 30 s), damit ein Beenden der App nichts verliert.
    /// Nur neue Punkte werden als Segment angehängt (kein Neuschreiben des ganzen Tracks).
    private func checkpoint() {
        guard var a = active else { return }
        let now = Date()
        guard now.timeIntervalSince(lastCheckpoint) >= 30 else { return }
        lastCheckpoint = now
        a.distanceMeters = recorder.distanceMeters
        a.lastMovingAt = recorder.lastPoint.map { Date(timeIntervalSince1970: $0.ts) }
        if !a.privateMode {
            let points = recorder.points
            if points.count > checkpointedPoints {
                tracks.appendActivePoints(Array(points[checkpointedPoints...]))
                checkpointedPoints = points.count
            }
            a.points = []
            a.first = recorder.firstPoint
            a.last = recorder.lastPoint
        }
        active = a
        tracks.saveActive(a)
    }

    /// Nach Neustart: laufende Aufzeichnung fortsetzen bzw. gestoppte Fahrt fertigstellen.
    /// Gesperrte Datei (Q1): nichts verwerfen, beim Entsperren (`protectedDataDidBecomeAvailable`) erneut.
    private func resumeIfNeeded() {
        guard !isRecording else { return }
        let a: TrackStore.ActiveRecording
        switch tracks.loadActiveState() {
        case .none:
            activeLocked = false
            return
        case .unreadable:
            activeLocked = true
            return
        case .recording(let loaded):
            activeLocked = false
            a = loaded
        }
        if let finished = a.finished {
            // Beendet, aber noch nicht gespeichert (App während des Abschlusses beendet bzw. ältere App-Version)
            DetectionLog.shared.add("Neustart: beendete Fahrt \(Self.span(finished.startAt, finished.endAt)) "
                                    + "wird abgeschlossen")
            parkAndFinish(a, track: finished)
            return
        }
        let now = Date()
        if now.timeIntervalSince(a.startedAt) > Self.maxResumeAge
            || RecordingGap.endsOnResume(source: a.source, lastMovingAt: a.lastMovement, now: now) {
            // App lange beendet bzw. automatische Fahrt seit > 10 min ohne Bewegung (geparkt, Q2): am letzten
            // Bewegungspunkt abschliessen statt fortsetzen – fährt man weiter, beginnt die Automatik eine neue Fahrt
            let track = Self.staleTrack(a, now: now)
            var stale = a
            stale.finished = track
            tracks.saveActive(stale)
            DetectionLog.shared.add("Neustart: Aufzeichnung \(Self.span(track.startAt, track.endAt)) ohne neue "
                                    + "Bewegung – am letzten Bewegungspunkt abgeschlossen")
            parkAndFinish(stale, track: track)
            return
        }
        recorder.splitsOnGap = a.source == "auto"
        recorder.resume(a)
        checkpointedPoints = a.privateMode ? 0 : a.points.count
        var resumed = a
        resumed.points = []
        active = resumed
        lastCheckpoint = now
        isRecording = true
        recordingVehicleId = a.vehicleId
        recordingStartedAt = a.startedAt
        recordingTenant = a.tenant
        recordingPrivate = a.privateMode
        recordingSource = a.source
        liveDistanceKm = (a.distanceMeters / 10).rounded() / 100
        detector.recordingStarted(auto: a.source == "auto")
    }

    /// Abgebrochene Aufzeichnung ohne gespeichertes Ende: Track bis zum letzten Bewegungspunkt.
    private static func staleTrack(_ a: TrackStore.ActiveRecording, now: Date) -> RecordedTrack {
        let end = TripTiming.endDate(lastMovingTs: a.lastMovement.timeIntervalSince1970, startedAt: a.startedAt, now: now)
        return TripRecorder.makeTrack(points: a.points, distanceMeters: a.distanceMeters, startAt: a.startedAt,
                                      endAt: end, first: a.first, last: a.last, privateMode: a.privateMode)
    }

    /// Entsperrt: gesperrte Aufzeichnung fortsetzen/abschliessen, zurückgestellte Fahrten speichern.
    private func protectedDataBecameAvailable() {
        guard configured else { return }
        #if DEBUG
        if Demo.isActive { return }
        #endif
        if activeLocked { resumeIfNeeded() }
        finalizeParked()
    }

    /// Zurückgestellte Aufzeichnungen (beendet, beim Start einer neuen Fahrt gesperrt bzw. an einer Lücke
    /// abgetrennt) zum Abschluss einreihen – auch nach einem Neustart. Die Warteschlange ordnet nach Startzeit und
    /// reiht eine Fahrt, die schon wartet oder bearbeitet wird, nicht ein zweites Mal ein.
    private func finalizeParked() {
        guard configured else { return }
        #if DEBUG
        if Demo.isActive { return }
        #endif
        for item in tracks.parkedRecordings() {
            let track = item.recording.finished ?? Self.staleTrack(item.recording, now: Date())
            enqueueFinish(FinishJob(recording: item.recording, track: track, directory: item.directory))
        }
    }

    /// `active.json` (beendet, noch nicht gespeichert) nach `Parked/` verschieben und abschliessen; schlägt das
    /// Verschieben fehl, direkt aus `active.json` abschliessen.
    private func parkAndFinish(_ a: TrackStore.ActiveRecording, track: RecordedTrack) {
        if tracks.parkActive() != nil {
            finalizeParked()
        } else {
            enqueueFinish(FinishJob(recording: a, track: track, directory: nil))
        }
    }

    // MARK: Lücken (Q2)

    /// Bewegung nach > 10 min Lücke: CoreMotion-Historie der Lücke prüfen – Stau (überwiegend «automotive»)
    /// bleibt eine Fahrt, sonst endet die alte Fahrt am letzten Punkt und die neue beginnt.
    private func scheduleGapCheck() {
        guard !gapCheckRunning, let gap = recorder.pendingGap else { return }
        gapCheckRunning = true
        let gapStart = Date(timeIntervalSince1970: gap.lastBefore.ts)
        let gapEnd = Date(timeIntervalSince1970: gap.firstAfter.ts)
        Task {
            let samples = await self.detector.motionHistory(from: gapStart, to: gapEnd)
            self.gapCheckRunning = false
            guard self.isRecording, self.recorder.pendingGap != nil else { return }
            if RecordingGap.shouldSplit(gapStart: gapStart, gapEnd: gapEnd, samples: samples) {
                self.splitAtGap()
            } else {
                self.recorder.acceptGap()
            }
        }
    }

    /// Fahrt an der Lücke teilen: erster Teil wird zurückgestellt und gespeichert, die Aufzeichnung läuft als
    /// neue Fahrt (gleiches Fahrzeug, gleiche Quelle) ohne Unterbruch weiter.
    private func splitAtGap() {
        guard isRecording, var old = active, let split = recorder.splitAtGap() else { return }
        old.finished = split.track
        old.points = []
        old.distanceMeters = split.track.distanceKm * 1000
        old.lastMovingAt = split.track.endAt
        let parkedOld = tracks.park(old)   // zuerst sichern, dann die laufende Aufzeichnung ersetzen

        var next = TrackStore.ActiveRecording(tenant: old.tenant, vehicleId: old.vehicleId, startedAt: split.newStart,
                                              privateMode: old.privateMode, source: old.source,
                                              distanceMeters: recorder.distanceMeters, points: [], first: nil,
                                              last: nil, finished: nil)
        next.lastMovingAt = recorder.lastPoint.map { Date(timeIntervalSince1970: $0.ts) }
        next.carConnection = old.carConnection
        if !next.privateMode {
            next.first = recorder.firstPoint
            next.last = recorder.lastPoint
        }
        tracks.clearActive()
        if !next.privateMode && !recorder.points.isEmpty { tracks.appendActivePoints(recorder.points) }
        checkpointedPoints = next.privateMode ? 0 : recorder.points.count
        active = next
        tracks.saveActive(next)
        lastCheckpoint = Date()
        recordingStartedAt = split.newStart
        liveDistanceKm = (recorder.distanceMeters / 10).rounded() / 100
        stopSuggested = false
        detector.recordingStarted(auto: next.source == "auto")
        DetectionLog.shared.add("Fahrt an einer Lücke geteilt: erster Teil "
                                + "\(Self.span(split.track.startAt, split.track.endAt)) wird abgeschlossen")
        if parkedOld == nil {
            enqueueFinish(FinishJob(recording: old, track: split.track, directory: nil))
        }
        finalizeParked()
    }

    // MARK: Automatik

    /// Start der Automatik (CoreMotion «automotive» bzw. Verbindung zum Auto). Mit Auto-Erkennung startet
    /// «automotive» nur, wenn CarPlay, ein gelerntes Bluetooth-Gerät oder der Kurzbefehl «Auto verbunden» eine
    /// Verbindung meldet (Route bei jedem Aufruf neu gelesen); `known` = Verbindung, die den Start ausgelöst hat.
    /// Jeder Abbruch wird mit Grund im Erkennungsprotokoll festgehalten.
    private func autoStart(connection known: CarConnection? = nil, trigger: String = "iOS-Fahrterkennung") async {
        let log = DetectionLog.shared
        guard autoDetectEnabled else {
            log.add("Kein Start (\(trigger)): «Fahrten automatisch erkennen» ist aus")
            return
        }
        guard !isRecording else {
            let since = recordingStartedAt.map { " seit " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            log.add("Kein neuer Start (\(trigger)): Aufzeichnung läuft bereits\(since) (\(recordingSource ?? "?"))")
            return
        }
        // Ein laufender Abschluss der vorherigen Fahrt (Entwurf, Anreicherung) blockiert keinen Start: die beendete
        // Aufzeichnung liegt bereits unter `Parked/` (früher: «die vorherige Fahrt wird noch abgeschlossen»)
        #if DEBUG
        if Demo.isActive { return }
        #endif
        guard configured, settings != nil else {
            log.add("Kein Start (\(trigger)): App noch nicht eingerichtet")
            return
        }
        let car = CarConnectionMonitor.shared
        let outputs = car.currentOutputs()
        let connection = known ?? car.connection(outputs: outputs)
        log.add("Prüfung (\(trigger), App \(Self.appStateLabel)): Auto erkennen über \(car.mode.label); "
                + car.routeSummary(outputs))
        guard known != nil || CarRouteMatcher.motionStartAllowed(mode: car.mode, connection: connection) else {
            // iOS meldet «im Auto», aber (noch) keine Verbindung: Autoradio/CarPlay verbindet oft erst nach dem
            // Losfahren → App kurz wach halten und die Route mehrmals neu lesen
            log.add("Kein Start: iOS meldet «im Auto», aber keine Verbindung zum Auto (\(car.mode.label))")
            // Route im Hintergrund ohne Auto-Ausgang (meist nur Lautsprecher): zählen, ab 3-mal Tipp Kurzbefehl
            if UIApplication.shared.applicationState != .active, CarRouteMatcher.learnable(outputs).isEmpty,
               let note = car.noteRouteWithoutCar() {
                log.add(note)
            }
            startStandby(reason: "warte auf Verbindung zum Auto")
            return
        }
        guard let current = await currentStore() else {
            log.add("Kein Start: kein Fahrzeugbuch geöffnet (nicht angemeldet oder Mandant nicht geladen)")
            return
        }
        if !current.isPersistenceBlocked { saveAutomationVehicles(current) }
        // Zugeordnetes Fahrzeug kann ein geteiltes Fahrzeug eines anderen Fahrzeugbuchs sein (Fahrt dort)
        let target = await automationTarget(current, preferred: connection?.vehicleId)
        let store = target.store
        guard store.canWrite else {
            log.add("Kein Start: keine Schreibberechtigung im Fahrzeugbuch «\(store.tenant.slug)»")
            return
        }
        guard let vehicle = automationVehicle(forStart: store, preferredId: target.preferredId) else {
            lastError = "Automatik: " + DefaultVehicleChoice.missingText
            log.add("Kein Start: kein Fahrzeug bestimmbar (" + vehicleDiagnosis(store, preferredId: target.preferredId)
                    + ")")
            await warnMissingVehicle()
            return
        }
        let via = connection.map { " über \($0.name)" } ?? ""
        let cached = store.vehicle(id: vehicle.id) == nil ? " (Fahrzeugbuch gesperrt, Fahrzeug aus Zwischenspeicher)" : ""
        let other = store === current ? "" : " im Fahrzeugbuch «\(store.tenant.title)»"
        await startRecording(vehicle: vehicle, privateMode: autoPrivateMode, source: "auto", in: store,
                             carConnection: connection?.kind)
        if isRecording && recordingSource == "auto" {
            log.add("Fahrt gestartet: «\(vehicle.name)»\(other)\(via)\(cached)")
        } else if !isRecording {
            log.add("Kein Start: " + (lastError ?? "Aufzeichnung nicht gestartet"))
        }
    }

    /// CarPlay/Bluetooth verbunden bzw. getrennt (`CarConnectionMonitor`).
    private func handleCarEvent(_ event: CarConnectionEvent) async {
        guard configured else { return }
        #if DEBUG
        if Demo.isActive { return }
        #endif
        switch event {
        case .connected(let connection):
            disconnectStopTask?.cancel()
            disconnectStopTask = nil
            guard autoDetectEnabled, !isRecording else { return }
            let mode = CarConnectionMonitor.shared.mode
            if !CarRouteMatcher.connectStartAllowed(mode: mode, connection: connection,
                                                    lastCarMotionAt: detector.lastCarMotionAt) {
                // iOS hat die Fahrt evtl. erkannt, während die App suspendiert war → Historie prüfen
                if let result = await detector.assessNow(), result.assessment.inCar {
                    detector.noteCarMotion(at: result.assessment.lastCarAt)
                }
            }
            guard CarRouteMatcher.connectStartAllowed(mode: mode, connection: connection,
                                                      lastCarMotionAt: detector.lastCarMotionAt) else {
                DetectionLog.shared.add("Verbunden mit \(connection.name), iOS meldet (noch) keine Fahrt – Start, "
                                        + "sobald iOS «im Auto» meldet")
                if UIApplication.shared.applicationState != .active {
                    startStandby(reason: "verbunden mit \(connection.name), warte auf iOS-Fahrterkennung")
                }
                return
            }
            await autoStart(connection: connection, trigger: "Verbindung \(connection.name)")
        case .disconnected(let connection):
            scheduleDisconnectStop(trigger: "\(connection.name) getrennt")
        }
    }

    /// Trennen = starkes Stopp-Signal für automatische Fahrten, mit Karenz (Tankstopp, kurz unterbrochene
    /// Verbindung).
    private func scheduleDisconnectStop(trigger: String) {
        guard isRecording, recordingSource == "auto" else {
            if isRecording { DetectionLog.shared.add("\(trigger): manuelle Fahrt läuft weiter") }
            return
        }
        DetectionLog.shared.add("Stopp-Signal: \(trigger) – Fahrt endet nach \(Int(Self.disconnectGrace / 60)) min, "
                                + "falls das Auto steht")
        disconnectStopTask?.cancel()
        disconnectStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(TripCoordinator.disconnectGrace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.stopAfterDisconnect()
        }
    }

    private func stopAfterDisconnect() async {
        disconnectStopTask = nil
        guard isRecording, recordingSource == "auto" else { return }
        if let connection = CarConnectionMonitor.shared.connectionNow() {
            DetectionLog.shared.add("Kein Stopp: wieder verbunden mit \(connection.name)")
            return
        }
        // Fährt noch (Verbindung nur weg)? Dann regulär über die Bewegungserkennung beenden
        guard !detector.movedRecently(within: 60) else {
            DetectionLog.shared.add("Kein Stopp nach Trennung: das Auto fährt noch (Stopp-Erkennung entscheidet)")
            return
        }
        DetectionLog.shared.add("Fahrt beendet: Verbindung zum Auto getrennt")
        _ = await stop()   // Ende = letzter Bewegungspunkt
    }

    private func autoStop() async {
        guard isRecording, recordingSource == "auto" else { return }
        DetectionLog.shared.add("Fahrt beendet: Stopp-Erkennung")
        _ = await stop()
    }

    // MARK: Bereitschaft (App kurz wach halten)

    /// Nach «im Auto» ohne Verbindung bzw. nach «Auto verbunden» ohne Fahrt: alle 10 s Route und Bewegung prüfen
    /// (höchstens 3 min, `BackgroundStandby`).
    private func startStandby(reason: String, ignoreCooldown: Bool = false) {
        guard autoDetectEnabled, !isRecording else { return }
        BackgroundStandby.shared.start(reason: reason, ignoreCooldown: ignoreCooldown) { [weak self] in
            guard let self else { return "App beendet" }
            return await self.standbyCheck()
        }
    }

    /// Eine Prüfung der Bereitschaft: `nil` = weiter warten, sonst Ergebnis.
    private func standbyCheck() async -> String? {
        if isRecording { return "Fahrt läuft" }
        guard autoDetectEnabled else { return "Automatik ausgeschaltet" }
        let car = CarConnectionMonitor.shared
        let connection = car.connectionNow()
        func startAllowed() -> Bool {
            CarRouteMatcher.connectStartAllowed(mode: car.mode, connection: connection,
                                                lastCarMotionAt: detector.lastCarMotionAt)
        }
        if !startAllowed(), let result = await detector.assessNow() {
            if result.assessment.onFoot { return "iOS meldet «zu Fuss»" }
            if result.assessment.inCar { detector.noteCarMotion(at: result.assessment.lastCarAt) }
        }
        guard let found = connection, startAllowed() else { return nil }
        DetectionLog.shared.add("Bereitschaft: verbunden mit \(found.name) und «im Auto» → Start")
        await autoStart(connection: found, trigger: "Bereitschaft")
        return isRecording ? "Fahrt gestartet" : "Start nicht möglich (siehe oben)"
    }

    // MARK: Kurzbefehle «Auto verbunden» / «Auto getrennt»

    /// Kurzbefehl «Auto verbunden»: Verbindung merken. Startet nur dann eine Fahrt, wenn iOS kürzlich
    /// (`pairingWindow`) «im Auto» gemeldet hat; sonst wartet die Bereitschaft bis 3 min auf die Fahrterkennung
    /// (danach startet das nächste Weck-Ereignis die Fahrt über diese Verbindung).
    func carConnectedFromIntent(vehicleId: String?, vehicleName: String?) async -> String {
        guard configured, settings != nil else { return "Bitte die odovio-App einmal öffnen." }
        let car = CarConnectionMonitor.shared
        car.setShortcutConnection(vehicleId: vehicleId, vehicleName: vehicleName)
        disconnectStopTask?.cancel()
        disconnectStopTask = nil
        DetectionLog.shared.add("Kurzbefehl «Auto verbunden»" + (vehicleName.map { " (Fahrzeug «\($0)»)" } ?? "")
                                + ", App \(Self.appStateLabel)")
        if isRecording { return "Auto verbunden – die Fahrt läuft bereits." }
        guard autoDetectEnabled else {
            DetectionLog.shared.add("Kein Start: «Fahrten automatisch erkennen» ist aus")
            return "Auto verbunden. «Fahrten automatisch erkennen» ist aus – Fahrten startest du mit «Fahrt starten»."
        }
        #if DEBUG
        if Demo.isActive { return "Im Demo-Modus nicht verfügbar." }
        #endif
        if let result = await detector.assessNow() {
            DetectionLog.shared.add("Bewegung: \(result.summary) → "
                                    + (result.assessment.inCar ? "im Auto" : result.assessment.reason))
            if result.assessment.inCar { detector.noteCarMotion(at: result.assessment.lastCarAt) }
        } else {
            DetectionLog.shared.add("Bewegung: nicht verfügbar («Bewegung & Fitness» erlaubt?)")
        }
        guard let connection = car.connectionNow() else { return "Auto verbunden." }
        if CarRouteMatcher.connectStartAllowed(mode: car.mode, connection: connection,
                                               lastCarMotionAt: detector.lastCarMotionAt) {
            await autoStart(connection: connection, trigger: "Kurzbefehl «Auto verbunden»")
            if isRecording, let id = recordingVehicleId {
                let name = settings?.store?.vehicle(id: id)?.name ?? vehicleName ?? "dem Fahrzeug"
                return "Fahrt mit \(name) gestartet."
            }
            return lastError ?? "Auto verbunden – die Fahrt konnte nicht gestartet werden."
        }
        startStandby(reason: "Kurzbefehl «Auto verbunden», warte auf iOS-Fahrterkennung", ignoreCooldown: true)
        return "Auto verbunden. Die Fahrt startet, sobald iOS die Fahrt erkennt."
    }

    /// Kurzbefehl «Auto getrennt»: Verbindung vergessen; automatische Fahrt wie beim Trennen nach Karenz beenden.
    func carDisconnectedFromIntent() async -> String {
        CarConnectionMonitor.shared.clearShortcutConnection()
        DetectionLog.shared.add("Kurzbefehl «Auto getrennt», App \(Self.appStateLabel)")
        BackgroundStandby.shared.stop(reason: "Kurzbefehl «Auto getrennt»")
        guard isRecording else { return "Auto getrennt." }
        guard recordingSource == "auto" else {
            DetectionLog.shared.add("Kurzbefehl «Auto getrennt»: manuelle Fahrt läuft weiter")
            return "Auto getrennt. Die manuell gestartete Fahrt läuft weiter – beenden mit «Fahrt beenden»."
        }
        scheduleDisconnectStop(trigger: "Kurzbefehl «Auto getrennt»")
        return "Auto getrennt – die Fahrt endet in \(Int(Self.disconnectGrace / 60)) min, sobald das Auto steht."
    }

    /// Fahrzeuge für die Auswahl im Kurzbefehl «Auto verbunden».
    /// Geteilte Fahrzeuge anderer Fahrzeugbücher tragen eine Referenz mit Mandant (`VehicleRef`).
    func intentVehicles() async -> [AutomationVehicleCache.Entry] {
        let store = await currentStore()
        var list: [AutomationVehicleCache.Entry] = []
        if let store, !store.isVehicleScoped, !store.vehicleList.isEmpty {
            list = store.vehicleList.map { AutomationVehicleCache.Entry(id: $0.id, name: $0.name) }
        } else if store == nil || store?.isVehicleScoped == false {
            list = cachedAutomationVehicles()?.vehicles ?? []
        }
        let shared = (settings?.automationVehicleChoices() ?? []).filter { VehicleRef($0.id)?.tenant != nil }
        return list + shared
    }

    // MARK: Fahrzeug der Automatik

    /// Fahrzeugbuch und Fahrzeug-ID einer Zuordnung (Gerät, «Fahrzeug für CarPlay», Kurzbefehl). Eine Referenz mit
    /// Mandant (geteiltes Fahrzeug) öffnet dessen Fahrzeugbuch im Hintergrund – die Fahrt gehört dorthin.
    private func automationTarget(_ current: TenantStore, preferred raw: String?) async
        -> (store: TenantStore, preferredId: String?) {
        guard let ref = VehicleRef(raw) else { return (current, nil) }
        guard let tenant = ref.tenant, ref.isOtherTenant(than: current.tenant.slug) else {
            return (current, ref.vehicleId)
        }
        if let other = await resolveStore(tenant) { return (other, ref.vehicleId) }
        DetectionLog.shared.add("Zugeordnetes Fahrzeug im Fahrzeugbuch «\(tenant)» nicht verfügbar (Freigabe entzogen "
                                + "oder nicht angemeldet) – es gilt das Standardfahrzeug")
        return (current, nil)
    }

    /// Wie `automationVehicle`, bei gesperrtem Fahrzeugbuch (keine Fahrzeuge lesbar) aus dem Zwischenspeicher bzw.
    /// – für ein geteiltes Fahrzeug – aus der Liste der Freigaben (`/api/me`).
    private func automationVehicle(forStart store: TenantStore, preferredId: String?) -> Vehicle? {
        if let vehicle = automationVehicle(store, preferredId: preferredId) { return vehicle }
        guard store.vehicleList.isEmpty else { return nil }
        if store.isPersistenceBlocked, let cache = cachedAutomationVehicles(), cache.tenant == store.tenant.slug,
           let entry = cache.choose(preferredId: preferredId) {
            return Vehicle(id: entry.id, name: entry.name)
        }
        // Geteiltes Fahrzeug, dessen Fahrzeugbuch gesperrt bzw. noch nie abgeglichen ist
        if let preferredId, let shared = settings?.sharedVehicle(tenant: store.tenant.slug, vehicleId: preferredId),
           shared.canWrite {
            return Vehicle(id: shared.vehicleId, name: shared.displayVehicle)
        }
        return nil
    }

    private func isCachedAutomationVehicle(_ id: String, store: TenantStore) -> Bool {
        guard store.vehicleList.isEmpty else { return false }
        if store.isPersistenceBlocked, let cache = cachedAutomationVehicles(), cache.tenant == store.tenant.slug,
           cache.vehicles.contains(where: { $0.id == id }) {
            return true
        }
        return settings?.sharedVehicle(tenant: store.tenant.slug, vehicleId: id)?.canWrite == true
    }

    private func cachedAutomationVehicles() -> AutomationVehicleCache? {
        UserDefaults.standard.data(forKey: Keys.automationVehicles)
            .flatMap { try? JSONDecoder().decode(AutomationVehicleCache.self, from: $0) }
    }

    /// Fahrzeuge und Standardfahrzeug merken (nur aus einem lesbaren Fahrzeugbuch).
    private func saveAutomationVehicles(_ store: TenantStore) {
        guard !store.isPersistenceBlocked else { return }
        let cache = AutomationVehicleCache(tenant: store.tenant.slug,
                                           vehicles: store.vehicleList.map { .init(id: $0.id, name: $0.name) },
                                           defaultId: store.explicitDefaultVehicleId)
        guard cache != cachedAutomationVehicles() else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(cache), forKey: Keys.automationVehicles)
    }

    /// Nach Änderung von Standardfahrzeug bzw. Gerätezuordnung (Einstellungen).
    func refreshAutomationVehicles() {
        guard let store = settings?.store else { return }
        saveAutomationVehicles(store)
    }

    private func vehicleDiagnosis(_ store: TenantStore, preferredId: String?) -> String {
        let count = store.vehicleList.count
        var parts = ["\(count) Fahrzeug(e) lesbar"]
        if store.isPersistenceBlocked { parts.append("Fahrzeugbuch gesperrt (iPhone gesperrt)") }
        parts.append(store.explicitDefaultVehicleId == nil ? "kein Standardfahrzeug gewählt" : "Standardfahrzeug gesetzt")
        if let preferredId, store.vehicle(id: preferredId) == nil { parts.append("zugeordnetes Fahrzeug fehlt") }
        return parts.joined(separator: ", ")
    }

    /// Mitteilung «kein Fahrzeug» höchstens alle 6 h (im Hintergrund sieht der Nutzer `lastError` nicht).
    private func warnMissingVehicle() async {
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: Keys.vehicleWarningAt) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 6 * 3600 else { return }
        defaults.set(Date(), forKey: Keys.vehicleWarningAt)
        await TripNotifications.shared.notifyInfo(title: "Fahrt nicht aufgezeichnet",
                                                  body: DefaultVehicleChoice.missingText)
    }

    // MARK: Protokoll

    private static var appStateLabel: String {
        switch UIApplication.shared.applicationState {
        case .active: return "im Vordergrund"
        case .inactive: return "inaktiv"
        case .background: return "im Hintergrund"
        @unknown default: return "unbekannt"
        }
    }

    private var locationLabel: String {
        switch authorizer.status {
        case .authorizedAlways: return "Immer"
        case .authorizedWhenInUse: return "Beim Verwenden"
        case .denied: return "abgelehnt"
        case .restricted: return "eingeschränkt"
        case .notDetermined: return "nicht gefragt"
        @unknown default: return "unbekannt"
        }
    }

    /// Ein Eintrag je Prozessstart: zeigt im Protokoll, ob und wie iOS die App geweckt hat.
    private func logLaunchOnce(_ settings: AppSettings) {
        guard !launchLogged else { return }
        launchLogged = true
        var text = "App gestartet (\(Self.appStateLabel)): Automatik \(autoDetectEnabled ? "an" : "aus"), "
            + "Auto erkennen über \(CarConnectionMonitor.shared.mode.label), Standort \(locationLabel), "
            + "Bewegung & Fitness \(MotionPermission.isAuthorized ? "erlaubt" : "nicht erlaubt")"
        if settings.awaitingFirstUnlock {
            text += " – vor der ersten Entsperrung: Einstellungen noch gesperrt, Automatik startet erst danach"
        } else if !UIApplication.shared.isProtectedDataAvailable {
            text += " – iPhone gesperrt"
        }
        DetectionLog.shared.add(text)
    }

    private func refreshDetector() {
        #if DEBUG
        if Demo.isActive {
            detector.disable()
            return
        }
        #endif
        if autoDetectEnabled && configured {
            detector.enable(places: monitoredPlaces())
        } else {
            detector.disable()
        }
    }

    /// Orte für die Weck-Regionen. Ohne geöffneten (bzw. noch gesperrten) Mandanten – z. B. Start im
    /// Hintergrund im Servermodus – die zuletzt bekannten Orte aus dem Cache, damit die Regionen nicht
    /// entfernt werden (Q7).
    private func monitoredPlaces() -> [MonitoredPlace] {
        let defaults = UserDefaults.standard
        // Geteiltes Fahrzeug (Fahrzeug-Scope) hat keine Orte: die bisherigen Weck-Regionen behalten
        guard let store = settings?.store, !store.isPersistenceBlocked, !store.isVehicleScoped else {
            if let store = settings?.store, store.isVehicleScoped, !store.isPersistenceBlocked {
                saveAutomationVehicles(store)
            }
            return defaults.data(forKey: Keys.monitoredPlaces)
                .flatMap { try? JSONDecoder().decode([MonitoredPlace].self, from: $0) } ?? []
        }
        let list: [MonitoredPlace] = store.placeList.compactMap { p in
            guard !p.deleted, let lat = p.lat, let lon = p.lon else { return nil }
            return MonitoredPlace(id: p.id, lat: lat, lon: lon, radius: Double(p.radiusM))
        }
        defaults.set(try? JSONEncoder().encode(list), forKey: Keys.monitoredPlaces)
        saveAutomationVehicles(store)
        return list
    }

    // MARK: Abschluss-Warteschlange (Entwurf zuerst speichern)

    /// Beendete Aufzeichnung, deren Entwurf noch nicht gespeichert ist.
    private struct FinishJob {
        var recording: TrackStore.ActiveRecording
        var track: RecordedTrack
        /// Ordner unter `Parked/` (nach dem Speichern entfernt); `nil` = liegt noch in `active.json`
        var directory: URL?

        /// Deterministische Fahrt-ID = Schlüssel der Warteschlange (Wiederholung → dieselbe Fahrt)
        var key: String {
            TripIdentity.tripId(tenant: recording.tenant, vehicleId: recording.vehicleId,
                                startedAt: recording.startedAt)
        }
    }

    /// Gespeicherter Entwurf, der mit Netzdiensten ergänzt wird (Strassendistanz, Adressen, Vorschlag).
    private struct EnrichJob {
        var tripId: String
        var tenant: String
        var startedAt: Date
        /// auto | manual
        var source: String
        var privateMode: Bool
        /// Reduzierter Track (leer im Privatmodus bzw. ohne gespeicherten Track)
        var points: [TrackPoint]
        var start: TrackPoint?
        var end: TrackPoint?
        /// Entwurf beim Einreihen – geändert wird nur, solange der Nutzer nichts geändert hat
        var baseline: Trip
        /// Beim Öffnen der App nachgeholt (statt direkt nach dem Abschluss)
        var catchUp: Bool
    }

    /// Reiht die beendete Aufzeichnung ein und wartet auf ihren Entwurf (ältere Fahrten zuerst).
    private func finishRecording(_ job: FinishJob) async -> Trip? {
        let key = job.key
        return await withCheckedContinuation { (continuation: CheckedContinuation<Trip?, Never>) in
            finishWaiters[key, default: []].append(continuation)
            enqueueFinish(job)
        }
    }

    /// Einreihen (nie doppelt: wartet oder läuft die Fahrt schon, bleibt es bei einem Abschluss).
    private func enqueueFinish(_ job: FinishJob) {
        if finishQueue.enqueue(key: job.key, startedAt: job.recording.startedAt) {
            finishJobs[job.key] = job
            let open = finishQueue.count
            DetectionLog.shared.add("Abschluss eingereiht: Fahrt \(Self.span(job.track.startAt, job.track.endAt))"
                                    + (open > 1 ? " (\(open) offen, älteste zuerst)" : ""))
        }
        runFinishQueue()
    }

    private func runFinishQueue() {
        guard finishRunner == nil, !finishQueue.isIdle else { return }
        isFinishing = true
        beginBackgroundWork()
        finishRunner = Task { [weak self] in
            await self?.drainFinishQueue()
        }
    }

    /// Seriell in Startreihenfolge: jeder Entwurf setzt auf dem km-Ende des vorherigen auf (`lastKnownKm`).
    private func drainFinishQueue() async {
        while let key = finishQueue.next() {
            var trip: Trip?
            if let job = finishJobs.removeValue(forKey: key) {
                let span = Self.span(job.track.startAt, job.track.endAt)
                DetectionLog.shared.add("Abschluss gestartet: Fahrt \(span)")
                trip = await createDraft(job, id: key)
                cleanUp(job)
                recordFinishOutcome(key, saved: trip != nil)
                DetectionLog.shared.add("Abschluss fertig: Fahrt \(span)"
                                        + (trip == nil ? " (kein Entwurf)" : " – Entwurf gespeichert"))
            }
            finishQueue.finish(key)
            for waiter in finishWaiters.removeValue(forKey: key) ?? [] {
                waiter.resume(returning: trip)
            }
        }
        finishRunner = nil
        isFinishing = false
        endBackgroundWorkIfIdle()
    }

    /// Abschluss merken (Seite der eben beendeten Fahrt im Review); «verworfen» setzt `createDraft` selbst.
    private func recordFinishOutcome(_ key: String, saved: Bool) {
        let discarded = finishOutcomes[key] == .discarded
        if finishOutcomes.count > 100 { finishOutcomes.removeAll() }   // nur diese Sitzung, klein halten
        finishOutcomes[key] = saved ? .saved : (discarded ? .discarded : .failed)
    }

    /// Zurückgestellte Aufzeichnung entfernen; lag sie noch in `active.json`, diese nur leeren, wenn sie noch
    /// genau diese beendete Fahrt enthält (nie eine inzwischen gestartete neue Aufzeichnung).
    private func cleanUp(_ job: FinishJob) {
        if let dir = job.directory {
            tracks.removeParked(dir)
        } else if case .recording(let current) = tracks.loadActiveState(), current.finished != nil,
                  TripIdentity.tripId(tenant: current.tenant, vehicleId: current.vehicleId,
                                      startedAt: current.startedAt) == job.key {
            tracks.clearActive()
        }
    }

    /// Entwurf nur mit lokal bekannten Daten speichern (Orte aus der Ortsliste, Wohnort-Schutz, km-Schätzung,
    /// Vorschlag aus Regel/Kalender/Muster) und Mitteilung senden – ohne Netz, damit der Abschluss auch in der
    /// kurzen Hintergrundzeit fertig wird. Die Anreicherung folgt danach (`enrich`).
    private func createDraft(_ job: FinishJob, id tripId: String) async -> Trip? {
        let a = job.recording
        let track = job.track
        let span = Self.span(track.startAt, track.endAt)
        let log = DetectionLog.shared
        // Fehlalarm der Automatik (Bus, Umparkieren) verwerfen – Mindestwerte nur für reine Bewegungsstarts; eine
        // über die Verbindung zum Auto gestartete Fahrt ab 3 min bleibt auch ohne GPS erhalten (TestFlight 0.3.1)
        let duration = track.endAt.timeIntervalSince(track.startAt)
        let seconds = Int(duration)
        let distanceText = String(format: "%.2f", track.distanceKm) + " km, \(seconds) s"
        // Im Privatmodus ist `start` auf ~1 km gerundet, aber gesetzt, sobald ein Fix kam
        let hasFix = track.start != nil || track.distanceKm > 0
        let carKind = a.carConnection.flatMap(CarConnection.Kind.init(rawValue:))
        let keep = TripKeepRule.decide(source: a.source, carConnected: a.carConnection != nil,
                                       distanceKm: track.distanceKm, duration: duration, hasFix: hasFix)
        let via: String = carKind.map { "über \($0.label)" } ?? (a.carConnection.map { "über \($0)" } ?? "")
        switch keep {
        case .discard:
            let why: String = a.carConnection != nil
                ? "Start \(via), aber kürzer als \(Int(TripKeepRule.carConfirmedMinDuration / 60)) min"
                : "reiner Bewegungsstart ohne Verbindung zum Auto"
            log.add("Fahrt verworfen: zu kurz (\(distanceText); Minimum \(TripKeepRule.minDistanceKm) km, "
                    + "\(Int(TripKeepRule.minDuration)) s; \(why))")
            finishOutcomes[tripId] = .discarded
            return nil
        case .keepWithoutGPS:
            let minMinutes = Int(TripKeepRule.carConfirmedMinDuration / 60)
            let why: String = a.source == "auto" ? "Start \(via), mindestens \(minMinutes) min" : "manuell gestartet"
            log.add("Fahrt ohne GPS behalten (\(distanceText)): \(why) – Entwurf mit km aus der km-Kette "
                    + "(geschätzt), bitte km prüfen")
        case .keepIncompleteGPS:
            let minMinutes = Int(TripKeepRule.carConfirmedMinDuration / 60)
            log.add("Fahrt mit lückenhaftem GPS behalten (\(distanceText)): Start \(via), mindestens "
                    + "\(minMinutes) min – bitte km prüfen")
        case .keep:
            break
        }
        guard let settings else { return nil }
        let store = await resolveStore(a.tenant)
        if let store, let existing = store.trip(id: tripId) {
            // Wiederholung (z. B. Neustart zwischen Speichern und Aufräumen): dieselbe Fahrt, nie eine zweite
            log.add("Abschluss: Fahrt \(span) ist bereits gespeichert" + (existing.deleted ? " (storniert)" : "")
                    + " – keine zweite Fahrt")
            return existing.deleted ? nil : existing
        }
        let places = store?.placeList ?? []

        var trip = Trip(id: tripId, vehicleId: a.vehicleId, startAt: Trip.isoString(track.startAt))
        trip.endAt = Trip.isoString(track.endAt)
        trip.source = a.source == "auto" ? "auto" : "manual"
        trip.status = "draft"
        trip.privateMode = a.privateMode
        if settings.isLocal {
            trip.driverName = LocalIdentity.actorName
        } else {
            trip.driverName = settings.displayName ?? settings.auth.userName
            trip.driverSub = UserDefaults.standard.string(forKey: "dataOwnerSub")
        }
        // Ohne GPS keine (falsche) 0-km-Distanz speichern
        trip.distanceGps = keep == .keepWithoutGPS ? nil : track.distanceKm
        trip.trackHash = track.hash

        // Tacho bleibt massgebend: Vorschlag ab letztem bekannten Stand, als Schätzung gekennzeichnet (U3);
        // Auto-Bestätigung greift dann nicht, der Abschluss verlangt den abgelesenen Stand. `lastKnownKm` zählt
        // auch unbestätigte Entwürfe – die Warteschlange speichert ältere Fahrten zuerst, die Kette stimmt.
        // Ohne (vollständiges) GPS: km-Beginn aus der km-Kette, km-Ende vorerst gleich – der Nutzer trägt den Tacho ein.
        if let store, store.vehicle(id: a.vehicleId) != nil {
            let km = store.lastKnownKm(for: a.vehicleId)
            trip.kmStart = km
            trip.kmEnd = km + Int(track.distanceKm.rounded())
            trip.kmEstimated = true
        }
        if keep != .keep {
            // Auch ohne lesbares Fahrzeug (gesperrtes Fahrzeugbuch) als Schätzung markieren: keine Auto-Bestätigung
            // durch eine Regel, der Abschluss verlangt den abgelesenen Stand
            trip.kmEstimated = true
        }

        if !a.privateMode {
            Self.applyLocalPlaces(&trip, start: track.start, end: track.end, places: places)
        }

        var reason: String?
        var notes: [String] = []
        if let store, store.isMonthClosed(vehicleId: a.vehicleId, month: LogbookRules.month(track.startAt)) {
            notes.append("Nachtrag nach Monatsabschluss")
            reason = Self.lateEntryReason
        }
        if let note = keep.note { notes.append(note) }
        if !notes.isEmpty { trip.note = notes.joined(separator: " · ") }

        // Lokale Stufen (Regel, Kalender, Muster); das LLM folgt mit der Anreicherung
        if let store, let s = await suggestion(for: trip, store: store, endPoint: track.end, allowLLM: false) {
            RuleEngine.apply(s, to: &trip)
        }

        if let store, store.canWrite {
            store.save(trip, reason: reason)
            // «Fahrt beenden» mit abgelesenem Kilometerstand: im selben Abschluss in genau diesem Entwurf speichern
            // (vor Mitteilung und Anreicherung, damit diese vom abgelesenen Stand ausgehen)
            var endKmApplied = false
            if let pending = pendingEndKm.removeValue(forKey: tripId) {
                let result = RunningTripEnd.apply(pending, tripId: tripId, store: store)
                endKmResults[tripId] = result
                endKmApplied = result.isApplied
                let detail = endKmApplied ? "als abgelesen gespeichert"
                    : "nicht übernommen – " + (result.message ?? "unbekannt")
                log.add("Kilometerstand Ende \(pending.km) eingegeben: " + detail)
            }
            store.flush()   // vor dem Ende der Hintergrundzeit sicher auf die Platte
            if store.isPersistenceBlocked {
                // Mandantendatei gesperrt (Gerät gesperrt) → Fahrt zusätzlich als ausstehend ablegen,
                // damit sie ein Beenden der App vor dem Entsperren übersteht
                tracks.addPending(endKmApplied ? (store.trip(id: trip.id) ?? trip) : trip, tenant: a.tenant)
            }
            tracks.save(track, tripId: trip.id, tenant: a.tenant, vehicleId: a.vehicleId,
                        confirmed: trip.status == "confirmed")
            let saved = store.trip(id: trip.id) ?? trip
            var text = "Entwurf gespeichert: Fahrt \(span)"
            if saved.kmEstimated, let from = saved.kmStart, let to = saved.kmEnd {
                text += ", km \(from)–\(to) geschätzt"
            }
            if let s = saved.suggestionSource { text += ", Vorschlag (\(s))" }
            if let note = keep.note { text += " (\(note))" }
            log.add(text)
            if a.source == "auto" {
                await TripNotifications.shared.notifyDetected(saved, tenant: a.tenant)
            }
            refreshReminders()
            // Ohne GPS gibt es nichts anzureichern (kein Track, kein Start/Ziel)
            if keep != .keepWithoutGPS, enrichmentAvailable(privateMode: a.privateMode) {
                enqueueEnrichment(EnrichJob(tripId: saved.id, tenant: a.tenant, startedAt: track.startAt,
                                            source: a.source, privateMode: a.privateMode, points: track.points,
                                            start: track.start, end: track.end, baseline: saved, catchUp: false))
            }
            return saved
        }
        if settings.auth.isLoggedIn && settings.allTenants.contains(where: { $0.slug == a.tenant }) {
            // Mandant gerade nicht geöffnet → beim nächsten Öffnen übernehmen (Anreicherung dann nachgeholt)
            tracks.addPending(trip, tenant: a.tenant)
            tracks.save(track, tripId: trip.id, tenant: a.tenant, vehicleId: a.vehicleId,
                        confirmed: trip.status == "confirmed")
            lastError = "Fahrt gespeichert – erscheint beim Öffnen von Mandant «\(a.tenant)»."
            log.add("Entwurf zurückgestellt: Fahrt \(span) erscheint beim Öffnen des Fahrzeugbuchs «\(a.tenant)»")
            return trip
        }
        lastError = "Fahrt konnte nicht gespeichert werden (nicht angemeldet oder keine Schreibberechtigung)."
        log.add("Fahrt \(span) nicht gespeichert: nicht angemeldet oder keine Schreibberechtigung")
        return nil
    }

    /// Start/Ziel aus der Ortsliste bzw. im Wohnort-Radius der Ort selbst (nie eine Adresse) – nur lokal.
    /// Setzt nur fehlende Bezeichnungen.
    private static func applyLocalPlaces(_ trip: inout Trip, start: TrackPoint?, end: TrackPoint?, places: [Place]) {
        let zones = GeoPrivacy.zones(places)
        let homes = places.filter { $0.isHome && $0.hasCoordinate }
        if trip.startLabel == nil, let s = start {
            if let p = PlaceLearner.match(lat: s.lat, lon: s.lon, places: places) {
                trip.startPlaceId = p.id
                trip.startLabel = p.name
            } else if GeoPrivacy.isProtected(s, zones: zones) {
                // Wohnort-Radius: nie eine Adresse, sondern der Ort selbst
                let home = PlaceLearner.match(lat: s.lat, lon: s.lon, places: homes, slack: GeoPrivacy.minHomeRadius)
                trip.startPlaceId = home?.id
                trip.startLabel = home?.name ?? GeoPrivacy.homeLabel
            }
        }
        if trip.endLabel == nil, let e = end {
            if let p = PlaceLearner.match(lat: e.lat, lon: e.lon, places: places) {
                trip.endPlaceId = p.id
                trip.endLabel = p.name
            } else if GeoPrivacy.isProtected(e, zones: zones) {
                let home = PlaceLearner.match(lat: e.lat, lon: e.lon, places: homes, slack: GeoPrivacy.minHomeRadius)
                trip.endPlaceId = home?.id
                trip.endLabel = home?.name ?? GeoPrivacy.homeLabel
            }
        }
    }

    // MARK: Anreicherung (Netz) – Aktualisierung desselben Entwurfs

    /// Gibt es etwas anzureichern? Server: Strassendistanz, Adressen, LLM; Lokalmodus nur mit Apple-Geocoding.
    private func enrichmentAvailable(privateMode: Bool) -> Bool {
        guard let settings else { return false }
        if privateMode && !privateMunicipalityEnabled { return false }
        return settings.isLocal ? settings.useAppleGeocoding : true
    }

    private func enqueueEnrichment(_ job: EnrichJob) {
        guard enrichQueue.enqueue(key: job.tripId, startedAt: job.startedAt) else { return }
        enrichJobs[job.tripId] = job
        runEnrichQueue()
    }

    private func runEnrichQueue() {
        guard enrichRunner == nil, !enrichQueue.isIdle else { return }
        beginBackgroundWork()
        enrichRunner = Task { [weak self] in
            await self?.drainEnrichQueue()
        }
    }

    /// Seriell, älteste Fahrt zuerst. Wird die App mitten in einem Netzaufruf suspendiert, wartet nur diese
    /// Warteschlange – Aufzeichnung und Abschluss neuer Fahrten laufen unabhängig weiter.
    private func drainEnrichQueue() async {
        while let key = enrichQueue.next() {
            if let job = enrichJobs.removeValue(forKey: key) {
                await enrich(job)
            }
            enrichQueue.finish(key)
        }
        enrichRunner = nil
        endBackgroundWorkIfIdle()
    }

    /// Entwürfe ohne Start/Ziel (Anreicherung im Hintergrund bzw. offline ausgefallen) erneut anreichern.
    private func catchUpEnrichment(_ store: TenantStore) {
        guard store.canWrite, !store.isPersistenceBlocked, enrichmentAvailable(privateMode: false) else { return }
        let now = Date()
        var count = 0
        for trip in allTrips(store) where TripEnrichment.needsCatchUp(trip, now: now) && !store.isForeign(trip) {
            guard count < TripEnrichment.catchUpLimit else { break }
            guard !enrichQueue.contains(trip.id), !finishQueue.contains(trip.id) else { continue }
            if let last = enrichAttempts[trip.id], now.timeIntervalSince(last) < TripEnrichment.retryAfter { continue }
            guard let meta = tracks.meta(tripId: trip.id), meta.tenant == store.tenant.slug,
                  meta.start != nil || meta.end != nil else { continue }
            enrichAttempts[trip.id] = now
            count += 1
            let points = tracks.track(tripId: trip.id)?.points ?? []
            enqueueEnrichment(EnrichJob(tripId: trip.id, tenant: store.tenant.slug,
                                        startedAt: trip.startDate ?? meta.startAt, source: trip.source,
                                        privateMode: false, points: points, start: meta.start, end: meta.end,
                                        baseline: trip, catchUp: true))
        }
        if count > 0 {
            DetectionLog.shared.add("Anreicherung wird nachgeholt: \(count) Entwurf/Entwürfe ohne Start/Ziel")
        }
    }

    /// Strassendistanz, Adressen (Wohnort-Radius und erste/letzte 200 m verlassen das Gerät nicht) und Vorschlag
    /// (inkl. LLM) ergänzen – nur solange der Entwurf seit `baseline` unverändert ist (nach allen Netzaufrufen
    /// erneut geprüft). Ergänzt nur Fehlendes; ein inzwischen anders gesetzter Vorschlag bleibt.
    private func enrich(_ job: EnrichJob) async {
        let log = DetectionLog.shared
        let what = job.catchUp ? "Anreicherung nachgeholt" : "Anreicherung"
        let span = job.baseline.startDate.map { Self.span($0, job.baseline.endDate ?? $0) } ?? job.baseline.startAt
        guard let settings, let store = await resolveStore(job.tenant), store.canWrite else { return }
        guard let before = store.trip(id: job.tripId), TripEnrichment.isUntouched(before, since: job.baseline) else {
            log.add("\(what) übersprungen: Fahrt \(span) inzwischen bearbeitet, bestätigt oder storniert")
            return
        }
        let places = store.placeList
        let zones = GeoPrivacy.zones(places)
        let hasHome = !store.needsHomePlace
        var work = before
        if !job.privateMode {
            // Inzwischen erfasster Ort/Wohnort zuerst (lokal)
            Self.applyLocalPlaces(&work, start: job.start, end: job.end, places: places)
        }
        var routeKm: Double?
        let geo = GeoClient(api: settings.api)
        if settings.isLocal {
            // Lokalmodus: keine Server-Geodienste; optional Apple-Geocoding (nur Strasse/Gemeinde)
            if settings.useAppleGeocoding {
                if job.privateMode {
                    if privateMunicipalityEnabled {
                        if work.startLabel == nil {
                            work.startLabel = await AppleGeocoder.reverse(job.start, roundingMeters: 1000)?.municipality
                        }
                        if work.endLabel == nil {
                            work.endLabel = await AppleGeocoder.reverse(job.end, roundingMeters: 1000)?.municipality
                        }
                    }
                } else {
                    let rounding: Double = hasHome ? 50 : 1000
                    if work.startLabel == nil, let r = await AppleGeocoder.reverse(job.start, roundingMeters: rounding) {
                        work.startLabel = Self.label(r, municipalityOnly: !hasHome)
                    }
                    if work.endLabel == nil, let r = await AppleGeocoder.reverse(job.end, roundingMeters: rounding) {
                        work.endLabel = Self.label(r, municipalityOnly: !hasHome)
                    }
                }
            }
        } else if job.privateMode {
            if privateMunicipalityEnabled {
                let startPoint = work.startLabel == nil ? job.start : nil
                let endPoint = work.endLabel == nil ? job.end : nil
                async let rs = geo.reverse(startPoint, roundingMeters: 1000)
                async let re = geo.reverse(endPoint, roundingMeters: 1000)
                let (revStart, revEnd) = await (rs, re)
                if let m = revStart?.municipality { work.startLabel = m }
                if let m = revEnd?.municipality { work.endLabel = m }
            }
        } else {
            // Wohnort-Radius und erste/letzte 200 m verlassen das Gerät nicht
            let points = before.distanceRoute == nil ? GeoPrivacy.trimmed(job.points, zones: zones) : []
            let startPoint = work.startLabel == nil ? job.start : nil
            let endPoint = work.endLabel == nil ? job.end : nil
            // Ohne erfassten Wohnort: nur Gemeinde (Start könnte zu Hause sein)
            let rounding: Double = hasHome ? 50 : 1000
            async let m = geo.match(points)
            async let rs = geo.reverse(startPoint, roundingMeters: rounding)
            async let re = geo.reverse(endPoint, roundingMeters: rounding)
            let (match, revStart, revEnd) = await (m, rs, re)
            if let match { routeKm = (match.distanceKm * 100).rounded() / 100 }
            if let r = revStart { work.startLabel = Self.label(r, municipalityOnly: !hasHome) }
            if let r = revEnd { work.endLabel = Self.label(r, municipalityOnly: !hasHome) }
        }

        var proposal: TripSuggestion?
        if !job.privateMode && TripEnrichment.maySuggest(before, since: job.baseline) {
            if work.distanceRoute == nil { work.distanceRoute = routeKm }
            proposal = await suggestion(for: work, store: store, endPoint: job.end, allowLLM: true)
        }

        // Nach allen Netzaufrufen erneut: hat der Nutzer die Fahrt inzwischen bearbeitet, nichts überschreiben
        guard var current = store.trip(id: job.tripId), TripEnrichment.isUntouched(current, since: job.baseline) else {
            log.add("\(what) verworfen: Fahrt \(span) wurde inzwischen bearbeitet, bestätigt oder storniert")
            return
        }
        var added: [String] = []
        if current.startLabel == nil, let label = work.startLabel {
            current.startLabel = label
            current.startPlaceId = work.startPlaceId
            added.append("Start")
        }
        if current.endLabel == nil, let label = work.endLabel {
            current.endLabel = label
            current.endPlaceId = work.endPlaceId
            added.append("Ziel")
        }
        if current.distanceRoute == nil, let km = routeKm {
            current.distanceRoute = km
            added.append("Strassendistanz")
        }
        let previousCategory = current.suggestionCategory
        if let proposal, TripEnrichment.maySuggest(current, since: job.baseline),
           proposal.category != current.suggestionCategory || proposal.purpose != current.suggestionPurpose
            || proposal.customerId != current.suggestionCustomerId || proposal.source != current.suggestionSource {
            RuleEngine.apply(proposal, to: &current)
            added.append("Vorschlag (\(proposal.source))")
        }
        guard !added.isEmpty else {
            if !job.catchUp {
                log.add("\(what): Fahrt \(span) – keine weiteren Angaben (offline oder Dienst nicht verfügbar); "
                        + "fehlende Orte werden beim nächsten Öffnen der App nachgeholt")
            }
            return
        }
        store.save(current, reason: store.requiresReason(for: current) ? Self.lateEntryReason : nil)
        store.flush()
        if store.isPersistenceBlocked { tracks.addPending(current, tenant: job.tenant) }
        log.add("\(what): Fahrt \(span) – " + added.joined(separator: ", ") + " ergänzt")
        if job.source == "auto", current.suggestionCategory != previousCategory, let saved = store.trip(id: job.tripId) {
            await TripNotifications.shared.updateDetected(saved, tenant: job.tenant)
        }
        refreshReminders()
    }

    /// App im Vordergrund: liegengebliebene Abschlüsse einreihen und – höchstens alle 15 min – Anreicherung und
    /// Vorschläge für Entwürfe nachholen.
    private func appBecameActive() {
        guard configured else { return }
        #if DEBUG
        if Demo.isActive { return }
        #endif
        finalizeParked()
        let now = Date()
        guard now.timeIntervalSince(lastActivationCatchUp) > 900, settings?.store?.canWrite == true else { return }
        lastActivationCatchUp = now
        Task { await self.applySuggestions() }
    }

    /// «2. Dez. 2026, 14:02–14:31» fürs Erkennungsprotokoll (nur Zeiten, keine Orte).
    private static func span(_ start: Date, _ end: Date) -> String {
        start.formatted(date: .abbreviated, time: .shortened) + "–" + end.formatted(date: .omitted, time: .shortened)
    }

    private static func label(_ r: GeoClient.ReverseResult, municipalityOnly: Bool = false) -> String? {
        let text = municipalityOnly ? r.municipality?.nilIfEmpty : (r.label?.nilIfEmpty ?? r.municipality?.nilIfEmpty)
        return text.map { String($0.prefix(200)) }
    }

    // MARK: Vorschläge

    private func suggestion(for trip: Trip, store: TenantStore, endPoint: TrackPoint?, allowLLM: Bool) async -> TripSuggestion? {
        guard let start = TripTime.parse(trip.startAt) else { return nil }
        if trip.privateMode {
            return TripSuggestion(category: "private", purpose: nil, customerId: nil, confidence: 0.9,
                                  reason: "Als Privatfahrt aufgezeichnet (Privatmodus)", source: "rule")
        }
        let places = store.placeList
        let endPlace = trip.endPlaceId.flatMap { id in places.first { $0.id == id } }
        let end = trip.endAt.flatMap { TripTime.parse($0) }
        let facts = TripFacts(tripId: trip.id, vehicleId: trip.vehicleId, start: start, end: end,
                              startPlaceId: trip.startPlaceId, endPlaceId: trip.endPlaceId,
                              startLabel: trip.startLabel, endLabel: trip.endLabel,
                              endPlaceName: endPlace?.name, endPlaceCustomerId: endPlace?.customerId,
                              endPlaceCategory: endPlace?.defaultCategory,
                              endLat: endPoint?.lat ?? endPlace?.lat, endLon: endPoint?.lon ?? endPlace?.lon,
                              privateMode: trip.privateMode, distanceKm: trip.distanceGps)

        // (1) Regeln
        var placeNames: [String: String] = [:]
        for p in places { placeNames[p.id] = p.name }
        if let s = RuleEngine.ruleSuggestion(rules: store.ruleList, facts: facts, placeNames: placeNames) {
            return s
        }
        // (2) Kalender (lokal)
        let customers = store.customerList.filter { !$0.deleted }.map { RuleEngine.CustomerName(id: $0.id, name: $0.name) }
        if CalendarMatcher.isAuthorized {
            let arrival = end ?? start
            let appointments = calendarMatcher.appointments(from: start.addingTimeInterval(-RuleEngine.calendarWindow),
                                                            to: arrival.addingTimeInterval(RuleEngine.calendarWindow))
            if let s = RuleEngine.calendarSuggestion(facts: facts, appointments: appointments, customers: customers) {
                return s
            }
        }
        // (3) Wiederholungsmuster
        let history = allTrips(store)
        if let s = RuleEngine.patternSuggestion(facts: facts, history: history) {
            return s
        }
        // (4) LLM auf dem eigenen Server – nur pseudonymisierte Merkmale, nie Koordinaten (nicht im Lokalmodus)
        guard allowLLM, let settings, !settings.isLocal, !store.isLocal else { return nil }
        let request = suggestRequest(trip: trip, facts: facts, endPlace: endPlace, places: places,
                                     customers: customers, history: history)
        guard var s = await GeoClient(api: settings.api).suggest(tenant: store.tenant.slug, request: request) else {
            return nil
        }
        if let c = s.customerId, !customers.contains(where: { $0.id == c }) { s.customerId = nil }
        return s
    }

    private func suggestRequest(trip: Trip, facts: TripFacts, endPlace: Place?, places: [Place],
                                customers: [RuleEngine.CustomerName], history: [Trip]) -> GeoClient.SuggestRequest {
        func cut(_ s: String?) -> String? { s?.nilIfEmpty.map { String($0.prefix(120)) } }
        let startPlace = trip.startPlaceId.flatMap { id in places.first { $0.id == id } }
        let features = GeoClient.SuggestRequest.Features(
            startAt: trip.startAt, endAt: trip.endAt,
            startLabel: cut(trip.startLabel), endLabel: cut(trip.endLabel),
            startPlaceName: cut(startPlace?.name), endPlaceName: cut(endPlace?.name),
            distanceKm: trip.distanceRoute ?? trip.distanceGps,
            weekday: TripTime.isoWeekday(facts.start), privateMode: false)
        // Nie Privatfahrten (Privatmodus oder Kategorie „privat“) als Kontext
        let recent = GeoClient.SuggestRequest.recentContext(history: history, excluding: trip.id)
        let customerRefs = customers.prefix(200).map {
            GeoClient.SuggestRequest.CustomerRef(id: String($0.id.prefix(64)), name: String($0.name.prefix(120)))
        }
        return GeoClient.SuggestRequest(trip: features, customers: Array(customerRefs), recent: Array(recent))
    }

    // MARK: Hilfen

    /// Geöffneter Mandant; bei Start im Hintergrund (Kurzbefehl/Automatik) ggf. erst laden.
    private func currentStore() async -> TenantStore? {
        guard let settings else { return nil }
        if let store = settings.store { return store }
        if settings.isConfigured && settings.auth.isLoggedIn {
            await settings.loadTenants()
        }
        return settings.store
    }

    /// Mandant `slug`: der geöffnete, sonst – ohne die Anzeige zu wechseln – im Hintergrund geöffnet (Fahrt eines
    /// geteilten Fahrzeugs im Fahrzeugbuch des Eigentümers, Mandantenwechsel während der Fahrt).
    private func resolveStore(_ slug: String) async -> TenantStore? {
        if let s = settings?.store, s.tenant.slug == slug { return s }
        if settings?.store == nil, let s = await currentStore(), s.tenant.slug == slug { return s }
        guard let s = settings?.backgroundStore(for: slug) else { return nil }
        adoptPendingTrips(into: s)
        return s
    }

    /// Früher zurückgestellte Fahrten dieses Mandanten übernehmen (Mandant war nicht geöffnet).
    private func adoptPendingTrips(into store: TenantStore) {
        guard store.canWrite, !store.isPersistenceBlocked else { return }
        for trip in tracks.takePending(tenant: store.tenant.slug) where store.trip(id: trip.id) == nil {
            store.save(trip, reason: store.requiresReason(for: trip) ? Self.lateEntryReason : nil)
        }
    }

    /// Fahrzeug für Automatik/Siri/CarPlay (Q3): Zuordnung der Auto-Erkennung, sonst ausdrücklich gewähltes
    /// Standardfahrzeug, sonst das einzige Fahrzeug – nie stillschweigend das alphabetisch erste.
    private func automationVehicle(_ store: TenantStore, preferredId: String? = nil) -> Vehicle? {
        let ids = store.vehicleList.map(\.id)
        guard let id = DefaultVehicleChoice.automation(preferredId: preferredId, storedId: store.explicitDefaultVehicleId,
                                                       activeIds: ids) else { return nil }
        return store.vehicle(id: id)
    }

    private func allTrips(_ store: TenantStore) -> [Trip] {
        store.vehicleList.flatMap { store.trips(for: $0.id) }.filter { !$0.deleted }
    }

    /// Aufräumen (Aufbewahrungsfristen), ausstehende Fahrten übernehmen, Regionen aktualisieren.
    private func housekeeping(force: Bool) {
        guard let store = settings?.store else { return }
        let now = Date()
        if !force, let last = lastHousekeeping, last.slug == store.tenant.slug, now.timeIntervalSince(last.at) < 3600 {
            return
        }
        lastHousekeeping = (store.tenant.slug, now)
        if store.canWrite {
            for trip in tracks.takePending(tenant: store.tenant.slug) where store.trip(id: trip.id) == nil {
                store.save(trip, reason: store.requiresReason(for: trip) ? Self.lateEntryReason : nil)
            }
        }
        tracks.purge(store: store, now: now)
        detector.updatePlaces(monitoredPlaces())
    }

    private func beginBackgroundWork() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Fahrt abschliessen") {
            Task { @MainActor in TripCoordinator.shared.endBackgroundWork() }
        }
    }

    private func endBackgroundWork() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Hintergrundzeit erst freigeben, wenn weder ein Abschluss noch eine Anreicherung läuft.
    private func endBackgroundWorkIfIdle() {
        guard finishRunner == nil, enrichRunner == nil else { return }
        endBackgroundWork()
    }
}
