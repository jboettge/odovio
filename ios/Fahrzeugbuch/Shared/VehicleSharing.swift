import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Fahrzeug teilen (Servermodus) – Vertrag: docs/FAHRZEUG-TEILEN.md.
//
// Ein einzelnes Fahrzeug eines fremden Fahrzeugbuchs (Mandant des Eigentümers) wird für einen Benutzer
// freigegeben. Die App öffnet dafür einen `TenantStore` des fremden Mandanten mit Fahrzeug-Scope
// (`TenantInfo.vehicleScope`); der Server liefert dort nur die freigegebenen Fahrzeuge, fremde Fahrten maskiert.
// Diese Datei enthält nur reine Logik und die Server-Modelle (Unit-Tests ohne UI).

// MARK: Geteilte Fahrzeuge (`GET /api/me` › `shared_vehicles`)

/// Freigabe eines Fahrzeugs aus einem fremden Fahrzeugbuch.
struct SharedVehicle: Codable, Hashable, Identifiable {
    /// Slug des Fahrzeugbuchs (Mandant des Eigentümers)
    var tenant: String
    var tenantName: String?
    var vehicleId: String
    var vehicleName: String?
    /// "write" | "read"
    var role: String

    enum CodingKeys: String, CodingKey { case tenant, tenantName, vehicleId, vehicleName, role }

    init(tenant: String, tenantName: String? = nil, vehicleId: String, vehicleName: String? = nil,
         role: String = "read") {
        self.tenant = tenant
        self.tenantName = tenantName
        self.vehicleId = vehicleId
        self.vehicleName = vehicleName
        self.role = role
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tenant: try c.decode(String.self, forKey: .tenant),
                  tenantName: c.lenientString(.tenantName),
                  vehicleId: c.lenientString(.vehicleId) ?? c.lenientInt(.vehicleId).map(String.init) ?? "",
                  vehicleName: c.lenientString(.vehicleName),
                  role: c.lenientString(.role) ?? "read")
    }

    var id: String { ref }
    var canWrite: Bool { role == "write" || role == "admin" }
    var displayVehicle: String { vehicleName?.nilIfEmpty ?? "Fahrzeug" }
    var displayTenant: String { tenantName?.nilIfEmpty ?? tenant }
    /// Fahrzeugreferenz mit Mandant (Zuordnung für Automatik, CarPlay, Bluetooth, Kurzbefehl)
    var ref: String { VehicleRef(tenant: tenant, vehicleId: vehicleId).stored }
}

// MARK: Fahrzeugreferenz (Mandant + Fahrzeug)

/// Fahrzeug der Automatik (Gerät, «Fahrzeug für CarPlay», Kurzbefehl «Auto verbunden»).
///
/// Gespeichert als Text, damit bestehende Zuordnungen gültig bleiben: eine blosse Fahrzeug-ID gilt für das
/// geöffnete Fahrzeugbuch (bisheriges Verhalten); `<mandant>/<fahrzeug-id>` bezeichnet ein Fahrzeug eines
/// bestimmten Fahrzeugbuchs (geteilte Fahrzeuge – die Fahrt landet im Fahrzeugbuch des Eigentümers).
/// Slugs und Fahrzeug-IDs enthalten nie «/» (beide sind Pfadteile der API).
struct VehicleRef: Equatable, Hashable {
    /// `nil` = geöffnetes Fahrzeugbuch
    var tenant: String?
    var vehicleId: String

    init(tenant: String?, vehicleId: String) {
        self.tenant = tenant?.nilIfEmpty
        self.vehicleId = vehicleId
    }

    /// Gespeicherten Text lesen; `nil` bei leerem bzw. unvollständigem Wert.
    init?(_ stored: String?) {
        guard let text = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if let slash = text.firstIndex(of: "/") {
            let tenant = String(text[..<slash])
            let vehicle = String(text[text.index(after: slash)...])
            guard !tenant.isEmpty, !vehicle.isEmpty, !vehicle.contains("/") else { return nil }
            self.tenant = tenant
            self.vehicleId = vehicle
        } else {
            self.tenant = nil
            self.vehicleId = text
        }
    }

