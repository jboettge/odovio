import AppIntents
import Foundation

// App-Intents „Fahrt starten/beenden“ (Siri, Kurzbefehle, Action-Button) und „Auto verbunden/getrennt“.
//
// Auto-Erkennung per Kurzbefehle-Automation (vom Nutzer einzurichten, App → Kurzbefehle → Automation):
//   • „Bluetooth (Auto) – Verbindet“ bzw. „CarPlay – Verbindet“ → „Auto verbunden“ (Sofort ausführen)
//   • „… – Trennt“                                              → „Auto getrennt“
// „Auto verbunden“ ist nur das Signal «im Auto, in diesem Fahrzeug»; die Fahrt startet, sobald iOS die Fahrt
// erkennt (CoreMotion «automotive», Fenster `CarRouteMatcher.pairingWindow`). Das ist der verlässliche Weg:
// iOS weckt die App nicht, wenn sich ein Bluetooth-Gerät oder CarPlay verbindet, und die Audio-Route zeigt
// ein Auto nur, solange es als Audio-Ausgang verbunden ist.
// Alternativ (ohne Fahrterkennung): „Verbindet“ → „Fahrt starten“, „Trennt“ → „Fahrt beenden“.
// Die Intents laufen ohne Öffnen der App im Hintergrund; damit die Aufzeichnung dort weiterläuft,
// braucht es die Standortberechtigung „Immer“ (sonst die App einmal öffnen).
// Fahrzeug = ausdrücklich gewähltes Standardfahrzeug des geöffneten Mandanten (Einstellungen › Fahrtenbuch)
// bzw. das einzige Fahrzeug – bei mehreren ohne Wahl startet nichts (klare Meldung statt falscher km-Kette).

struct StartTripIntent: AppIntent {
    static let title: LocalizedStringResource = "Fahrt starten"
    static let description: IntentDescription? = IntentDescription(
        "Startet die Aufzeichnung einer Fahrt mit dem Standardfahrzeug im Fahrtenbuch.")
    static let openAppWhenRun: Bool = false

