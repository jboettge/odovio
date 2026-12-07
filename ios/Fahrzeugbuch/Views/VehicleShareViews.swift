import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import UIKit
import VisionKit

// Fahrzeug teilen (Servermodus) – Vertrag: docs/FAHRZEUG-TEILEN.md.
// Verwalter: Einladung mit QR-Code/Link erzeugen, Einladungen und Freigaben verwalten.
// Eingeladene: QR-Code scannen bzw. Link einfügen → Vorschau → Annehmen.

// MARK: QR-Code

/// QR-Code lokal mit Core Image erzeugen (keine externe Bibliothek, kein Netz).
enum QRCodeRenderer {
    static func image(for text: String, scale: CGFloat = 10) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: Teilen (Verwalter)

/// Fahrzeugdetail › «Teilen …»: Einladung erzeugen (Rolle, Gültigkeit, QR-Code, Link) sowie offene Einladungen
/// und aktive Freigaben widerrufen bzw. entziehen. Nur für Verwalter des Fahrzeugbuchs im Servermodus.
@MainActor
struct VehicleShareView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(TenantStore.self) private var store
    let vehicle: Vehicle

    @State private var role = "write"
    @State private var days = 7
    @State private var created: CreatedVehicleInvite?
    @State private var qrImage: UIImage?
    @State private var copied = false
    @State private var invites: [VehicleInviteInfo] = []
    @State private var shares: [VehicleShareInfo] = []
    @State private var loaded = false
    @State private var loading = false
    @State private var creating = false
    @State private var loadError: String?
    @State private var error: String?
    @State private var inviteToRevoke: VehicleInviteInfo?
    @State private var shareToRevoke: VehicleShareInfo?
    /// Nur Anzeige (Screenshots): Einladung, offene Einladungen und Freigaben vorgegeben, ohne Server
    private let isPreview: Bool

    init(vehicle: Vehicle, previewInvite: CreatedVehicleInvite? = nil, previewInvites: [VehicleInviteInfo]? = nil,
         previewShares: [VehicleShareInfo]? = nil) {
        self.vehicle = vehicle
        isPreview = previewInvite != nil || previewInvites != nil || previewShares != nil
        if let previewInvite {
            _role = State(initialValue: previewInvite.role)
            _created = State(initialValue: previewInvite)
            _qrImage = State(initialValue: QRCodeRenderer.image(for: previewInvite.url))
        }
        if isPreview {
            _invites = State(initialValue: previewInvites ?? [])
            _shares = State(initialValue: previewShares ?? [])
            _loaded = State(initialValue: true)
        }
    }

    private var slug: String { store.tenant.slug }
    private var copyTitle: String { copied ? "Link kopiert" : "Link kopieren" }

    var body: some View {
        Form {
            Section {
                Picker("Rolle", selection: $role) {
                    Text(ShareText.roleLabel("write")).tag("write")
                    Text(ShareText.roleLabel("read")).tag("read")
                }
                Stepper(value: $days, in: 1...7) {
                    LabeledContent("Gültig", value: days == 1 ? "1 Tag" : "\(days) Tage")
                }
                Button {
                    Task { await create() }
                } label: {
                    HStack {
                        Label("QR-Code erstellen", systemImage: "qrcode")
                        if creating { Spacer(); ProgressView() }
                    }
                }
                .disabled(creating)
            } header: {
                Text("Neue Einladung")
            } footer: {
                Text(ShareText.roleExplanation(role) + " Fahrten anderer Personen sieht die eingeladene Person nur "
                     + "mit Zeit und Kilometern. Der Code gilt einmal und höchstens 7 Tage.")
            }

            if let created {
                createdSection(created)
            }

            if let loadError {
                Section {
                    Label(loadError, systemImage: "wifi.exclamationmark")
                        .font(.subheadline)
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                if loaded && invites.isEmpty {
                    Text("Keine offenen Einladungen.").foregroundStyle(.secondary)
                }
                ForEach(invites) { invite in
                    inviteRow(invite)
                }
            } header: {
                HStack {
                    Text("Offene Einladungen")
                    if loading && !loaded { Spacer(); ProgressView() }
                }
            }

            Section {
                if loaded && shares.isEmpty {
                    Text("Mit niemandem geteilt.").foregroundStyle(.secondary)
                }
                ForEach(shares) { share in
                    shareRow(share)
                }
            } header: {
                Text("Geteilt mit")
            } footer: {
                Text("Entziehen wirkt sofort. Bereits erfasste Fahrten bleiben im Fahrzeugbuch.")
            }
        }
        .navigationTitle("Teilen")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !loaded && !isPreview { await reload() } }
        .refreshable { if !isPreview { await reload() } }
        .confirmationDialog("Einladung widerrufen?", isPresented: Binding(
            get: { inviteToRevoke != nil }, set: { if !$0 { inviteToRevoke = nil } }),
                            titleVisibility: .visible, presenting: inviteToRevoke) { invite in
            Button("Widerrufen", role: .destructive) {
                Task { await revoke(invite) }
            }
        } message: { _ in
            Text("Der QR-Code bzw. Link ist danach ungültig.")
        }
        .confirmationDialog("Freigabe entziehen?", isPresented: Binding(
            get: { shareToRevoke != nil }, set: { if !$0 { shareToRevoke = nil } }),
                            titleVisibility: .visible, presenting: shareToRevoke) { share in
            Button("Entziehen", role: .destructive) {
                Task { await revoke(share) }
            }
        } message: { share in
            Text("\(share.displayName) sieht «\(vehicle.name)» danach nicht mehr.")
        }
        .errorAlert($error)
    }

