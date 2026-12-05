import Foundation

/// Laufende Fahrt mit dem abgelesenen Kilometerstand beenden (Wunsch nach TestFlight 0.3.3; Logik ohne UI, in den
/// Unit-Tests `RunningTripEndTests` geprüft).
///
/// Ablauf: Die Seite der laufenden Fahrt in «Fahrten bestätigen» zeigt Start-km und Live-Distanz; der Nutzer trägt
/// beim Anhalten den Tachostand ein und tippt «Fahrt beenden». `TripCoordinator.finishRunningTrip` stoppt die
/// Aufzeichnung, wartet auf den Entwurf (deterministische Fahrt-ID `TripIdentity`) und speichert den Stand dort als
/// **abgelesen** (`kmEstimated = false`; km-Beginn wie beim Bestätigen über `KmChain.confirmValues`: rückwärts aus
/// der Eingabe, an den Stand davor angeglichen bzw. bei Konflikt aus der Vorwärtskette). Die Rückwärtskette für
/// frühere offene Fahrten nutzt den km-Beginn dieser Fahrt danach als Anker.
///
/// Rennen: Endet die Fahrt gleichzeitig automatisch (Stopp-Erkennung, Trennen), wartet der Aufruf auf genau diesen
/// Abschluss bzw. ergänzt den bereits gespeicherten Entwurf – nie eine zweite Fahrt, nie ein anderer Entwurf.
/// Das Anwenden ist idempotent (derselbe Stand ein zweites Mal ändert nichts).
enum RunningTripEnd {
    /// Eingegebener Kilometerstand Ende einer laufenden Fahrt (angewendet, sobald ihr Entwurf gespeichert ist).
    struct Pending: Equatable {
        var km: Int
        /// km-Beginn, den die Ansicht gezeigt hat – nur, falls der Entwurf keinen hat (Fahrzeugbuch beim Speichern
        /// gesperrt, Fahrzeug nicht lesbar)
        var fallbackStartKm: Int?
    }

    /// Abschluss einer Aufzeichnung (für die Seite der laufenden Fahrt nach dem Ende).
    enum FinishState: Equatable {
        /// Entwurf wird gespeichert
        case finishing
        /// Entwurf gespeichert
        case saved
        /// Fehlalarm der Automatik (zu kurz), nichts gespeichert
        case discarded
        /// nicht gespeichert (z. B. nicht angemeldet, keine Schreibberechtigung)
        case failed
    }

    // MARK: Kilometerstand Beginn, Vorschlag Ende

    /// Kilometerstand Beginn der laufenden Fahrt: wie der Abschluss der letzte bekannte Stand (`lastKnownKm`).
    struct StartKm: Equatable {
        var km: Int
        /// stammt aus einer Fahrt mit geschätzten km (sonst abgelesen: Fahrt, km-Stand, Tankvorgang, Anfangsstand)
        var estimated: Bool
    }

    /// - Parameters:
    ///   - lastKnown: `TenantStore.lastKnownKm` (0 = unbekannt)
    ///   - newestTrip: neueste Fahrt des Fahrzeugs (ohne die laufende)
    static func startKm(lastKnown: Int, newestTrip: Trip?) -> StartKm? {
        guard lastKnown > 0 else { return nil }
        guard let t = newestTrip, t.kmEstimated, (t.kmEnd ?? t.kmStart) == lastKnown else {
            return StartKm(km: lastKnown, estimated: false)
        }
        return StartKm(km: lastKnown, estimated: true)
    }

    /// Vorschlag (Schätzung) für den Kilometerstand Ende: Beginn + Live-Distanz (gerundet).
    static func suggestedEndKm(start: Int?, liveKm: Double) -> Int? {
        guard let start, start > 0 else { return nil }
        return start + Int(max(liveKm, 0).rounded())
    }

    // MARK: Prüfung der Eingabe

    /// Ab dieser GPS-Distanz wird die Eingabe mit ihr verglichen
    static let gpsCompareMinKm = 0.5
    /// Ohne brauchbare GPS-Distanz: Hinweis ab so vielen km seit Beginn (Tippfehler)
    static let noGpsWarnKm = 1000

    struct Check: Equatable {
        /// Eingabe nicht übernehmbar («Fahrt beenden» gesperrt)
        var error: String? = nil
        /// Hinweis (Plausibilität gegenüber GPS) – übernehmbar
        var warning: String? = nil

        var isValid: Bool { error == nil }
    }