    /// Privatmodus: nur km und Zeit speichern – kein Track, keine Adressen
    @Parameter(title: "Privatfahrt", default: false)
    var privateMode: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await TripCoordinator.shared.startFromIntent(privateMode: privateMode)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

struct StartPrivateTripIntent: AppIntent {
    static let title: LocalizedStringResource = "Privatfahrt starten"
    static let description: IntentDescription? = IntentDescription(
        "Startet eine Fahrt im Privatmodus: nur km und Zeit, kein Track, keine Adressen.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await TripCoordinator.shared.startFromIntent(privateMode: true)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

struct StopTripIntent: AppIntent {
    static let title: LocalizedStringResource = "Fahrt beenden"
    static let description: IntentDescription? = IntentDescription(
        "Beendet die laufende Fahrt und legt einen Entwurf im Fahrtenbuch an.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await TripCoordinator.shared.stopFromIntent()
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

/// Fahrzeug für den Kurzbefehl «Auto verbunden» (Auswahl in der App «Kurzbefehle»).
struct VehicleEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Fahrzeug"
    static let defaultQuery = VehicleEntityQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }

    /// Fahrzeuge des geöffneten Fahrzeugbuchs (bei gesperrtem iPhone aus dem Zwischenspeicher der Automatik).
    @MainActor
    static func all() async -> [VehicleEntity] {
        await TripCoordinator.shared.intentVehicles().map { VehicleEntity(id: $0.id, name: $0.name) }
    }
}

struct VehicleEntityQuery: EntityQuery {
    func entities(for identifiers: [VehicleEntity.ID]) async throws -> [VehicleEntity] {
        let all = await VehicleEntity.all()
        return identifiers.compactMap { id in all.first { $0.id == id } }
    }

    func suggestedEntities() async throws -> [VehicleEntity] {
        await VehicleEntity.all()
    }
}

/// „Auto verbunden“ (Kurzbefehle-Automation «Bluetooth/CarPlay verbindet»): merkt sich die Verbindung zum Auto.
/// Startet selbst keine Fahrt – ausser iOS hat eben «im Auto» erkannt; sonst startet die Fahrt, sobald iOS die
/// Fahrt erkennt. Gilt bis «Auto getrennt» bzw. höchstens 12 h (2 h ohne erkannte Autofahrt).
struct CarConnectedIntent: AppIntent {
    static let title: LocalizedStringResource = "Auto verbunden"
    static let description: IntentDescription? = IntentDescription(
        "Meldet odovio, dass das iPhone mit dem Auto verbunden ist. Die Fahrt startet, sobald iOS die Fahrt erkennt.")
    static let openAppWhenRun: Bool = false

    /// Fahrzeug dieser Verbindung; leer = Standardfahrzeug
    @Parameter(title: "Fahrzeug", description: "Leer lassen für das Standardfahrzeug.")
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await TripCoordinator.shared.carConnectedFromIntent(vehicleId: vehicle?.id,
                                                                         vehicleName: vehicle?.name)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

/// „Auto getrennt“ (Kurzbefehle-Automation «Bluetooth/CarPlay trennt»): Stopp-Signal wie das Trennen – eine
/// automatisch gestartete Fahrt endet nach 2 min, sobald das Auto steht.
struct CarDisconnectedIntent: AppIntent {
    static let title: LocalizedStringResource = "Auto getrennt"
    static let description: IntentDescription? = IntentDescription(
        "Meldet odovio, dass das iPhone nicht mehr mit dem Auto verbunden ist. Eine automatische Fahrt endet kurz danach.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await TripCoordinator.shared.carDisconnectedFromIntent()
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

/// „Tanken erfassen“: öffnet die App direkt im Tank-Formular (Standardfahrzeug).
struct AddFuelIntent: AppIntent {
    static let title: LocalizedStringResource = "Tanken erfassen"
    static let description: IntentDescription? = IntentDescription(
        "Öffnet das Fahrzeugbuch direkt beim Erfassen eines Tankvorgangs.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.pending = .addFuel(vehicleId: nil)
        return .result()
    }
}

/// „Fahrten bestätigen“: öffnet das Review offener Fahrten.
struct ReviewTripsIntent: AppIntent {
    static let title: LocalizedStringResource = "Fahrten bestätigen"
    static let description: IntentDescription? = IntentDescription(
        "Öffnet die Liste der Fahrten, die noch bestätigt werden müssen.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.pending = .review(vehicleId: nil)
        return .result()
    }
}

struct FahrtenbuchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartTripIntent(),
            phrases: [
                "Fahrt starten mit \(.applicationName)",
                "Starte eine Fahrt in \(.applicationName)",
                "\(.applicationName) Fahrt starten",
            ],
            shortTitle: "Fahrt starten",
            systemImageName: "car.fill"
        )
        AppShortcut(
            intent: StartPrivateTripIntent(),
            phrases: [
                "Privatfahrt starten mit \(.applicationName)",
                "Starte eine Privatfahrt in \(.applicationName)",
            ],
            shortTitle: "Privatfahrt starten",
            systemImageName: "car.side"
        )
        AppShortcut(
            intent: StopTripIntent(),
            phrases: [
                "Fahrt beenden mit \(.applicationName)",
                "Beende die Fahrt in \(.applicationName)",
                "\(.applicationName) Fahrt beenden",
            ],
            shortTitle: "Fahrt beenden",
            systemImageName: "flag.checkered"
        )
        AppShortcut(
            intent: AddFuelIntent(),
            phrases: [
                "Tanken erfassen mit \(.applicationName)",
                "Tankvorgang in \(.applicationName) erfassen",
                "\(.applicationName) Tanken",
            ],
            shortTitle: "Tanken erfassen",
            systemImageName: "fuelpump.fill"
        )
        AppShortcut(
            intent: ReviewTripsIntent(),
            phrases: [
                "Fahrten bestätigen in \(.applicationName)",
                "\(.applicationName) Fahrten bestätigen",
            ],
            shortTitle: "Fahrten bestätigen",
            systemImageName: "checkmark.circle"
        )
    }
}