    var stored: String { tenant.map { "\($0)/\(vehicleId)" } ?? vehicleId }

    /// Fahrzeug-ID, falls die Referenz zum Fahrzeugbuch `slug` gehört (ohne Mandant: immer).
    func vehicleId(in slug: String) -> String? {
        tenant == nil || tenant == slug ? vehicleId : nil
    }

    /// Verweist auf ein anderes als das geöffnete Fahrzeugbuch?
    func isOtherTenant(than slug: String?) -> Bool {
        guard let tenant else { return false }
        return tenant != slug
    }
}

// MARK: Fahrzeug-Scope

/// Regeln für geteilte Fahrzeuge (Fahrzeug-Scope eines fremden Fahrzeugbuchs).
enum VehicleScope {
    /// Bereiche der App, die im Fahrzeug-Scope ausgeblendet bzw. gesperrt sind.
    enum Area: CaseIterable {
        /// Orte, Kunden, Regeln, Materialstamm, Steuerparameter
        case masterData
        case members
        case activity
        case monthClose
        /// Jahresbericht/Steuerposten
        case taxReport
        case integrity
        /// Fahrzeug anlegen, ändern, stornieren
        case vehicleEdit
        /// Fahrzeug teilen (Einladungen, Freigaben) – nur Verwalter des eigenen Fahrzeugbuchs
        case sharing
        /// Fahrtenbuch-PDF/CSV je Fahrzeug (fremde Fahrten maskiert)
        case reports
        /// Eigene Fahrten, Tanken, Wartungen, km-Stände erfassen
        case recordEntries
    }

    /// Ist der Bereich verfügbar? `scoped` = Fahrzeug-Scope (nur Freigabe, keine Mitgliedschaft).
    static func allows(_ area: Area, scoped: Bool, role: String) -> Bool {
        let canWrite = role == "write" || role == "admin"
        switch area {
        case .reports:
            return true
        case .recordEntries:
            return canWrite
        case .vehicleEdit:
            return canWrite && !scoped
        case .sharing:
            return role == "admin" && !scoped
        case .masterData, .members, .activity, .monthClose, .taxReport, .integrity:
            return !scoped
        }
    }

    /// Geteilte Fahrzeuge je fremdem Fahrzeugbuch als Mandant mit Fahrzeug-Scope (Reihenfolge wie geliefert).
    /// Fahrzeugbücher mit Mitgliedschaft entfallen – Mitglieder haben vollen Zugriff (Vertrag).
    /// Rolle: «write», sobald ein Fahrzeug des Fahrzeugbuchs bearbeitet werden darf (der Server prüft je Fahrzeug).
    static func tenants(_ shared: [SharedVehicle], memberSlugs: Set<String>) -> [TenantInfo] {
        var order: [String] = []
        var groups: [String: [SharedVehicle]] = [:]
        for s in shared where !s.tenant.isEmpty && !s.vehicleId.isEmpty && !memberSlugs.contains(s.tenant) {
            if groups[s.tenant] == nil { order.append(s.tenant) }
            groups[s.tenant, default: []].append(s)
        }
        return order.map { slug in
            let list = groups[slug] ?? []
            let role = list.contains(where: \.canWrite) ? "write" : "read"
            let ids = Array(Set(list.map(\.vehicleId))).sorted()
            let name = list.compactMap { $0.tenantName?.nilIfEmpty }.first
            // Gemischte Rollen: Schreibrecht prüft der Server je Fahrzeug – die App sperrt Lese-Fahrzeuge selbst
            let writable = Set(list.filter(\.canWrite).map(\.vehicleId))
            let readOnly = role == "write" ? ids.filter { !writable.contains($0) } : []
            return TenantInfo(slug: slug, role: role, vehicleScope: ids, name: name,
                              readOnlyVehicles: readOnly.isEmpty ? nil : readOnly)
        }
    }

