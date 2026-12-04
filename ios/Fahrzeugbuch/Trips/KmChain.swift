import Foundation

/// Kilometerkette rückwärts (TestFlight 0.3.2, reine Logik ohne Store/UI, in den Unit-Tests geprüft).
///
/// Vorwärts schätzt die App beim Speichern eines Entwurfs: km-Beginn = letzter bekannter Stand (`lastKnownKm`),
/// km-Ende = km-Beginn + GPS-Distanz (`kmEstimated`). Diese Schätzung summiert die GPS-Fehler über alle offenen
/// Fahrten. Ist **nach** offenen Fahrten ein **abgelesener** Stand bekannt (km-Beginn einer späteren, nicht
/// geschätzten Fahrt, ein km-Stand oder ein Tankvorgang), ist er der bessere Anker – rückwärts:
///
///     km-Ende(Fahrt n)   = km-Beginn(Fahrt n+1)  bzw. der abgelesene Stand danach
///     km-Beginn(Fahrt n) = km-Ende(Fahrt n) − gefahrene km (Strassendistanz, sonst GPS, gerundet)
///
/// Regeln:
/// - Vorschläge nur für `editable` Fahrten (offen, geschätzt, eigene Fahrt, Monat nicht abgeschlossen, nicht
///   gesperrt, Schreibrecht). Abgelesene, bestätigte, gesperrte und fremde Fahrten werden nie verändert; sie sind
///   Anker (wenn abgelesen) oder unterbrechen die Kette (wenn geschätzt) – ausser eine bestätigte Schätzung passt
///   genau zur Kette (km-Ende = Kettenwert, z. B. eben mit dem Vorschlag bestätigt): dann läuft die Kette über ihren
///   km-Beginn weiter.
/// - Ohne Distanz (Fahrt ohne GPS) erhält die Fahrt nur das km-Ende; km-Beginn bleibt aus der Vorwärtskette, die
///   Kette endet dort.
/// - Am Anfang der Rückwärtskette wird mit dem Stand davor verglichen (Ende der Vorfahrt bzw. km-Stand): innerhalb
///   der Toleranz wird angeglichen (lückenlos, die früheste Fahrt nimmt die Differenz auf); darüber ist es ein
///   Konflikt (`conflictKm`) – Hinweis/Lücke statt stilles Überschreiben.
/// - Abgelesene Stände ohne Uhrzeit (km-Stand, Tankvorgang: nur der Tag) zählen nur, wenn ihr ganzer Tag
///   zwischen zwei Fahrten liegt (sonst ist die Reihenfolge unbekannt).
enum KmChain {
    /// Toleranz zwischen Rückwärts- und Vorwärtskette: mindestens 3 km, sonst 5 % der rückwärts gerechneten km
    static let minTolerance = 3
    static let relativeTolerance = 0.05

    static func tolerance(spanKm: Int) -> Int {
        max(minTolerance, Int((Double(max(spanKm, 0)) * relativeTolerance).rounded()))
    }

    /// Fahrt der Kette (nicht storniert).
    struct Leg: Equatable {
        var id: String
        var start: Date
        var end: Date
        var kmStart: Int?
        var kmEnd: Int?
        /// km-Stände geschätzt (nicht abgelesen)
        var estimated: Bool
        /// darf einen Vorschlag erhalten (offen, geschätzt, eigene Fahrt, Monat offen, Schreibrecht)
        var editable: Bool
        /// gefahrene km (Strassendistanz, sonst GPS); `nil` = unbekannt (ohne GPS)
        var distanceKm: Double?
    }

    /// Abgelesener Stand ausserhalb einer Fahrt, irgendwann in `from…to` (Tag eines km-Stands/Tankvorgangs bzw.
    /// genau das Ende einer Fahrt bei einer Eingabe in der Bestätigung).
    struct Reading: Equatable {
        enum Kind: Equatable {
            case odometer, fuel, entered
        }

        var from: Date
        var to: Date
        var km: Int
        var kind: Kind
    }

    /// Herkunft eines Vorschlags (Hinweis «rückwärts aus abgelesenem Stand vom …»).
    struct Anchor: Equatable {
        enum Kind: Equatable {
            /// km-Beginn einer späteren, nicht geschätzten Fahrt
            case trip(id: String)
            case odometer
            case fuel
            /// in der Bestätigung eingegebener Stand
            case entered
        }

        var kind: Kind
        var date: Date
        var km: Int
        /// Uhrzeit bekannt (Fahrt, Eingabe); km-Stand/Tankvorgang nur mit Tag
        var hasTime: Bool {
            switch kind {
            case .trip, .entered: return true
            case .odometer, .fuel: return false
            }
        }
    }

