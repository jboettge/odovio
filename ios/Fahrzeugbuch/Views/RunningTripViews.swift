import SwiftUI

/// Seite der laufenden Fahrt in «Fahrten bestätigen»: «Fahrt läuft seit 14:02 · 12,4 km (live)», Fahrzeug,
/// Kilometerstand Beginn, Eingabe «Kilometerstand Ende» (Vorschlag = Beginn + Live-Distanz, als Schätzung) und
/// «Fahrt beenden». Eigene View: Live-Distanz und Dauer zeichnen nur diese Seite neu.
@MainActor
struct RunningTripPage: View {
    @Environment(TenantStore.self) private var store
    @Environment(TripCoordinator.self) private var coordinator
    let vehicle: Vehicle
    @Binding var input: String
    /// Beenden läuft (Knopf gesperrt, Fortschritt)
    let ending: Bool
    /// «Fahrt beenden»; Parameter: angezeigter Kilometerstand Beginn (nur Rückfall, falls der Entwurf keinen hat)
    let onEnd: (Int?) -> Void
    /// Nur Anzeige (Screenshots): «Fahrt beenden» auch im Demo-Modus aktiv zeigen (`onEnd` tut dort nichts)
    private let preview: Bool

    init(vehicle: Vehicle, input: Binding<String>, ending: Bool, preview: Bool = false,
         onEnd: @escaping (Int?) -> Void) {
        self.vehicle = vehicle
        self._input = input
        self.ending = ending
        self.preview = preview
        self.onEnd = onEnd
    }

    var body: some View {
        let start = RunningTripEnd.startKm(lastKnown: store.lastKnownKm(for: vehicle.id),
                                           newestTrip: store.trips(for: vehicle.id).first)
        let live = coordinator.liveDistanceKm
        let entered: Int? = input.trimmed.isEmpty ? nil : input.asInt
        let check: RunningTripEnd.Check = entered.map {
            RunningTripEnd.check(endKm: $0, startKm: start?.km, gpsKm: live)
        } ?? RunningTripEnd.Check()
        ScrollView {
            VStack(spacing: 16) {
                header(start: start, live: live)
                odometer(start: start, live: live, check: check)
                endButton(entered: entered, check: check, start: start)
            }
            .padding()
        }
    }

    // MARK: Kopf

