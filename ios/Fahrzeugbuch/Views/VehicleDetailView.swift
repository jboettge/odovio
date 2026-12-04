import SwiftUI

struct VehicleDetailView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(TenantStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let vehicle: Vehicle

    /// Vier Bereiche; Kilometerstände sind über die Übersicht erreichbar.
    enum Pane: String, CaseIterable, Identifiable {
        case overview = "Übersicht"
        case trips = "Fahrten"
        case fuel = "Tanken"
        case maintenance = "Wartung"
        var id: Self { self }

        var systemImage: String {
            switch self {
            case .overview: "gauge.with.dots.needle.67percent"
            case .trips: "car"
            case .fuel: "fuelpump"
            case .maintenance: "wrench.and.screwdriver"
            }
        }
    }

    enum Export: String, Identifiable {
        case logbook, vehicle, activity
        var id: String { rawValue }
    }

    @State private var pane: Pane
    @State private var export: Export?
    /// Fahrzeug teilen (Verwalter): Einladungen und Freigaben
    @State private var showShare = false
    /// Geteiltes Fahrzeug: eigene Freigabe aufgeben
    @State private var confirmLeave = false
    @State private var leaving = false
    @State private var leaveError: String?

    init(vehicle: Vehicle, pane: Pane = .overview) {
        self.vehicle = vehicle
        _pane = State(initialValue: pane)
    }

    private var current: Vehicle { store.vehicle(id: vehicle.id) ?? vehicle }

    var body: some View {
        VStack(spacing: 0) {
            panePicker
                .padding(.horizontal)
                .padding(.bottom, 8)

            switch pane {
            case .overview: OverviewView(vehicle: current)
            case .trips: TripsListView(vehicle: current)
            case .fuel: FuelListView(vehicle: current)
            case .maintenance: MaintenanceListView(vehicle: current)
            }
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if pane == .trips {
                        exportButton(.logbook)
                        exportButton(.vehicle)
                    } else {
                        exportButton(.vehicle)
                        exportButton(.logbook)
                    }
                    if showActivity || canShare {
                        Section("Gemeinsam") {
                            if canShare {
                                Button { showShare = true } label: {
                                    Label("Teilen …", systemImage: "person.crop.circle.badge.plus")
                                }
                            }
                            if showActivity {
                                Button { export = .activity } label: {
                                    Label("Aktivität", systemImage: "clock.arrow.circlepath")
                                }
                            }
                        }
                    }
                    if store.isVehicleScoped {
                        Section("Geteiltes Fahrzeug") {
                            Button(role: .destructive) { confirmLeave = true } label: {
                                Label("Freigabe aufgeben …", systemImage: "person.crop.circle.badge.minus")
                            }
                            .disabled(leaving)
                        }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(menuLabel)
            }
        }
        .sheet(item: $export) { e in
            switch e {
            case .vehicle: ReportView(vehicle: current)
            case .logbook: ModalNavigation { TripReportsView(vehicle: current) }
            case .activity: ModalNavigation { ActivityView(vehicleId: current.id) }
            }
        }
        .sheet(isPresented: $showShare) {
            ModalNavigation { VehicleShareView(vehicle: current) }
        }
        .confirmationDialog("Freigabe aufgeben?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Freigabe aufgeben", role: .destructive) {
                Task { await leaveShare() }
            }
        } message: {
            Text("«\(current.name)» verschwindet aus deiner App. Deine erfassten Fahrten bleiben im Fahrzeugbuch "
                 + "des Eigentümers. Für einen erneuten Zugriff braucht es eine neue Einladung.")
        }
        .errorAlert($leaveError)
        // Kein Setzen des Standardfahrzeugs beim blossen Öffnen (Q3): Automatik/Siri/CarPlay nutzen nur die
        // ausdrückliche Wahl (Einstellungen › Fahrtenbuch bzw. Fahrt starten mit diesem Fahrzeug).
    }

    /// Aktivität (wer hat was geändert) nur im Servermodus
    private var showActivity: Bool { !store.isLocal && settings.capabilities.activity }

    /// Teilen nur im Servermodus, als Verwalter des eigenen Fahrzeugbuchs (nicht im Fahrzeug-Scope)
    private var canShare: Bool {
        !store.isLocal && !AppMode.isDemo
            && VehicleScope.allows(.sharing, scoped: store.isVehicleScoped, role: store.tenant.role)
    }

    private var menuLabel: String {
        let base: String = pane == .trips ? "Fahrtenbuch exportieren" : "Fahrzeug-PDF exportieren"
        var extras: [String] = []
        if canShare { extras.append("teilen") }
        if showActivity { extras.append("Aktivität ansehen") }
        return extras.isEmpty ? base : base + " oder " + extras.joined(separator: " oder ")
    }

    /// Eigene Freigabe aufgeben (`DELETE …/shares/me`), danach Fahrzeugbücher neu laden.
    private func leaveShare() async {
        leaving = true
        defer { leaving = false }
        do {
            try await settings.api.leaveVehicleShare(tenant: store.tenant.slug, vehicleId: current.id)
            await settings.loadTenants()
        } catch {
            leaveError = "Freigabe nicht aufgegeben: \(error.userMessage)"
        }
    }

    private func exportButton(_ e: Export) -> some View {
        Button { export = e } label: {
            switch e {
            case .logbook: Label("Fahrtenbuch (PDF/CSV)", systemImage: "car.side")
            case .vehicle: Label("Fahrzeug-PDF (Tanken, Wartung)", systemImage: "doc.richtext")
            case .activity: Label("Aktivität", systemImage: "clock.arrow.circlepath")
            }
        }
    }

    /// Segmente; bei sehr grosser Schrift als Menü (Segmente skalieren nicht mit Dynamic Type).
    @ViewBuilder
    private var panePicker: some View {
        if typeSize.isAccessibilitySize {
            Picker(selection: $pane) {
                ForEach(Pane.allCases) { p in
                    Label(p.rawValue, systemImage: p.systemImage).tag(p)
                }
            } label: {
                Text("Bereich")
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Picker("Bereich", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}
