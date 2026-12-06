import SwiftUI
import UIKit

/// Knopf «Einstellungen öffnen» (iOS-Einstellungen der App «odovio»).
struct OpenSystemSettingsButton: View {
    var title = "Einstellungen öffnen"

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        } label: {
            Label(title, systemImage: "gear")
        }
    }
}

/// Standardfahrzeug für Automatik, Siri/Kurzbefehle und CarPlay (Q3). Ohne Wahl gilt nur ein einziges
/// Fahrzeug automatisch – bei mehreren startet nichts, statt das falsche Fahrzeug zu buchen.
struct DefaultVehiclePicker: View {
    let store: TenantStore
    @State private var selection: String?
    @State private var loaded = false

    var body: some View {
        let vehicles = store.vehicleList
        Picker(selection: $selection) {
            Text("Nicht festgelegt").tag(String?.none)
            ForEach(vehicles) { v in
                Text(v.name).tag(Optional(v.id))
            }
        } label: {
            Label("Standardfahrzeug", systemImage: "car")
        }
        .onAppear {
            selection = store.explicitDefaultVehicleId
            loaded = true
        }
        .onChange(of: selection) { _, value in
            guard loaded else { return }
            store.defaultVehicleId = value
            TripCoordinator.shared.refreshAutomationVehicles()   // auch bei gesperrtem iPhone verfügbar
        }
        if selection == nil && vehicles.count > 1 {
            Label("Für Automatik, Siri und CarPlay ein Standardfahrzeug wählen – sonst startet keine Fahrt "
                  + "automatisch.", systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(Color.warningText)
        }
    }
}

/// «Auto erkennen über»: CarPlay und/oder Bluetooth-Gerät(e), unabhängig wählbar. Mit Auto-Erkennung startet die Automatik nur,
/// wenn CoreMotion «im Auto» meldet UND CarPlay, ein gelerntes Gerät oder der Kurzbefehl «Auto verbunden» eine
/// Verbindung meldet (weniger Fehlalarme in Zug/Tram/Bus) – die Verbindung bestimmt auch das Fahrzeug. Verbinden
/// allein startet nichts; beim Trennen endet die automatische Fahrt nach 2 min. Dazu Einrichtung der
/// Kurzbefehle-Automation und das Erkennungsprotokoll.
struct CarDetectionSettingsView: View {
    let store: TenantStore
    @Environment(TripCoordinator.self) private var coordinator
    @Environment(AppSettings.self) private var settings
    @State private var car = CarConnectionMonitor.shared
    @State private var message: String?
    @State private var routeNames: [String] = []

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $car.mode.useCarPlay) {
                    Label("CarPlay", systemImage: "carplay")
                }
                Toggle(isOn: $car.mode.useBluetooth) {
                    Label("Bluetooth (Autoradio, Freisprecher)", systemImage: "dot.radiowaves.left.and.right")
                }
            } header: {
                Text("Auto erkennen über")
            } footer: {
                Text(modeFooter)
            }

            if car.mode.useCarPlay {
                carPlaySection
            }
            if car.mode.useBluetooth {
                bluetoothSections
            }

            Section {
                if car.routeWithoutCarTipVisible {
                    RouteWithoutCarTip(count: car.routeWithoutCarCount)
                }
                Text("Empfohlen für jedes Auto: iOS weckt Apps nicht, wenn sich das Auto verbindet, und meldet die "
                     + "Verbindung im Hintergrund oft nicht (die Audio-Route zeigt dann nur «Lautsprecher», z. B. "
                     + "wenn das Auto nur zum Telefonieren verbunden ist). Verlässlich ist ein Kurzbefehl als "
                     + "Verbindungssignal:")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. App «Kurzbefehle» › Automation › «+» › «Bluetooth» › dein Auto wählen › «Verbindet» › "
                         + "«Sofort ausführen» › Weiter.")
                    Text("2. Aktion «Auto verbunden» (odovio) wählen; optional das Fahrzeug festlegen.")
                    Text("3. Zweite Automation: «Bluetooth» › dein Auto › «Trennt» › «Sofort ausführen» › Aktion "
                         + "«Auto getrennt».")
                    Text("Mit CarPlay gleich, aber «CarPlay» statt «Bluetooth».")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Kurzbefehl", value: shortcutStatus)
                if car.shortcutConnection != nil {
                    Button("Verbindung per Kurzbefehl zurücksetzen", role: .destructive) {
                        car.clearShortcutConnection()
                        DetectionLog.shared.add("Kurzbefehl-Verbindung in den Einstellungen zurückgesetzt")
                    }
                }
                if !coordinator.autoDetectEnabled {
                    Label("Die automatische Erkennung ist ausgeschaltet – die Auto-Erkennung wirkt erst, wenn "
                          + "«Fahrten automatisch erkennen» an ist.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Kurzbefehle-Automation (empfohlen)")
            } footer: {
                Text("«Auto verbunden» startet selbst keine Fahrt: Die Fahrt beginnt, sobald iOS die Fahrt erkennt "
                     + "(innert 5 min). «Auto getrennt» beendet eine automatisch gestartete Fahrt nach 2 min, wenn "
                     + "das Auto steht. Die Verbindung gilt höchstens 12 h bzw. 2 h ohne erkannte Autofahrt.")
            }

            Section {
                NavigationLink {
                    DetectionLogView()
                } label: {
                    Label("Erkennungsprotokoll", systemImage: "list.bullet.rectangle")
                }
            } footer: {
                Text("Zeigt, wann iOS die App geweckt hat, was «Bewegung & Fitness» und die Audio-Route meldeten und "
                     + "warum eine Fahrt (nicht) gestartet wurde – zum Teilen bei Problemen.")
            }
        }
        .navigationTitle("Auto erkennen")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadRoute() }
    }

    private var modeFooter: String {
        let base = "Die Fahrt erkennt iOS («Bewegung & Fitness»: im Auto unterwegs). "
        switch (car.mode.useCarPlay, car.mode.useBluetooth) {
        case (false, false):
            return base + "Ohne Auto-Erkennung startet jede erkannte Autofahrt – auch in Zug, Tram oder Bus – auf "
                + "das Standardfahrzeug."
        case (true, false):
            return base + "Gestartet wird nur mit verbundenem CarPlay, gebucht auf das «Fahrzeug für CarPlay». Autos "
                + "ohne CarPlay: zusätzlich Bluetooth einschalten."
        case (false, true):
            return base + "Gestartet wird nur, wenn ein gelerntes Bluetooth-Gerät (Autoradio, Freisprecher) verbunden "
                + "ist – gebucht auf das Fahrzeug dieses Geräts."
        case (true, true):
            return base + "Gestartet wird nur, wenn CarPlay oder ein gelerntes Bluetooth-Gerät verbunden ist; die "
                + "Verbindung bestimmt das Fahrzeug. So klappt es auch in Autos ohne CarPlay."
        }
    }

    /// Fahrzeuge des geöffneten Fahrzeugbuchs und geteilte Fahrzeuge anderer Fahrzeugbücher (Referenz mit Mandant:
    /// die Fahrt landet im Fahrzeugbuch des Eigentümers).
    private var vehicleChoices: [AutomationVehicleCache.Entry] {
        let list = settings.automationVehicleChoices()
        return list.isEmpty ? store.vehicleList.map { AutomationVehicleCache.Entry(id: $0.id, name: $0.name) } : list
    }

    private var shortcutStatus: String {
        guard let link = car.shortcutConnection else { return "nicht verbunden" }
        let time = link.connectedAt.formatted(date: .abbreviated, time: .shortened)
        return "verbunden seit \(time)" + (link.vehicleName.map { " (\($0))" } ?? "")
    }

    @ViewBuilder
    private var carPlaySection: some View {
        Section {
            Picker(selection: $car.carPlayVehicleId) {
                Text("Standardfahrzeug").tag(String?.none)
                ForEach(vehicleChoices, id: \.id) { v in
                    Text(v.name).tag(Optional(v.id))
                }
            } label: {
                Label("Fahrzeug für CarPlay", systemImage: "car")
            }
            LabeledContent("Jetzt", value: car.current?.kind == .carPlayRoute || car.carPlaySceneConnected
                           ? "CarPlay verbunden" : "CarPlay nicht verbunden")
        } header: {
            Text("CarPlay")
        }
    }

    @ViewBuilder
    private var bluetoothSections: some View {
        Section {
            if car.devices.isEmpty {
                Text("Noch kein Gerät gelernt.")
                    .foregroundStyle(.secondary)
            }
            ForEach(car.devices) { device in
                Picker(selection: Binding(
                    get: { device.vehicleId },
                    set: { car.assign(vehicleId: $0, to: device.id) })) {
                    Text("Standardfahrzeug").tag(String?.none)
                    ForEach(vehicleChoices, id: \.id) { v in
                        Text(v.name).tag(Optional(v.id))
                    }
                } label: {
                    Label(device.name, systemImage: car.current?.deviceKey == device.id
                          ? "dot.radiowaves.left.and.right" : "car")
                }
            }
            .onDelete { offsets in car.removeDevices(at: offsets) }
        } header: {
            Text("Gelernte Geräte")
        } footer: {
            Text("Je Gerät optional ein Fahrzeug: Die Automatik bucht dann auf dieses Fahrzeug. Wischen zum Entfernen.")
        }
        Section {
            Button {
                message = car.learnCurrentDevice()
                reloadRoute()
            } label: {
                Label("Aktuell verbundenes Gerät als Auto übernehmen", systemImage: "plus.circle")
            }
            LabeledContent("Verbunden", value: routeNames.isEmpty ? "kein Bluetooth-Audiogerät" : routeNames.joined(separator: ", "))
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Text("Im Auto mit dem Autoradio verbunden sein (am sichersten mit laufender Musik über Bluetooth). Ein "
                 + "Auto, das nur zum Telefonieren verbunden ist, erscheint hier oft nicht – dann die "
                 + "Kurzbefehle-Automation unten nutzen. Gelesen werden nur Name und Kennung des Audiogeräts – keine "
                 + "Bluetooth-Berechtigung nötig.")
        }
    }

    private func reloadRoute() {
        routeNames = car.learnableNow().map { $0.name.isEmpty ? "Audiogerät" : $0.name }
        car.refresh(emit: false)
    }
}

