import AVFoundation
import Foundation
import Observation

/// Wie die Automatik erkennt, dass man im (eigenen) Auto sitzt. CarPlay und Bluetooth sind unabhängig
/// voneinander wählbar (auch beide): Autos ohne CarPlay werden über ein gelerntes Bluetooth-Gerät erkannt.
struct CarDetectionMode: Equatable, Hashable {
    /// CarPlay verbunden (CarPlay-Szene oder Audio-Route `.carAudio`)
    var useCarPlay: Bool
    /// Gelerntes Bluetooth-Audiogerät (Freisprecher/Autoradio) in der Audio-Route
    var useBluetooth: Bool

    init(useCarPlay: Bool = false, useBluetooth: Bool = false) {
        self.useCarPlay = useCarPlay
        self.useBluetooth = useBluetooth
    }

    /// Nur CoreMotion «automotive» (auch Zug/Tram/Bus lösen aus)
    static let off = CarDetectionMode()
    static let carPlay = CarDetectionMode(useCarPlay: true)
    static let bluetooth = CarDetectionMode(useBluetooth: true)
    static let carPlayAndBluetooth = CarDetectionMode(useCarPlay: true, useBluetooth: true)

    var isOff: Bool { !useCarPlay && !useBluetooth }

    /// Gespeicherter Wert; kompatibel mit früheren Einzelwerten («off», «carPlay», «bluetooth»).
    var rawValue: String {
        switch (useCarPlay, useBluetooth) {
        case (false, false): "off"
        case (true, false): "carPlay"
        case (false, true): "bluetooth"
        case (true, true): "carPlay+bluetooth"
        }
    }

    init?(rawValue: String) {
        let parts = Set(rawValue.split(separator: "+").map(String.init))
        guard !parts.isEmpty, parts.isSubset(of: ["off", "carPlay", "bluetooth"]) else { return nil }
        self.init(useCarPlay: parts.contains("carPlay"), useBluetooth: parts.contains("bluetooth"))
    }

    var label: String {
        switch (useCarPlay, useBluetooth) {
        case (false, false): "Aus"
        case (true, false): "CarPlay"
        case (false, true): "Bluetooth"
        case (true, true): "CarPlay und Bluetooth"
        }
    }
}

/// Gelerntes Auto-Audiogerät (Bluetooth/CarPlay-Audio), optional einem Fahrzeug zugeordnet.
struct CarDevice: Codable, Hashable, Identifiable {
    /// `AVAudioSessionPortDescription.uid` beim Lernen
    var uid: String
    var name: String
    /// Fahrzeug für die Automatik; `nil` = Standardfahrzeug. Text einer `VehicleRef`: Fahrzeug-ID des geöffneten
    /// Fahrzeugbuchs oder «<mandant>/<fahrzeug-id>» (geteiltes Fahrzeug eines anderen Fahrzeugbuchs)
    var vehicleId: String?

    var id: String { CarRouteMatcher.deviceKey(uid: uid, name: name) }
}

/// Ausgang der aktuellen Audio-Route (wertbasiert, testbar ohne `AVAudioSession`).
struct AudioPortInfo: Equatable {
    /// `AVAudioSession.Port.rawValue`
    var type: String
    var uid: String
    var name: String
}

/// Erkannte Verbindung zum Auto.
struct CarConnection: Equatable {
    enum Kind: String {
        /// CarPlay-Oberfläche der App verbunden (`CPTemplateApplicationScene`)
        case carPlayScene
        /// CarPlay-Audio in der Route (`.carAudio`)
        case carPlayRoute
        /// Gelerntes Bluetooth-Gerät in der Route
        case bluetooth
        /// Kurzbefehl «Auto verbunden» (Kurzbefehle-Automation «Bluetooth/CarPlay verbindet»)
        case shortcut

        /// Bezeichnung fürs Erkennungsprotokoll
        var label: String {
            switch self {
            case .carPlayScene, .carPlayRoute: return "CarPlay"
            case .bluetooth: return "Bluetooth"
            case .shortcut: return "Kurzbefehl «Auto verbunden»"
            }
        }
    }

