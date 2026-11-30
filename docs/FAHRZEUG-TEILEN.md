# Fahrzeug teilen (Mehrbenutzer je Fahrzeug, Servermodus)

Stand 30.11.2026 – Vertrag für Server, Web und iOS. Status: **Web umgesetzt** (inkl. Mock, `web/README.md`).
Entscheide des Nutzers:

1. **Geteilt wird ein einzelnes Fahrzeug** – auch mit Nutzern, die nicht Mitglied des Fahrzeugbuchs sind.
2. **Sichtbarkeit:** Fremde Fahrten zeigen nur Fahrer, Zeit und km-Stände (lückenlose Kette); Ziel, Zweck, Route,
   Kunde, Orte nur bei eigenen Fahrten und für Mitglieder des Fahrzeugbuchs (Rolle ≥ write wie bisher).
3. **Einladung:** nur Verwalter (`admin` des Fahrzeugbuchs) erzeugen einen QR-Code (App und Web), Rolle
   «Bearbeiten» (`write`) oder «Lesen» (`read`) wählbar; Code einmalig, höchstens 7 Tage gültig, widerrufbar.

## Grundsatz

Das Fahrzeug bleibt im Fahrzeugbuch des Eigentümers (Mandant). Alle Fahrten, Tankvorgänge usw. **aller** Fahrer
liegen dort – eine Hash-Kette, ein Monatsabschluss, eine km-Kette. Eine **Fahrzeugfreigabe** (`vehicle_share`)
gibt einem Nutzer Zugriff auf genau dieses Fahrzeug im fremden Mandanten («Fahrzeug-Scope»).

## Datenmodell (Server, Migration 0006)

`vehicle_shares`: `id` (uuid, PK), `tenant_id` (FK), `vehicle_id` (FK vehicles), `user_sub` (str 255),
`user_name` (str 100, Anzeige), `role` (`write`|`read`), `created_by` (sub), `created_at`, `revoked_at` (null =
aktiv). Unique aktiv: (`tenant_id`, `vehicle_id`, `user_sub`) solange `revoked_at IS NULL`.

`vehicle_invites`: `id` (uuid), `tenant_id`, `vehicle_id`, `token_hash` (sha256 hex, unique), `role`,
`created_by`, `created_at`, `expires_at` (≤ 7 Tage), `used_at`, `used_by`, `revoked_at`.
Token: 32 Byte Zufall, base64url ohne Padding (43 Zeichen); nur der Hash wird gespeichert.

Änderungen an Freigaben/Einladungen werden im Journal des Mandanten protokolliert (wie Mitgliederänderungen,
`JOURNAL_ONLY`, Entität `vehicle_share`), ohne Token.

## Zugriff

`Access` erhält `vehicle_scope: str | None`. Wer **Mitglied** des Mandanten ist, hat wie bisher vollen Zugriff
(`vehicle_scope = None`), auch wenn zusätzlich eine Freigabe besteht. Wer **nur** eine aktive Freigabe hat:
`vehicle_scope = <vehicle_id>`, Rolle aus der Freigabe. Ein Nutzer kann mehrere Fahrzeuge desselben Mandanten
geteilt bekommen → `vehicle_scope` ist eine Menge (`frozenset[str]`).

Im Fahrzeug-Scope gilt:
- `/changes`: nur Zeilen des/der freigegebenen Fahrzeuge(s) – `vehicles` (die Fahrzeuge selbst), `trips`, `fuel`,
  `odometer`, `maintenance` (+ `maintenance_items`, `maintenance_materials` dieser Wartungen), `attachments`
  (mit `vehicle_id` bzw. Tankvorgang/Wartung dieses Fahrzeugs), `trip_periods`. **Keine** Orte, Kunden, Regeln,
  Steuerparameter, Materialstamm. Revisions-/Cursorlogik unverändert (Cursor = Mandanten-Seq; gefilterte Zeilen
  fehlen einfach).
- **Fremde Fahrten** (`driver_sub != user.sub`) maskiert: nur `id`, `vehicle_id`, `start_at`, `end_at`,
  `km_start`, `km_end`, `distance_gps`, `distance_route`, `status`, `category`, `private_mode`, `driver_name`,
  `km_estimated`, `deleted`, Metadaten; `purpose`, `customer_*`, `*_label`, `*_place_id`, `note`, `suggestion_*`,
  `track_hash`, `split_of` → `null`. Eigene Fahrten ungekürzt.
  Fremde Tankvorgänge/Wartungen/km-Stände: sichtbar (Fahrzeugdaten, nicht personenbezogen), Belege ebenfalls.
- `/sync`: erlaubt nur `trip`, `fuel`, `odometer`, `maintenance`, `maintenance_item`, `maintenance_material`,
  `attachment` mit `vehicle_id` im Scope (bzw. Eltern im Scope); `trip` nur eigene (`driver_sub` = user, wird
  serverseitig gesetzt) – fremde Fahrten weder ändern noch stornieren. Das Fahrzeug selbst nicht ändern.
  Rolle `read` → keine Schreib-Ops. Abgeschlossener Monat: Regeln wie bisher (Begründung).
