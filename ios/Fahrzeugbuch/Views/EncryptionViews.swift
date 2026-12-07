import SwiftUI

// Ende-zu-Ende-Verschlüsselung (Variante B) – Einrichtung, Entsperren, Status (docs/KONZEPT-E2E.md, KRYPTO-SPEC.md).
// Schlüssel und Codes werden nie geloggt; der Wiederherstellungscode steht nur im Speicher dieser Ansichten und im
// (temporären, beim Schliessen gelöschten) Notfallblatt-PDF.

enum E2EText {
    static let title = "Verschlüsselung"

    static func error(_ error: Error) -> String {
        if let c = error as? CryptoV1Error {
            switch c {
            case .recoveryCodeInvalid:
                return "Der Wiederherstellungscode ist ungültig – bitte alle 55 Zeichen (11 Gruppen) prüfen."
            case .decryptionFailed:
                return "Der Code passt nicht zu deinem Konto."
            case .accountKeyInvalid:
                return "Die entsperrten Schlüssel passen nicht zu den hinterlegten Kontoschlüsseln."
            default:
                break
            }
        }
        if let p = error as? PasskeyPRF.Failure { return p.errorDescription ?? "Passkey fehlgeschlagen." }
        if let api = error as? APIError, api.status == 409, api.message.contains("Kontoschl") {
            return "Für dein Konto sind bereits Schlüssel hinterlegt – bitte entsperren statt neu einrichten."
        }
        return error.userMessage
    }
}

/// Notfallblatt mit dem Wiederherstellungscode (PDF über die vorhandenen Berichts-Helfer).
enum RecoverySheet {
    static func document(code: String, userName: String?, date: Date = Date()) -> ReportDocument {
        let groups = E2EUnlock.groups(code)
        let rows = groups.enumerated().map { [String($0.offset + 1), $0.element] }
        var subtitle = ["Ende-zu-Ende-Verschlüsselung deiner Fahrzeugbücher"]
        if let userName = userName?.nilIfEmpty { subtitle.append("Konto: \(userName)") }
        subtitle.append("erstellt \(Fmt.dateTime(date))")
        return ReportDocument(
            title: "Notfallblatt – Wiederherstellungscode",
            subtitle: subtitle,
            landscape: false,
            blocks: [
                .paragraph("Mit diesem Code entsperrst du deine Schlüssel auf einem neuen oder zurückgesetzten Gerät. "
                           + "Ohne Code und ohne Passkey kann niemand deine verschlüsselten Einträge wiederherstellen – "
                           + "auch der Betreiber des Servers nicht."),
                .heading("Wiederherstellungscode"),
                .paragraph(groups.joined(separator: "  ")),
                .table(ReportTable(headers: ["Gruppe", "Zeichen"], rows: rows, widths: [20, 80])),
                .heading("Aufbewahren"),
                .paragraph("• Ausdrucken und an einem sicheren Ort ablegen (z. B. bei wichtigen Unterlagen)."),
                .paragraph("• Nicht als Foto oder Datei in einer Cloud speichern und niemandem weitergeben."),
                .paragraph("• Ein neuer Code (Einstellungen › Verschlüsselung) ersetzt diesen – dann dieses Blatt "
                           + "vernichten."),
                .small("Gross-/Kleinschreibung und Bindestriche spielen keine Rolle; O gilt als 0, I und L als 1."),
            ],
            footer: "Odovio · Notfallblatt · vertraulich",
            fileName: "Fahrzeugbuch_Notfallblatt")
    }
}

/// Welches Blatt der Verschlüsselung gezeigt wird.
enum E2ESheet: String, Identifiable {
    case setup
    case newCode
    case unlock
    var id: String { rawValue }

    @MainActor @ViewBuilder var view: some View {
        switch self {
        case .setup: E2ESetupView(purpose: .newAccount)
        case .newCode: E2ESetupView(purpose: .newRecoveryCode)
        case .unlock: E2EUnlockView()
        }
    }
}

// MARK: - Einrichtung / neuer Wiederherstellungscode

@MainActor
struct E2ESetupView: View {
    enum Purpose { case newAccount, newRecoveryCode }
    private enum Step { case intro, code, confirm, done }

    let purpose: Purpose
    /// In einer bestehenden Navigation (aus «Entsperren» aufgerufen): ohne eigenen NavigationStack
    var embedded = false
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .intro
    @State private var setup: E2EUnlock.Setup?
    @State private var pdfURL: URL?
    @State private var challenge: [Int] = []
    @State private var inputs: [String] = ["", ""]
    @State private var busy = false
    @State private var error: String?
    @State private var passkeyAdded = false