    struct Proposal: Equatable {
        var tripId: String
        var kmStart: Int
        var kmEnd: Int
        var anchor: Anchor
        /// km-Beginn minus Stand davor, wenn ausserhalb der Toleranz (> 0 Lücke, < 0 Überschneidung); sonst `nil`
        var conflictKm: Int?
        /// Stand davor (Ende der Vorfahrt bzw. km-Stand), mit dem verglichen wurde
        var previousKm: Int?
        /// km-Beginn aus der Vorwärtskette (Fahrt ohne Distanz) bzw. an den Stand davor angeglichen
        var startFromForward = false

        var hasConflict: Bool { conflictKm != nil }

        /// Unterscheidet sich vom gespeicherten Wert?
        func differs(kmStart current: Int?, kmEnd currentEnd: Int?) -> Bool {
            current != kmStart || currentEnd != kmEnd
        }
    }

    /// Rückwärtsvorschläge je Fahrt-ID. `legs` in beliebiger Reihenfolge (sortiert wird nach Start, dann ID).
    static func backward(legs input: [Leg], readings rawReadings: [Reading]) -> [String: Proposal] {
        let legs = input.sorted { a, b in a.start != b.start ? a.start < b.start : a.id < b.id }
        guard legs.contains(where: \.editable) else { return [:] }
        let readings = rawReadings.sorted { a, b in a.from != b.from ? a.from < b.from : a.km < b.km }
        var result: [String: Proposal] = [:]
        /// Vorschlag der Fahrt rechts der aktuellen Lücke, dessen km-Beginn rückwärts gerechnet wurde
        var pending: Proposal?
        /// Kettenwert am Beginn der Fahrt rechts der aktuellen Lücke (Anker für das km-Ende der linken)
        var startAnchor: Anchor?
        /// rückwärts gerechnete km seit dem Anker (Toleranz)
        var span = 0
        /// Stände ab Index `upper` gehören zu späteren Lücken (schon betrachtet)
        var upper = readings.count

        // Lücken von rechts nach links: zwischen legs[i] (links, i = -1: vor der ersten Fahrt) und legs[i+1]
        for i in stride(from: legs.count - 1, through: -1, by: -1) {
            let leftLeg: Leg? = i >= 0 ? legs[i] : nil
            let gapStart = leftLeg?.end ?? Date.distantPast
            let gapEnd = i + 1 < legs.count ? legs[i + 1].start : Date.distantFuture
            var lower = upper
            while lower > 0 && readings[lower - 1].from >= gapStart { lower -= 1 }
            let inGap = readings[lower..<upper].filter { $0.to <= gapEnd }
            upper = lower

            // 1. Rückwärtskette der rechten Fahrt mit dem Stand davor vergleichen
            let previous: Int? = inGap.last?.km ?? ((leftLeg.map { !$0.editable } ?? false) ? leftLeg?.kmEnd : nil)
            if var p = pending, let previous {
                let diff = p.kmStart - previous
                if diff != 0 {
                    if abs(diff) <= tolerance(spanKm: span) && previous <= p.kmEnd {
                        p.kmStart = previous
                        p.startFromForward = true
                        startAnchor?.km = previous
                    } else {
                        p.conflictKm = diff
                    }
                }
                p.previousKm = previous
                result[p.tripId] = p
            }
            pending = nil

            // 2. Anker für das km-Ende der linken Fahrt: abgelesener Stand in der Lücke, sonst Kettenwert rechts
            guard let left = leftLeg else { break }
            var found = startAnchor
            if let first = inGap.first {
                found = Anchor(kind: readingKind(first.kind), date: first.from, km: first.km)
                span = 0
            }
            startAnchor = nil

            // 3a. Nicht veränderbare Fahrt: nie ein Vorschlag
            guard left.editable else {
                if !left.estimated {
                    // abgelesen → km-Beginn ist Anker für die Fahrten davor
                    if let s = left.kmStart {
                        startAnchor = Anchor(kind: .trip(id: left.id), date: left.start, km: s)
                    }
                    span = 0
                } else if let chained = found, let e = left.kmEnd, e == chained.km, let s = left.kmStart, s <= e {
                    // bestätigte Schätzung, die genau zur Kette passt (z. B. eben mit dem Vorschlag bestätigt):
                    // Kette läuft über ihren km-Beginn weiter
                    startAnchor = Anchor(kind: chained.kind, date: chained.date, km: s)
                    span += e - s
                } else {
                    span = 0   // geschätzt und unpassend → Kette unterbrochen
                }
                continue
            }

            // 3b. Vorschlag für die offene, geschätzte Fahrt
            guard let anchor = found else {
                span = 0
                continue
            }
            let end = anchor.km
            if let d = left.distanceKm, d >= 0 {
                let km = Int(d.rounded())
                let start = end - km
                guard start >= 0 else {
                    span = 0
                    continue
                }
                let p = Proposal(tripId: left.id, kmStart: start, kmEnd: end, anchor: anchor)
                result[left.id] = p
                pending = p
                // Herkunft bleibt der ursprüngliche Anker (Art, Datum), km = Kettenwert
                startAnchor = Anchor(kind: anchor.kind, date: anchor.date, km: start)
                span += km
            } else {
                // Ohne Distanz: km-Ende aus dem Anker, km-Beginn aus der Vorwärtskette; die Kette endet hier
                span = 0
                guard let s = left.kmStart, s <= end else { continue }
                result[left.id] = Proposal(tripId: left.id, kmStart: s, kmEnd: end, anchor: anchor,
                                           startFromForward: true)
            }
        }
        return result
    }

