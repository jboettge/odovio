import CoreLocation
import Foundation
import UIKit

/// Bereitschaft der Automatik: hält die App nach einem Weck-Ereignis kurz wach (höchstens ~3 min), damit sie
/// die Verbindung zum Auto mehrmals neu prüfen kann – iOS suspendiert die App sonst nach wenigen Sekunden, und
/// eine später verbundene Freisprechanlage bliebe unbemerkt.
///
/// - Wach halten wie die Aufzeichnung (`TripRecorder`): `CLBackgroundActivitySession` und ein
///   `CLLocationUpdate.liveUpdates`-Strom; dazu eine kurze `beginBackgroundTask`-Frist als Brücke. Ausserhalb
///   des Vordergrunds (der Normalfall) zusätzlich klassische Updates (`ClassicLocationSource`, grobe Genauigkeit):
///   `liveUpdates` lieferten bei Start im Hintergrund in TestFlight 0.3.1 nichts – die App wurde dann trotz
///   Bereitschaft suspendiert. Die Standorte werden nicht ausgewertet, nicht gespeichert und nicht protokolliert.
/// - Akku: nur wenn iOS «im Auto» meldet (bzw. nach Kurzbefehl «Auto verbunden»), endet beim ersten Ergebnis,
///   spätestens nach `maxDuration`. Nach einer erfolglosen Bereitschaft pausiert sie (`cooldown`), damit
///   Zug-/Busfahrten das GPS nicht dauernd einschalten.
@MainActor
final class BackgroundStandby {
    static let shared = BackgroundStandby()

    /// Höchstdauer einer Bereitschaft
    static let maxDuration: TimeInterval = 180
    /// Abstand der Prüfungen
    static let interval: TimeInterval = 10
    /// Nach einer erfolglosen Bereitschaft so lange keine neue (ausser ausdrücklich, z. B. Kurzbefehl)
    static let cooldown: TimeInterval = 900

    private(set) var isActive = false
    private var session: CLBackgroundActivitySession?
    private var updatesTask: Task<Void, Never>?
    /// Klassische Updates (nur ausserhalb des Vordergrunds) – halten die App wach
    private let classic = ClassicLocationSource()
    private var updatesLogged = false
    private var loopTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var startedAt: Date?
    private var pausedUntil = Date.distantPast

    private init() {}

    /// Bereitschaft starten. `check` läuft alle `interval` Sekunden: `nil` = weiter warten, sonst fertig
    /// (Text fürs Protokoll). Rückgabe: gestartet?
    @discardableResult
    func start(reason: String, ignoreCooldown: Bool = false, check: @escaping @MainActor @Sendable () async -> String?) -> Bool {
        guard !isActive else { return false }
        let now = Date()
        if !ignoreCooldown && now < pausedUntil {
            DetectionLog.shared.add("Bereitschaft pausiert bis "
                                    + pausedUntil.formatted(date: .omitted, time: .shortened)
                                    + " (vorherige ohne Verbindung): \(reason)")
            return false
        }
        isActive = true
        startedAt = now
        DetectionLog.shared.add("Bereitschaft gestartet (höchstens \(Int(Self.maxDuration / 60)) min): \(reason)")
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Verbindung zum Auto prüfen") {
            Task { @MainActor in BackgroundStandby.shared.endBackgroundTask() }
        }
        updatesLogged = false
        if UIApplication.shared.applicationState != .active {
            classic.onLocations = { locations in
                guard !locations.isEmpty else { return }
                BackgroundStandby.shared.noteUpdates(source: "klassisch")
            }
            classic.start(accuracy: kCLLocationAccuracyHundredMeters, distanceFilter: kCLDistanceFilterNone)
        }
        session = CLBackgroundActivitySession()
        updatesTask = Task {
            do {
                for try await update in CLLocationUpdate.liveUpdates(.automotiveNavigation) {
                    if Task.isCancelled { break }
                    if update.location != nil { BackgroundStandby.shared.noteUpdates(source: "liveUpdates") }
                }
            } catch {
                DetectionLog.shared.add("Bereitschaft: keine Standort-Updates (\(error.localizedDescription))")
            }
        }
        loopTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(BackgroundStandby.interval * 1_000_000_000))
                guard !Task.isCancelled, BackgroundStandby.shared.isActive else { return }
                if let done = await check() {
                    BackgroundStandby.shared.finish(done, success: true)
                    return
                }
                if Date().timeIntervalSince(now) >= BackgroundStandby.maxDuration {
                    BackgroundStandby.shared.finish("keine Verbindung zum Auto innert \(Int(BackgroundStandby.maxDuration / 60)) min",
                                                    success: false)
                    return
                }
            }
        }
        return true
    }

    /// Bereitschaft abbrechen (z. B. Fahrt gestartet, Kurzbefehl «Auto getrennt»).
    func stop(reason: String?) {
        guard isActive else { return }
        if let reason { DetectionLog.shared.add("Bereitschaft beendet: \(reason)") }
        tearDown()
    }

    private func finish(_ text: String, success: Bool) {
        guard isActive else { return }
        let seconds = startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        DetectionLog.shared.add("Bereitschaft beendet nach \(seconds) s: \(text)")
        if !success { pausedUntil = Date().addingTimeInterval(Self.cooldown) }
        tearDown()
    }

    private func tearDown() {
        isActive = false
        startedAt = nil
        loopTask?.cancel()
        loopTask = nil
        updatesTask?.cancel()
        updatesTask = nil
        session?.invalidate()
        session = nil
        classic.stop()
        endBackgroundTask()
    }

    /// Erstes Standort-Update der Bereitschaft einmal protokollieren (zeigt, dass die App wach bleibt).
    private func noteUpdates(source: String) {
        guard isActive, !updatesLogged else { return }
        updatesLogged = true
        DetectionLog.shared.add("Bereitschaft: Standort-Updates laufen (App bleibt wach, \(source))")
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
