# Feldzuordnung odovio-v1

Stand 06.12.2026. Ergänzt [KRYPTO-SPEC.md](KRYPTO-SPEC.md) Kap. 5: welche Felder im Klartext (Metadaten) bleiben,
welche in `core` bzw. `detail` liegen und mit welcher Stufe sie eingepackt werden.
Massstab: Die Verschlüsselung bildet die heutige Maskierung ab (`server/app/privacy.py`), nie mehr Sichtbarkeit als heute.

## 1. Klartext-Metadaten (alle Typen)

`id`, `tenant_id`, `version`, `deleted`, `last_seq`, `created_at` (Serverzeit), Elternverweise für den Fahrzeug-Scope
(`vehicle_id`, `maintenance_id`, `fuel_id`), `period` (`YYYY-MM`, nur `trip` und `trip_period`, für die Monatssperre),
Belege: Grösse und SHA-256 **des Chiffrats**.
Nicht im Klartext: Fahrer, Datum, km, Beträge, Namen, Orte, Notizen.

## 2. Stufen

| Stufe | `level` | bekommen |
|---|---|---|
| Fahrzeug | `veh.{vehicle_id}` | Mitglieder, Freigabe-Empfänger dieses Fahrzeugs |
| Lesen | `read` | alle Mitglieder |
| Privat | `priv` | Mitglieder ab *Bearbeiten* |
| Freigabe-Person | `shr.{vehicle_id}.{sub}` | Freigabe-Empfänger `sub` für dieses Fahrzeug und Mitglieder ab *Bearbeiten* |

`shr` ersetzt in Variante B den Wrap an den Kontoschlüssel (`acct:`), damit der Server in der Anfrage der Person auch
deren eigene Fahrt-Details verarbeiten kann (PDF, Berichte). Der `acct:`-Wrap bleibt für Variante A.

## 3. Zuordnung je Typ

Typnamen wie im Sync-Protokoll (`server/app/sync.py`, `ENTITIES`); sie gehen in die Signatur ein.

| Typ | `core` (Stufe `veh.{vehicle_id}`) | `detail` (Stufe) |
|---|---|---|
| `trip` | alle Felder ausser `detail` | Felder aus `TRIP_FOREIGN_MASKED`: `purpose`, `customer_id`, `customer_name`, `start_label`, `end_label`, `start_place_id`, `end_place_id`, `note`, `suggestion_*`, `track_hash`, `split_of`, `storno_reason`, `correction_reason`. Stufe: `priv` wenn privat (Kategorie `private` oder `private_mode`), sonst `read`; zusätzlich `shr.{vehicle_id}.{driver_sub}`, wenn der Fahrer Freigabe-Empfänger ist |
| `vehicle` | alle Felder | – |
| `odometer`, `fuel`, `maintenance`, `maintenance_item`, `maintenance_material`, `attachment` | alle Felder | – |
| `trip_period` | alle Felder | – |
| `material_article` | – | alle Felder; `read`, bei gesetztem `vehicle_id` zusätzlich `veh.{vehicle_id}` |
| `customer`, `purpose_rule`, `tax_param` | – | alle Felder; `read` |
| `place` | – | alle Felder; `priv` wenn `private`, sonst `read` |

Typen ohne `core` haben nur den Teil `detail`.

## 4. Regeln

- **Fahrt wird privat** (Kategorie → `private`): Der Server entfernt in der Anfrage des Schreibenden bei **allen** Revisionen
  dieser Fahrt die `read`-Wraps von `detail` und ergänzt `priv`-Wraps (Wraps sind nicht signiert, Kap. 5 der Spezifikation).
  Entspricht `privacy.mask(force=True)` für ältere Revisionen.
- **Freigabe entzogen**: neue Generation von `veh.{vehicle_id}` und Löschen der `shr.{vehicle_id}.{sub}`-Zuteilung.
- **Mitglied entfernt / Rolle gesenkt**: neue Generation von `read` (und `priv` bei Senkung von *Bearbeiten*) sowie aller `veh.*`.
- **Belege**: Datei mit eigenem Schlüssel `file_key` (32 Byte, Feld in `core` des `attachment`),
  `AEAD(file_key, n, datei, T("odovio-v1 blob", tenant, attachment_id))`, abgelegt als `n ‖ ct ‖ tag` in S3.
  `sha256` (Klartext) bleibt im verschlüsselten `core`; `blob_checks` prüfen den Hash des Chiffrats.
- **Revisionen** speichern den vollständigen Umschlag; die Hash-Kette läuft über den kanonischen Umschlag (ohne `wraps`,
  damit das Umpacken die Kette nicht bricht).

## 5. Umsetzung Server (Phase 2b-1)

- Spalten: `env` (Umschlag mit `wraps`) in allen synchronisierten Tabellen, `trips.period`; `revisions.data` = Umschlag
  ohne `wraps`, die `wraps` je Revision in `revision_wraps` (Alembic 0008).
