import CryptoKit
import Foundation

/// Deterministische Fahrt-ID: Mandant + Fahrzeug + Startzeit der Aufzeichnung (auf ms) → UUID-Format
/// (SHA-256, Version-/Varianten-Bits wie UUIDv5, klein geschrieben wie `Trip.init`).
///
/// Wird dieselbe Aufzeichnung ein zweites Mal abgeschlossen (Neustart zwischen Speichern und Aufräumen,
/// doppelt eingereiht), entsteht dieselbe ID: der Store findet die Fahrt bzw. aktualisiert sie (Upsert mit
/// gleicher ID, Server `sync.py`), statt eine zweite Fahrt anzulegen.
enum TripIdentity {
    static func tripId(tenant: String, vehicleId: String, startedAt: Date) -> String {
        let millis = Int64((startedAt.timeIntervalSince1970 * 1000).rounded())
        let seed = "odovio-trip|\(tenant)|\(vehicleId)|\(millis)"
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50   // Version 5 (namensbasiert)
        bytes[8] = (bytes[8] & 0x3F) | 0x80   // Variante RFC 4122
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4),
                     hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        return parts.map { String($0) }.joined(separator: "-")
    }
}

/// Serielle Warteschlange (reine Logik) für den Abschluss beendeter Aufzeichnungen bzw. die Anreicherung von
/// Entwürfen: immer die älteste Fahrt (Startzeit, dann Schlüssel) zuerst, damit die km-Kette stimmt; ein
/// Schlüssel, der schon wartet oder gerade bearbeitet wird, wird nicht ein zweites Mal eingereiht.
struct FinishQueue: Equatable {
    struct Entry: Equatable {
        var key: String
        var startedAt: Date
    }

    private(set) var waiting: [Entry] = []
    private(set) var inFlight: Set<String> = []

    /// Wartende und laufende Einträge
    var count: Int { waiting.count + inFlight.count }
    var isIdle: Bool { waiting.isEmpty && inFlight.isEmpty }

    func contains(_ key: String) -> Bool {
        inFlight.contains(key) || waiting.contains { $0.key == key }
    }

    /// Einreihen; `false`, wenn der Schlüssel schon wartet oder bearbeitet wird.
    @discardableResult
    mutating func enqueue(key: String, startedAt: Date) -> Bool {
        guard !contains(key) else { return false }
        waiting.append(Entry(key: key, startedAt: startedAt))
        return true
    }

    /// Nächster (ältester) Eintrag; er gilt bis `finish` als in Bearbeitung.
    mutating func next() -> String? {
        guard let index = waiting.indices.min(by: { Self.before(waiting[$0], waiting[$1]) }) else { return nil }
        let entry = waiting.remove(at: index)
        inFlight.insert(entry.key)
        return entry.key
    }

    mutating func finish(_ key: String) {
        inFlight.remove(key)
    }

    static func before(_ a: Entry, _ b: Entry) -> Bool {
        a.startedAt != b.startedAt ? a.startedAt < b.startedAt : a.key < b.key
    }
}

/// Regeln der Anreicherung (Orte, Strassendistanz, Vorschlag) eines bereits gespeicherten Entwurfs.
enum TripEnrichment {
    /// Nachholen nur für Fahrten der letzten Tage
    static let catchUpWindow: TimeInterval = 14 * 86_400
    /// Höchstens so viele Fahrten je Nachholen
    static let catchUpLimit = 10
    /// Dieselbe Fahrt frühestens nach dieser Zeit erneut versuchen (offline)
    static let retryAfter: TimeInterval = 600

    /// Status, den die Anreicherung (und `applySuggestions`) setzen darf, ohne dass es eine Nutzeränderung ist.
    private static let openStatus: Set<String> = ["draft", "suggested"]

    /// Seit dem Speichern des Entwurfs (`baseline`) unverändert durch den Nutzer? Vorschlagsfelder und Version
    /// (Sync) zählen nicht; «Entwurf → vorgeschlagen» auch nicht.
    static func isUntouched(_ current: Trip, since baseline: Trip) -> Bool {
        guard !current.deleted, !current.isLocked else { return false }
        let sameStatus = current.status == baseline.status
            || (openStatus.contains(current.status) && openStatus.contains(baseline.status))
        return sameStatus
            && current.vehicleId == baseline.vehicleId
            && current.startAt == baseline.startAt && current.endAt == baseline.endAt
            && current.kmStart == baseline.kmStart && current.kmEnd == baseline.kmEnd
            && current.kmEstimated == baseline.kmEstimated
            && current.category == baseline.category && current.purpose == baseline.purpose
            && current.customerId == baseline.customerId
            && current.startPlaceId == baseline.startPlaceId && current.endPlaceId == baseline.endPlaceId
            && current.startLabel == baseline.startLabel && current.endLabel == baseline.endLabel
            && current.privateMode == baseline.privateMode && current.note == baseline.note
    }

    /// Vorschlag darf (neu) gesetzt werden: noch nicht bestätigt und seit dem Entwurf nicht anderweitig
    /// (Review, `applySuggestions`) vorgeschlagen.
    static func maySuggest(_ current: Trip, since baseline: Trip) -> Bool {
        openStatus.contains(current.status)
            && current.suggestionCategory == baseline.suggestionCategory
            && current.suggestionSource == baseline.suggestionSource
    }

    /// Entwurf ohne Start-/Zielbezeichnung, dessen Anreicherung (Hintergrund, offline) ausgefallen ist.
    static func needsCatchUp(_ trip: Trip, now: Date) -> Bool {
        guard !trip.deleted, !trip.isLocked, openStatus.contains(trip.status), !trip.privateMode,
              trip.startLabel == nil || trip.endLabel == nil,
              let start = trip.startDate, now.timeIntervalSince(start) < catchUpWindow else { return false }
        return trip.source == "auto" || trip.source == "manual"
    }
}
