# Konzept: Verschlüsselung der Kundendaten

Stand 06.12.2026 – Entwurf, nichts umgesetzt. Ergänzt [KONZEPT-ABO.md](KONZEPT-ABO.md). Entscheide offen (Kap. 0.7 und 12).

## 0. Empfehlung: voller Funktionsumfang mit Schlüsseln beim Kunden (Variante B)

Kap. 1–12 beschreiben **Variante A** (strikte Ende-zu-Ende-Verschlüsselung): maximal sicher, aber ohne Server-PDF,
Server-KI, Routing und vorerst ohne Web. **Variante B** behält alle Funktionen und schützt fast genauso gut.
Schlüssel, Signaturen, Einladungen und Wiederherstellung aus Variante A (Kap. 4–6) gelten unverändert.

### 0.1 Prinzip

- **Gespeichert wird nur Chiffrat**: Datenbank, Revisionen, Backups, S3-Belege.
- **Der Schlüssel liegt beim Kunden**, nicht auf dem Server. Der Client schickt ihn mit jeder Anfrage mit, für den Server
  verschlüsselt (HPKE an einen Prozess-Schlüssel des Servers, nicht im Klartext im Header).
- **Klartext nur im Arbeitsspeicher**, nur während der Anfrage eines berechtigten Benutzers. Danach verworfen.
  Der Server braucht nie Daten ohne anwesenden Benutzer: Integritätsprüfung läuft über Chiffrat, Erinnerungen auf dem Gerät,
  Paperless-Ablage beim Monatsabschluss in der Anfrage des Benutzers.
- **Rollen über Schlüsselstufen** (wie Kap. 5): Wer *Lesen* hat oder ein geteiltes Fahrzeug nutzt, schickt nur die Schlüssel seiner Stufe mit.
  Auch ein kompromittierter Server sieht während dieser Anfrage keine Privatfahrt-Details oder fremden Orte.
- **Jeder Eintrag vom Autor signiert** (Ed25519): der Server kann nichts unbemerkt fälschen oder unterschieben.

### 0.2 Vergleich

| Szenario | heute | Variante B (empfohlen) | Variante A (strikt) |
|---|---|---|---|
| Datenbank, Backup, S3 gestohlen | alles lesbar | nur Chiffrat | nur Chiffrat |
| Server übernommen, Angreifer liest mit | alle Mandanten | nur Mandanten, die **während** der Übernahme aktiv sind, nur in der Stufe des Benutzers | nichts (App); Web nur bei Variante C |
| Einträge fälschen | möglich | erkennbar (Signatur) | erkennbar (Signatur) |
| Betreiber/Insider | alles | nur durch Code-Änderung und nur aktive Mandanten, erschwert durch signierte Images (0.4) | nichts |
| Funktionen | alle | **alle**, Web inklusive | eingeschränkt |
| Aufwand | – | ca. 3–4 Monate | ca. 4–5 Monate + Web |

### 0.3 Schlüssel entsperren ohne Komfortverlust

- **Passkey mit PRF-Erweiterung** (iOS 18+, Safari 18+, Chrome): aus dem Passkey wird ein Schlüssel abgeleitet, der den Kontoschlüssel entsperrt.
  Passkeys synchronisieren über den iCloud-Schlüsselbund bzw. Passwortmanager → neues Gerät oder Browser ohne QR-Code und ohne Code-Eingabe.
- Ersatzweise: Gerät koppeln per QR-Code oder Wiederherstellungscode (Notfallblatt, Kap. 4).
- Im Browser liegt der Kontoschlüssel als nicht exportierbarer `CryptoKey` in IndexedDB, beim Abmelden gelöscht.

### 0.4 Härtung ohne Funktionsverlust

| Massnahme | Wirkung |
|---|---|
| TLS bis in den Pod (Caddy auf OPNsense leitet heute HTTP ins LAN weiter → neu: HTTPS zum Ingress oder TLS-Passthrough) | kein Klartext im internen Netz |
| Schlüssel-Header und Request-Bodies nie loggen (Caddy, Uvicorn, Fehlerberichte); Swap und Core-Dumps aus | keine Schlüssel/Daten in Logs |
| Interne Dienste (vLLM, OSRM, Photon) ohne Request-Logging, nur aus dem odovio-Namespace erreichbar (NetworkPolicy) | Klartext nur flüchtig |
| KI-Anfragen weiter ohne Privatfahrten und Koordinaten (heute schon) | Datensparsamkeit |
| Signierte Images (cosign), Argo CD nimmt nur signierte Images, reproduzierbare Builds | Code-Änderung durch Angreifer oder Insider fällt auf |
| Prozess-Schlüssel des Servers (HPKE) nur im Speicher, bei jedem Start neu, öffentlicher Teil signiert ausgeliefert | mitgeschnittene Anfragen später nicht entschlüsselbar |
| Später: Confidential VM (AMD SEV-SNP, EPYC ab Milan; Unterstützung in Proxmox prüfen) mit Remote Attestation – Clients geben Schlüssel nur an nachgewiesen unveränderten Server-Code | schützt auch gegen Host/Hypervisor und unbemerkte Code-Änderung, nähert sich Variante A |

### 0.5 Datenmodell

- Fachtabellen: Metadaten im Klartext (`id`, `tenant_id`, `vehicle_id`, `version`, `deleted`, `last_seq`, Monat), Inhalt als Umschlag (`core`, `detail`, Signatur) wie Kap. 5.
- Abfragen nach Inhalt (Datum, Kategorie, km) laufen nach dem Entschlüsseln im Speicher. Mandanten sind klein (einige tausend Einträge) → je Anfrage vertretbar, Zwischenspeicher nur im Prozess und nur für die Dauer der Anfrage.
- Hash-Kette über die Umschläge, signierte Anker wie heute.

### 0.6 Umsetzung (grob)

