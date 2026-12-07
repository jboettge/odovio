import CryptoKit
import Foundation
import Observation

/// Modus eines Fahrzeugbuchs (GET /api/v2/e2e/tenants/{t}/migration → `mode`).
enum E2EMode: String, Codable {
    case plain
    case migrating
    case encrypted
}

/// Zustand und Serveraufrufe der Ende-zu-Ende-Verschlüsselung (Variante B) für die App.
///
/// - Konto: Kontoschlüssel einrichten (PUT /api/v2/crypto/account), Entsperr-Blobs (…/account/unlocks),
///   entsperren per Wiederherstellungscode oder Passkey (PRF, iOS 18+). Schlüssel: `KeyVault`.
/// - Zuteilungen: je verschlüsseltem Fahrzeugbuch GET …/grants, Signaturen mit den öffentlichen Schlüsseln der
///   Zuteilenden (GET users/{sub}/keys) prüfen, mit dem Kontoschlüssel öffnen → Schlüsselbund.
/// - Verwalter: fehlende Zuteilungen an Mitglieder (GET /api/t/{t}/members + ?all=1) automatisch nachreichen,
///   Fahrzeugschlüssel neuer Fahrzeuge anlegen (Bootstrap). Freigabe-Empfänger kennt die App nicht (ShareOut ohne
///   sub) – Lücke, siehe docs/TESTFLIGHT.md.
/// - `Odovio-Keys` für Inhalte lesende Endpunkte: HPKE an den Serverschlüssel, ~3 min zwischengespeichert.
/// Nie geloggt: Schlüssel, Klartext.
@MainActor
@Observable
final class E2EService {
    static let shared = E2EService()
    typealias C = OdovioCryptoV1

    enum AccountState: Equatable {
        case unknown
        /// Server ohne Kontoschlüssel für diesen Benutzer
        case notSetUp
        /// Kontoschlüssel hinterlegt, auf diesem Gerät nicht entsperrt
        case locked
        case unlocked
        /// Server ohne Verschlüsselungs-API (ältere Version) bzw. nicht erreichbar
        case unavailable(String)
    }

    private(set) var accountState: AccountState = .unknown
    private(set) var account: E2EUnlock.AccountPublic?
    private(set) var unlocks: [E2EUnlock.UnlockBlob] = []
    /// Blatt, das die App oben einblendet (428 eines Inhalte lesenden Endpunkts, Hinweis in der Fahrzeugliste)
    var requestedSheet: E2ESheet?
    /// Hinweis für die Einstellungen (letzter Fehler, nie mit Schlüsselinhalten)
    var lastMessage: String?
    /// Einladung mit `#k=`: Geheimnis nur im Speicher (Server-Endpunkt für Einladungs-Blobs fehlt noch)
    @ObservationIgnored private(set) var inviteSecret: Data?
    /// Fahrzeugbücher, deren Einladung angenommen wurde und die auf die Zuteilung warten
    private(set) var awaitingGrant: Set<String> = []
    private(set) var modes: [String: E2EMode] = [:]
    private(set) var keyCounts: [String: Int] = [:]

    @ObservationIgnored private var authorKeyCache: [String: Data] = [:]
    @ObservationIgnored private var x25519Cache: [String: Data] = [:]
    @ObservationIgnored private var grantFetch: [String: Date] = [:]
    @ObservationIgnored private var autoGrantRun: [String: Date] = [:]
    @ObservationIgnored private var serverKey: (kid: String, pk: Data, until: Date)?
    @ObservationIgnored private var headerCache: [String: (value: String, until: Date)] = [:]

    static let headerTTL: TimeInterval = 180            // Odovio-Keys: exp = jetzt + 180 s (≤ 300)
    static let grantRefresh: TimeInterval = 600
    static let autoGrantInterval: TimeInterval = 1800
    private static let modePrefix = "e2eMode-"

    private init() {}

    var isUnlocked: Bool { accountState == .unlocked }

    // MARK: Modus je Fahrzeugbuch

    /// Ohne Schreibzugriff (auch aus `View.body` aufrufbar): Speicher, sonst UserDefaults.
    func mode(_ slug: String) -> E2EMode? {
        modes[slug] ?? UserDefaults.standard.string(forKey: Self.modePrefix + slug).flatMap(E2EMode.init(rawValue:))
    }

