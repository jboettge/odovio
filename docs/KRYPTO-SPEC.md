# Krypto-Spezifikation odovio-v1

Stand 06.12.2026. Verbindlich für Server (Python), App (Swift/CryptoKit) und Web (TypeScript).
Konzept: [KONZEPT-E2E.md](KONZEPT-E2E.md), Variante B. Testvektoren: [crypto/vectors-v1.json](crypto/vectors-v1.json)
(Referenz-Implementierung `server/app/crypto_v1.py`, Generator `server/tools/gen_crypto_vectors.py`).

Jede Implementierung muss **alle** Testvektoren bestehen. Änderungen an diesem Dokument nur mit neuer Suite-Version.

## 1. Bausteine

| Zweck | Verfahren |
|---|---|
| Daten verschlüsseln (AEAD) | AES-256-GCM, Nonce 12 Byte zufällig, Tag 16 Byte; Ausgabe `ct ‖ tag` |
| Schlüssel ableiten | HKDF-SHA256 (RFC 5869), Ausgabe 32 Byte |
| An öffentlichen Schlüssel verschlüsseln | HPKE RFC 9180, Mode Base, KEM `0x0020` DHKEM(X25519, HKDF-SHA256), KDF `0x0001` HKDF-SHA256, AEAD `0x0002` AES-256-GCM; Single-Shot, `aad` leer; Ausgabe `enc (32 Byte) ‖ ct` |
| Signieren | Ed25519 (RFC 8032, rein, ohne Kontext) |
| Hash | SHA-256 |
| Zufall | CSPRNG des Systems (`SecRandomCopyBytes`, `crypto.getRandomValues`, `os.urandom`) |

Nicht erlaubt: eigene Konstruktionen, Nonce-Wiederverwendung, Schlüssel in Logs.
Ein AES-Schlüssel verschlüsselt höchstens 2^32 Nachrichten (Rotation über Generationen, Kap. 4).

## 2. Kodierung

- `b64(x)`: Base64url ohne Padding (RFC 4648 §5). Beim Dekodieren Padding und Zeichen ausserhalb des Alphabets → Fehler.
- `u32(n)`: 4 Byte Big Endian.
- `lp(x) = u32(len(x)) ‖ x`; Strings als UTF-8 (NFC, keine Normalisierung durch die Bibliothek – Eingaben sind ASCII-IDs).
- `T(a, b, …) = lp(a) ‖ lp(b) ‖ …` – Grundlage für alle `info`, `aad` und Signatur-Eingaben. Kein JSON in Krypto-Eingaben.
- Zahlen in `T(…)` als Dezimalstring ohne führende Nullen (`"0"`, `"17"`).

## 3. Konto

### 3.1 Kontoschlüssel

`AKB` (Account Key Bundle, 64 Byte) = `x25519_sk (32) ‖ ed25519_seed (32)`.
Öffentlich: `x25519_pk`, `ed25519_pk`. Gebunden an das Konto über `sub` (OIDC).

### 3.2 Wiederherstellungscode

- `RK` = 32 Byte Zufall. Anzeige: Crockford-Base32 von `RK ‖ SHA256(RK)[0:2]` (34 Byte → 55 Zeichen), Bitfolge wie RFC 4648,
  letzte Gruppe mit Null-Bits aufgefüllt, Alphabet `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, Gruppen zu 5 Zeichen mit `-`.
- Eingabe: Gross/klein egal, `I`/`L` → `1`, `O` → `0`, `-` und Leerzeichen ignorieren; Prüfsumme falsch → Fehler «Code falsch».

### 3.3 Entsperren (Wrapping des AKB)

```
UWK  = HKDF(ikm = secret, salt = "", info = T("odovio-v1 unlock", method, sub))
aad  = T("odovio-v1 akb", sub, method, cred_id)
blob = nonce ‖ AEAD(UWK, nonce, AKB, aad)
```

| `method` | `secret` | `cred_id` |
|---|---|---|
| `recovery` | `RK` | `""` |
| `passkey` | PRF-Ausgabe (32 Byte) | Credential-ID als `b64` |
| `device` | Geräte-Geheimnis beim Koppeln (32 Byte, nur im QR-Code) | Kopplungs-ID |

Passkey: WebAuthn/ASAuthorization mit Erweiterung `prf`, `eval.first = SHA256("odovio-v1 prf salt")`, RP-ID `www.odovio.ch`.
Der Server speichert nur `blob`, `method`, `cred_id` und die öffentlichen Schlüssel; er prüft keine WebAuthn-Assertion
(die Sicherheit liegt im PRF-Geheimnis), liefert Blobs aber nur an den angemeldeten Benutzer.

## 4. Stufenschlüssel

`LK` = 32 Byte Zufall. Kennung `kid = "{tenant}/{level}/{gen}"`, `gen` ≥ 1.

| `level` | Inhalt | erhalten |
|---|---|---|
| `read` | Details geschäftlicher Fahrten und Arbeitswege, Stammdaten, Tanken/Wartung-Details | alle Mitglieder |
| `priv` | Details von Privatfahrten, private Orte | Mitglieder ab *Bearbeiten* |
| `veh.{vehicle_id}` | Kerndaten aller Einträge des Fahrzeugs | Mitglieder, Freigabe-Empfänger des Fahrzeugs |
| `shr.{vehicle_id}.{sub}` | Details der eigenen Fahrten eines Freigabe-Empfängers | diese Person, Mitglieder ab *Bearbeiten* |

Zuordnung der Felder je Typ: [KRYPTO-FELDER.md](KRYPTO-FELDER.md).

Entzug (Mitglied entfernt, Rolle gesenkt, Freigabe entzogen) → neue `gen` der betroffenen Stufe(n); neue Einträge nur noch damit.

### 4.1 Zuteilung (Grant)

```
info = T("odovio-v1 grant", tenant, kid, recipient_sub)
hpke = HPKE.Seal(recipient_x25519_pk, info, LK)
sig  = Ed25519(granter_sk, T("odovio-v1 grant-sig", tenant, kid, recipient_sub, recipient_x25519_pk, granter_sub, hpke))
```

### 4.2 Einladung

Geheimnis `IS` (32 Byte) nur im Link nach `#k=` bzw. im QR-Code.
```
IK      = HKDF(ikm = IS, salt = "", info = T("odovio-v1 invite", tenant, invite_id))
payload = KEYS(kid₁, LK₁, kid₂, LK₂, …)      # KEYS = lp(kid) ‖ lp(LK) je Schlüssel, Reihenfolge wie übergeben
blob    = nonce ‖ AEAD(IK, nonce, payload, T("odovio-v1 invite", tenant, invite_id))
```