    var kind: Kind
    var name: String
    /// Schlüssel des gelernten Geräts (nur `.bluetooth`)
    var deviceKey: String?
    /// Zugeordnetes Fahrzeug (Gerät bzw. «Fahrzeug für CarPlay»); `nil` = Standardfahrzeug
    var vehicleId: String?
}

/// Reine Abgleichslogik Audio-Route ↔ gelernte Geräte (Unit-Tests ohne Hardware).
enum CarRouteMatcher {
    /// Ports, die als «Auto» gelernt werden können
    static let carPortTypes: Set<String> = [
        AVAudioSession.Port.bluetoothA2DP.rawValue,
        AVAudioSession.Port.bluetoothHFP.rawValue,
        AVAudioSession.Port.bluetoothLE.rawValue,
        AVAudioSession.Port.carAudio.rawValue,
    ]
    static let carPlayPortType = AVAudioSession.Port.carAudio.rawValue

    /// Vergleichsschlüssel eines Geräts. Bluetooth-UIDs tragen je Profil eine Endung
    /// (z. B. `00:11:22:33:44:55-tacl` für A2DP, `…-tsco` für HFP) → nur die Adresse vergleichen.
    /// Ohne UID: Name (klein geschrieben).
    static func deviceKey(uid: String, name: String) -> String {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "name:" + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if let dash = trimmed.firstIndex(of: "-") {
            let head = String(trimmed[..<dash])
            if head.contains(":") { return head }
        }
        return trimmed
    }

    /// Ausgänge, die als Auto übernommen werden können (Bluetooth, CarPlay-Audio).
    static func learnable(_ outputs: [AudioPortInfo]) -> [AudioPortInfo] {
        outputs.filter { carPortTypes.contains($0.type) }
    }

    static func isCarPlayRoute(_ outputs: [AudioPortInfo]) -> Bool {
        outputs.contains { $0.type == carPlayPortType }
    }

    /// Gelerntes Gerät in der Route? Zuerst über die Kennung (Adresse ohne Profil-Endung); sonst über den
    /// Namen, falls iOS dasselbe Auto mit einer anderen Kennung meldet (anderes Profil/Format, z. B. BLE).
    /// Der Namensabgleich gilt nur für Bluetooth-Ausgänge und nur, wenn genau ein gelerntes Gerät so heisst.
    static func matchingDevice(_ outputs: [AudioPortInfo], devices: [CarDevice]) -> (CarDevice, AudioPortInfo)? {
        let candidates = learnable(outputs)
        for output in candidates {
            let key = deviceKey(uid: output.uid, name: output.name)
            if let device = devices.first(where: { $0.id == key }) { return (device, output) }
        }
        for output in candidates where output.type != carPlayPortType {
            let name = normalizedName(output.name)
            guard !name.isEmpty else { continue }
            let named = devices.filter { normalizedName($0.name) == name }
            if named.count == 1, let device = named.first { return (device, output) }
        }
        return nil
    }

    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Kurzbezeichnung eines Port-Typs fürs Erkennungsprotokoll.
    static func portLabel(_ type: String) -> String {
        switch type {
        case AVAudioSession.Port.bluetoothA2DP.rawValue: "Bluetooth-Audio (A2DP)"
        case AVAudioSession.Port.bluetoothHFP.rawValue: "Bluetooth-Freisprechen (HFP)"
        case AVAudioSession.Port.bluetoothLE.rawValue: "Bluetooth LE"
        case AVAudioSession.Port.carAudio.rawValue: "CarPlay-Audio"
        case AVAudioSession.Port.builtInSpeaker.rawValue: "Lautsprecher"
        case AVAudioSession.Port.builtInReceiver.rawValue: "Hörmuschel"
        case AVAudioSession.Port.headphones.rawValue: "Kopfhörer (Kabel)"
        case AVAudioSession.Port.airPlay.rawValue: "AirPlay"
        case AVAudioSession.Port.usbAudio.rawValue: "USB-Audio"
        case AVAudioSession.Port.HDMI.rawValue: "HDMI"
        default: type
        }
    }