| Phase | Inhalt | Aufwand |
|---|---|---|
| 1 | Krypto-Kern App + Web (Kap. 4), Passkey-PRF, Notfallblatt | 3–4 Wochen |
| 2 | Server: Datenzugriffsschicht (ent-/verschlüsseln), Migration der Fachtabellen auf Umschläge, HPKE-Schlüsselübergabe | 4–5 Wochen |
| 3 | Signaturen, Mitgliederkette, Einladungen mit Geheimnis im `#`-Teil, Schlüsselstufen für Lesen/Freigaben | 3 Wochen |
| 4 | Härtung 0.4 (TLS bis Pod, Logs, signierte Images), externes Review | 2–3 Wochen |

### 0.7 Entscheide (Jakob, 06.12.2026)

1. **Variante B ist Standard** für alle Kundenmandanten. Variante A kommt später als Option «Maximaler Schutz».
2. **Entsperren per Passkey (PRF)**, Wiederherstellungscode als Ersatz. Passkey-PRF ab iOS 18; unter iOS 17 Gerät koppeln oder Code.
3. **Confidential VM entfällt**: EPYC 7302P (Rome, Zen 2) kann SEV/SEV-ES, aber kein SEV-SNP. SEV-ES ohne SNP bietet keine belastbare
   Attestierung. Möglich später mit EPYC 7003 (Milan, gleicher Sockel SP3; BIOS-Unterstützung des Boards prüfen).
4. **Interne j-mb-Mandanten ebenfalls auf Variante B**. Umstellung je Mandant durch einen Verwalter (Kap. 0.8).

### 0.8 Umstellung bestehender Mandanten

Ein Verwalter startet in der App «Verschlüsseln». Der Mandant ist bis zum Abschluss schreibgeschützt.
Die App lädt alle Einträge und Belege, erzeugt die Stufenschlüssel, verschlüsselt und **signiert** jeden Eintrag
und lädt die Umschläge in Stapeln hoch. Der Server prüft und ersetzt den Klartext im **aktuellen Stand** (Fachtabellen,
Belegdateien). Die bisherige Hash-Kette wird mit einem signierten Anker abgeschlossen; die neue Kette beginnt mit einem
Verweis darauf. So gibt es keinen Eintrag ohne Signatur, und der Server muss nie selbst verschlüsseln.

**Umgesetzt (Phase 2b-1, `app/e2e_migration.py`)** – Endpunkte unter `/api/v2/e2e/tenants/{t}/migration`:

| Schritt | Endpunkt | Wirkung |
|---|---|---|
| Stand | `GET …/migration` | Modus, offene/umgestellte Einträge je Typ (Mitglieder) |
| Start | `POST …/start` | nur Verwalter mit Kontoschlüsseln, der die aktuelle Generation von `read`, `priv`, `veh.{v}` (jedes Fahrzeug) und `shr.{v}.{s}` (jede aktive Freigabe) hält – sonst 409 mit `missing`. Signierter Anker auf den Klartext-Kopf, Journal `tenant_crypto` (`plain_head`), Modus `migrating`: Sync/Upload/Pull/Auswertungen 423, nur die Umstellungs-Endpunkte schreiben |
| Export | `GET …/export?cursor=&limit=` | noch nicht umgestellte Einträge im Klartext (Format wie `/changes`, unmaskiert), je Eintrag `expect` (erwartetes `vehicle`/`period`, Stufe `read`/`priv`, nötiger `shr`-Wrap, `veh` bei Artikeln mit Fahrzeug), Belege mit `blob_present`; Dateien über den bisherigen `GET …/attachments/{id}/blob` |
| Stapel | `POST …/batch` `{items:[{entity,id,env,blob?}]}` (≤ 200, alles oder nichts) | Umschlag auf der **aktuellen** Version, geprüft wie im Sync; Metadaten = Klartext; Privatfahrt/privater Ort → `priv`, Fahrt eines Freigabe-Empfängers → zusätzlich sein `shr`; Inhalt → NULL, Revision `encrypt` (Version unverändert). Gleicher Umschlag erneut → `unchanged`; anderer → 409 |
| Belegdatei | `POST …/attachments/{id}/blob` (Roh-Body) | Chiffrat ersetzt die Klartextdatei (Grösse/SHA-256 wie im Stapel angegeben); idempotent |
| Abschluss | `POST …/finish` | nur wenn alle Einträge und alle gespeicherten Dateien umgestellt sind (sonst 409 mit `pending`/`blobs_pending`): Journal (`gens`, Zähler), signierter Anker, Modus `encrypted` |
| Abbruch | `POST …/abort` | nur solange nichts umgestellt ist → zurück auf `plain`; danach 409 (Umstellung abschliessen) |

**Klartext im Journal: verschlüsselt archivieren (Phase 2b-3, Entscheid Jakob «Verschlüsselt archivieren»).** Die
Umstellung verschlüsselt nur den aktuellen Stand. Die Revisionen aus der Klartext-Zeit (`revisions.data`,
`seq ≤ plain_head`) sind per DB-Trigger unveränderlich, die App-Rolle hat kein UPDATE/DELETE, und sie sind Glieder der
Hash-Kette. Sie werden deshalb in zwei getrennten Schritten ersetzt – der Inhalt geht nie verloren, die Kette bleibt
prüfbar und der Verlauf mit Schlüsseln lesbar:

1. **App archiviert** (Verwalter, jederzeit nach Abschluss der Umstellung, `app/e2e_archive.py`) – Endpunkte unter
   `/api/v2/e2e/tenants/{t}/archive`, nur Verwalter:

   | Endpunkt | Wirkung |
   |---|---|
   | `GET …/status` | Modus, `plain_head`, `candidates`, `archived`, `pending`, `purged` (jeder Modus) |
   | `GET …/export?cursor=&limit=` | nur `encrypted` (sonst 409): noch nicht archivierte Klartext-Revisionen der Fachobjekte (`seq ≤ plain_head`) mit `data`, `fields` (Feld → kanonischer JSON-Text) und `expect` (`type`, `id`, `version`, `deleted`, `vehicle`, `period`, `parts`, `levels`) |
   | `POST …/batch` `{items:[{seq, env}]}` (≤ 200, alles oder nichts) | nur `encrypted`, mit `Odovio-Keys` (sonst 428): Archiv-Umschlag ([KRYPTO-SPEC.md](KRYPTO-SPEC.md) Kap. 9) prüfen – Signatur des Verwalters, Typ/Id/Version/Metadaten, **genau** die erwarteten Stufen, jeder Wrap öffnet denselben DEK (alle Schlüssel mitschicken), Teile ergeben zusammengesetzt **exakt** `revisions.data` (sonst 422). Speichern in `revision_archive` (Umschlag ohne wraps, wraps getrennt, SHA-256 des geprüften Klartexts). Gleicher Umschlag erneut → `unchanged`, anderer → 409 |

   Revisionen der Mitglieder-/Freigabe-/Krypto-Journale (`membership`, `vehicle_share`, `tenant_crypto`) enthalten
   keine Fachdaten und bleiben Klartext.