    private var service: E2EService { E2EService.shared }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
                .interactiveDismissDisabled(busy || step == .confirm)
        }
    }

    private var content: some View {
        Form {
            switch step {
            case .intro: intro
            case .code: codeStep
            case .confirm: confirmStep
            case .done: doneStep
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle(purpose == .newAccount ? "Verschlüsselung einrichten" : "Neuer Code")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(step == .done ? "Fertig" : "Abbrechen") { close() }
                    .disabled(busy)
            }
        }
        .navigationBarBackButtonHidden(embedded && (busy || step != .intro))
        .onDisappear { removePDF() }
    }

    // MARK: Schritte

    @ViewBuilder
    private var intro: some View {
        Section {
            Text(purpose == .newAccount
                 ? "Deine Einträge werden auf deinen Geräten verschlüsselt. Der Server speichert nur verschlüsselte "
                   + "Daten und kann sie nicht lesen."
                 : "Der neue Wiederherstellungscode ersetzt den bisherigen. Der alte Code funktioniert danach nicht mehr.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Du erhältst gleich einen Wiederherstellungscode (11 Gruppen à 5 Zeichen). Bewahre ihn sicher auf – "
                 + "ohne ihn (oder einen Passkey) kommst du auf einem neuen Gerät nicht mehr an deine Daten.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Section {
            Button {
                generate()
            } label: {
                Label("Code erzeugen", systemImage: "key.horizontal")
            }
        }
    }

    @ViewBuilder
    private var codeStep: some View {
        if let setup {
            Section {
                let groups = setup.groups
                ForEach(groups.indices, id: \.self) { i in
                    LabeledContent {
                        Text(groups[i])
                            .font(.title3.monospaced().weight(.semibold))
                            .privacySensitive()
                    } label: {
                        Text("Gruppe \(i + 1)")
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Dein Wiederherstellungscode")
            } footer: {
                Text("Schreibe den Code ab oder sichere das Notfallblatt (drucken bzw. in Dateien auf einem "
                     + "Datenträger ablegen). Nicht als Bildschirmfoto in der Cloud speichern.")
            }
            Section {
                if let pdfURL {
                    ShareLink(item: pdfURL) {
                        Label("Notfallblatt (PDF) sichern oder drucken", systemImage: "printer")
                    }
                }
                Button {
                    challenge = E2EUnlock.challenge(groupCount: setup.groups.count)
                    inputs = ["", ""]
                    error = nil
                    step = .confirm
                } label: {
                    Label("Ich habe den Code notiert", systemImage: "checkmark")
                }
            }
        }
    }

    @ViewBuilder
    private var confirmStep: some View {
        Section {
            ForEach(Array(challenge.enumerated()), id: \.offset) { pos, index in
                TextField("Gruppe \(index + 1)", text: $inputs[pos])
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .disabled(busy)
            }
        } header: {
            Text("Code bestätigen")
        } footer: {
            Text("Gib zur Kontrolle die Gruppen \(challenge.map { String($0 + 1) }.joined(separator: " und ")) "
                 + "aus deinem Notfallblatt ein.")
        }
        Section {
            Button {
                Task { await confirm() }
            } label: {
                HStack {
                    Label("Bestätigen", systemImage: "checkmark.shield")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || inputs.contains { $0.trimmed.isEmpty })
            Button("Code nochmals anzeigen") {
                error = nil
                step = .code
            }
            .disabled(busy)
        }
    }

    @ViewBuilder
    private var doneStep: some View {
        Section {
            Label(purpose == .newAccount ? "Verschlüsselung eingerichtet" : "Neuer Wiederherstellungscode hinterlegt",
                  systemImage: "checkmark.seal.fill")
                .foregroundStyle(Color.successText)
            Text("Bewahre das Notfallblatt sicher auf. Die Schlüssel liegen im Schlüsselbund dieses Geräts "
                 + "(nicht in iCloud).")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if PasskeyPRF.isAvailable && purpose == .newAccount {
            Section {
                if passkeyAdded {
                    Label("Passkey hinzugefügt", systemImage: "person.badge.key.fill")
                        .foregroundStyle(Color.successText)
                } else {
                    Button {
                        Task { await addPasskey() }
                    } label: {
                        HStack {
                            Label("Passkey hinzufügen", systemImage: "person.badge.key")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy)
                }
            } footer: {
                Text("Empfohlen: Mit einem Passkey entsperrst du deine Schlüssel auf weiteren Geräten ohne den Code.")
            }
        }
    }

    // MARK: Aktionen

    private func generate() {
        guard let sub = E2EService.currentSub else {
            error = "Bitte zuerst anmelden."
            return
        }
        do {
            let s = try purpose == .newAccount ? E2EUnlock.makeSetup(sub: sub) : service.newRecoverySetup(sub: sub)
            setup = s
            removePDF()
            pdfURL = try? LocalReports.pdf(RecoverySheet.document(code: s.code, userName: settings.auth.userName))
            error = nil
            step = .code
        } catch {
            self.error = E2EText.error(error)
        }
    }

    private func confirm() async {
        guard let setup, let sub = E2EService.currentSub else { return }
        let wrong = challenge.enumerated().first { pos, index in
            !E2EUnlock.confirmGroup(code: setup.code, index: index, input: inputs[pos])
        }
        if let wrong {
            error = "Gruppe \(wrong.element + 1) stimmt nicht – bitte im Notfallblatt nachsehen."
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await service.completeRecovery(setup, newAccount: purpose == .newAccount, api: settings.api, sub: sub)
            error = nil
            step = .done
            removePDF()
        } catch {
            self.error = E2EText.error(error)
        }
    }

    private func addPasskey() async {
        guard let sub = E2EService.currentSub else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.addPasskey(userName: settings.auth.userName ?? "Odovio", api: settings.api, sub: sub)
            passkeyAdded = true
            error = nil
        } catch PasskeyPRF.Failure.cancelled {
            error = nil
        } catch {
            self.error = E2EText.error(error)
        }
    }

    private func close() {
        removePDF()
        if step == .done {
            Task { await settings.store?.sync() }
        }
        dismiss()
    }

    private func removePDF() {
        if let pdfURL { try? FileManager.default.removeItem(at: pdfURL) }
        pdfURL = nil
    }
}

// MARK: - Entsperren

@MainActor
struct E2EUnlockView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    /// Einmal «nicht eingerichtet» gesehen → Einrichtung anbieten (bleibt, auch wenn die Einrichtung den Zustand
    /// unterwegs auf «entsperrt» setzt, sonst verschwände die laufende Einrichtung)
    @State private var needsSetup = false

    private var service: E2EService { E2EService.shared }
    private var codeComplete: Bool { E2EUnlock.normalize(code).count == 55 }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Deine Fahrzeugbücher sind Ende-zu-Ende-verschlüsselt. Entsperre deine Schlüssel auf diesem "
                         + "Gerät mit einem Passkey oder deinem Wiederherstellungscode.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if needsSetup {
                    Section {
                        Label("Für dein Konto ist noch keine Verschlüsselung eingerichtet.", systemImage: "info.circle")
                            .foregroundStyle(Color.infoText)
                        NavigationLink("Verschlüsselung einrichten") {
                            E2ESetupView(purpose: .newAccount, embedded: true)
                        }
                    }
                } else {
                    if PasskeyPRF.isAvailable && !service.passkeyBlobs.isEmpty {
                        Section {
                            Button {
                                Task { await unlockPasskey() }
                            } label: {
                                Label("Mit Passkey entsperren", systemImage: "person.badge.key")
                            }
                            .disabled(busy)
                        }
                    }
                    Section {
                        TextField("XXXXX XXXXX XXXXX …", text: $code, axis: .vertical)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .lineLimit(2...4)
                            .disabled(busy)
                        Button {
                            Task { await unlockCode() }
                        } label: {
                            HStack {
                                Label("Entsperren", systemImage: "lock.open")
                                if busy { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(busy || !codeComplete)
                    } header: {
                        Text("Wiederherstellungscode")
                    } footer: {
                        Text("Der Code steht auf deinem Notfallblatt (11 Gruppen à 5 Zeichen).")
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Color.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .navigationTitle("Entsperren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                    .disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .onAppear {
            if service.accountState == .notSetUp { needsSetup = true }
            // Zurück aus der eingebetteten Einrichtung (abgeschlossen): nichts mehr zu entsperren
            if needsSetup && service.accountState == .unlocked { dismiss() }
        }
        .task {
            await service.refreshAccount(api: settings.api, sub: E2EService.currentSub)
            if service.accountState == .notSetUp { needsSetup = true }
        }
    }

    private func unlockCode() async {
        guard let sub = E2EService.currentSub else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.unlock(recoveryCode: E2EUnlock.normalize(code), api: settings.api, sub: sub)
            finished()
        } catch {
            self.error = E2EText.error(error)
        }
    }

    private func unlockPasskey() async {
        guard let sub = E2EService.currentSub else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.unlockWithPasskey(api: settings.api, sub: sub)
            finished()
        } catch PasskeyPRF.Failure.cancelled {
            error = nil
        } catch {
            self.error = E2EText.error(error)
        }
    }

    private func finished() {
        code = ""
        error = nil
        dismiss()
        Task { await settings.store?.sync() }
    }
}

// MARK: - Einstellungen

/// Abschnitt «Verschlüsselung» in den Einstellungen (Servermodus, angemeldet).
@MainActor
struct EncryptionSection: View {
    @Environment(AppSettings.self) private var settings
    @State private var sheet: E2ESheet?
    @State private var busy = false
    @State private var message: String?
    @State private var confirmRemove = false

    private var service: E2EService { E2EService.shared }

    var body: some View {
        Section {
            statusRows
            tenantRows
            if let text = message ?? service.lastMessage {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(Color.neutralText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(E2EText.title)
        } footer: {
            Text("Ende-zu-Ende: Einträge werden auf deinen Geräten verschlüsselt; Verwalter teilen die Schlüssel der "
                 + "Fahrzeugbücher zu. Die Schlüssel liegen nur im Schlüsselbund dieses Geräts.")
        }
        .task { await service.refreshAccount(api: settings.api, sub: E2EService.currentSub) }
        .sheet(item: $sheet) { s in
            s.view.environment(settings)
        }
        .confirmationDialog("Schlüssel von diesem Gerät entfernen?", isPresented: $confirmRemove,
                            titleVisibility: .visible) {
            Button("Entfernen", role: .destructive) { service.removeLocalKeys() }
        } message: {
            Text("Verschlüsselte Fahrzeugbücher sind danach auf diesem Gerät gesperrt, bis du sie mit dem "
                 + "Wiederherstellungscode oder einem Passkey wieder entsperrst.")
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        switch service.accountState {
        case .unknown:
            HStack { Text("Prüfe …"); Spacer(); ProgressView() }
        case .unavailable(let reason):
            Label(reason == "Server ohne Verschlüsselung" ? "Auf diesem Server nicht verfügbar" : reason,
                  systemImage: "lock.slash")
                .foregroundStyle(Color.neutralText)
        case .notSetUp:
            Label("Noch nicht eingerichtet", systemImage: "lock.open")
                .foregroundStyle(Color.neutralText)
            Button { sheet = .setup } label: { Label("Verschlüsselung einrichten", systemImage: "key.horizontal") }
        case .locked:
            Label("Auf diesem Gerät gesperrt", systemImage: "lock.fill")
                .foregroundStyle(Color.warningText)
            Button { sheet = .unlock } label: { Label("Entsperren", systemImage: "lock.open") }
        case .unlocked:
            Label("Entsperrt auf diesem Gerät", systemImage: "checkmark.shield.fill")
                .foregroundStyle(Color.successText)
            if !service.hasRecoveryBlob {
                Label("Kein Wiederherstellungscode hinterlegt", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.warningText)
                Button { sheet = .newCode } label: { Label("Wiederherstellungscode erstellen", systemImage: "doc.text") }
            } else {
                Button { sheet = .newCode } label: {
                    Label("Neuen Wiederherstellungscode erstellen", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            LabeledContent("Passkeys", value: "\(service.passkeyBlobs.count)")
            if PasskeyPRF.isAvailable {
                Button {
                    Task { await addPasskey() }
                } label: {
                    HStack {
                        Label("Passkey hinzufügen", systemImage: "person.badge.key")
                        if busy { Spacer(); ProgressView() }
                    }
                }
                .disabled(busy)
            }
            if service.hasRecoveryBlob || !service.passkeyBlobs.isEmpty {
                Button("Schlüssel von diesem Gerät entfernen", role: .destructive) { confirmRemove = true }
            }
        }
    }

    @ViewBuilder
    private var tenantRows: some View {
        ForEach(settings.allTenants.filter { (service.mode($0.slug) ?? .plain) != .plain }) { t in
            LabeledContent {
                EncryptionStatusText(slug: t.slug)
            } label: {
                Label(settings.tenantLabel(t), systemImage: t.isVehicleScoped ? "car.2" : "book.closed")
            }
        }
    }

    private func addPasskey() async {
        guard let sub = E2EService.currentSub else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.addPasskey(userName: settings.auth.userName ?? "Odovio", api: settings.api, sub: sub)
            message = "Passkey hinzugefügt."
        } catch PasskeyPRF.Failure.cancelled {
            message = nil
        } catch {
            message = E2EText.error(error)
        }
    }
}

/// Kurzer Status eines Fahrzeugbuchs (Einstellungen).
struct EncryptionStatusText: View {
    let slug: String
    private var service: E2EService { E2EService.shared }

    var body: some View {
        switch service.mode(slug) {
        case .some(.migrating):
            Label("wird verschlüsselt", systemImage: "lock.rotation").foregroundStyle(Color.warningText)
        case .some(.encrypted):
            if service.awaitingGrant.contains(slug) {
                Label("wartet auf Freigabe", systemImage: "hourglass").foregroundStyle(Color.warningText)
            } else if let n = service.keyCounts[slug], n > 0 {
                Label("\(n) Schlüssel", systemImage: "lock.fill").foregroundStyle(Color.successText)
            } else {
                Label("verschlüsselt", systemImage: "lock.fill").foregroundStyle(Color.neutralText)
            }
        default:
            EmptyView()
        }
    }
}

// MARK: - Fahrzeugliste

/// Hinweise oben in der Fahrzeugliste: Umstellung läuft (schreibgeschützt), gesperrt, wartet auf Freigabe.
/// Die Blätter (Einrichten/Entsperren) zeigt `E2EUnlockPrompt` (stabil, auch wenn dieser Hinweis verschwindet).
@MainActor
struct EncryptionBanner: View {
    @Environment(TenantStore.self) private var store

    private var service: E2EService { E2EService.shared }

    var body: some View {
        if store.isMigrating {
            Section {
                Label {
                    Text("«\(store.tenant.title)» wird gerade verschlüsselt – bis zum Abschluss schreibgeschützt. "
                         + "Deine Änderungen bleiben auf dem Gerät und werden danach übertragen.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock.rotation")
                }
                .foregroundStyle(Color.warningText)
            }
        } else if store.isEncrypted {
            switch service.accountState {
            case .notSetUp:
                Section {
                    Button { service.requestedSheet = .setup } label: {
                        Label("Verschlüsselt – richte deine Schlüssel ein, um Einträge zu lesen und zu erfassen.",
                              systemImage: "key.horizontal")
                    }
                }
            case .locked:
                Section {
                    Button { service.requestedSheet = .unlock } label: {
                        Label("Verschlüsselt – auf diesem Gerät entsperren", systemImage: "lock.fill")
                    }
                }
            case .unlocked where service.awaitingGrant.contains(store.tenant.slug):
                Section {
                    Label {
                        Text("Wartet auf Freigabe durch Verwalter – sobald dir die Schlüssel zugeteilt sind, "
                             + "erscheinen die Einträge.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "hourglass")
                    }
                    .foregroundStyle(Color.infoText)
                }
            default:
                EmptyView()
            }
        }
    }
}

/// Schloss in der Symbolleiste: Fahrzeugbuch ist Ende-zu-Ende-verschlüsselt (Tippen → Einstellungen).
@MainActor
struct EncryptionBadge: View {
    @Environment(TenantStore.self) private var store
    let action: () -> Void

    var body: some View {
        if store.isEncrypted {
            let ok = E2EService.shared.isUnlocked && !E2EService.shared.awaitingGrant.contains(store.tenant.slug)
            Button(action: action) {
                Image(systemName: ok ? "lock.fill" : "lock.trianglebadge.exclamationmark")
                    .foregroundStyle(ok ? Color.successText : Color.warningText)
            }
            .accessibilityLabel(ok ? "Ende-zu-Ende-verschlüsselt" : "Verschlüsselt – Schlüssel fehlen")
        }
    }
}

// MARK: - Entsperren auf Anfrage (428)

/// Blendet Einrichten/Entsperren ein, wenn der Server Schlüssel verlangt (428) oder ein Hinweis es anfordert, und
/// prüft den Kontostand, sobald ein Fahrzeugbuch als verschlüsselt erkannt ist. An einer stabilen Stelle (RootView)
/// angebracht, damit das Blatt bei Zustandswechseln (z. B. «entsperrt» mitten in der Einrichtung) offen bleibt.
struct E2EUnlockPrompt: ViewModifier {
    @Environment(AppSettings.self) private var settings

    private var active: Bool { !settings.isLocal && settings.auth.isLoggedIn }
    private var encryptedSlug: String? {
        guard active, let store = settings.store, store.isEncrypted || store.isMigrating else { return nil }
        return store.tenant.slug
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { active ? E2EService.shared.requestedSheet : nil },
                set: { E2EService.shared.requestedSheet = $0 })) { s in
                s.view.environment(settings)
            }
            .task(id: encryptedSlug) {
                guard encryptedSlug != nil, E2EService.shared.accountState == .unknown else { return }
                await E2EService.shared.refreshAccount(api: settings.api, sub: E2EService.currentSub)
            }
    }
}