    /// Eintrag im Fahrzeugbuch-Wechsel: «Geteilt: Golf (Firma AG)».
    static func switcherLabel(vehicleNames: [String], tenantName: String) -> String {
        let names = vehicleNames.compactMap { $0.nilIfEmpty }
        let vehicles = names.isEmpty ? "Fahrzeug" : names.joined(separator: ", ")
        return "Geteilt: \(vehicles) (\(tenantName))"
    }

    /// Vergleichswert des Scopes (Wechsel → vollständiger Abgleich); `nil` = Mitglied.
    static func signature(_ tenant: TenantInfo) -> String? {
        tenant.vehicleScope.map { Array(Set($0)).sorted().joined(separator: ",") }
    }

    /// Fahrt einer anderen Person im Fahrzeug-Scope (vom Server maskiert). Ohne bekannte eigene `sub` gilt jede
    /// Fahrt als fremd (nichts ändern, was dem Benutzer evtl. nicht gehört).
    static func isForeignTrip(driverSub: String?, mySub: String?, scoped: Bool) -> Bool {
        guard scoped else { return false }
        guard let mySub = mySub?.nilIfEmpty else { return true }
        return driverSub?.nilIfEmpty != mySub
    }

    /// Bezeichnung einer fremden Fahrt statt Strecke: «Fahrt von Anna».
    static func foreignTripTitle(driverName: String?) -> String {
        if let name = driverName?.nilIfEmpty { return "Fahrt von \(name)" }
        return "Fahrt einer anderen Person"
    }

    /// Hinweis zu fremden Fahrten (Liste, Detail).
    static let foreignTripNote = "Nur Zeit und Kilometer sichtbar"
}

// MARK: Einladungslink

/// Einladung per QR-Code bzw. Link: `https://<server>/einladung/<token>` (QR-Inhalt, Web) oder
/// `fahrzeugbuch://einladung/<token>` (App-Link). Token: 32 Byte Zufall, base64url ohne Padding (43 Zeichen).
enum InviteLink {
    static let scheme = "fahrzeugbuch"
    static let pathSegment = "einladung"

    /// Token aus einem Link, einem eingefügten Text (z. B. Nachricht mit Link) oder dem blossen Token.
    static func token(from text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if isToken(raw) { return raw }
        if !raw.contains(where: \.isWhitespace), let url = URL(string: raw), let token = token(fromURL: url) {
            return token
        }
        // Link irgendwo im Text: erstes «einladung/<token>»
        var rest = Substring(raw)
        while let range = rest.range(of: pathSegment + "/", options: .caseInsensitive) {
            let candidate = String(rest[range.upperBound...].prefix(while: isTokenCharacter))
            if isToken(candidate) { return candidate }
            rest = rest[range.upperBound...]
        }
        return nil
    }