2. **Betrieb bereinigt** (einmalig, DB-Owner, nur mit ausdrücklicher Freigabe des Inhabers) –
   `python -m app.purge_archived_revisions --tenant <slug>` (Probelauf, Standard), nach Sicherung
   `… --execute --approved-by "<Name, Datum, Referenz>"`. Betrieb: [BETRIEB-ARCHIV.md](BETRIEB-ARCHIV.md).
   Verweigert (Exit 2, nichts geändert) bei Modus `plain`/`migrating`, fehlendem Archiv-Eintrag, ungültigem Archiv,
   Klartext ≠ dem beim Hochladen geprüften, fehlerhafter Kette oder fehlerhaften Ankern, fehlendem/abgeschaltetem
   Trigger, Verbindung ohne Owner-Recht. In **einer** Transaktion: `revisions` für Schreiber sperren (Leser laufen
   weiter), nur den Trigger `fzb_revisions_no_change` abschalten (transaktionale DDL – für andere Sitzungen nie sichtbar
   aus, Fehler → Rollback stellt ihn wieder her), `data` = `{"archive":true,"purged":true}`, `payload_sha256` = SHA-256
   der bisherigen Hash-Eingabe (Alembic 0009), Trigger an und kontrollieren, Kette erneut prüfen, Journal
   `tenant_crypto`/`archive` Aktion `purge` (Akteur `system:archive-purge`, Freigabe im Inhalt), signierter Anker,
   Prüfstand entwertet (nächste Prüfung vollständig).
3. **Prüfen** (`GET /api/t/{t}/audit/verify`, Antwort `purged`, `purged_verified`, `verification_mode`):
   - **ohne Schlüssel – «ohne Schlüssel eingeschränkt»:** Platzhalter unverändert, `prev_hash`-Verkettung, gespeicherter
     Hash wird übernommen (nicht neu berechnet), Archiv-Eintrag vorhanden, passend (Typ/Id/Version/Mandant) und gültig
     signiert; signierte Anker über die Kettenköpfe. Belegt: kein Glied fehlt, wurde umgehängt oder nachträglich
     ersetzt; das Archiv stammt von einem Verwalter. Nicht belegt: dass das Archiv den ursprünglichen Klartext enthält.
   - **mit Schlüsseln (`Odovio-Keys`) – «vollständig»:** zusätzlich je bereinigter Revision das Archiv entschlüsseln,
     Klartext zusammensetzen, SHA-256 = `data_sha256` = `payload_sha256` und Hash **neu berechnet** = gespeicherter Hash.
     Belegt: der archivierte Inhalt ist genau der ursprünglich gehashte. Mit Schlüsseln prüft auch die inkrementelle
     Prüfung alle bereinigten Revisionen bis zum Prüfstand nach.
   - Verlauf, Bericht (Änderungen), Aktivität lesen bereinigte Revisionen aus dem Archiv (Stufen wie beim aktuellen
     Stand; Stufe steht nicht zu → Felder maskiert; zugeteilt, aber nicht mitgeschickt → 428/403).
4. **Danach (Betrieb):** Klartext bleibt noch in Datenbank-Sicherungen, im WAL/PITR-Archiv, in freien Datenbankseiten
   (bis `VACUUM FULL revisions`, SQLite `VACUUM`), in alten S3-Objektversionen der ersetzten Belegdateien
   (Bucket-Versionierung → Altversionen löschen) und in nicht überschriebenen Dateisystem-Blöcken. Sicherungen nach
   ihrem Aufbewahrungsplan auslaufen lassen. **Vorher klären:** Aufbewahrungspflicht (z. B. 10 Jahre Geschäftsbücher) –
   das Archiv erfüllt sie nur, solange die Schlüssel verfügbar sind (Notfallblatt, Wiederherstellungscode).

Erst danach gilt «der Server speichert nur Chiffrat» auch für die Geschichte eines umgestellten Mandanten.

### 0.9 Architektur der Umsetzung

| Weg | Ablauf |
|---|---|
| Schreiben (App, Web) | Client verschlüsselt und signiert den Umschlag. Server prüft Signatur (Schlüssel des Autors), Rolle, Abo, Monatssperre und speichert. |
| Lesen App | Sync liefert Umschläge; die App prüft Signaturen und entschlüsselt lokal (Offline wie heute). |
| Lesen Web, Berichte, PDF, KI, Statistik | Client schickt `Odovio-Keys`; der Server entschlüsselt im Speicher und antwortet wie heute. Die Web-Oberfläche prüft keine Signaturen selbst: ihr Code kommt ohnehin vom Server. |
| Datenhaltung | Fachtabellen: Metadaten-Spalten + Spalte `env` (Umschlag); Inhaltsspalten bleiben leer. Lesezugriff nur über eine Schicht `vault`, die Zeilen entschlüsselt und als losgelöste Objekte liefert (nie zurück in die Session, damit kein Klartext gespeichert wird). |
| Integrität | Hash-Kette über Umschläge ohne `wraps`; Prüfung ohne Schlüssel möglich. |

Technische Festlegungen: [KRYPTO-SPEC.md](KRYPTO-SPEC.md).

**Stand Phase 2b-1 (Speichern und Sync, `app/e2e_sync.py`, Alembic 0008):**