/// Tipp: Im Hintergrund zeigte die Route im Auto mehrmals kein Auto → Kurzbefehle-Automation einrichten.
struct RouteWithoutCarTip: View {
    let count: Int

    var body: some View {
        Label("Bei \(count) Fahrten in den letzten 14 Tagen zeigte die Audio-Route im Hintergrund kein Auto "
              + "(nur «Lautsprecher»), obwohl iOS eine Autofahrt meldete. Richte die Kurzbefehle-Automation "
              + "«Auto verbunden»/«Auto getrennt» ein – sonst startet die Automatik in diesem Auto oft keine Fahrt.",
              systemImage: "lightbulb")
            .font(.footnote)
            .foregroundStyle(Color.warningText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Erkennungsprotokoll der Automatik ansehen, teilen (Text) und löschen.
struct DetectionLogView: View {
    @Environment(TripCoordinator.self) private var coordinator
    @State private var log = DetectionLog.shared
    @State private var car = CarConnectionMonitor.shared
    @State private var confirmDelete = false
    /// Nur Anzeige (Screenshots): Einträge vorgegeben statt des Protokolls auf diesem Gerät
    private let preview: [DetectionLogEntry]?

    init(preview: [DetectionLogEntry]? = nil) {
        self.preview = preview
    }

    private var entries: [DetectionLogEntry] { preview ?? log.entries }

    var body: some View {
        List {
            if car.routeWithoutCarTipVisible {
                Section {
                    RouteWithoutCarTip(count: car.routeWithoutCarCount)
                } footer: {
                    Text("Einrichtung: Einstellungen › Fahrtenbuch › Auto erkennen über › Kurzbefehle-Automation.")
                }
            }
            Section {
                if entries.isEmpty {
                    Text("Noch keine Einträge.").foregroundStyle(.secondary)
                }
                ForEach(Array(entries.reversed())) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.at.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(entry.text)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Neueste zuerst (höchstens \(DetectionLogBuffer.defaultCapacity))")
            } footer: {
                Text("Datenschutz: Das Protokoll bleibt auf diesem iPhone, bis du es teilst. Es enthält Zeitpunkte, "
                     + "die von iOS gemeldete Bewegungsart, Typ und Name der Audio-Ausgänge (z. B. dein Autoradio), "
                     + "Fahrzeugnamen und die Entscheide der Automatik – keine Koordinaten, Orte oder Adressen.")
            }
            if !entries.isEmpty {
                Section {
                    Button("Protokoll löschen", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle("Erkennungsprotokoll")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: exportText) {
                    Label("Teilen", systemImage: "square.and.arrow.up")
                }
                .disabled(entries.isEmpty)
            }
        }
        .confirmationDialog("Erkennungsprotokoll löschen?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Löschen", role: .destructive) { if preview == nil { log.clear() } }
        }
        .onAppear { log.loadIfNeeded() }
    }

    private var exportText: String {
        let car = CarConnectionMonitor.shared
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String ?? "?") + " ("
            + (info?["CFBundleVersion"] as? String ?? "?") + ")"
        let automatik = coordinator.autoDetectEnabled ? "an" : "aus"
        let always = coordinator.hasAlwaysLocationAccess ? "ja" : "nein"
        let motion = MotionPermission.isAuthorized ? "erlaubt" : "nicht erlaubt"
        let devices = car.devices.isEmpty ? "keine" : car.devices.map { "«\($0.name)»" }.joined(separator: ", ")
        var lines: [String] = ["odovio – Erkennungsprotokoll"]
        lines.append("App \(version), iOS \(UIDevice.current.systemVersion)")
        lines.append("Automatik: \(automatik); Auto erkennen über: \(car.mode.label)")
        lines.append("Standort «Immer»: \(always); Bewegung & Fitness: \(motion)")
        lines.append("Gelernte Geräte: \(devices)")
        lines.append("Route ohne Auto im Hintergrund (14 Tage): \(car.routeWithoutCarCount)-mal; Kurzbefehl zuletzt: "
                     + (car.shortcutUsedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "nie"))
        if let link = car.shortcutConnection {
            lines.append("Kurzbefehl «Auto verbunden» seit " + link.connectedAt.formatted(date: .abbreviated, time: .shortened))
        }
        return log.exportText(header: lines.joined(separator: "\n"))
    }
}