    /// Ausgänge der Route fürs Protokoll: Typ und Name, keine Kennungen.
    static func describe(_ outputs: [AudioPortInfo]) -> String {
        guard !outputs.isEmpty else { return "keine Ausgänge" }
        return outputs.map { port in
            let name = port.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = portLabel(port.type)
            return name.isEmpty || name == label ? label : "\(label) «\(name)»"
        }.joined(separator: ", ")
    }

    /// Abgleich mit den gelernten Geräten fürs Protokoll (z. B. «passt: Golf», «Name passt, Kennung nicht»).
    static func matchDiagnosis(_ outputs: [AudioPortInfo], devices: [CarDevice]) -> String {
        if devices.isEmpty { return "kein Gerät gelernt" }
        let candidates = learnable(outputs)
        if candidates.isEmpty { return "kein Bluetooth-/CarPlay-Ausgang in der Route" }
        for output in candidates {
            let key = deviceKey(uid: output.uid, name: output.name)
            if let device = devices.first(where: { $0.id == key }) { return "gelerntes Gerät «\(device.name)» erkannt" }
        }
        if let match = matchingDevice(outputs, devices: devices) {
            return "gelerntes Gerät «\(match.0.name)» über den Namen erkannt (Kennung abweichend)"
        }
        return "Ausgang ist kein gelerntes Gerät (gelernt: "
            + devices.map { "«\($0.name)»" }.joined(separator: ", ") + ")"
    }

    /// Aktuelle Verbindung zum Auto gemäss Einstellung. Eine verbundene CarPlay-Szene zählt immer.
    /// Sind CarPlay und Bluetooth gewählt, gilt zuerst ein gelerntes Gerät (genauere Fahrzeugzuordnung),
    /// sonst CarPlay-Audio – ein Auto ohne CarPlay wird so über Bluetooth erkannt.
    /// Zuletzt zählt eine Verbindung per Kurzbefehl «Auto verbunden» (`shortcut`, bereits auf Ablauf geprüft) –
    /// unabhängig von der Einstellung, weil der Nutzer sie ausdrücklich eingerichtet hat.
    static func connection(mode: CarDetectionMode, outputs: [AudioPortInfo], devices: [CarDevice],
                           carPlaySceneConnected: Bool, carPlayVehicleId: String?,
                           shortcut: ShortcutCarConnection? = nil) -> CarConnection? {
        if carPlaySceneConnected {
            return CarConnection(kind: .carPlayScene, name: "CarPlay", deviceKey: nil, vehicleId: carPlayVehicleId)
        }
        if mode.useBluetooth, let match = matchingDevice(outputs, devices: devices) {
            let (device, port) = match
            return CarConnection(kind: .bluetooth, name: port.name.isEmpty ? device.name : port.name,
                                 deviceKey: device.id, vehicleId: device.vehicleId)
        }
        if mode.useCarPlay, let port = outputs.first(where: { $0.type == carPlayPortType }) {
            return CarConnection(kind: .carPlayRoute, name: port.name.isEmpty ? "CarPlay" : port.name,
                                 deviceKey: nil, vehicleId: carPlayVehicleId)
        }
        if let shortcut { return ShortcutCarLink.connection(shortcut) }
        return nil
    }

    /// Fenster, in dem iOS-Fahrterkennung («im Auto») und Verbindung zum Auto zusammenkommen müssen
    /// (das Autoradio verbindet sich oft erst einige Sekunden nach dem Losfahren – oder schon davor).
    static let pairingWindow: TimeInterval = 300

    /// Intelligente Erkennung: Die Fahrt erkennt iOS (CoreMotion «automotive»). Mit Auto-Erkennung bestätigt
    /// CarPlay bzw. ein gelerntes Bluetooth-Gerät, DASS man im Auto sitzt (nicht in Zug/Tram/Bus) und in
    /// WELCHEM (Fahrzeug der Verbindung). Ohne Auto-Erkennung genügt «automotive».
    static func motionStartAllowed(mode: CarDetectionMode, connection: CarConnection?) -> Bool {
        mode.isOff || connection != nil
    }