- Berichte/PDF/CSV/Statistik je Fahrzeug: erlaubt, fremde Fahrten maskiert. Monatsabschluss, Mitglieder,
  Integritätsprüfung, Aktivität des Mandanten, Steuer/Jahresbericht: **nicht** im Fahrzeug-Scope (403).
- Belege-Blob GET/PUT: nur Belege des Scopes.

## API

Verwalter (`admin` des Mandanten):
- `POST /api/t/{tenant}/vehicles/{vid}/invites` `{role: "write"|"read", days?: 1..7 (Default 7)}` →
  201 `{id, token, url, role, expires_at, vehicle: {id, name, plate}}`;
  `url = "{PUBLIC_URL}/einladung/{token}"` (`PUBLIC_URL` aus Env, Default `https://www.odovio.ch`).
- `GET /api/t/{tenant}/vehicles/{vid}/invites` → offene Einladungen (ohne Token).
- `DELETE /api/t/{tenant}/vehicles/{vid}/invites/{id}` → widerrufen (204).
- `GET /api/t/{tenant}/vehicles/{vid}/shares` → `[{id, user_name, role, created_at}]` (aktive).
- `DELETE /api/t/{tenant}/vehicles/{vid}/shares/{id}` → Freigabe entziehen (204).

Eingeladene (angemeldet, beliebiger Nutzer):
- `GET /api/invites/{token}` → `{tenant: {slug, name}, vehicle: {id, name, plate}, role, expires_at,
  already: "member"|"shared"|null}`; 404 ungültig/abgelaufen/verbraucht/widerrufen (eine Meldung für alle).
- `POST /api/invites/{token}/accept` → 200 `{tenant, vehicle_id, role}`; legt Freigabe an (oder aktualisiert
  Rolle), markiert Einladung verbraucht. Mitglied des Mandanten → 409 «bereits Mitglied».
  Rate-Limit wie Login-Fehler (Brute-Force).
- `DELETE /api/t/{tenant}/vehicles/{vid}/shares/me` → eigene Freigabe aufgeben.

`GET /api/me` ergänzt: `shared_vehicles: [{tenant, tenant_name, vehicle_id, vehicle_name, role}]`. `tenants`
unverändert (nur Mitgliedschaften).

## Clients

**QR-Inhalt:** die `url` (`https://www.odovio.ch/einladung/<token>`). iPhone-Kamera öffnet die Web-Seite; in der
App «Einladung scannen» (VisionKit, wie VIN-Scan) bzw. Universal-/Custom-Link `fahrzeugbuch://einladung/<token>`.

**Web:**
- Fahrzeugseite › «Teilen» (nur Verwalter): Rolle wählen → QR (lokal gerendert, keine externe Bibliothek ausser
  einer kleinen gepinnten QR-Bibliothek; CSP beachten) + Link kopieren; Liste offener Einladungen und aktiver
  Freigaben mit Widerrufen/Entziehen.
- Route `/einladung/:token`: Vorschau (Fahrzeug, Fahrzeugbuch, Rolle) → «Annehmen» (Login falls nötig, Token
  nur im `sessionStorage` über den Login retten, nicht in Logs/Referrer).
- Fahrzeugbuch-Wechsler/Übersicht: geteilte Fahrzeuge als eigener Eintrag «Geteilt: <Fahrzeug> (<Fahrzeugbuch>)»;
  im Scope nur Fahrzeugseiten (Übersicht, Fahrten, Tanken, Wartungen, km, Berichte); Stammdaten, Mitglieder,
  Integrität, Aktivität ausgeblendet. Fremde Fahrten: «Fahrt von <Name>» ohne Ziel/Zweck.

**iOS:**
- Fahrzeugdetail › «Teilen…» (nur Verwalter): Rolle, QR-Code (CoreImage `CIQRCodeGenerator`), Teilen-Link,
  Einladungen/Freigaben verwalten.
- «Einladung scannen» (Fahrzeugliste «+»-Menü bzw. Einstellungen) und Link-Handler → Vorschau → Annehmen.
- Geteilte Fahrzeuge erscheinen in der Fahrzeugauswahl/Fahrzeugbuch-Wechsel als eigener Bereich; Automatik,
  CarPlay, Bluetooth-Zuordnung funktionieren auch für geteilte Fahrzeuge (Fahrten im Mandanten des Eigentümers,
  `driver_sub` = ich). Fremde Fahrten in der Liste als «Fahrt von <Name>» (nur km/Zeit), nicht bearbeitbar.
- Lokalmodus: kein Teilen (Hinweis).

## Sicherheit

- Token nur gehasht gespeichert; einmalig; ≤ 7 Tage; Widerruf; Accept rate-limitiert.
- Fahrzeug-Scope serverseitig erzwungen (nie nur im Client); IDOR-Tests: fremde Fahrzeuge, Orte, Kunden,
  Belege, Revisionsverlauf (`/history`) fremder Fahrten maskiert bzw. 404.
- Entzug wirkt sofort (Access-Prüfung je Request).
