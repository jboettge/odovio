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