    /// Verbindung kommt NACH der Fahrterkennung: starten, wenn iOS kürzlich (≤ `pairingWindow`) «im Auto»
    /// gemeldet hat. Verbinden allein (Auto steht, Radio an, Garage neben dem Haus) startet keine Fahrt.
    static func connectStartAllowed(mode: CarDetectionMode, connection: CarConnection?,
                                    lastCarMotionAt: Date?, now: Date = Date()) -> Bool {
        guard let connection else { return false }
        guard connection.kind == .carPlayScene || connection.kind == .shortcut || !mode.isOff else { return false }
        guard let lastCarMotionAt else { return false }
        return now.timeIntervalSince(lastCarMotionAt) <= pairingWindow
    }
}

/// Verbindung, die der Kurzbefehl «Auto verbunden» gemeldet hat (UserDefaults, bis «Auto getrennt» bzw. Ablauf).
struct ShortcutCarConnection: Codable, Equatable {
    var connectedAt: Date
    /// Fahrzeug aus dem Kurzbefehl; `nil` = Standardfahrzeug
    var vehicleId: String?
    /// Name des Fahrzeugs (Anzeige, Protokoll)
    var vehicleName: String?
}

/// Ablauf der Kurzbefehl-Verbindung (reine Logik). Kommt «Auto getrennt» nicht an (Automation aus, iPhone leer),
/// darf eine alte Verbindung nicht jede spätere Zugfahrt als Autofahrt gelten lassen.
enum ShortcutCarLink {
    /// Spätestens nach 12 h ungültig
    static let maxAge: TimeInterval = 12 * 3600
    /// Ungültig, wenn seit der Verbindung bzw. dem letzten «im Auto» 2 h vergangen sind
    static let idleExpiry: TimeInterval = 2 * 3600

    /// `nil` = gültig, sonst Ablaufgrund (fürs Protokoll).
    static func expiryReason(_ link: ShortcutCarConnection, now: Date, lastCarMotionAt: Date?) -> String? {
        if now.timeIntervalSince(link.connectedAt) > maxAge { return "älter als 12 h" }
        let lastActive = max(link.connectedAt, lastCarMotionAt ?? link.connectedAt)
        if now.timeIntervalSince(lastActive) > idleExpiry { return "seit 2 h keine Autofahrt erkannt" }
        return nil
    }

    static func isActive(_ link: ShortcutCarConnection, now: Date, lastCarMotionAt: Date?) -> Bool {
        expiryReason(link, now: now, lastCarMotionAt: lastCarMotionAt) == nil
    }

    static func connection(_ link: ShortcutCarConnection) -> CarConnection {
        let name = link.vehicleName.map { "Kurzbefehl (\($0))" } ?? "Kurzbefehl"
        return CarConnection(kind: .shortcut, name: name, deviceKey: nil, vehicleId: link.vehicleId)
    }
}

/// Ereignis des `CarConnectionMonitor`.
enum CarConnectionEvent {
    case connected(CarConnection)
    case disconnected(CarConnection)
}

/// Zählt, wie oft iOS im Hintergrund «im Auto» meldete, die Audio-Route aber keinen Auto-Ausgang zeigte (meist nur
/// «Lautsprecher»): Auto nur zum Freisprechen verbunden, Autoradio verbindet erst später oder gar kein Bluetooth.
/// Ab `tipThreshold` Fahrten in `window` empfiehlt die App die Kurzbefehle-Automation (reine Logik, testbar).
struct RouteWithoutCarStats: Codable, Equatable {
    /// Betrachteter Zeitraum
    static let window: TimeInterval = 14 * 86400
    /// Mehrere Weck-Ereignisse derselben Fahrt zählen einmal
    static let minSpacing: TimeInterval = 1800
    /// Ab so vielen Fahrten Tipp zeigen
    static let tipThreshold = 3
    /// Tipp im Protokoll höchstens so oft
    static let logTipInterval: TimeInterval = 86400

    /// Zeitpunkte der gezählten Ereignisse (älteste zuerst, nur innerhalb `window`)
    var events: [Date] = []
    var lastLogTipAt: Date?