    /// Token aus einem App- bzw. https-Link; `nil` für andere Links (z. B. Einrichtungslink).
    static func token(fromURL url: URL) -> String? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased() else { return nil }
        let parts = comps.path.split(separator: "/").map(String.init)
        if scheme == Self.scheme {
            // fahrzeugbuch://einladung/<token>
            guard comps.host?.lowercased() == pathSegment, parts.count == 1, isToken(parts[0]) else { return nil }
            return parts[0]
        }
        guard scheme == "https" || scheme == "http", comps.host?.isEmpty == false,
              parts.count >= 2, parts[parts.count - 2].lowercased() == pathSegment,
              isToken(parts[parts.count - 1]) else { return nil }
        return parts[parts.count - 1]
    }

    /// Einladungsgeheimnis der Ende-zu-Ende-Verschlüsselung aus dem Fragment `#k=<b64url>` (32 Byte,
    /// docs/KRYPTO-SPEC.md 4.2). Das Fragment wird nie an den Server gesendet (Vorschau/Annehmen nutzen nur den Token).
    static func keySecret(fromURL url: URL) -> Data? {
        guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment else { return nil }
        return keySecret(fragment: fragment)
    }

    /// Geheimnis aus einem eingefügten Text bzw. QR-Inhalt (erstes `#k=` nach dem Einladungs-Token).
    static func keySecret(from text: String) -> Data? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hash = raw.range(of: "#") else { return nil }
        let fragment = raw[hash.upperBound...].prefix { !$0.isWhitespace }
        return keySecret(fragment: String(fragment))
    }

    static func keySecret(fragment: String) -> Data? {
        for part in fragment.split(separator: "&") where part.hasPrefix("k=") {
            guard let secret = try? OdovioCryptoV1.unb64(String(part.dropFirst(2))), secret.count == 32 else {
                return nil
            }
            return secret
        }
        return nil
    }

    /// Ist `url` ein App-Link zu einer Einladung (`fahrzeugbuch://einladung/…`)?
    static func isAppInviteLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == pathSegment
    }

    /// Host eines https-Einladungslinks (Hinweis, falls er nicht zum eingerichteten Server passt).
    static func webHost(in text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = raw.range(of: "https://", options: .caseInsensitive) else { return nil }
        let tail = raw[start.lowerBound...].prefix { !$0.isWhitespace }
        guard let comps = URLComponents(string: String(tail)), let host = comps.host?.lowercased(),
              !host.isEmpty else { return nil }
        return host
    }

    static func isToken(_ text: String) -> Bool {
        (16...256).contains(text.count) && text.allSatisfy(isTokenCharacter)
    }

    private static func isTokenCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "-" || c == "_")
    }
}

// MARK: Server-Modelle

/// Fahrzeug in Einladung/Vorschau: `{id, name, plate}`.
struct SharedVehicleSummary: Decodable, Hashable {
    var id: String
    var name: String?
    var plate: String?

    enum CodingKeys: String, CodingKey { case id, name, plate }

    init(id: String, name: String? = nil, plate: String? = nil) {
        self.id = id
        self.name = name
        self.plate = plate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.lenientString(.id) ?? c.lenientInt(.id).map(String.init) ?? "",
                  name: c.lenientString(.name), plate: c.lenientString(.plate))
    }

    var title: String {
        let name = self.name?.nilIfEmpty ?? "Fahrzeug"
        guard let plate = plate?.nilIfEmpty else { return name }
        return "\(name) (\(plate))"
    }
}

/// Fahrzeugbuch in Vorschau/Annahme: `{slug, name}` oder nur der Slug als Text.
struct SharedTenantSummary: Decodable, Hashable {
    var slug: String
    var name: String?

    enum CodingKeys: String, CodingKey { case slug, name }

    init(slug: String, name: String? = nil) {
        self.slug = slug
        self.name = name
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
            self.init(slug: text)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(slug: try c.decode(String.self, forKey: .slug), name: c.lenientString(.name))
    }

    var title: String { name?.nilIfEmpty ?? slug }
}

/// `POST …/vehicles/{vid}/invites` → 201 (Token nur in dieser Antwort).
struct CreatedVehicleInvite: Decodable, Identifiable {
    var id: String
    var token: String
    var url: String
    var role: String
    var expiresAt: String?
    var vehicle: SharedVehicleSummary?

    enum CodingKeys: String, CodingKey { case id, token, url, role, expiresAt, vehicle }

    init(id: String, token: String, url: String, role: String, expiresAt: String? = nil,
         vehicle: SharedVehicleSummary? = nil) {
        self.id = id
        self.token = token
        self.url = url
        self.role = role
        self.expiresAt = expiresAt
        self.vehicle = vehicle
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.lenientString(.id) ?? c.lenientInt(.id).map(String.init) ?? "",
                  token: try c.decode(String.self, forKey: .token),
                  url: try c.decode(String.self, forKey: .url),
                  role: c.lenientString(.role) ?? "read",
                  expiresAt: c.lenientString(.expiresAt),
                  vehicle: try? c.decodeIfPresent(SharedVehicleSummary.self, forKey: .vehicle))
    }

    var expiryDate: Date? { expiresAt.flatMap(ISODate.parse) }
    var shareURL: URL? { URL(string: url) }
}