## 5. Einträge

Jeder Eintrag (je Version) wird zum Umschlag:

```json
{
  "v": 1, "tenant": "…", "type": "trip", "id": "uuid", "version": 3, "deleted": false,
  "vehicle": "uuid|null", "period": "2026-12|null",
  "parts": {
    "core":   { "n": "b64", "ct": "b64", "wraps": [ { "kid": "…/veh.…/1", "n": "b64", "ct": "b64" } ] },
    "detail": { "n": "b64", "ct": "b64", "wraps": [ { "kid": "…/read/1", "n": "b64", "ct": "b64" },
                                                     { "kid": "acct:{sub}", "hpke": "b64" } ] }
  },
  "author": "sub", "sig": "b64"
}
```

Je Teil ein eigener Datenschlüssel `DEK` (32 Byte Zufall):
```
ct   = AEAD(DEK, n, utf8(JSON des Teils), T("odovio-v1 rec", tenant, type, id, version, part))
wrap = AEAD(LK,  n', DEK,                 T("odovio-v1 dek", tenant, type, id, version, part, kid))
wrap (Autor ohne Stufenschlüssel, z. B. Freigabe-Empfänger: eigene Details)
     = HPKE.Seal(author_x25519_pk, T("odovio-v1 dek-acct", tenant, type, id, version, part, sub), DEK)
sig  = Ed25519(author_sk, T("odovio-v1 rec-sig", tenant, type, id, version, deleted ? "1" : "0",
                            vehicle ?? "", period ?? "", für jeden Teil nach Name sortiert: name, n, ct))
```

- `wraps` sind nicht signiert: ein vertauschter Wrap liefert einen falschen `DEK`, und die signierte Nachricht lässt sich damit nicht entschlüsseln.
- Teile-Zuordnung je Typ (welche Felder in `core`/`detail`, welche Stufe) legt `docs/KRYPTO-FELDER.md` fest (Phase 2).

## 6. Schlüssel an den Server (Variante B)

Server veröffentlicht `GET /api/v2/crypto/server-key` →
`{ "kid": "srv-YYYYMMDD", "pk": "b64", "not_after": "YYYY-MM-DDT00:00:00Z", "previous": { "kid": "…", "pk": "b64" } }`
(X25519, täglich neu um 00:00 UTC; aktueller und vorheriger Schlüssel werden angenommen).
Ableitung: `sk = HKDF(CRYPTO_SERVER_MASTER, info = T("odovio-v1 server-key", "YYYY-MM-DD"))`.

Client sendet je Anfrage den Header `Odovio-Keys: {srv_kid}.{b64(hpke)}`:
```
pt   = lp(exp) ‖ KEYS(kid₁, LK₁, …)        # exp = Ablauf als Unix-Sekunden (Dezimalstring), höchstens jetzt + 300
info = T("odovio-v1 request-keys", tenant, sub, srv_kid)
hpke = HPKE.Seal(server_pk, info, pt)
```
Der Server prüft `exp`, `tenant` und `sub` (aus dem Token), hält die Schlüssel nur für die Anfrage im Speicher und loggt den Header nie.

## 7. Präzisierungen (aus den Umsetzungen)