    /// Ereignis zählen. Rückgabe: gezählt (`false` innert `minSpacing` nach dem letzten – gleiche Fahrt).
    mutating func record(at now: Date) -> Bool {
        events = events.filter { now.timeIntervalSince($0) < Self.window }
        if let last = events.last, now.timeIntervalSince(last) < Self.minSpacing { return false }
        events.append(now)
        return true
    }

    func count(now: Date) -> Int {
        events.filter { now.timeIntervalSince($0) < Self.window }.count
    }

    /// Tipp «Kurzbefehl einrichten» zeigen? Nicht, wenn der Kurzbefehl «Auto verbunden» im Zeitraum lief.
    func showsTip(now: Date, shortcutUsedAt: Date?) -> Bool {
        if let used = shortcutUsedAt, now.timeIntervalSince(used) < Self.window { return false }
        return count(now: now) >= Self.tipThreshold
    }

    /// Tipp jetzt ins Protokoll schreiben? (höchstens einmal je `logTipInterval`, merkt sich den Zeitpunkt)
    mutating func takeLogTip(now: Date, shortcutUsedAt: Date?) -> Bool {
        guard showsTip(now: now, shortcutUsedAt: shortcutUsedAt) else { return false }
        if let last = lastLogTipAt, now.timeIntervalSince(last) < Self.logTipInterval { return false }
        lastLogTipAt = now
        return true
    }
}

/// Einstellung «Auto erkennen über» und Beobachtung der Audio-Route / CarPlay-Szene.
///
/// - Die Route (`AVAudioSession.sharedInstance().currentRoute`) wird bei jedem Weck-Ereignis der Automatik
///   geprüft (`connectionNow()`); `routeChangeNotification` kommt nur, solange die App läuft – iOS weckt
///   keine App, wenn sich ein Bluetooth-Gerät verbindet. Ein Auto, das nur zum Freisprechen (HFP) verbunden
///   ist, erscheint ohne Anruf meist nicht unter `outputs`. `availableInputs` würde es zeigen, verlangt aber die
///   Kategorie `playAndRecord` (Mikrofon-Session der App) – bewusst nicht genutzt.
/// - Keine Audio-Kategorie gesetzt (Standard `soloAmbient`, Session nie aktiviert): `currentRoute` meldet die
///   Ausgabe-Route des Systems für eine Wiedergabe-Kategorie. `ambient` (+ `mixWithOthers`) würde dieselben
///   Ausgänge melden (beides reine Wiedergabe-Kategorien, gleiches Routing) – es brächte im Hintergrund keine
///   zuverlässigere Route, nur eine Änderung ohne Nutzen. Zeigt die Route im Auto «Lautsprecher», ist das Auto
///   nicht als Audio-Ausgang (A2DP/CarPlay) verbunden – dagegen hilft nur der Kurzbefehl; die App zählt solche
///   Fälle (`RouteWithoutCarStats`) und empfiehlt ihn.
/// - Verlässliches Signal: Kurzbefehl «Auto verbunden»/«Auto getrennt» aus einer Kurzbefehle-Automation
///   (Bluetooth/CarPlay «Verbindet»/«Trennt»), gespeichert als `ShortcutCarConnection` (siehe docs/TESTFLIGHT.md).
/// - Datenschutz: Gelesen werden nur Typ, Name und UID der Audio-Ausgänge; kein CoreBluetooth, keine
///   Berechtigung und kein Usage-String nötig. Gespeichert werden nur die gelernten Geräte und die
///   Kurzbefehl-Verbindung (UserDefaults).
@MainActor
@Observable
final class CarConnectionMonitor {
    static let shared = CarConnectionMonitor()