    func setMode(_ mode: E2EMode, for slug: String) {
        guard self.mode(slug) != mode else { return }
        modes[slug] = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modePrefix + slug)
        headerCache[slug] = nil
    }

    func isEncrypted(_ slug: String) -> Bool { mode(slug) == .encrypted }

    /// Stand der Umstellung (nur Mitglieder; im Fahrzeug-Scope 403 → nil).
    @discardableResult
    func refreshMode(_ slug: String, api: APIClient) async -> E2EMode? {
        struct Status: Decodable { var mode: String }
        guard let s: Status = try? await api.get("api/v2/e2e/tenants/\(slug)/migration"),
              let m = E2EMode(rawValue: s.mode) else { return mode(slug) }
        setMode(m, for: slug)
        return m
    }

    // MARK: Konto

    /// Kontostand vom Server (404 = nicht eingerichtet) und lokale Schlüssel abgleichen.
    func refreshAccount(api: APIClient, sub: String?) async {
        guard let sub else { accountState = .unknown; return }
        do {
            let a: E2EUnlock.AccountPublic = try await api.get("api/v2/crypto/account")
            account = a
            unlocks = (try? await api.get("api/v2/crypto/account/unlocks")) ?? unlocks
            if let keys = KeyVault.shared.accountKeys(sub: sub), E2EUnlock.matches(keys, a) {
                accountState = .unlocked
            } else {
                accountState = .locked
            }
        } catch let e as APIError where e.status == 404 {
            account = nil
            unlocks = []
            // 404 ohne Detail «Keine Kontoschlüssel…» = Server ohne Verschlüsselungs-API
            accountState = e.message.contains("Kontoschl") ? .notSetUp : .unavailable("Server ohne Verschlüsselung")
        } catch {
            if accountState == .unknown { accountState = .unavailable(error.userMessage) }
        }
    }

    /// Hat das Konto einen Wiederherstellungs-Blob?
    var hasRecoveryBlob: Bool { unlocks.contains { $0.method == "recovery" } }
    var passkeyBlobs: [E2EUnlock.UnlockBlob] { unlocks.filter { $0.method == "passkey" } }

    /// Einrichtung Schritt 1: öffentliche Kontoschlüssel hinterlegen und Schlüssel auf dem Gerät speichern.
    /// 409 (andere Schlüssel hinterlegt) → Fehler; dann entsperren statt neu einrichten.
    func register(_ setup: E2EUnlock.Setup, api: APIClient, sub: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["x25519_pk": setup.account.x25519Pk,
                                                               "ed25519_pk": setup.account.ed25519Pk])
        let a: E2EUnlock.AccountPublic = try await api.send("PUT", "api/v2/crypto/account", body: body)
        guard a.x25519Pk == setup.account.x25519Pk, a.ed25519Pk == setup.account.ed25519Pk else {
            throw APIError(status: 409, message: "Andere Kontoschlüssel bereits hinterlegt")
        }
        guard KeyVault.shared.storeAccount(setup.keys, sub: sub) else {
            throw APIError(status: 0, message: "Schlüssel konnten nicht im Schlüsselbund gespeichert werden.")
        }
        account = a
        accountState = .unlocked
    }

    /// Einrichtung Schritt 2 (nach Bestätigung des Codes) bzw. neuer Wiederherstellungscode.
    func uploadUnlock(method: String, credId: String, blob: Data, api: APIClient) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["method": method, "cred_id": credId,
                                                               "blob": C.b64(blob)])
        let u: E2EUnlock.UnlockBlob = try await api.send("PUT", "api/v2/crypto/account/unlocks", body: body)
        unlocks.removeAll { $0.method == u.method && $0.credId == u.credId }
        unlocks.append(u)
    }

    /// Neuer Wiederherstellungscode für die entsperrten Schlüssel (alter Code wird beim Hochladen ersetzt).
    func newRecoverySetup(sub: String) throws -> E2EUnlock.Setup {
        guard let keys = KeyVault.shared.accountKeys(sub: sub) else { throw E2EError.locked }
        return try E2EUnlock.makeSetup(sub: sub, keys: keys)
    }

    /// Angemeldeter Benutzer (Eigentümer der lokalen Daten), wie in AppSettings.login gesetzt.
    nonisolated static var currentSub: String? { UserDefaults.standard.string(forKey: "dataOwnerSub") }

    /// Einrichtung bzw. neuer Code: Code bestätigt → (neues Konto: öffentliche Schlüssel hinterlegen) →
    /// Wiederherstellungs-Blob hochladen.
    func completeRecovery(_ setup: E2EUnlock.Setup, newAccount: Bool, api: APIClient, sub: String) async throws {
        if newAccount { try await register(setup, api: api, sub: sub) }
        try await uploadUnlock(method: C.UnlockMethod.recovery.rawValue, credId: "", blob: setup.recoveryBlob,
                               api: api)
    }

    /// Passkey anlegen (ab iOS 18, PRF) und als weiteren Entsperrweg hinterlegen.
    func addPasskey(userName: String, api: APIClient, sub: String) async throws {
        guard let keys = KeyVault.shared.accountKeys(sub: sub) else { throw E2EError.locked }
        // WebAuthn user.id (≤ 64 Byte, keine Personendaten): SHA-256 des Benutzers
        let userID = Data(SHA256.hash(data: Data("odovio-v1 passkey user\(sub)".utf8)))
        let out = try await PasskeyPRF.register(userName: userName, userID: userID)
        let u = try E2EUnlock.passkeyBlob(keys: keys, prfOutput: out.prf, credentialId: out.credentialID, sub: sub)
        try await uploadUnlock(method: u.method, credId: u.credId, blob: try C.unb64(u.blob), api: api)
    }

    /// Entsperren mit einem hinterlegten Passkey (Auswahl durch das System).
    func unlockWithPasskey(api: APIClient, sub: String) async throws {
        if unlocks.isEmpty { await refreshAccount(api: api, sub: sub) }
        let ids = passkeyBlobs.compactMap { try? C.unb64($0.credId) }
        guard !ids.isEmpty else { throw APIError(status: 404, message: "Kein Passkey hinterlegt") }
        let out = try await PasskeyPRF.assert(allowed: ids)
        try await unlock(secret: out.prf, method: .passkey, credId: C.b64(out.credentialID), api: api, sub: sub)
    }

    /// Schlüssel nur von diesem Gerät entfernen (Konto und Zuteilungen auf dem Server bleiben).
    func removeLocalKeys() {
        KeyVault.shared.wipe()
        if account != nil { accountState = .locked }
        grantFetch = [:]
        headerCache = [:]
        keyCounts = [:]
    }

    func unlock(recoveryCode: String, api: APIClient, sub: String) async throws {
        await refreshAccount(api: api, sub: sub)
        guard let account else { throw E2EError.noAccountKeys }
        guard let blob = unlocks.first(where: { $0.method == "recovery" }) else {
            throw APIError(status: 404, message: "Kein Wiederherstellungscode hinterlegt")
        }
        let keys = try E2EUnlock.unlock(recoveryCode: recoveryCode, blob: blob, sub: sub, account: account)
        try finishUnlock(keys, sub: sub)
    }

    /// Entsperren mit einem Geheimnis (Passkey-PRF): passenden Blob per cred_id suchen.
    func unlock(secret: Data, method: C.UnlockMethod, credId: String, api: APIClient, sub: String) async throws {
        if account == nil || unlocks.isEmpty { await refreshAccount(api: api, sub: sub) }
        guard let account else { throw E2EError.noAccountKeys }
        guard let blob = unlocks.first(where: { $0.method == method.rawValue && $0.credId == credId }) else {
            throw APIError(status: 404, message: "Für diesen Passkey ist kein Entsperrweg hinterlegt")
        }
        let keys = try E2EUnlock.unlock(secret: secret, method: method, credId: credId, blob: blob, sub: sub,
                                        account: account)
        try finishUnlock(keys, sub: sub)
    }

    private func finishUnlock(_ keys: C.AccountKeys, sub: String) throws {
        guard KeyVault.shared.storeAccount(keys, sub: sub) else {
            throw APIError(status: 0, message: "Schlüssel konnten nicht im Schlüsselbund gespeichert werden.")
        }
        accountState = .unlocked
        requestedSheet = nil
        grantFetch = [:]
        headerCache = [:]
    }

    /// Abmelden/Benutzerwechsel: Schlüssel (Speicher + Schlüsselbund) und aller Zustand weg.
    func wipe() {
        KeyVault.shared.wipe()
        accountState = .unknown
        account = nil
        unlocks = []
        requestedSheet = nil
        lastMessage = nil
        inviteSecret = nil
        awaitingGrant = []
        modes = [:]
        keyCounts = [:]
        authorKeyCache = [:]
        x25519Cache = [:]
        grantFetch = [:]
        autoGrantRun = [:]
        serverKey = nil
        headerCache = [:]
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix(Self.modePrefix) || key.hasPrefix("e2eIncomplete-") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: Öffentliche Schlüssel anderer

    private struct UserKeys: Decodable {
        var sub: String
        var x25519Pk: String
        var ed25519Pk: String
    }

    private func fetchKeys(_ sub: String, api: APIClient) async -> Bool {
        guard let k: UserKeys = try? await api.get("api/v2/crypto/users/\(sub)/keys"),
              k.sub == sub, let ed = try? C.unb64(k.ed25519Pk), ed.count == 32,
              let x = try? C.unb64(k.x25519Pk), x.count == 32 else { return false }
        authorKeyCache[sub] = ed
        x25519Cache[sub] = x
        return true
    }

    /// Ed25519-Schlüssel der Autoren (zwischengespeichert; fehlende werden nachgeladen).
    func authorKeys(_ subs: Set<String>, api: APIClient) async -> [String: Data] {
        for sub in subs where authorKeyCache[sub] == nil && sub.count <= 255 && !sub.contains("/") {
            _ = await fetchKeys(sub, api: api)
        }
        return authorKeyCache.filter { subs.contains($0.key) }
    }

    // MARK: Zuteilungen → Schlüsselbund

    /// Schlüsselbund eines verschlüsselten Fahrzeugbuchs: aus dem Speicher/Schlüsselbund, Zuteilungen höchstens alle
    /// 10 min (bzw. `force`) neu laden. `nil` = gesperrt. Verwalter: fehlende Zuteilungen nachreichen.
    func keyring(for tenant: TenantInfo, api: APIClient, sub: String?, force: Bool = false) async -> E2EKeyring? {
        guard let sub, let keys = KeyVault.shared.accountKeys(sub: sub) else {
            if accountState == .unlocked { accountState = .locked }
            return nil
        }
        let slug = tenant.slug
        let stored = KeyVault.shared.keyring(tenant: slug, sub: sub)
        let due = force || stored == nil || Date().timeIntervalSince(grantFetch[slug] ?? .distantPast) > Self.grantRefresh
        guard due else { return stored }
        var ring = stored ?? E2EKeyring(tenant: slug)
        do {
            let grants: [E2EGrantRecord] = try await api.get("api/v2/crypto/tenants/\(slug)/grants")
            let granters = Set(grants.map(\.granterSub))
            let pks = await authorKeys(granters, api: api)
            let opened = E2EGrants.open(grants, tenant: slug, me: sub, account: keys, granterKeys: pks)
            if !opened.rejected.isEmpty {
                lastMessage = "\(opened.rejected.count) Zuteilung(en) in «\(slug)» ungültig und verworfen."
            }
            ring = opened.keyring
            KeyVault.shared.storeKeyring(ring, sub: sub)
            grantFetch[slug] = Date()
            headerCache[slug] = nil
            if ring.isEmpty { awaitingGrant.insert(slug) } else { awaitingGrant.remove(slug) }
        } catch {
            if stored == nil { return nil }
        }
        keyCounts[slug] = ring.keys.count
        if tenant.role == "admin", !tenant.isVehicleScoped {
            await autoGrant(tenant: tenant, ring: ring, api: api, sub: sub, keys: keys)
        }
        return ring
    }

    // MARK: Verwalter

    private struct MemberList: Decodable {
        struct Member: Decodable {
            var id: String
            var role: String?
        }
        var members: [Member]
    }

    /// Fehlende Zuteilungen an Mitglieder (Rolle aus /members, Kontoschlüssel vorhanden) – höchstens alle 30 min.
    /// Je Empfänger ein Stapel (alles-oder-nichts des Servers betrifft so nur diesen Empfänger).
    func autoGrant(tenant: TenantInfo, ring: E2EKeyring, api: APIClient, sub: String,
                   keys: C.AccountKeys) async {
        let slug = tenant.slug
        guard !ring.isEmpty,
              Date().timeIntervalSince(autoGrantRun[slug] ?? .distantPast) > Self.autoGrantInterval else { return }
        autoGrantRun[slug] = Date()
        guard let list: MemberList = try? await api.get("api/t/\(slug)/members"),
              let all: [E2EGrantRecord] = try? await api.get("api/v2/crypto/tenants/\(slug)/grants",
                                                             query: [URLQueryItem(name: "all", value: "1")])
        else { return }
        let members = list.members.filter { $0.role != nil }.map { (sub: $0.id, role: $0.role) }
        for m in members where m.sub != sub && x25519Cache[m.sub] == nil {
            _ = await fetchKeys(m.sub, api: api)
        }
        let existing = Set(all.map { "\($0.kid)\n\($0.recipientSub)" })
        let plan = E2EGrants.plan(keyring: ring, members: members, memberKeys: x25519Cache, existing: existing,
                                  me: sub)
        let byRecipient = Dictionary(grouping: plan, by: \.sub)
        var created = 0
        for (recipient, items) in byRecipient {
            guard let pk = x25519Cache[recipient] else { continue }
            let posts = items.compactMap {
                try? E2EGrants.make(levelKey: $0.levelKey, tenant: slug, recipientSub: recipient,
                                    recipientX25519PublicKey: pk, granterSub: sub, granterSeed: keys.ed25519Seed)
            }
            guard !posts.isEmpty else { continue }
            if (try? await postGrants(posts, slug: slug, api: api)) != nil { created += posts.count }
        }
        if created > 0 { lastMessage = "\(created) Schlüssel an Mitglieder von «\(slug)» zugeteilt." }
    }

    private func postGrants(_ posts: [E2EGrantPost], slug: String, api: APIClient) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["grants": posts.map {
            ["kid": $0.kid, "recipient_sub": $0.recipientSub, "hpke": $0.hpke, "sig": $0.sig]
        }])
        _ = try APIClient.check(try await api.rawResponse("POST", "api/v2/crypto/tenants/\(slug)/grants",
                                                          body: body))
    }

    /// Stufe ohne Schlüssel (z. B. `veh.{id}` eines neuen Fahrzeugs): Verwalter erzeugt Generation 1 und teilt sie
    /// sich selbst zu (Bootstrap, POST …/grants), danach den Mitgliedern. Sonst `E2EError.keyMissing`.
    func ensureLevel(_ level: String, tenant: TenantInfo, ring: E2EKeyring, api: APIClient,
                     sub: String) async throws -> E2EKeyring {
        if ring.holds(level) { return ring }
        guard tenant.role == "admin", !tenant.isVehicleScoped,
              let keys = KeyVault.shared.accountKeys(sub: sub) else { throw E2EError.keyMissing(level: level) }
        let lk = C.LevelKey(kid: try C.kid(tenant: tenant.slug, level: level, gen: 1), key: C.randomBytes(32))
        let post = try E2EGrants.make(levelKey: lk, tenant: tenant.slug, recipientSub: sub,
                                      recipientX25519PublicKey: keys.x25519PublicKey, granterSub: sub,
                                      granterSeed: keys.ed25519Seed)
        let body = try JSONSerialization.data(withJSONObject: ["grants": [
            ["kid": post.kid, "recipient_sub": post.recipientSub, "hpke": post.hpke, "sig": post.sig]]])
        _ = try APIClient.check(try await api.rawResponse("POST", "api/v2/crypto/tenants/\(tenant.slug)/grants",
                                                          body: body))
        var next = ring
        next.insert(kid: lk.kid, key: lk.key)
        KeyVault.shared.storeKeyring(next, sub: sub)
        keyCounts[tenant.slug] = next.keys.count
        headerCache[tenant.slug] = nil
        autoGrantRun[tenant.slug] = nil      // neue Stufe sofort an Mitglieder verteilen
        await autoGrant(tenant: tenant, ring: next, api: api, sub: sub, keys: keys)
        return next
    }

    // MARK: Odovio-Keys

    private struct ServerKeyInfo: Decodable {
        var kid: String
        var pk: String
        var notAfter: String
    }

    /// Endpunkte, die Inhalte entschlüsselt lesen (Berichte, PDF, KI, Monatsabschluss …): alles unter
    /// `api/t/{slug}/` ausser Sync, Änderungen, Belegdateien (Chiffrat), Mitglieder, Freigaben, Einladungen.
    nonisolated static func needsKeys(path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[0] == "api", parts[1] == "t" else { return nil }
        let rest = parts[3]
        if ["sync", "changes", "members", "shares", "invites", "invite"].contains(rest) { return nil }
        if rest == "attachments", parts.last == "blob" { return nil }
        return parts[2]
    }

    /// Header für eine Anfrage (nil = keiner nötig bzw. gesperrt). Zwischengespeichert bis kurz vor `exp`.
    func keysHeader(path: String, api: APIClient, sub: String?) async -> String? {
        guard let slug = Self.needsKeys(path: path), isEncrypted(slug), let sub,
              KeyVault.shared.accountKeys(sub: sub) != nil else { return nil }
        if let c = headerCache[slug], c.until > Date() { return c.value }
        guard let ring = KeyVault.shared.keyring(tenant: slug, sub: sub), !ring.isEmpty,
              let key = await currentServerKey(api: api) else { return nil }
        let exp = Int(Date().timeIntervalSince1970) + Int(Self.headerTTL)
        guard let value = try? C.requestKeysSeal(serverPublicKey: key.pk, srvKid: key.kid, tenant: slug, sub: sub,
                                                 exp: exp, keys: ring.levelKeys) else { return nil }
        headerCache[slug] = (value, Date().addingTimeInterval(Self.headerTTL - 30))
        return value
    }

    private func currentServerKey(api: APIClient) async -> (kid: String, pk: Data)? {
        if let k = serverKey, k.until > Date() { return (k.kid, k.pk) }
        guard let info: ServerKeyInfo = try? await api.get("api/v2/crypto/server-key"),
              let pk = try? C.unb64(info.pk), pk.count == 32 else { return nil }
        let until = ISODate.parse(info.notAfter).map { min($0, Date().addingTimeInterval(3600)) }
            ?? Date().addingTimeInterval(600)
        serverKey = (info.kid, pk, until)
        return (info.kid, pk)
    }

    /// 428 eines Inhalte lesenden Endpunkts: Header verwerfen, Entsperren anbieten.
    func keysRequired(path: String) {
        let slug = Self.needsKeys(path: path)
        if let slug {
            headerCache[slug] = nil
            setMode(.encrypted, for: slug)
        }
        if accountState == .unlocked {
            // Entsperrt, aber keine (passenden) Stufenschlüssel: Zuteilungen neu laden lassen, kein Entsperr-Dialog
            if let slug {
                grantFetch[slug] = nil
                if (KeyVault.shared.keyring(tenant: slug, sub: Self.currentSub ?? "")?.isEmpty ?? true) {
                    awaitingGrant.insert(slug)
                }
            }
            lastMessage = "Für diese Ansicht fehlen Schlüssel – wartet auf Freigabe durch Verwalter."
        } else if requestedSheet == nil {
            requestedSheet = accountState == .notSetUp ? .setup : .unlock
        }
    }

    /// Sync ohne Kontoschlüssel auf dem Gerät: Zustand «gesperrt» (kein Dialog – die Fahrzeugliste zeigt den Hinweis,
    /// sonst erschiene bei jedem Sync ein Blatt).
    func noteLocked() {
        if accountState == .unlocked { accountState = .locked }
    }

    // MARK: Einladungen (#k=)

    /// Geheimnis aus dem Fragment einer Einladung (nur im Speicher, nie gespeichert oder gesendet).
    func rememberInviteSecret(_ secret: Data?) { inviteSecret = secret }

    func markAwaitingGrant(_ slug: String) { awaitingGrant.insert(slug) }
}