    // MARK: Bausteine

    @ViewBuilder
    private func createdSection(_ invite: CreatedVehicleInvite) -> some View {
        Section {
            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(12)
                    .background(Color.white)
                    .frame(maxWidth: 260)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .accessibilityLabel("QR-Code der Einladung für \(vehicle.name)")
            }
            LabeledContent("Rolle", value: ShareText.roleLabel(invite.role))
            if let expiry = invite.expiryDate {
                LabeledContent("Gültig bis", value: Fmt.dateTime(expiry))
            }
            if let url = invite.shareURL {
                ShareLink(item: url, subject: Text("Einladung: \(vehicle.name)"),
                          message: Text("Einladung zum Fahrzeug «\(vehicle.name)» in odovio")) {
                    Label("Link teilen", systemImage: "square.and.arrow.up")
                }
            }
            Button {
                UIPasteboard.general.string = invite.url
                copied = true
            } label: {
                Label(copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc")
            }
        } header: {
            Text("Einladung")
        } footer: {
            Text("Scannen mit der Kamera oder in odovio unter «+» › «Einladung scannen». Der Code ist nur jetzt "
                 + "sichtbar, gilt einmal und läuft ab – nur an die gewünschte Person weitergeben.")
        }
    }

    private func inviteRow(_ invite: VehicleInviteInfo) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                RoleTag(role: invite.role)
                if let expiry = invite.expiryDate {
                    Text("Gültig bis \(Fmt.dateTime(expiry))")
                        .font(.footnote)
                        .foregroundStyle(Color.neutralText)
                }
                if let by = invite.createdBy?.nilIfEmpty {
                    Text("Erstellt von \(by)").font(.footnote).foregroundStyle(Color.neutralText)
                }
            }
            Spacer()
            Button("Widerrufen", role: .destructive) { inviteToRevoke = invite }
                .buttonStyle(.borderless)
        }
        .accessibilityElement(children: .combine)
    }

    private func shareRow(_ share: VehicleShareInfo) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(share.displayName).font(.headline)
                HStack(spacing: 8) {
                    RoleTag(role: share.role)
                    if let since = share.createdDate {
                        Text("seit \(Fmt.day(since))").font(.footnote).foregroundStyle(Color.neutralText)
                    }
                }
            }
            Spacer()
            Button("Entziehen", role: .destructive) { shareToRevoke = share }
                .buttonStyle(.borderless)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Server

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let openInvites = try await settings.api.vehicleInvites(tenant: slug, vehicleId: vehicle.id)
            let activeShares = try await settings.api.vehicleShares(tenant: slug, vehicleId: vehicle.id)
            invites = openInvites
            shares = activeShares.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            loadError = nil
        } catch {
            loadError = "Einladungen und Freigaben nicht geladen: \(error.userMessage)"
        }
        loaded = true
    }

    private func create() async {
        guard !isPreview else { return }
        creating = true
        defer { creating = false }
        do {
            let invite = try await settings.api.createVehicleInvite(tenant: slug, vehicleId: vehicle.id,
                                                                    role: role, days: days)
            created = invite
            copied = false
            qrImage = QRCodeRenderer.image(for: invite.url)
            await reload()
        } catch {
            self.error = "Einladung nicht erstellt: \(error.userMessage)"
        }
    }

    private func revoke(_ invite: VehicleInviteInfo) async {
        guard !isPreview else { return }
        do {
            try await settings.api.revokeVehicleInvite(tenant: slug, vehicleId: vehicle.id, inviteId: invite.id)
            if created?.id == invite.id {
                created = nil
                qrImage = nil
            }
            await reload()
        } catch {
            self.error = "Einladung nicht widerrufen: \(error.userMessage)"
        }
    }

    private func revoke(_ share: VehicleShareInfo) async {
        guard !isPreview else { return }
        do {
            try await settings.api.revokeVehicleShare(tenant: slug, vehicleId: vehicle.id, shareId: share.id)
            await reload()
        } catch {
            self.error = "Freigabe nicht entzogen: \(error.userMessage)"
        }
    }
}