    /// Eingabe «Kilometerstand Ende» prüfen: nie kleiner als der Beginn; Abweichung zur GPS-Distanz nur als Hinweis.
    static func check(endKm: Int, startKm: Int?, gpsKm: Double) -> Check {
        guard let start = startKm, start > 0 else { return Check() }
        if endKm < start {
            return Check(error: "Kleiner als der Kilometerstand Beginn (\(Fmt.km(start))). Bitte den Tacho prüfen.")
        }
        let driven = endKm - start
        if gpsKm >= gpsCompareMinKm {
            if Double(driven) > max(gpsKm * 1.5, gpsKm + 10) {
                return Check(warning: "\(Fmt.km(driven)) seit Beginn, GPS misst ca. \(Fmt.kmD(gpsKm)) – Tippfehler?")
            }
            if Double(driven) < gpsKm * 0.7 - 2 {
                return Check(warning: "Nur \(Fmt.km(driven)) seit Beginn, GPS misst bereits ca. \(Fmt.kmD(gpsKm)) – "
                             + "Kilometerstand Beginn oder Tacho prüfen.")
            }
        } else if driven > noGpsWarnKm {
            return Check(warning: "Mehr als \(Fmt.km(noGpsWarnKm)) seit Beginn – Tippfehler?")
        }
        return Check()
    }

    // MARK: Anwenden auf den Entwurf

    enum Values: Equatable {
        case set(kmStart: Int?, kmEnd: Int)
        /// Eingabe kleiner als der km-Beginn der Fahrt
        case belowStart(Int)
    }

    /// km-Stände des Entwurfs mit dem abgelesenen Stand Ende – wie «OK» im Review mit Eingabe
    /// (`KmChain.confirmValues`, ohne Konflikt-Übernahme).
    static func values(endKm: Int, trip: Trip, enteredProposal: KmChain.Proposal?, fallbackStartKm: Int?) -> Values {
        let v = KmChain.confirmValues(kmStart: trip.kmStart, kmEnd: trip.kmEnd, entered: endKm, proposal: nil,
                                      enteredProposal: enteredProposal, acceptConflict: false)
        var start = v.kmStart
        if start == nil, let fallback = fallbackStartKm, fallback > 0, fallback <= endKm { start = fallback }
        if let s = start, s > endKm { return .belowStart(s) }
        return .set(kmStart: start, kmEnd: endKm)
    }

    enum Applied: Equatable {
        case applied(kmStart: Int?, kmEnd: Int)
        case belowStart(Int)
        /// Die Fahrt hat bereits einen anderen abgelesenen Stand
        case alreadyRead(Int?)
        /// bestätigt, gesperrt, storniert, fremd oder ohne Schreibrecht
        case notEditable
        case missing

        var isApplied: Bool {
            if case .applied = self { return true }
            return false
        }

        /// Grund, warum der Stand nicht übernommen wurde (Hinweis auf der Karte)
        var message: String? {
            switch self {
            case .applied: return nil
            case .belowStart(let s):
                return "Der eingegebene Stand ist kleiner als der Kilometerstand Beginn dieser Fahrt (\(Fmt.km(s))). "
                    + "Bitte prüfen und unten eintragen."
            case .alreadyRead(let km):
                return "Die Fahrt hat bereits einen abgelesenen Kilometerstand Ende"
                    + (km.map { " (\(Fmt.km($0)))" } ?? "") + " – nicht überschrieben."
            case .notEditable:
                return "Die Fahrt kann nicht mehr geändert werden (bestätigt, gesperrt oder ohne Schreibrecht)."
            case .missing:
                return "Die Fahrt wurde nicht gefunden."
            }
        }
    }

    /// Begründung, falls die Fahrt in einem abgeschlossenen Monat liegt (Server verlangt ≥ 10 Zeichen)
    static let lateReason = "Kilometerstand bei Fahrtende abgelesen (Nachtrag nach Monatsabschluss)"