- Modus je Mandant in `tenant_crypto.mode`: `plain` (unverändert wie bisher) · `migrating` · `encrypted`.
- Datenhaltung: `env` = vollständiger Umschlag (kanonisches JSON inkl. `wraps`); Metadaten-Spalten `id`, `version`,
  `deleted`, `last_seq`, `vehicle_id`, `maintenance_id` (Wartungspositionen/-material), `fuel_id`/`maintenance_id`
  (Belege), `trips.period`, `trip_periods.month`, Prüfsumme/Grösse des Beleg-Chiffrats; alle Inhaltsspalten NULL
  (NOT NULL in der DB aufgehoben, Pflichtfelder prüft im Klartext-Modus weiter das Schema).
- Hash-Kette: `revisions.data` = kanonischer Umschlag **ohne** `wraps`, gehasht wie bisher (Format von `app/audit.py`
  unverändert); `wraps` in der veränderlichen Tabelle `revision_wraps` (umpackbar). Die Integritätsprüfung vergleicht
  ohne Schlüssel: Umschlag ohne `wraps` = letzte Revision, Version/`deleted`/Metadaten passend, Inhaltsspalten leer,
  Signatur gültig (öffentlicher Kontoschlüssel des Autors).
- Sync (`POST /api/t/{t}/sync`, `GET …/changes`, gleiche Pfade): Ops mit `env` (+ optional `meta`: `maintenance_id`,
  `fuel_id`, `blob_sha256`, `blob_size`) statt `data`. Klartext-Ops an verschlüsselte Mandanten → 409 (ganze Anfrage),
  Umschläge an Klartext-Mandanten → 409, während der Umstellung 423. Version = aktuelle + 1 (sonst `rejected` mit
  aktueller `version`; der Client lädt neu und signiert neu); `base_version` ≠ aktuell bei passender Version →
  `conflict`. Löschen = Umschlag mit `deleted: true`. Monatssperre über die Metadaten (Begründung `reason` der Op nur
  geprüft, nicht gespeichert – sie gehört verschlüsselt in den Eintrag). Monatsabschlüsse schreibt der Client
  (`trip_period`, nur abgelaufene Monate, Fahrzeug/Monat unveränderlich, kein Storno).
- Belege: Chiffrat per `PUT …/attachments/{id}/blob` (`application/octet-stream`), `GET` liefert das Chiffrat.
- Umpacken: `POST /api/v2/e2e/tenants/{t}/rewrap` (Prüfung mit `Odovio-Keys`: alter und neuer DEK gleich).

**Stand Phase 2b-2 (Lesen verschlüsselter Mandanten: `app/vault.py`, `app/vault_source.py`, `app/source.py`,
`app/vault_guard.py`):** alle Auswertungen wie im Klartext – Fahrzeugliste, Statistik, Fahrzeug-PDF,
Fahrtenbuch-PDF/CSV, Jahresbericht (JSON/PDF), Monatsprüfung, Monatsabschluss, Verlauf, Aktivität, KI-Vorschlag,
Beleg-Scan.

- **Eine Rechenlogik, zwei Quellen:** Statistik, Fahrtenbuch, Bericht, Steuer, Aktivität und Monatsprüfung lesen über
  eine Quelle (`src`): `DbSource` (Klartext, SQL wie bisher) oder `VaultSource` (verschlüsselt). `VaultSource` lädt
  Zeilen über Metadaten (Fahrzeug, Monat `period`, Elternverweise), `Vault` prüft je Umschlag die Signatur (öffentlicher
  Kontoschlüssel des Autors, je Anfrage zwischengespeichert), entschlüsselt die Teile, für die `Odovio-Keys` einen
  Schlüssel liefert, und gibt **losgelöste** Modellobjekte zurück (nie in einer Session). Revisionen (Verlauf, Bericht,
  Aktivität) mit den wraps aus `revision_wraps`; Revisionen aus der Klartext-Zeit bleiben Klartext. Abgeleitet wie im
  Klartext: Monat mit nicht storniertem `trip_period` = abgeschlossen, seine Fahrten = `locked`; technische
  Revisionen (`encrypt`, `rewrap`) erscheinen nicht in Bericht/Fahrtenbuch-Änderungen und Aktivität.
- **Teile-Inhalt** (Format der Clients): JSON-Objekt mit den Feldern wie im Klartext-Sync, Datum als ISO-Text;
  Fahrt: `detail` = Felder von `privacy.TRIP_FOREIGN_MASKED`, `core` = übrige; einteilige Typen: alle Felder.
  Fehlende Felder → Schema-Default; Metadaten (Fahrzeug, Monat, Elternverweise) gelten aus Zeile/Umschlag.
- **Fehlende Schlüssel:** ohne `Odovio-Keys` → **428** «Schlüssel fehlen – bitte in der App/im Web entsperren»
  (nie leere Daten). Teil mit Wrap einer Stufe, die dem Benutzer nach Rolle/Freigabe zusteht, aber Schlüssel fehlt →
  428, wenn zugeteilt, sonst **403** «Schlüssel … nicht zugeteilt». Steht die Stufe nicht zu → Felder des Teils
  `null` (= heutige Maskierung: Leser ohne `priv`, Gast bei fremden Fahrten); privater Ort → «Privater Ort».
  Ungültige Signatur/Umschlag/Inhalt → 409 (Integritätsprüfung ausführen). Bewusste Abweichung: ein privater Ort
  erscheint für die Leserolle auch in Fahrtenbuch/CSV als «Privater Ort» (Klartext zeigte dort den Namen).
- **Monatsabschluss verschlüsselt:** `POST …/periods/{m}/close` prüft wie im Klartext (Lücken, unbestätigte Fahrten,
  km-Kette, Begründung bei `force`) und liefert nur einen **Vorschlag** `{sign_required: true, period: {…summary},
  freeze: [{trip_id, changes}], locked_trips, gaps, mismatches, forced}` – der Server schreibt nichts. Der Client
  übernimmt `freeze` (eingefrorene Kunden-/Ortsnamen) als neue Fahrt-Versionen, signiert dann den `trip_period`
  (Inhalt = `period`) und schickt ihn per Sync. Ab dann sperrt der Server über die Metadaten (`trips.period`,
  `trip_periods.month`); ein Sync mit einem `trip_period` erzwingt den signierten Anker wie im Klartext.
