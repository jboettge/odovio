import Foundation
import Observation

/// Eintrag im Erkennungsprotokoll: Zeit und kurzer Text (keine Koordinaten, keine Orte).
struct DetectionLogEntry: Codable, Equatable, Identifiable {
    var id = UUID()
    var at: Date
    var text: String
}

/// Ringpuffer des Erkennungsprotokolls (reine Logik, testbar ohne Datei).
struct DetectionLogBuffer: Equatable {
    static let defaultCapacity = 300
    /// Längster gespeicherter Text (Zeichen)
    static let maxTextLength = 400
    /// Gleicher Text wie der letzte Eintrag innert dieser Zeit → nicht erneut speichern (Vordergrund prüft im
    /// Minutentakt, das soll das Protokoll nicht füllen)
    static let dedupeWindow: TimeInterval = 300

    let capacity: Int
    private(set) var entries: [DetectionLogEntry]

    init(capacity: Int = DetectionLogBuffer.defaultCapacity, entries: [DetectionLogEntry] = []) {
        self.capacity = max(1, capacity)
        self.entries = Array(entries.sorted { $0.at < $1.at }.suffix(self.capacity))
    }

    /// Einzeilig, ohne Steuerzeichen, gekürzt.
    static func sanitize(_ text: String) -> String {
        let single = text.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard single.count > maxTextLength else { return single }
        return String(single.prefix(maxTextLength - 1)) + "…"
    }

    /// Hängt an; ältester Eintrag fällt weg, sobald die Kapazität überschritten ist.
    /// Rückgabe: `false`, wenn der Eintrag als Wiederholung übersprungen wurde.
    @discardableResult
    mutating func append(_ text: String, at date: Date = Date()) -> Bool {
        let clean = Self.sanitize(text)
        guard !clean.isEmpty else { return false }
        if let last = entries.last, last.text == clean, date.timeIntervalSince(last.at) < Self.dedupeWindow {
            return false
        }
        entries.append(DetectionLogEntry(at: date, text: clean))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        return true
    }

    /// Früher gespeicherte Einträge (Datei war gesperrt) mit den neuen zusammenführen.
    mutating func merge(_ older: [DetectionLogEntry]) {
        var seen = Set(entries.map(\.id))
        var all = entries
        for e in older where !seen.contains(e.id) {
            all.append(e)
            seen.insert(e.id)
        }
        entries = Array(all.sorted { $0.at < $1.at }.suffix(capacity))
    }

    mutating func removeAll() { entries = [] }

    /// Text zum Teilen (älteste zuerst).
    func exportText(header: String, formatter: DateFormatter) -> String {
        var lines = [header, ""]
        lines += entries.map { "\(formatter.string(from: $0.at))  \($0.text)" }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Erkennungsprotokoll der Fahrt-Automatik (Weck-Quelle, Bewegung, Audio-Route, Entscheid, Fahrzeugwahl,
/// Stopp-Signale), damit sich «Fahrt nicht erkannt» auf dem Gerät nachvollziehen lässt.
///
/// - Datei im App-Container (Application Support), Schutzklasse `completeUntilFirstUserAuthentication`: die
///   Automatik schreibt auch bei gesperrtem iPhone. Vor der ersten Entsperrung (Q6) nur im Speicher, beim
///   nächsten Schreiben zusammengeführt.
/// - Datenschutz: keine Koordinaten, keine Orte, keine Adressen; nur Zeit, Typ und Name der Audio-Ausgänge,
///   Bewegungsart und Entscheide. Bleibt auf dem iPhone, bis der Nutzer es teilt.
@MainActor
@Observable
final class DetectionLog {
    static let shared = DetectionLog(fileURL: DetectionLog.defaultURL)

    private(set) var buffer: DetectionLogBuffer
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var loaded = false

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "detection-log.json")
    }

    init(fileURL: URL, capacity: Int = DetectionLogBuffer.defaultCapacity) {
        self.fileURL = fileURL
        buffer = DetectionLogBuffer(capacity: capacity)
        loadIfNeeded()
    }

    var entries: [DetectionLogEntry] { buffer.entries }

    /// Neuer Eintrag (einzeilig). Schreibt die Datei sofort (wenige Einträge je Fahrt).
    func add(_ text: String, at date: Date = Date()) {
        loadIfNeeded()
        guard buffer.append(text, at: date) else { return }
        save()
    }

    /// Datei (nach dem Entsperren) nachladen.
    func loadIfNeeded() {
        guard !loaded else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            loaded = true
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else { return }   // gesperrt: später erneut
        loaded = true
        if let older = try? JSONDecoder().decode([DetectionLogEntry].self, from: data) {
            buffer.merge(older)
        }
    }

    func clear() {
        buffer.removeAll()
        loaded = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    func exportText(header: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_CH")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return buffer.exportText(header: header, formatter: f)
    }

    private func save() {
        // Nicht gelesene (gesperrte) Datei nicht überschreiben – beim nächsten Mal zusammenführen
        guard loaded, let data = try? JSONEncoder().encode(buffer.entries) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