    /// Abgelesenen Stand Ende in genau diesem Entwurf speichern (Fahrt-ID). Nur offene, eigene Fahrten mit noch
    /// geschätzten km; derselbe Stand ein zweites Mal gilt als übernommen (idempotent, kein weiterer Sync-Op).
    @MainActor
    static func apply(_ pending: Pending, tripId: String, store: TenantStore) -> Applied {
        guard let current = store.trip(id: tripId), !current.deleted else { return .missing }
        guard !current.isLocked, current.needsReview, store.canEdit(current) else { return .notEditable }
        // Bereits abgelesen (nicht geschätzt, km-Ende gesetzt): nie überschreiben
        if !current.kmEstimated, let end = current.kmEnd {
            return end == pending.km ? .applied(kmStart: current.kmStart, kmEnd: end) : .alreadyRead(end)
        }
        let proposal = store.kmBackwardProposals(for: current.vehicleId,
                                                 enteredEnd: (tripId: tripId, km: pending.km))[tripId]
        switch values(endKm: pending.km, trip: current, enteredProposal: proposal,
                      fallbackStartKm: pending.fallbackStartKm) {
        case .belowStart(let start):
            return .belowStart(start)
        case .set(let start, let end):
            var t = current
            t.kmStart = start
            t.kmEnd = end
            t.kmEstimated = false
            store.save(t, reason: store.requiresReason(for: t) ? lateReason : nil)
            guard let saved = store.trip(id: tripId), !saved.kmEstimated, saved.kmEnd == end else { return .notEditable }
            return .applied(kmStart: saved.kmStart, kmEnd: end)
        }
    }

    // MARK: Rennen «Fahrt beenden» gegen automatisches Ende

    enum Route: Equatable {
        /// Fahrt läuft noch: jetzt stoppen (Eingabe vorher registrieren)
        case stop
        /// Fahrt endete eben (automatisch): auf ihren Abschluss warten
        case awaitDraft
        /// Entwurf gespeichert: direkt ergänzen
        case saved
        /// zu kurz, verworfen
        case discarded
        /// kein Abschluss bekannt (z. B. nach Neustart): im Fahrzeugbuch nachsehen
        case unknown
    }

    static func route(tripId: String, recordingTripId: String?, finishing: Bool, outcome: FinishState?) -> Route {
        if recordingTripId == tripId { return .stop }
        if finishing { return .awaitDraft }
        switch outcome {
        case .saved?: return .saved
        case .discarded?: return .discarded
        case .finishing?: return .awaitDraft
        case .failed?, nil: return .unknown
        }
    }

    /// Nach einem automatischen Ende während der Eingabe: was mit der Eingabe geschieht.
    enum AutoEnd: Equatable {
        /// gültig und plausibel → als abgelesen speichern
        case apply(Int)
        /// unvollständig/unplausibel → ins Feld der Karte übernehmen (nicht gespeichert, Nutzer prüft)
        case prefill(String)
        /// keine Eingabe
        case nothing
    }

    /// - Parameters:
    ///   - startKm: km-Beginn des entstandenen Entwurfs
    ///   - gpsKm: GPS-Distanz des Entwurfs
    static func afterAutoStop(input: String, startKm: Int?, gpsKm: Double?) -> AutoEnd {
        guard !input.trimmed.isEmpty, let km = input.asInt else { return .nothing }
        guard let start = startKm, start > 0 else { return .prefill(input) }
        let c = check(endKm: km, startKm: start, gpsKm: gpsKm ?? 0)
        return c.isValid && c.warning == nil ? .apply(km) : .prefill(input)
    }

    /// Ergebnis von `TripCoordinator.finishRunningTrip` für die Anzeige.
    enum Outcome: Equatable {
        /// beendet, Stand als abgelesen gespeichert
        case applied(tripId: String, kmEnd: Int)
        /// beendet ohne Eingabe (km bleiben geschätzt)
        case ended(tripId: String)
        /// beendet, Stand nicht übernommen (Grund); die Eingabe bleibt im Feld der Karte
        case notApplied(tripId: String, reason: String)
        /// zu kurz, nichts gespeichert
        case discarded
        /// gespeichert, aber (noch) nicht in diesem Fahrzeugbuch bzw. nicht gespeichert (Text)
        case failed(String)
    }

    static func outcome(_ a: Applied, tripId: String) -> Outcome {
        if case .applied(_, let km) = a { return .applied(tripId: tripId, kmEnd: km) }
        return .notApplied(tripId: tripId, reason: a.message ?? "Der Kilometerstand wurde nicht übernommen.")
    }
}

extension ReviewPager {
    /// Seiten im Review: offene Fahrten (Warteschlange), danach laufende bzw. eben beendete Fahrten an ihrer
    /// chronologischen Stelle (zuletzt), ohne Doppel; `visible` entscheidet je laufender/beendeter Fahrt.
    static func pages(open: [String], live: [String], visible: (String) -> Bool) -> [String] {
        var result = open
        for id in live where !result.contains(id) && visible(id) {
            result.append(id)
        }
        return result
    }
}