- **Sperre gegen Klartext** (`app/vault_guard.py`, SQLAlchemy `before_flush`): Fachobjekte mit Umschlag oder in
  Mandanten `migrating`/`encrypted` dürfen keine Inhaltsspalte setzen (auch nicht über Spalten-Defaults oder `merge`
  eines entschlüsselten Objekts), neue Revisionen von Fachobjekten müssen Umschläge sein → Abbruch + Sicherheitsereignis.
- **Umpacken verteilen:** ändert `rewrap` den aktuellen Stand, schreibt der Server eine technische Revision `rewrap`
  (gleiche Version, gleicher Umschlag ohne wraps, neue wraps in `revision_wraps`) und setzt `last_seq` – andere Geräte
  erhalten die neuen wraps über `/changes`.
- **KI** (Vorschlag, Scan): Klartext kommt vom Client im Body, der Server liest dafür nichts aus der DB.
- **Leistung** (Messung `tests/test_e2e_read.py::test_benchmark_year_report`, `FZB_BENCH=1`): 5'000 Fahrten +
  1'000 Tankvorgänge eines Fahrzeugs, verschlüsselt → Jahresbericht 1.3 s (SQLite) / 1.6 s (PostgreSQL),
  Fahrtenbuch-CSV 1.2–1.3 s, Statistik 1.3 s (je Anfrage alles neu entschlüsselt, Zwischenspeicher nur je Anfrage).
  CSV verschlüsselter Mandanten wird im Speicher erzeugt (nicht gestreamt).
- Offen: Schlüssel älterer Generationen nach einer Rotation (Einträge, die noch nicht umgepackt sind, brauchen sie –
  heute 403, wenn nicht zugeteilt); Gast-Fahrtenbuch löst Orte/Kunden des Mandanten nicht auf (Stufe `read` fehlt
  ihm, Anzeige «–» wie bei fremden Fahrten).

**Stand Phase 2b-3 (verschlüsseltes Archiv der Klartext-Revisionen: `app/e2e_archive.py`, `app/archive_check.py`,
`app/purge_archived_revisions.py`, Alembic 0009):** Ablauf in 0.8.

- Tabelle `revision_archive` (`tenant_id`, `seq`) → Archiv-Umschlag ohne wraps (`env`), wraps getrennt (`wraps`),
  `data_sha256` (SHA-256 des beim Hochladen geprüften Klartexts), `archived_by`, Zeitpunkte. App-Rolle: SELECT, INSERT,
  UPDATE (wie alle Fachtabellen, kein DELETE); Schutz über die Signatur und den Hash in der Kette, nicht über Rechte.
- Spalte `revisions.payload_sha256`: nur bei bereinigten Revisionen (Platzhalter `{"archive":true,"purged":true}`).
  Format der Hash-Kette unverändert: `hash = sha256(prev_hash + "\n" + kanonisch(Hash-Felder))`; für bereinigte
  Revisionen ist die Hash-Eingabe nur über das Archiv rekonstruierbar.
- `app.audit.verify_chain(…, purged=Prüfer)`: bereinigte Revisionen → Platzhalter + `prev_hash` + Prüfer
  (`archive_check.ArchiveVerifier`: ohne Schlüssel Archiv/Signatur, mit `Vault` zusätzlich Inhalt und Hash).
- System-Akteure (`system:…`) erscheinen nicht in Mitgliederliste/Rollen-Journal.
- Offen: Umpacken (`rewrap`) der Archiv-wraps nach einer Schlüsselrotation (Endpunkt fehlt; bis dahin ältere
  Generationen aufbewahren); PDF-Berichte prüfen die Kette nur ohne Schlüssel.

**Stand Phase 3 Web (Variante B im Web-Frontend, `web/src/crypto/`, Server `app/e2e_api.py`, Alembic 0010):**

- **Tresor** (`crypto/tresor.ts`, `crypto/session.ts`): Kontoschlüssel (X25519/Ed25519) und Stufenschlüssel nur im
  Speicher des Tabs (Neuladen = gesperrt). Einrichten: Wiederherstellungscode (11 Gruppen), Notfallblatt mit QR,
  Kontrolle von zwei zufälligen Gruppen, danach optional Passkey mit PRF (`rp.id` = Hostname; ohne PRF: Hinweis, Code
  bleibt). Entsperren mit Passkey oder Code. Konto → «Verschlüsselung»: Stand, einrichten, entsperren, Passkey
  hinzufügen, sperren. Geräte koppeln folgt.
- **Anfragen** (`api/client.ts` `decorate`/`recover`): an verschlüsselte Fahrzeugbücher `Odovio-Keys` mit den
  gehaltenen Stufenschlüsseln, HPKE an den Server-Schlüssel, `exp` = jetzt + 240 s, ca. 3 min wiederverwendet.
  428 → Entsperren-Dialog, danach genau einmal neu senden; 403 «nicht zugeteilt» → Hinweis «Wartet auf Freigabe».
- **Schreiben** (`crypto/engine.ts` `encryptOps`, eine Stelle für alle Schreibwege über `store/sealed.ts`): Inhalt =
  aktueller Stand + Änderung, Version = aktuelle + 1, Teile und Stufen nach KRYPTO-FELDER, signiert; Op ohne Klartext
  (`data: {}`, nur `env`/`meta`). Fahrer/Fahrername werden beim Anlegen gesetzt und bleiben, eingefrorene Kundennamen
  nur über den Monatsabschluss. Belege: Datei mit eigenem Schlüssel verschlüsselt, `file_key` im Umschlag, Chiffrat
  per `PUT …/blob`. Versionskonflikt → neu laden, neu versiegeln, einmal wiederholen.
- **Monatsabschluss** (`store/monthClose.ts`): Vorschlag des Servers → eingefrorene Fahrten als neue Versionen, dann
  `trip_period` (Inhalt = `period`) signiert per Sync.