    private static func readingKind(_ k: Reading.Kind) -> Anchor.Kind {
        switch k {
        case .odometer: return .odometer
        case .fuel: return .fuel
        case .entered: return .entered
        }
    }

    // MARK: Bestätigen (Review)

    /// km-Stände beim Bestätigen einer Fahrt mit geschätzten km.
    /// - Parameters:
    ///   - entered: abgelesener Stand Ende (Eingabe) oder `nil`
    ///   - proposal: Rückwärtsvorschlag ohne Eingabe
    ///   - enteredProposal: Rückwärtsvorschlag mit der Eingabe als Anker (km-Beginn = Eingabe − Distanz bzw.
    ///     an den Stand davor angeglichen)
    ///   - acceptConflict: Nutzer übernimmt die Rückwärtskette trotz Konflikt ausdrücklich
    /// - Returns: zu speichernde Werte; ohne Eingabe bleibt die Fahrt «geschätzt».
    static func confirmValues(kmStart: Int?, kmEnd: Int?, entered: Int?, proposal: Proposal?,
                              enteredProposal: Proposal?, acceptConflict: Bool)
        -> (kmStart: Int?, kmEnd: Int?, estimated: Bool) {
        if let entered {
            if let p = enteredProposal, p.kmEnd == entered, !p.hasConflict || acceptConflict, p.kmStart <= entered {
                return (p.kmStart, entered, false)
            }
            return (kmStart, entered, false)
        }
        if let p = proposal, !p.hasConflict || acceptConflict, p.kmStart <= p.kmEnd {
            return (p.kmStart, p.kmEnd, true)
        }
        return (kmStart, kmEnd, true)
    }
}

/// Texte zur Rückwärtskette (Review, Formular).
enum KmChainText {
    /// «1’004 km → 1’014 km»
    static func range(_ p: KmChain.Proposal) -> String {
        Fmt.km(p.kmStart) + " → " + Fmt.km(p.kmEnd)
    }

    /// Herkunft, z. B. «rückwärts aus abgelesenem Stand vom 4. Dez. 2026, 17:20»
    static func source(_ a: KmChain.Anchor) -> String {
        switch a.kind {
        case .trip: return "rückwärts aus abgelesenem Stand vom \(Fmt.dateTime(a.date))"
        case .odometer: return "rückwärts aus abgelesenem Stand vom \(Fmt.day(a.date)) (km-Stand)"
        case .fuel: return "rückwärts aus abgelesenem Stand vom \(Fmt.day(a.date)) (Tankvorgang)"
        case .entered: return "rückwärts aus dem eingegebenen Stand"
        }
    }

    /// Konflikt mit der Kette davor – Hinweis statt stilles Überschreiben.
    static func conflict(_ p: KmChain.Proposal) -> String? {
        guard let diff = p.conflictKm, let previous = p.previousKm else { return nil }
        if diff > 0 {
            return "Passt nicht zur Kette davor (Stand \(Fmt.km(previous))): \(Fmt.km(diff)) Lücke – nicht erfasste "
                + "Fahrt oder GPS-Distanz zu kurz. Bitte Tacho prüfen."
        }
        return "Passt nicht zur Kette davor (Stand bereits \(Fmt.km(previous))): Überschneidung von "
            + "\(Fmt.km(-diff)) – GPS-Distanz zu lang? Bitte Tacho prüfen."
    }
}