    private func header(start: RunningTripEnd.StartKm?, live: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "record.circle")
                    .font(.title2)
                    .foregroundStyle(Color.dangerText)
                    .symbolEffect(.pulse)
                    .accessibilityHidden(true)
                Text(RunningTripText.title(since: coordinator.recordingStartedAt, liveKm: live))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(vehicleLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let since = coordinator.recordingStartedAt {
                TimelineView(.everyMinute) { context in
                    Text("Dauer: " + RunningTripText.duration(from: since, to: context.date))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Color.neutralText)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { tags }
                VStack(alignment: .leading, spacing: 4) { tags }
            }
            Divider()
            startLine(start)
            if coordinator.stopSuggested {
                Label("Das Fahrzeug steht seit einigen Minuten still – Fahrt beenden?",
                      systemImage: "parkingsign.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private var vehicleLine: String {
        let v = store.vehicle(id: vehicle.id) ?? vehicle
        return [v.name, v.plate?.nilIfEmpty].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var tags: some View {
        StatusTag(text: coordinator.recordingSource == "auto" ? "Automatisch erkannt" : "Manuell gestartet",
                  color: .blue)
        if coordinator.recordingPrivate {
            StatusTag(text: "Privatmodus", color: .gray, systemImage: "eye.slash")
        }
    }

    @ViewBuilder
    private func startLine(_ start: RunningTripEnd.StartKm?) -> some View {
        if let start {
            LabeledContent("Kilometerstand Beginn", value: KmText.value(start.km, estimated: start.estimated))
            Text(start.estimated
                 ? "Vorschlag aus der letzten Fahrt (geschätzt) – massgebend ist der Tacho."
                 : "Letzter abgelesener Stand (Fahrt, km-Stand oder Tankvorgang).")
                .font(.footnote)
                .foregroundStyle(Color.neutralText)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            LabeledContent("Kilometerstand Beginn", value: "unbekannt")
        }
    }

    // MARK: Kilometerstand Ende

    private func odometer(start: RunningTripEnd.StartKm?, live: Double, check: RunningTripEnd.Check) -> some View {
        let suggestion = RunningTripEnd.suggestedEndKm(start: start?.km, liveKm: live)
        let placeholder: String = suggestion.map { "ca. \($0)" } ?? "km"
        return VStack(alignment: .leading, spacing: 8) {
            Label("Kilometerstand ablesen", systemImage: "gauge.with.dots.needle.67percent")
                .font(.headline)
            Text("Beim Anhalten den Tacho ablesen und eintragen: Die Fahrt wird beendet und der Stand als abgelesen "
                 + "in dieser Fahrt gespeichert.")
                .font(.footnote)
                .foregroundStyle(Color.neutralText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text("Kilometerstand Ende")
                Spacer(minLength: 8)
                TextField(placeholder, text: $input)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 140)
                    .accessibilityLabel("Kilometerstand Ende")
                Text("km").foregroundStyle(.secondary)
            }
            if let suggestion {
                Text("Schätzung: ca. " + Fmt.km(suggestion) + " (Beginn + GPS-Distanz) – nur ein Vorschlag, "
                     + "nicht abgelesen.")
                    .font(.footnote)
                    .foregroundStyle(Color.neutralText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = check.error {
                Label(error, systemImage: "xmark.octagon")
                    .font(.footnote)
                    .foregroundStyle(Color.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let warning = check.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.warningText.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .disabled(ending || !store.canWriteVehicle(vehicle.id))
    }

    // MARK: Beenden

    private func endButton(entered: Int?, check: RunningTripEnd.Check, start: RunningTripEnd.StartKm?) -> some View {
        let footer: String = entered == nil
            ? "Ohne Eingabe bleibt der Kilometerstand geschätzt – du kannst ihn danach beim Bestätigen eintragen."
            : "Der Stand wird als abgelesen in dieser Fahrt gespeichert. Danach Kategorie wählen und bestätigen."
        let hint: String = entered == nil
            ? "Beendet die Fahrt. Der Kilometerstand bleibt geschätzt."
            : "Beendet die Fahrt und speichert den Kilometerstand Ende als abgelesen."
        return VStack(spacing: 8) {
            Button {
                onEnd(start?.km)
            } label: {
                HStack(spacing: 8) {
                    if ending {
                        ProgressView()
                    } else {
                        Image(systemName: "stop.fill")
                    }
                    Text("Fahrt beenden").lineLimit(1).minimumScaleFactor(0.8)
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .tint(Color(red: 0.70, green: 0.11, blue: 0.10))
            .disabled(ending || !check.isValid || (AppMode.isDemo && !preview) || !store.canWriteVehicle(vehicle.id))
            .accessibilityHint(Text(hint))
            Text(footer)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Zeile «Fahrt läuft …» oben in der Fahrtenliste des Fahrzeugs: öffnet «Fahrten bestätigen» auf der Seite der
/// laufenden Fahrt (Kilometerstand eintragen, beenden). Nur für die eigene Aufzeichnung im Fahrzeugbuch der Fahrt.
@MainActor
struct RunningTripLink: View {
    @Environment(TenantStore.self) private var store
    @Environment(TripCoordinator.self) private var coordinator
    let vehicle: Vehicle
    let onOpen: () -> Void

    init(vehicle: Vehicle, onOpen: @escaping () -> Void) {
        self.vehicle = vehicle
        self.onOpen = onOpen
    }

    var body: some View {
        if store.canWriteVehicle(vehicle.id)
            && coordinator.runningTripId(vehicleId: vehicle.id, tenant: store.tenant.slug) != nil {
            Section {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        Image(systemName: "record.circle")
                            .font(.title3)
                            .foregroundStyle(Color.dangerText)
                            .symbolEffect(.pulse)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(RunningTripText.title(since: coordinator.recordingStartedAt,
                                                       liveKm: coordinator.liveDistanceKm))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("Kilometerstand eintragen und Fahrt beenden")
                                .font(.footnote)
                                .foregroundStyle(Color.neutralText)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint(Text("Öffnet die laufende Fahrt"))
            }
        }
    }
}

/// Texte der laufenden Fahrt.
enum RunningTripText {
    /// «Fahrt läuft seit 14:02 · 12,4 km (live)»
    static func title(since: Date?, liveKm: Double) -> String {
        var text = "Fahrt läuft"
        if let since { text += " seit " + Fmt.time(since) }
        return text + " · " + Fmt.kmD(liveKm) + " (live)"
    }

    /// «23 min» bzw. «1 h 05 min»
    static func duration(from start: Date, to now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(start) / 60))
        guard minutes >= 60 else { return "\(minutes) min" }
        return "\(minutes / 60) h " + String(format: "%02d", minutes % 60) + " min"
    }
}