- **Einladungen:** Verwalter versiegelt die Stufenschlüssel der Einladung (`inviteSeal`) mit einem Geheimnis, das nur
  im Link-Fragment `#k=…` steht (nie zum Server); Server speichert das Schlüsselpaket (`PUT …/invites/{id}/key-blob`).
  Der Eingeladene öffnet es nach dem Annehmen und übernimmt die Schlüssel in seinen Tresor. Ohne Paket bzw. ohne
  Fragment: «Wartet auf Freigabe», bis ein Verwalter entsperrt – dessen App teilt offene Zuteilungen automatisch zu
  (`GET …/pending-grants`, Hinweis «Schlüssel zugeteilt an …»).
- **Verwaltung → Verschlüsselung** (`views/EncryptionView.vue`, nur Verwalter): Stand, Umstellung mit Fortschritt
  (Stapel à 200, Belege einzeln, fortsetzbar nach Abbruch/Neuladen, «Umstellung abbrechen» solange nichts umgestellt
  ist, Anhalten jederzeit), Mitglieder ohne Kontoschlüssel, Zuteilungen, Verlauf archivieren mit Fortschritt und
  Hinweis auf die Bereinigung durch den Betrieb ([BETRIEB-ARCHIV.md](BETRIEB-ARCHIV.md)).
- **Mock** (`web/mock/crypto.mjs`): verschlüsselter Modus mit derselben Krypto (`src/crypto/v1.ts`), vereinfachte
  Prüfung (siehe Kopfkommentar); E2E-Test `web/tests/e2e/encryption.spec.ts` (einrichten, umstellen, Beleg, Abschluss,
  Archiv, Entsperren mit Code, Passkey-PRF über den virtuellen Authenticator).
- Offen: Signaturen beim Lesen prüft das Web nicht selbst (siehe 0.9, Code kommt vom Server); Rolle des Zuteilenden
  wird im Client nicht geprüft; Umpacken älterer Revisionen nach einer Rotation; Geräte koppeln; Schlüssel werden je
  Vorgang neu importiert (kein `CryptoKey`-Zwischenspeicher).