/// Offene Einladung (`GET …/invites`, ohne Token).
struct VehicleInviteInfo: Decodable, Identifiable, Hashable {
    var id: String
    var role: String
    var expiresAt: String?
    var createdAt: String?
    var createdBy: String?

    enum CodingKeys: String, CodingKey { case id, role, expiresAt, createdAt, createdBy }

    init(id: String, role: String, expiresAt: String? = nil, createdAt: String? = nil, createdBy: String? = nil) {
        self.id = id
        self.role = role
        self.expiresAt = expiresAt
        self.createdAt = createdAt
        self.createdBy = createdBy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.lenientString(.id) ?? c.lenientInt(.id).map(String.init) ?? "",
                  role: c.lenientString(.role) ?? "read", expiresAt: c.lenientString(.expiresAt),
                  createdAt: c.lenientString(.createdAt), createdBy: c.lenientString(.createdBy))
    }

    var expiryDate: Date? { expiresAt.flatMap(ISODate.parse) }
}

/// Aktive Freigabe (`GET …/shares`).
struct VehicleShareInfo: Decodable, Identifiable, Hashable {
    var id: String
    var userName: String?
    var role: String
    var createdAt: String?

    enum CodingKeys: String, CodingKey { case id, userName, role, createdAt }

    init(id: String, userName: String? = nil, role: String, createdAt: String? = nil) {
        self.id = id
        self.userName = userName
        self.role = role
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.lenientString(.id) ?? c.lenientInt(.id).map(String.init) ?? "",
                  userName: c.lenientString(.userName), role: c.lenientString(.role) ?? "read",
                  createdAt: c.lenientString(.createdAt))
    }

    var displayName: String { userName?.nilIfEmpty ?? "Unbekannt" }
    var createdDate: Date? { createdAt.flatMap(ISODate.parse) }
}

/// Vorschau einer Einladung (`GET /api/invites/{token}`).
struct InvitePreview: Decodable {
    var tenant: SharedTenantSummary
    var vehicle: SharedVehicleSummary
    var role: String
    var expiresAt: String?
    /// "member" (schon Mitglied des Fahrzeugbuchs) | "shared" (Fahrzeug schon geteilt) | nil
    var already: String?

    enum CodingKeys: String, CodingKey { case tenant, vehicle, role, expiresAt, already }

    init(tenant: SharedTenantSummary, vehicle: SharedVehicleSummary, role: String, expiresAt: String? = nil,
         already: String? = nil) {
        self.tenant = tenant
        self.vehicle = vehicle
        self.role = role
        self.expiresAt = expiresAt
        self.already = already
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tenant: try c.decode(SharedTenantSummary.self, forKey: .tenant),
                  vehicle: try c.decode(SharedVehicleSummary.self, forKey: .vehicle),
                  role: c.lenientString(.role) ?? "read", expiresAt: c.lenientString(.expiresAt),
                  already: c.lenientString(.already)?.nilIfEmpty)
    }

    var expiryDate: Date? { expiresAt.flatMap(ISODate.parse) }
    var isMember: Bool { already == "member" }
    var isAlreadyShared: Bool { already == "shared" }
}

/// Antwort von `POST /api/invites/{token}/accept`: `{tenant, vehicle_id, role}`.
struct InviteAcceptResult: Decodable {
    var tenant: SharedTenantSummary
    var vehicleId: String?
    var role: String?

    enum CodingKeys: String, CodingKey { case tenant, vehicleId, role }

    init(tenant: SharedTenantSummary, vehicleId: String? = nil, role: String? = nil) {
        self.tenant = tenant
        self.vehicleId = vehicleId
        self.role = role
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tenant: try c.decode(SharedTenantSummary.self, forKey: .tenant),
                  vehicleId: c.lenientString(.vehicleId) ?? c.lenientInt(.vehicleId).map(String.init),
                  role: c.lenientString(.role))
    }
}