- `vehicle_id`/`period` kommen aus dem signierten Umschlag (`trip_period`: `period` → `month`). Die übrigen Elternverweise
  stehen nicht im Umschlag und kommen unsigniert im Feld `meta` der Sync-Op: `maintenance_id` (Pflicht bei
  `maintenance_item`/`maintenance_material`), `fuel_id`/`maintenance_id` (optional bei `attachment`), dazu
  `blob_sha256`/`blob_size` des Beleg-Chiffrats. Der Server prüft, dass das Elternobjekt zum selben Fahrzeug gehört.
- Nicht mehr serverseitig: Fahrer einer Fahrt (`driver_sub`, jetzt in `core`). Der Fahrzeug-Scope bestimmt «eigene
  Fahrt» über den Akteur der ersten Revision.
- Monatssperre: nur für `trip` (über `period`); `odometer`/`fuel`/`maintenance` haben kein Monats-Metadatum und sind im
  verschlüsselten Modus serverseitig nicht gesperrt (Clients prüfen).
- «Fahrt wird privat» und Rotation: Der Client schickt die neuen Wraps (`POST /api/v2/e2e/tenants/{t}/rewrap`); der
  Server prüft sie mit den Schlüsseln aus `Odovio-Keys` (alter DEK = neuer DEK, öffnet das signierte Chiffrat).
  Betrifft das den aktuellen Stand, folgt eine technische Revision `rewrap` (neue `last_seq`), damit andere Geräte die
  neuen wraps über `/changes` erhalten.

## 6. Inhalt eines Teils (Phase 2b-2, `server/app/vault.py`)

- Klartext eines Teils = UTF-8-JSON-Objekt; Schlüssel = Feldnamen wie im Klartext-Sync (`data` der Sync-Op, Schema in
  `server/app/schemas.py`), Datum als `YYYY-MM-DD`, Zeitpunkte als ISO-8601 mit Offset (wie im Sync).
- Fahrt: `detail` enthält genau die Felder der Tabelle oben (inkl. `storno_reason`/`correction_reason`, wenn die Version
  eine Begründung trägt), `core` alle übrigen. Einteilige Typen: alle Felder im einen Teil.
- Fehlende Felder gelten mit dem Schema-Default; unbekannte Felder ignoriert der Server; Pflichtfelder (ausser
  Elternverweisen/Monat, die aus den Metadaten kommen) müssen gesetzt sein, sonst gilt der Eintrag als ungültig (409).
- Metadaten (Fahrzeug, Monat, Elternverweise) gelten immer aus Zeile/Umschlag, auch wenn sie zusätzlich im Inhalt
  stehen. Belege: `sha256`/`size` im Inhalt beschreiben die Klartextdatei, die Spalten das Chiffrat.

## 7. Archiv der Klartext-Revisionen (Phase 2b-3, `server/app/e2e_archive.py`, Alembic 0009)

Umschlag und Prüfung: [KRYPTO-SPEC.md](KRYPTO-SPEC.md) Kap. 9. Zuordnung:

| Revision | Typ / Id | Teile und Stufen |
|---|---|---|
| `trip` | `rev:trip` / `{id}@{seq}` | `core` (`veh.{v}`): alle Felder ausser `detail`; `detail` (`priv` wenn damals oder heute privat, sonst `read`; + `shr.{v}.{Fahrer}` bei aktiver Freigabe): Felder aus `TRIP_FOREIGN_MASKED` |
| `vehicle`, `odometer`, `fuel`, `maintenance`, `maintenance_item`, `maintenance_material`, `attachment`, `trip_period` | `rev:{Typ}` / `{id}@{seq}` | `core` (`veh.{v}`): alle Felder |
| `material_article` | `rev:material_article` | `detail`: `read`, mit Fahrzeug + `veh.{v}` |
| `customer`, `purpose_rule`, `tax_param` | `rev:{Typ}` | `detail`: `read` |
| `place` | `rev:place` | `detail`: `priv` wenn damals oder heute privat, sonst `read` |
| `membership`, `vehicle_share`, `tenant_crypto` | – | nicht archiviert (keine Fachdaten, bleiben Klartext) |

- `v` = Fahrzeug des **aktuellen** Eintrags (Umschlag der Fachtabelle), nicht das historische `vehicle_id`: der Verlauf
  eines Objekts ist für dieselben Personen sichtbar wie das Objekt heute.
- Teil-Inhalt: Feldname → **JSON-Text** des Werts (nicht der Wert selbst, anders als Kap. 6), damit der Server den
  gehashten Text byte-genau zusammensetzen kann.
- Datenhaltung: `revision_archive (tenant_id, seq)` – `env` ohne `wraps`, `wraps` getrennt, `data_sha256`,
  `archived_by`, `created_at`/`updated_at`. Bereinigte Revisionen: `revisions.data = {"archive":true,"purged":true}`,
  `revisions.payload_sha256` = SHA-256 der ursprünglichen Hash-Eingabe.
- Lesen (Verlauf/Bericht/Aktivität): bereinigte Revision → Archiv entschlüsseln (Stufen wie oben; fehlende, nicht
  zustehende Stufe → Felder `null`, privater Ort → «Privater Ort»).