**Stand Phase 3 (iOS-App, `ios/Fahrzeugbuch/Crypto/E2E*.swift`, `KeyVault.swift`, `PasskeyPRF.swift`,
`Views/EncryptionViews.swift`):** Konto einrichten/entsperren (Wiederherstellungscode + Notfallblatt, Passkey-PRF ab
iOS 18, RP `www.odovio.ch`, AASA `server/app/web.py`), Zuteilungen → Schlüsselbund, automatische Zuteilung durch
Verwalter-Geräte, Sync mit Umschlägen (`env` + `meta`, Pull entschlüsselt/maskiert), Belege mit `file_key`,
`Odovio-Keys` (~3 min), 423/428/403, Monatsabschluss mit signiertem `trip_period`. Testvektoren der Umschläge:
`server/tools/gen_e2e_vectors.py` → `docs/crypto/e2e-records-v1.json`. Gerätetest, Exportkontrolle und Lücken
(Freigabe-Empfänger ohne Auto-Zuteilung, Einladungs-Schlüsselpakete und `pending-grants` in der App noch nicht angebunden – Endpunkte seit Phase 3 Web vorhanden, kein Rewrap älterer
Revisionen, Gerät koppeln): [TESTFLIGHT.md](TESTFLIGHT.md#ende-zu-ende-verschlüsselung-variante-b-phase-3--app).

## 1. Ziel und Bedrohungsmodell

Kundendaten (Fahrten, Orte, Tankvorgänge, Wartungen, Belege, Stammdaten) werden **auf dem Gerät** verschlüsselt.
Der Server speichert und verteilt nur Chiffrat. Er besitzt keinen Schlüssel.

| Angreifer | Geschützt? |
|---|---|
| liest Datenbank, Backups, S3-Belege | ja – nur Chiffrat |
| übernimmt den Server vollständig (root, Code, Secrets) | ja für gespeicherte und künftige Daten, **solange die Clients nicht von diesem Server ausgeliefert werden** (App: ja, Web: siehe Kap. 8) |
| Betreiber (odovio selbst), Hoster, Behörden mit Zugriff auf den Server | ja |
| fälscht oder verändert Einträge auf dem Server | ja – Einträge sind vom Autor signiert, Clients prüfen |
| unterdrückt Änderungen oder spielt alte Stände aus | erkennbar (signierte Kettenköpfe, Kap. 6) |
| kompromittiertes Endgerät eines Mitglieds | nein – dort liegen die Daten im Klartext |
| ehemaliges Mitglied | sieht nur, was es vor dem Entzug schon hatte |

Bewusst im Klartext bleiben (Metadaten): Konto (E-Mail, Name in Keycloak), Abo/Zahlung, Existenz der Mandanten, Anzahl/Grösse/Zeitpunkt
der Einträge, Objekt-IDs, Fahrzeug-ID, Monat (`YYYY-MM`, für die Sperre nach Monatsabschluss), IP-Adressen.

## 2. Grundidee: «Lokaler Modus + verschlüsselter Sync»

Die App kann heute schon alles ohne Server: Berichte, PDF, CSV, Monatsabschluss, Journal mit Hash-Kette
(`ios/Fahrzeugbuch/Local/*`). Der E2E-Modus baut darauf auf:

- **Rechnen, prüfen, Berichte**: nur auf dem Gerät (wie Betriebsart «Nur auf diesem iPhone»).
- **Server**: blinder Speicher und Verteiler für verschlüsselte Einträge, Schlüsselpakete und Signaturen. Dazu Konto, Abo, Rate-Limits.
- Bestehender Servermodus (Klartext) bleibt für interne Mandanten. Der Modus gilt je Mandant und ist nach dem Anlegen fix.

## 3. Was sich ändert

| Funktion heute (Server) | Im E2E-Modus |
|---|---|
| Fahrzeug-PDF, Fahrtenbuch-PDF, CSV, Jahresbericht (`report.py`, `logbook.py`, `tax.py`) | App (vorhanden: `LocalReports*.swift`) |
| Verbrauch, Kosten, Fälligkeiten (`stats.py`) | App (vorhanden im lokalen Modus) |
| km-Kette, Lücken, Monatsabschluss-Prüfung (`trips.py`) | App; Server sperrt nur nach Monat (Klartext-Metadatum) |
| Maskierung Leserolle / geteiltes Fahrzeug (`privacy.py`) | über getrennte Schlüssel (Kap. 5) |
| Aktivität (`activity.py`) | App entschlüsselt das Journal und baut die Texte selbst |
| Integritätsprüfung (`integrity.py`) | Server prüft Kette über Chiffrat; App prüft Signaturen und Inhalt |
| KI-Vorschläge Fahrtzweck (`classify.py`, vLLM) | auf dem Gerät (Regeln, Muster, Kalender; optional Apple-On-Device-Modell) oder ausdrückliches Opt-in je Anfrage |
| Beleg-Scan (`vision.py`) | Texterkennung auf dem Gerät (vorhanden: `TextRecognizer.swift`, `ReadingParser.swift`) |
| Routing/Adressen (OSRM, Photon) | Apple-Karten auf dem Gerät (vorhanden: `AppleGeocoder.swift`) |
| Monatsabschluss → n8n/Paperless | App lädt das PDF selbst hoch (Teilen-Menü) |
| Web-Oberfläche | eingeschränkt, siehe Kap. 8 |

## 4. Schlüssel

Algorithmen (iOS CryptoKit, Web Crypto API; keine Eigenbauten):
AES-256-GCM (Daten), X25519 + HKDF-SHA256 bzw. HPKE RFC 9180 (Schlüssel einpacken), Ed25519 (Signaturen), Argon2id (Wiederherstellungscode, im Web per WebAssembly).

| Schlüssel | Wo | Zweck |
|---|---|---|
| Geräteschlüssel (X25519, Ed25519) | Keychain «nur dieses Gerät», wenn möglich Secure Enclave | Gerät gegenüber Konto |
| Kontoschlüssel (X25519, Ed25519) | auf jedem Gerät des Kontos; auf dem Server nur verschlüsselt mit Wiederherstellungsschlüssel | Person: empfängt Mandanten-Schlüssel, signiert Einträge |
| Wiederherstellungscode | Papier/Passwortmanager der Person (24 Wörter oder QR), nie auf dem Server | Kontoschlüssel auf neuem Gerät wiederherstellen |
| Mandanten-Schlüssel je Stufe, mit Generation | beim Server je Mitglied eingepackt mit dessen Kontoschlüssel | Daten des Mandanten (Kap. 5) |
| Fahrzeug-Schlüssel, mit Generation | eingepackt für Mitglieder und Freigabe-Empfänger | Kerndaten eines Fahrzeugs |
| Dateischlüssel je Beleg | im (verschlüsselten) Eintrag | Belegdatei in S3 |

- Neues Gerät: QR-Code vom vorhandenen Gerät scannen (wie Signal) oder Wiederherstellungscode eingeben.
- **Alle Geräte und Code verloren = Daten verloren**, sofern kein anderes Mitglied den Mandanten hat. Darum beim Anlegen eines Mandanten Pflicht: **Notfallblatt** (PDF mit Wiederherstellungscode) ausdrucken oder sichern; die App fragt ihn einmal zur Bestätigung ab.

## 5. Daten verschlüsseln, Rollen und Freigaben abbilden

Jeder Eintrag (Revision) wird zum Umschlag:

```json
{ "id": "…", "type": "trip", "tenant": 42, "vehicle": "…", "period": "2026-12", "version": 3, "deleted": false,
  "core":   { "kid": "veh:…:g2", "nonce": "…", "ct": "…" },
  "detail": { "kid": "ten:write:g1", "nonce": "…", "ct": "…" },
  "author": "sub", "device": "dev-id", "sig": "Ed25519 über alles oben" }
```

- **AAD** = Mandant, ID, Typ, Version, Generation: der Server kann Chiffrate nicht zwischen Einträgen vertauschen.
- Rollen über Schlüsselstufen statt Server-Maskierung:

| Teil | Inhalt (Fahrt) | Schlüssel | lesen können |
|---|---|---|---|
| `core` | Fahrer, Zeit, km-Stände, Kategorie | Fahrzeug-Schlüssel | Mitglieder, Freigabe-Empfänger |
| `detail` | Ziel, Zweck, Route, Kunde, Orte | Mandanten-Schlüssel `write` | Mitglieder ab *Bearbeiten*, Autor (zusätzlich für den Autor eingepackt) |
| `detail` Privatfahrt | wie oben | Mandanten-Schlüssel `write` | wie oben; Rolle *Lesen* (Treuhand) bekommt diesen Schlüssel nicht → sieht Privatfahrten ohne Details |
| übrige Einträge | Tanken, Wartung, km-Stand | Fahrzeug-Schlüssel | Mitglieder, Freigabe-Empfänger |
| Stammdaten | Orte, Kunden, Regeln | Mandanten-Schlüssel `write` | ab *Bearbeiten* |

- Schreibrechte erzwingt weiter der Server (Rolle aus Mitgliedschaft). Zusätzlich prüfen die Clients: Signatur gültig, Autor zu diesem Zeitpunkt mit Schreibrecht Mitglied.
- **Entzug** (Mitglied entfernt, Freigabe entzogen): neue Schlüssel-Generation, neue Einträge nur noch damit. Alte Daten bleiben für die entfernte Person lesbar, soweit sie sie schon hatte (lässt sich technisch nicht zurückholen).

## 6. Mitglieder, Einladungen, Revisionssicherheit

- **Mitgliederliste ist signiert**: jede Änderung (hinzufügen, Rolle, entfernen) signiert ein Verwalter; die Clients prüfen die ganze Kette ab dem Gründer. Der Server kann kein Mitglied unbemerkt hinzufügen.
- **Einladung per QR-Code** (wie Fahrzeug teilen): der Link enthält nach `#` ein Einladungsgeheimnis. Browser und App senden den Teil nach `#` nie an den Server.
  Damit packt der Einladende die Schlüssel ein; die eingeladene Person entpackt sie, schickt ihren öffentlichen Kontoschlüssel, ein Verwalter-Gerät bestätigt und signiert die Aufnahme.
  Ein Angreifer auf dem Server kann so keinen eigenen Schlüssel unterschieben.
- **Hash-Kette** bleibt, aber über die Umschläge. Zusätzlich signieren die Clients regelmässig den Kettenkopf (z. B. beim Sync und beim Monatsabschluss). Ein Server, der Einträge unterdrückt oder alte Stände zeigt, fällt beim Vergleich der Köpfe auf.
- **Monatsabschluss**: die App erstellt PDF und Abschluss-Eintrag, signiert den Kettenkopf. Der Server sperrt den Monat (Metadatum `period`).
- **Konto löschen**: Kontoschlüssel und eingepackte Schlüssel löschen. Für alleinige Mandanten heisst das: Daten unlesbar (Crypto-Shredding). Vorher Export anbieten und auf Aufbewahrungspflicht hinweisen.

## 7. Abo und Mandant anlegen (zu KONZEPT-ABO.md)

- Kauf (App Store/Stripe) legt den Mandanten wie im Abo-Konzept an, aber **leer und ohne Schlüssel**.
- Danach erzeugt die App die Schlüssel, signiert den Gründungseintrag und lädt die eingepackten Schlüssel hoch. Erst dann ist der Mandant nutzbar.
- Für Abo und Abrechnung braucht der Server keine Kundendaten im Klartext.
- Abo-Ende `readonly`: der Server nimmt keine neuen Einträge an; Lesen und Export laufen auf dem Gerät weiter.
- Keycloak: eigener Realm `odovio` wie im Abo-Konzept. Keycloak kennt nur Anmeldedaten, nie Schlüssel.
  Das Keycloak-Passwort entsperrt **keine** Daten (sonst wäre der Schutz so stark wie die Anmeldung).

## 8. Web-Oberfläche

Kernproblem: Liefert der kompromittierte Server den JavaScript-Code aus, kann er beim nächsten Öffnen den Schlüssel abgreifen.
Die App ist davon nicht betroffen (Code von Apple signiert).

| Variante | Sicherheit | Aufwand |
|---|---|---|
| A: kein Web für E2E-Mandanten, nur App | höchste | klein |
| B: Web-App von getrenntem, statischem Hosting (eigene Domain, eigener Build mit Signatur, nicht auf dem API-Server) | schützt bei Kompromittierung des API-Servers, nicht bei Kompromittierung des Hostings | mittel–gross (Berichte, PDF im Browser neu) |
| C: Web vom selben Server | schützt nur gespeicherte Daten, nicht vor aktivem Angreifer | mittel–gross |

Empfehlung: **A** zum Start, **B** später, wenn Web nötig ist.
Admin-Aufgaben, die heute nur im Web gehen (Mitglieder, Steuerparameter), kommen für E2E-Mandanten in die App.

## 9. Server-Schnittstelle (neu, Version `/api/v2/e2e/…`)

| Endpunkt | Inhalt |
|---|---|
| `PUT /keys/account` | öffentlicher Kontoschlüssel, verschlüsselter Kontoschlüssel (Wiederherstellung) |
| `GET/PUT /tenants/{t}/keys` | eingepackte Schlüssel je Mitglied/Gerät und Generation |
| `GET/POST /tenants/{t}/members` | signierte Mitgliederkette |
| `POST /tenants/{t}/sync` / `GET …/changes` | Umschläge pushen/pullen (wie heutiger Sync, ohne Klartext) |
| `PUT/GET /tenants/{t}/blobs/{id}` | verschlüsselte Belegdateien |
| `POST /tenants/{t}/invites` | Einladung (nur verschlüsseltes Schlüsselpaket, Geheimnis bleibt im QR-Code) |
| `POST /tenants/{t}/heads` | vom Client signierter Kettenkopf |

Server prüft: Anmeldung, Rolle, Abo-Status, Monatssperre, Grössen-/Mengenlimits, Format und Signatur des Umschlags (öffentliche Schlüssel aus der Mitgliederkette).

## 10. Grenzen

- Keine serverseitige Suche, keine Auswertung über Mandanten hinweg, keine Server-PDFs.
- Support kann keine Daten einsehen und keine Schlüssel zurücksetzen.
- Metadaten (Kap. 1) bleiben sichtbar; wer viel Wert darauf legt: Monat statt Datum ist das Minimum, mehr ginge nur ohne serverseitige Monatssperre.
- Kein zertifiziertes Verfahren; Kryptografie-Review durch Dritte vor dem Start empfohlen.

## 11. Umsetzung in Phasen

| Phase | Inhalt | Aufwand (grob) |
|---|---|---|
| 1 | Krypto-Kern App (Schlüssel, Umschlag, Signatur, Tests mit Testvektoren), Wiederherstellungscode, Notfallblatt | 3–4 Wochen |
| 2 | Server `/api/v2/e2e`, Speicher für Umschläge, Schlüssel, Mitgliederkette, Blobs | 3 Wochen |
| 3 | App: Sync auf Umschläge, Rollen über Schlüsselstufen, Einladungen, Fahrzeug teilen, Geräte koppeln | 4–6 Wochen |
| 4 | Monatsabschluss, signierte Kettenköpfe, Konto löschen, Abo-Anbindung | 2 Wochen |
| 5 | Externes Review, Gerätetests, TestFlight | 2–4 Wochen |
| später | Web-Variante B | 4–6 Wochen |

## 12. Offene Entscheide (Jakob)

1. **E2E für alle Kundenmandanten** (empfohlen) oder als wählbare Option?
2. **Web**: zum Start ohne Web (A, empfohlen) oder sofort getrenntes Hosting (B)?
3. **Wiederherstellung**: nur Code/Notfallblatt (empfohlen, echtes Zero-Knowledge) oder zusätzlich ein Treuhand-Schlüssel bei odovio (bequemer, aber dann kann odovio entschlüsseln)?
4. **KI-Vorschläge**: nur auf dem Gerät (empfohlen) oder Opt-in zum eigenen vLLM mit Klartext je Anfrage?
5. **Interne Mandanten** (j-mb): im Klartext-Modus lassen (empfohlen) oder ebenfalls umstellen?