/// Liste als Array oder in einem Objekt (`{"invites": […]}`, `{"shares": […]}`, `{"items": […]}`).
struct LenientList<Element: Decodable>: Decodable {
    var items: [Element]

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        if let list = try? [Element](from: decoder) {
            items = list
            return
        }
        let c = try decoder.container(keyedBy: Key.self)
        for name in ["invites", "shares", "items"] {
            if let key = Key(stringValue: name), let list = try? c.decode([Element].self, forKey: key) {
                items = list
                return
            }
        }
        items = []
    }
}

// MARK: API

extension APIClient {
    private static func sharePath(_ tenant: String, _ vehicleId: String) -> String {
        "api/t/\(tenant)/vehicles/\(vehicleId)"
    }

    /// Einladung erzeugen (nur Verwalter). `days`: Gültigkeit 1…7 Tage.
    func createVehicleInvite(tenant: String, vehicleId: String, role: String, days: Int) async throws
        -> CreatedVehicleInvite {
        let payload: [String: Any] = ["role": role, "days": min(7, max(1, days))]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("POST", Self.sharePath(tenant, vehicleId) + "/invites", body: body)
    }

    func vehicleInvites(tenant: String, vehicleId: String) async throws -> [VehicleInviteInfo] {
        let list: LenientList<VehicleInviteInfo> = try await get(Self.sharePath(tenant, vehicleId) + "/invites")
        return list.items
    }

    func revokeVehicleInvite(tenant: String, vehicleId: String, inviteId: String) async throws {
        _ = try Self.check(try await rawResponse("DELETE", Self.sharePath(tenant, vehicleId) + "/invites/\(inviteId)"))
    }

    func vehicleShares(tenant: String, vehicleId: String) async throws -> [VehicleShareInfo] {
        let list: LenientList<VehicleShareInfo> = try await get(Self.sharePath(tenant, vehicleId) + "/shares")
        return list.items
    }

    func revokeVehicleShare(tenant: String, vehicleId: String, shareId: String) async throws {
        _ = try Self.check(try await rawResponse("DELETE", Self.sharePath(tenant, vehicleId) + "/shares/\(shareId)"))
    }

    /// Eigene Freigabe aufgeben.
    func leaveVehicleShare(tenant: String, vehicleId: String) async throws {
        _ = try Self.check(try await rawResponse("DELETE", Self.sharePath(tenant, vehicleId) + "/shares/me"))
    }

    /// Vorschau einer Einladung (404 = ungültig, abgelaufen, verbraucht oder widerrufen).
    func invitePreview(token: String) async throws -> InvitePreview {
        try await get("api/invites/\(token)")
    }

    /// Einladung annehmen (409 = bereits Mitglied des Fahrzeugbuchs).
    func acceptInvite(token: String) async throws -> InviteAcceptResult {
        try await send("POST", "api/invites/\(token)/accept", body: Data("{}".utf8))
    }
}

/// Texte rund ums Teilen.
enum ShareText {
    /// Eine Meldung für alle 404-Fälle (Vertrag: keine Unterscheidung)
    static let invalidInvite = "Die Einladung ist ungültig, abgelaufen, bereits verwendet oder widerrufen."
    static let localOnly = "Fahrzeuge teilen und Einladungen annehmen gibt es nur mit Server."

    static func roleLabel(_ role: String) -> String {
        role == "write" || role == "admin" ? "Bearbeiten" : "Nur lesen"
    }

    static func roleExplanation(_ role: String) -> String {
        role == "write" || role == "admin"
            ? "Eigene Fahrten, Tankvorgänge, Wartungen und Kilometerstände erfassen."
            : "Fahrzeug und Fahrten ansehen, nichts erfassen."
    }

    /// Fehlertext beim Vorschauen/Annehmen.
    static func inviteError(_ error: Error) -> String {
        if let api = error as? APIError, api.status == 404 { return invalidInvite }
        return error.userMessage
    }
}
