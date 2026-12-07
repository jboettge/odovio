import Foundation
import Security

/// Ablage der Schlüssel der Ende-zu-Ende-Verschlüsselung (Variante B) im Schlüsselbund dieses Geräts.
///
/// - Kontoschlüssel (AKB, 64 Byte) je Benutzer (`sub`) und Stufenschlüssel je Mandant (kid → LK, JSON).
/// - `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, nicht synchronisiert (`kSecAttrSynchronizable = false`):
///   nie in iCloud-Schlüsselbund oder Geräte-Backups, nur lesbar solange das Gerät entsperrt ist.
/// - Bewusst ohne `userPresence` (Face ID je Zugriff): der Sync im Hintergrund (Fahrtenbuch-Automatik) muss
///   Einträge signieren können, solange das Gerät entsperrt ist; der Gerätecode schützt den Schlüsselbund.
///   Während die App läuft, bleiben die Schlüssel zusätzlich im Speicher (auch bei gesperrtem Gerät).
/// - `wipe()` beim Abmelden bzw. Benutzerwechsel (AppSettings.resetLocalData) entfernt alles – Speicher und
///   Schlüsselbund. Neu-Installation: `Keychain.removeAllAfterFreshInstall` löscht alle Einträge der App.
final class KeyVault: @unchecked Sendable {
    static let shared = KeyVault()

    static let service = "ch.odovio.e2e"
    private let lock = NSLock()
    private var account: (sub: String, keys: OdovioCryptoV1.AccountKeys)?
    private var rings: [String: E2EKeyring] = [:]

    // MARK: Kontoschlüssel

    /// Kontoschlüssel im Speicher bzw. aus dem Schlüsselbund (nur für diesen Benutzer).
    func accountKeys(sub: String) -> OdovioCryptoV1.AccountKeys? {
        lock.lock()
        defer { lock.unlock() }
        if let account, account.sub == sub { return account.keys }
        guard let akb = Self.read("akb.\(sub)"), let keys = try? OdovioCryptoV1.AccountKeys(bundle: akb) else {
            return nil
        }
        account = (sub, keys)
        return keys
    }

    @discardableResult
    func storeAccount(_ keys: OdovioCryptoV1.AccountKeys, sub: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        account = (sub, keys)
        return Self.write(keys.bundle, for: "akb.\(sub)")
    }

    // MARK: Stufenschlüssel

    func keyring(tenant: String, sub: String) -> E2EKeyring? {
        lock.lock()
        defer { lock.unlock() }
        if let ring = rings[tenant] { return ring }
        guard let data = Self.read("lk.\(sub).\(tenant)"),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        var ring = E2EKeyring(tenant: tenant)
        for (kid, b64) in dict {
            if let key = try? OdovioCryptoV1.unb64(b64) { ring.insert(kid: kid, key: key) }
        }
        rings[tenant] = ring
        return ring
    }

    func storeKeyring(_ ring: E2EKeyring, sub: String) {
        lock.lock()
        defer { lock.unlock() }
        rings[ring.tenant] = ring
        let dict = ring.keys.mapValues { OdovioCryptoV1.b64($0) }
        if let data = try? JSONEncoder().encode(dict) {
            Self.write(data, for: "lk.\(sub).\(ring.tenant)")
        }
    }

    /// Nur Speicher leeren (z. B. «Sperren»): Schlüsselbund bleibt.
    func lockMemory() {
        lock.lock()
        account = nil
        rings = [:]
        lock.unlock()
    }

    /// Alles entfernen: Speicher und alle Einträge dieses Dienstes im Schlüsselbund.
    func wipe() {
        lock.lock()
        account = nil
        rings = [:]
        lock.unlock()
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: Self.service] as CFDictionary)
    }

    // MARK: Schlüsselbund

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key,
         kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
    }

    @discardableResult
    private static func write(_ data: Data, for key: String) -> Bool {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let updated = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var add = query(key)
        for (k, v) in attributes { add[k] = v }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private static func read(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }
}