// MARK: Einladung annehmen

/// «Einladung scannen»: QR-Code (Kamera oder Foto) bzw. Link einfügen → Vorschau → Annehmen.
/// `token` vorbelegt, wenn die App über einen Einladungslink geöffnet wurde.
@MainActor
struct InviteFlowView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var token: String?
    /// Host eines https-Einladungslinks (Hinweis bei anderem Server)
    @State private var linkHost: String?
    @State private var input = ""
    @State private var message: String?
    @State private var preview: InvitePreview?
    @State private var loading = false
    @State private var accepting = false
    @State private var error: String?
    @State private var accepted: InviteAcceptResult?
    @State private var liveReady = false
    @State private var checkedCamera = false
    @State private var photoItem: PhotosPickerItem?
    /// Verschlüsseltes Fahrzeugbuch (Einladung mit `#k=` bzw. als verschlüsselt bekannt): Hinweis nach dem Annehmen
    @State private var encryptedInvite = false
    @State private var showE2ESetup = false
    /// Nur Anzeige (Screenshots): Vorschau vorgegeben, ohne Server
    private let isPreview: Bool

    init(token: String?, preview: InvitePreview? = nil) {
        _token = State(initialValue: token)
        _preview = State(initialValue: preview)
        isPreview = preview != nil
    }

    private var closeTitle: String { accepted == nil ? "Abbrechen" : "Fertig" }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Einladung")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(closeTitle) { dismiss() }
                    }
                }
        }
        .task(id: token) { await loadPreview() }
        // Einladungsgeheimnis nur so lange wie dieses Blatt im Speicher
        .onDisappear { E2EService.shared.rememberInviteSecret(nil) }
        .sheet(isPresented: $showE2ESetup) {
            E2ESetupView(purpose: .newAccount).environment(settings)
        }
    }

    @ViewBuilder
    private var content: some View {
        if settings.isLocal {
            ContentUnavailableView {
                Label("Nur mit Server", systemImage: "server.rack")
            } description: {
                Text(ShareText.localOnly + " Ein geteiltes Fahrzeug liegt im Fahrzeugbuch des Eigentümers auf "
                     + "dessen Server.")
            }
        } else if !settings.isConfigured || !settings.auth.isLoggedIn {
            ContentUnavailableView {
                Label("Anmeldung nötig", systemImage: "person.crop.circle.badge.exclamationmark")
            } description: {
                Text("Bitte zuerst am Server anmelden. Die Einladung wird danach angezeigt.")
            }
        } else if let accepted {
            acceptedView(accepted)
        } else if token != nil {
            previewForm
        } else {
            scanView
        }
    }

    // MARK: Scannen / Einfügen

    private var scanView: some View {
        VStack(spacing: 0) {
            if liveReady {
                QRDataScanner { payload in handle(payload, fromScanner: true) }
                    .ignoresSafeArea(edges: .bottom)
            } else {
                ContentUnavailableView {
                    Label("Kamera-Scan nicht verfügbar", systemImage: "qrcode.viewfinder")
                } description: {
                    Text(checkedCamera
                         ? "Link einfügen oder ein Bildschirmfoto des QR-Codes aus der Mediathek wählen."
                         : "Kamera wird vorbereitet …")
                }
            }
            VStack(spacing: 10) {
                if let message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    TextField("Link einfügen", text: $input)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { handle(input, fromScanner: false) }
                    Button("Weiter") { handle(input, fromScanner: false) }
                        .disabled(input.trimmed.isEmpty)
                }
                HStack {
                    PasteButton(payloadType: String.self) { strings in
                        let text = strings.first ?? ""
                        Task { @MainActor in handle(text, fromScanner: false) }
                    }
                    .labelStyle(.titleAndIcon)
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("Aus Foto", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                }
                Text("Den QR-Code bzw. Link erhältst du vom Verwalter des Fahrzeugbuchs.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .background(.bar)
        }
        .task {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            liveReady = DataScannerViewController.isSupported && DataScannerViewController.isAvailable
            checkedCamera = true
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                photoItem = nil
                guard let data, let image = UIImage(data: data) else {
                    message = "Das Foto konnte nicht geladen werden."
                    return
                }
                let codes = QRImageDecoder.decode(image)
                if let code = codes.first(where: { InviteLink.token(from: $0) != nil }) {
                    handle(code, fromScanner: false)
                } else {
                    message = codes.isEmpty ? "Kein QR-Code im Foto gefunden."
                        : "Der QR-Code enthält keine Einladung."
                }
            }
        }
    }

    private func handle(_ payload: String, fromScanner: Bool) {
        guard token == nil else { return }   // Scanner meldet denselben Code mehrfach
        guard let found = InviteLink.token(from: payload) else {
            message = fromScanner ? "Dieser QR-Code ist keine Einladung." : "Kein gültiger Einladungslink."
            return
        }
        message = nil
        linkHost = InviteLink.webHost(in: payload)
        if let secret = InviteLink.keySecret(from: payload) { E2EService.shared.rememberInviteSecret(secret) }
        token = found
    }

    // MARK: Vorschau / Annehmen

    private var serverHost: String { ServerLink.host(settings.serverURL).lowercased() }

    /// Link eines anderen Hosts als des eingerichteten Servers (z. B. Einladung eines anderen Servers).
    private var hostMismatch: String? {
        guard let linkHost, !serverHost.isEmpty else { return nil }
        let strip: (String) -> String = { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        return strip(linkHost) == strip(serverHost) ? nil : linkHost
    }

    private var previewForm: some View {
        Form {
            if loading && preview == nil {
                Section {
                    HStack { Text("Lade Einladung …"); Spacer(); ProgressView() }
                }
            }
            if let preview {
                Section {
                    LabeledContent("Fahrzeug", value: preview.vehicle.title)
                    LabeledContent("Fahrzeugbuch", value: preview.tenant.title)
                    LabeledContent("Rolle") { RoleTag(role: preview.role) }
                    if let expiry = preview.expiryDate {
                        LabeledContent("Gültig bis", value: Fmt.dateTime(expiry))
                    }
                } header: {
                    Text("Einladung")
                } footer: {
                    Text(ShareText.roleExplanation(preview.role))
                }
                if preview.isMember {
                    Section {
                        Label("Du bist bereits Mitglied dieses Fahrzeugbuchs – das Fahrzeug ist schon in deiner App.",
                              systemImage: "info.circle")
                            .foregroundStyle(Color.infoText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Section {
                        if preview.isAlreadyShared {
                            Label("Das Fahrzeug ist bereits mit dir geteilt; Annehmen übernimmt die neue Rolle.",
                                  systemImage: "info.circle")
                                .font(.subheadline)
                                .foregroundStyle(Color.infoText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button {
                            Task { await accept() }
                        } label: {
                            HStack {
                                Label("Annehmen", systemImage: "checkmark.circle")
                                if accepting { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(accepting)
                    } footer: {
                        Text("Deine Fahrten mit diesem Fahrzeug landen im Fahrzeugbuch des Eigentümers und sind dort "
                             + "vollständig sichtbar (Ziel, Zweck). Andere Fahrer sehen davon nur Zeit und Kilometer.")
                    }
                }
            }
            if let hostMismatch {
                Section {
                    Label("Der Link stammt von «\(hostMismatch)», die App ist mit «\(serverHost)» verbunden. "
                          + "Einladungen gelten nur auf ihrem eigenen Server.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Andere Einladung scannen") { reset() }
                }
            }
        }
    }

    private func acceptedView(_ result: InviteAcceptResult) -> some View {
        let vehicleName = preview?.vehicle.title ?? "Das Fahrzeug"
        let tenantName = preview?.tenant.title ?? result.tenant.title
        let e2e = E2EService.shared
        return ContentUnavailableView {
            Label("Fahrzeug hinzugefügt", systemImage: "checkmark.circle.fill")
        } description: {
            Text("«\(vehicleName)» aus «\(tenantName)» erscheint in der Fahrzeugliste unter «Geteilte Fahrzeuge».")
            if encryptedInvite {
                Text(e2e.accountState == .notSetUp
                     ? "Das Fahrzeugbuch ist Ende-zu-Ende-verschlüsselt. Richte zuerst deine Verschlüsselung ein; "
                       + "danach wartet es auf Freigabe durch Verwalter."
                     : "Das Fahrzeugbuch ist Ende-zu-Ende-verschlüsselt – wartet auf Freigabe durch Verwalter. "
                       + "Sobald dir die Schlüssel zugeteilt sind, erscheinen die Einträge.")
            }
        } actions: {
            if encryptedInvite && e2e.accountState == .notSetUp {
                Button("Verschlüsselung einrichten") { showE2ESetup = true }
                    .buttonStyle(.borderedProminent)
                Button("Fahrzeug anzeigen") { open(result) }
            } else {
                Button("Fahrzeug anzeigen") { open(result) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func reset() {
        token = nil
        linkHost = nil
        preview = nil
        error = nil
        input = ""
    }

    private func loadPreview() async {
        guard !isPreview else { return }
        guard let token, !settings.isLocal, settings.isConfigured, settings.auth.isLoggedIn else { return }
        loading = true
        defer { loading = false }
        preview = nil
        error = nil
        do {
            preview = try await settings.api.invitePreview(token: token)
        } catch {
            self.error = ShareText.inviteError(error)
        }
    }

    private func accept() async {
        guard let token, !isPreview else { return }
        accepting = true
        defer { accepting = false }
        do {
            let result = try await settings.api.acceptInvite(token: token)
            await settings.loadTenants()   // geteiltes Fahrzeug aus /api/me übernehmen
            await noteEncryption(result.tenant.slug)
            accepted = result
        } catch {
            self.error = ShareText.inviteError(error)
        }
    }

    /// Einladung zu einem verschlüsselten Fahrzeugbuch: Das Geheimnis (`#k=`) bleibt ungenutzt, weil der Server
    /// (noch) keinen Endpunkt für Einladungs-Schlüsselpakete hat (Lücke, docs/TESTFLIGHT.md) – die Schlüssel kommen
    /// per Zuteilung eines Verwalters. Geheimnis sofort verwerfen.
    private func noteEncryption(_ slug: String) async {
        let e2e = E2EService.shared
        let hadSecret = e2e.inviteSecret != nil
        e2e.rememberInviteSecret(nil)
        guard hadSecret || e2e.isEncrypted(slug) else { return }
        encryptedInvite = true
        e2e.setMode(.encrypted, for: slug)
        e2e.markAwaitingGrant(slug)
        await e2e.refreshAccount(api: settings.api, sub: E2EService.currentSub)
    }

    /// Blatt schliessen und das geteilte Fahrzeug öffnen (Fahrzeugbuch-Wechsel nach dem Schliessen).
    private func open(_ result: InviteAcceptResult) {
        let slug = result.tenant.slug
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if let tenant = settings.allTenants.first(where: { $0.slug == slug }) {
                settings.selectTenant(tenant)
            }
        }
    }
}

// MARK: Fremde Fahrt

/// Fahrt einer anderen Person beim geteilten Fahrzeug (vom Server maskiert): nur Zeit und Kilometer.
struct ForeignTripView: View {
    let trip: Trip

    var body: some View {
        Form {
            Section {
                LabeledContent("Fahrer", value: trip.driverName?.nilIfEmpty ?? "Andere Person")
                if let start = trip.startDate {
                    LabeledContent("Beginn", value: Fmt.dateTime(start))
                }
                if let end = trip.endDate {
                    LabeledContent("Ende", value: Fmt.dateTime(end))
                }
                if let km = trip.kmStart {
                    LabeledContent("km-Stand Beginn", value: KmText.value(km, estimated: trip.kmEstimated))
                }
                if let km = trip.kmEnd {
                    LabeledContent("km-Stand Ende", value: KmText.value(km, estimated: trip.kmEstimated))
                }
                LabeledContent("Distanz", value: KmText.distance(trip))
            } footer: {
                Text("Beim geteilten Fahrzeug zeigen Fahrten anderer Personen nur Zeit und Kilometer (lückenlose "
                     + "km-Kette). Ziel, Zweck und Route sehen nur der Fahrer und das Fahrzeugbuch des Eigentümers. "
                     + "Die Fahrt kann hier weder geändert noch storniert werden.")
            }
        }
        .navigationTitle(VehicleScope.foreignTripTitle(driverName: trip.driverName))
        .navigationBarTitleDisplayMode(.inline)
    }
}