- `unb64`: Länge `% 4 == 1` und nicht-kanonische End-Bits → Fehler.
- Wiederherstellungscode: alle Leerraum-Zeichen und `-` werden ignoriert; die 3 Füll-Bits müssen 0 sein.
- `exp` (Kap. 6): nur Dezimalziffern; führende Nullen werden toleriert. Gültig, wenn `now ≤ exp ≤ now + 300`.
- «Nach Name sortiert» (Kap. 5): Unicode-Codepunkt-Reihenfolge (Teilnamen sind ASCII).
- `openPart`: Der erste Wrap mit passendem Schlüssel zählt; schlägt er fehl, ist das ein Fehler (kein Weiterprobieren).
- `verifyRecord` prüft nur die Signatur. Dass der Schlüssel zu `author` gehört und `author` zu diesem Zeitpunkt
  Schreibrecht hatte, prüft der Aufrufer.
- `vehicle`/`period` leer und fehlend werden gleich signiert (`""`).
- Ed25519-Prüfung strikt nach RFC 8032 (wie OpenSSL; kein ZIP-215).
- `deleted` ist ein echter Boolean, `v` genau die Zahl `1`.

## 8. Fehler

Jede fehlgeschlagene Prüfung (AEAD-Tag, Signatur, Prüfsumme, Länge, Kodierung) ist ein harter Fehler ohne Teilergebnis.
Fehlermeldungen nennen nie Schlüssel- oder Klartext-Inhalte.

## 9. Archiv-Umschlag (Klartext-Revisionen, Phase 2b-3)

Eine Revision aus der Klartext-Zeit eines umgestellten Mandanten (`seq ≤ plain_head`, Fachobjekt) archiviert der
Verwalter als Umschlag nach Kap. 5 – gleiche Kodierung, gleiche `T(…)`-Kontexte für `ct`, `wrap` und `sig`, nur mit
eigenem Typ und eigener Id, damit ein Archiv-Umschlag nie als Eintrag (oder umgekehrt) gilt:

| Feld | Wert |
|---|---|
| `type` | `"rev:" + Typ` der Revision (`rev:trip`, `rev:vehicle`, …; Typnamen wie Kap. 5) |
| `id` | `"{entity_id}@{seq}"` (seq = Position in der Hash-Kette des Mandanten, dezimal) |
| `version` | Version der Revision |
| `deleted` | `true` genau dann, wenn `data.deleted === true` |
| `vehicle` | Fahrzeug des **aktuellen** Umschlags des Eintrags (Sichtbarkeit folgt dem heutigen Objekt), sonst `null` |
| `period` | `trip`: lokaler Monat (Server-Zeitzone `APP_TIMEZONE`, Standard Europe/Zurich) von `data.start_at`; `trip_period`: `data.month`; sonst `null` (der Export nennt den Wert) |
| `author` | Verwalter, der hochlädt (Signatur mit seinem Kontoschlüssel) |
| `parts` | wie der Typ (KRYPTO-FELDER.md Kap. 3): Fahrt `core` + `detail`, sonst ein Teil |

**Inhalt eines Teils** (abweichend von KRYPTO-FELDER.md Kap. 6): JSON-Objekt *Feldname → JSON-Text des Werts*, genau
wie ihn der Export liefert (`fields`), z. B. `{"km_end":"80.0","purpose":"\"Kunde\"","deleted":"false"}`. Der Server
setzt daraus den gehashten Text zusammen – `"{" + join(",", canonical(name) + ":" + text) + "}"`, Namen nach
Codepunkten sortiert – und verlangt **Byte-Gleichheit** mit `revisions.data`. So hängt nichts an der
Zahlendarstellung des Clients (JS/Swift: `80.0` vs. `80`). Aufteilung: Fahrt `detail` = Felder aus
`TRIP_FOREIGN_MASKED` (auch `storno_reason`/`correction_reason`), `core` = alle übrigen (auch `deleted`); jedes Feld in
genau einem Teil.

**Stufen** (exakt diese Menge, kein zusätzlicher Wrap; jeweils aktuelle Generation): `core` → `veh.{vehicle}`;
`detail` → `priv`, wenn der historische **oder** der heutige Stand privat ist, sonst `read`; Fahrt zusätzlich
`shr.{vehicle}.{Fahrer}`, wenn der Fahrer eine aktive Freigabe des Fahrzeugs hat; Artikel mit Fahrzeug zusätzlich
`veh.{vehicle}`. Der Export liefert die erwartete Zuordnung je Revision (`expect`).

**Server-Prüfung beim Hochladen:** Signatur (Kontoschlüssel von `author` = anfragender Verwalter), alle Felder wie
`expect`, jeder Wrap öffnet mit den Schlüsseln aus `Odovio-Keys` denselben DEK (alle Stufen mitschicken), Teile
entschlüsselbar, Aufteilung und zusammengesetzter Text exakt. Gespeichert wird der Umschlag ohne `wraps` (unveränderlich
gemeint, durch die Signatur geschützt) und die `wraps` getrennt (umpackbar). Nach der Bereinigung gilt:
`revisions.payload_sha256 = SHA-256(kanonische Hash-Eingabe mit dem Original-data)` und
`hash = SHA-256(prev_hash ‖ "\n" ‖ Hash-Eingabe mit dem zusammengesetzten Text)` – nachrechenbar nur mit Schlüsseln.