    var mode: CarDetectionMode {
        didSet {
            guard oldValue != mode else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: Keys.mode)
            refresh(emit: false)
        }
    }

    private(set) var devices: [CarDevice]

    /// Fahrzeug für CarPlay (Szene oder Route); `nil` = Standardfahrzeug
    var carPlayVehicleId: String? {
        didSet { UserDefaults.standard.set(carPlayVehicleId, forKey: Keys.carPlayVehicle) }
    }

    private(set) var carPlaySceneConnected = false
    /// Zuletzt erkannte Verbindung (für Ereignisse und Anzeige)
    private(set) var current: CarConnection?

    /// Verbindung per Kurzbefehl «Auto verbunden» (gültig, nicht abgelaufen; Anzeige)
    private(set) var shortcutConnection: ShortcutCarConnection?
    /// Letzter Aufruf von «Auto verbunden» (auch nach «Auto getrennt»): Kurzbefehl ist eingerichtet
    private(set) var shortcutUsedAt: Date?
    /// Hintergrund-Prüfungen «im Auto» mit Route ohne Auto (Tipp Kurzbefehl)
    private(set) var routeWithoutCar: RouteWithoutCarStats

    /// Tipp «Kurzbefehle-Automation einrichten» anzeigen (Einstellungen, Protokoll)
    var routeWithoutCarTipVisible: Bool {
        routeWithoutCar.showsTip(now: Date(), shortcutUsedAt: shortcutUsedAt)
    }

    /// Anzahl Fahrten in den letzten 14 Tagen, bei denen die Route im Hintergrund kein Auto zeigte
    var routeWithoutCarCount: Int { routeWithoutCar.count(now: Date()) }

    @ObservationIgnored var onEvent: ((CarConnectionEvent) -> Void)?
    /// Zuletzt «im Auto» laut iOS (Ablauf der Kurzbefehl-Verbindung); setzt der `TripCoordinator`
    @ObservationIgnored var lastCarMotionProvider: (() -> Date?)?
    @ObservationIgnored private var routeObserver: NSObjectProtocol?

    private enum Keys {
        static let mode = "carDetectionMode"
        static let devices = "carDetectionDevices"
        static let carPlayVehicle = "carDetectionCarPlayVehicle"
        static let shortcut = "carDetectionShortcutConnection"
        static let shortcutUsed = "carDetectionShortcutUsedAt"
        static let routeWithoutCar = "carDetectionRouteWithoutCar"
    }

    private init() {
        let defaults = UserDefaults.standard
        mode = defaults.string(forKey: Keys.mode).flatMap(CarDetectionMode.init(rawValue:)) ?? .off
        if let data = defaults.data(forKey: Keys.devices),
           let list = try? JSONDecoder().decode([CarDevice].self, from: data) {
            devices = list
        } else {
            devices = []
        }
        carPlayVehicleId = defaults.string(forKey: Keys.carPlayVehicle)
        shortcutConnection = defaults.data(forKey: Keys.shortcut)
            .flatMap { try? JSONDecoder().decode(ShortcutCarConnection.self, from: $0) }
        shortcutUsedAt = defaults.object(forKey: Keys.shortcutUsed) as? Date
        routeWithoutCar = defaults.data(forKey: Keys.routeWithoutCar)
            .flatMap { try? JSONDecoder().decode(RouteWithoutCarStats.self, from: $0) } ?? RouteWithoutCarStats()
        current = nil
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in CarConnectionMonitor.shared.refresh() }
        }
        current = connectionNow()
    }

    /// Start vor der ersten Entsperrung (Q6): Modus und gelernte Geräte waren nicht lesbar → jetzt laden
    /// (ohne Ereignis; die Automatik prüft die Route beim nächsten Weck-Ereignis).
    func reloadAfterFirstUnlock() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.devices),
           let list = try? JSONDecoder().decode([CarDevice].self, from: data) {
            devices = list
        }
        let storedVehicle = defaults.string(forKey: Keys.carPlayVehicle)
        if storedVehicle != carPlayVehicleId { carPlayVehicleId = storedVehicle }
        shortcutConnection = defaults.data(forKey: Keys.shortcut)
            .flatMap { try? JSONDecoder().decode(ShortcutCarConnection.self, from: $0) }
        shortcutUsedAt = defaults.object(forKey: Keys.shortcutUsed) as? Date
        routeWithoutCar = defaults.data(forKey: Keys.routeWithoutCar)
            .flatMap { try? JSONDecoder().decode(RouteWithoutCarStats.self, from: $0) } ?? routeWithoutCar
        mode = defaults.string(forKey: Keys.mode).flatMap(CarDetectionMode.init(rawValue:)) ?? .off
        refresh(emit: false)
    }

    // MARK: Abfrage

    /// Ausgänge der aktuellen Audio-Route.
    func currentOutputs() -> [AudioPortInfo] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map {
            AudioPortInfo(type: $0.portType.rawValue, uid: $0.uid, name: $0.portName)
        }
    }

    /// Verbindung jetzt (liest die Route neu, ohne Ereignis).
    func connectionNow() -> CarConnection? {
        connection(outputs: currentOutputs())
    }

    /// Verbindung für bereits gelesene Ausgänge (dieselben Ausgänge auch fürs Protokoll).
    func connection(outputs: [AudioPortInfo]) -> CarConnection? {
        CarRouteMatcher.connection(mode: mode, outputs: outputs, devices: devices,
                                   carPlaySceneConnected: carPlaySceneConnected, carPlayVehicleId: carPlayVehicleId,
                                   shortcut: activeShortcutConnection())
    }

    /// Route und Abgleich in einer Zeile fürs Erkennungsprotokoll.
    func routeSummary(_ outputs: [AudioPortInfo]) -> String {
        var text = "Route: " + CarRouteMatcher.describe(outputs)
        if mode.useBluetooth { text += " – " + CarRouteMatcher.matchDiagnosis(outputs, devices: devices) }
        if carPlaySceneConnected { text += " – CarPlay-Szene verbunden" }
        if let link = activeShortcutConnection() {
            text += " – Kurzbefehl «Auto verbunden» seit "
                + link.connectedAt.formatted(date: .omitted, time: .shortened)
        }
        return text
    }

    // MARK: Kurzbefehl «Auto verbunden» / «Auto getrennt»

    /// Gültige Kurzbefehl-Verbindung; eine abgelaufene wird entfernt (und protokolliert).
    func activeShortcutConnection(now: Date = Date()) -> ShortcutCarConnection? {
        guard let link = shortcutConnection else { return nil }
        if let reason = ShortcutCarLink.expiryReason(link, now: now, lastCarMotionAt: lastCarMotionProvider?()) {
            storeShortcut(nil)
            DetectionLog.shared.add("Kurzbefehl-Verbindung abgelaufen (\(reason))")
            return nil
        }
        return link
    }

    /// «Auto verbunden» merken (ohne Ereignis – der Coordinator entscheidet über den Start).
    func setShortcutConnection(vehicleId: String?, vehicleName: String?, at date: Date = Date()) {
        storeShortcut(ShortcutCarConnection(connectedAt: date, vehicleId: vehicleId, vehicleName: vehicleName))
        shortcutUsedAt = date
        UserDefaults.standard.set(date, forKey: Keys.shortcutUsed)
        refresh(emit: false)
    }

    /// Hintergrund-Prüfung: iOS meldet «im Auto», die Route zeigt aber kein Auto (meist «Lautsprecher»). Zählt je
    /// Fahrt einmal; Rückgabe = Text fürs Protokoll (Zählung bzw. Tipp) oder `nil` (gleiche Fahrt schon gezählt).
    func noteRouteWithoutCar(now: Date = Date()) -> String? {
        var stats = routeWithoutCar
        guard stats.record(at: now) else { return nil }
        let tip = stats.takeLogTip(now: now, shortcutUsedAt: shortcutUsedAt)
        routeWithoutCar = stats
        UserDefaults.standard.set(try? JSONEncoder().encode(stats), forKey: Keys.routeWithoutCar)
        let count = stats.count(now: now)
        var text = "Route im Hintergrund ohne Auto-Ausgang, obwohl iOS «im Auto» meldet (\(count)-mal in 14 Tagen)"
        if tip {
            text += " – Tipp: Kurzbefehle-Automation «Auto verbunden»/«Auto getrennt» einrichten "
                + "(Einstellungen › Fahrtenbuch › Auto erkennen über); ohne sie erkennt die App dieses Auto im "
                + "Hintergrund oft nicht"
        }
        return text
    }

    /// «Auto getrennt»: Rückgabe = es war eine Kurzbefehl-Verbindung gespeichert.
    @discardableResult
    func clearShortcutConnection() -> Bool {
        let had = shortcutConnection != nil
        storeShortcut(nil)
        refresh(emit: false)
        return had
    }

    private func storeShortcut(_ link: ShortcutCarConnection?) {
        shortcutConnection = link
        if let link, let data = try? JSONEncoder().encode(link) {
            UserDefaults.standard.set(data, forKey: Keys.shortcut)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.shortcut)
        }
    }

    /// Lernbare Geräte der aktuellen Route (Anzeige in den Einstellungen).
    func learnableNow() -> [AudioPortInfo] { CarRouteMatcher.learnable(currentOutputs()) }

    // MARK: Ereignisse

    /// Route bzw. Szene neu auswerten und bei Änderung `onEvent` melden. `emit == false`: nur den Stand
    /// nachführen (Änderungen in den Einstellungen sollen keine Fahrt starten/beenden).
    func refresh(emit: Bool = true) {
        let now = connectionNow()
        let before = current
        current = now
        guard emit else { return }
        if before != now {
            let state = now.map { "verbunden mit \($0.name)" } ?? "keine Verbindung zum Auto"
            DetectionLog.shared.add("Audio-Route geändert: \(state) (\(CarRouteMatcher.describe(currentOutputs())))")
        }
        switch (before, now) {
        case (nil, let c?):
            onEvent?(.connected(c))
        case (let b?, nil):
            onEvent?(.disconnected(b))
        case (let b?, let c?) where b.kind != c.kind || b.deviceKey != c.deviceKey:
            onEvent?(.disconnected(b))
            onEvent?(.connected(c))
        default:
            break
        }
    }

    /// CarPlay-Szene verbunden/getrennt (`CarPlaySceneDelegate`).
    func setCarPlayScene(connected: Bool) {
        guard carPlaySceneConnected != connected else { return }
        carPlaySceneConnected = connected
        DetectionLog.shared.add(connected ? "CarPlay-Szene verbunden" : "CarPlay-Szene getrennt")
        refresh()
    }

    // MARK: Geräte

    /// Aktuell verbundenes Bluetooth-/CarPlay-Audiogerät als Auto übernehmen; Rückgabe = Meldung.
    @discardableResult
    func learnCurrentDevice(vehicleId: String? = nil) -> String {
        guard let port = learnableNow().first else {
            return "Kein Bluetooth- oder CarPlay-Audiogerät verbunden. Im Auto verbinden (Radio/Freisprecher an) "
                + "und erneut versuchen."
        }
        let device = CarDevice(uid: port.uid, name: port.name.isEmpty ? "Auto" : port.name, vehicleId: vehicleId)
        if devices.contains(where: { $0.id == device.id }) {
            return "«\(device.name)» ist bereits als Auto gespeichert."
        }
        devices.append(device)
        saveDevices()
        refresh(emit: false)
        return "«\(device.name)» als Auto übernommen."
    }

    func assign(vehicleId: String?, to deviceId: String) {
        guard let i = devices.firstIndex(where: { $0.id == deviceId }) else { return }
        devices[i].vehicleId = vehicleId
        saveDevices()
        refresh(emit: false)
    }

    func removeDevices(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where devices.indices.contains(index) {
            devices.remove(at: index)
        }
        saveDevices()
        refresh(emit: false)
    }

    private func saveDevices() {
        UserDefaults.standard.set(try? JSONEncoder().encode(devices), forKey: Keys.devices)
    }

    #if DEBUG
    /// Nur Screenshots/Demo: Modus, gelernte Geräte und Fahrzeug für CarPlay nur im Speicher vorgeben
    /// (nicht gespeichert – andere Demo-Screens zeigen den gespeicherten Stand).
    func demoSetUp(mode: CarDetectionMode, devices: [CarDevice], carPlayVehicleId: String?) {
        self.devices = devices
        self.mode = mode
        self.carPlayVehicleId = carPlayVehicleId
        UserDefaults.standard.removeObject(forKey: Keys.mode)
        UserDefaults.standard.removeObject(forKey: Keys.carPlayVehicle)
    }
    #endif
}
