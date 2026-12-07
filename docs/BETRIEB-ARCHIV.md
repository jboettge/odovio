# Betrieb: Klartext-Journal nach verschlüsselter Archivierung bereinigen

Gilt für Mandanten, die auf Verschlüsselung Variante B umgestellt sind (Konzept: [KONZEPT-E2E.md](KONZEPT-E2E.md) 0.8).
Werkzeug: `python -m app.purge_archived_revisions` (Image des Servers, ab Alembic 0009).

**Destruktiv und einmalig je Mandant.** Ersetzt den Klartext der Revisionen aus der Zeit vor der Umstellung durch
einen Platzhalter. Danach ist dieser Teil des Verlaufs nur noch mit den Schlüsseln des Mandanten lesbar und nur mit
Schlüsseln vollständig prüfbar. Ausführen **nur mit ausdrücklicher, schriftlicher Freigabe des Inhabers** des Mandanten.
Die App-Rolle kann das nicht; es gibt keinen API-Weg.

## 1. Voraussetzungen

| Prüfen | Wie |
|---|---|
| Freigabe des Inhabers liegt vor (Name, Datum, Referenz/Ticket) | schriftlich; Aufbewahrungspflicht geklärt (z. B. 10 Jahre Geschäftsbücher: das Archiv erfüllt sie nur, solange die Schlüssel verfügbar sind – Notfallblatt/Wiederherstellungscode beim Kunden) |
| Mandant ist verschlüsselt (Umstellung abgeschlossen) | App/Web: Status «Verschlüsselt»; sonst verweigert das Werkzeug |
| Ein Verwalter hat den Verlauf in der App oder im Web verschlüsselt archiviert (Web: Verwaltung → Verschlüsselung → «Verlauf archivieren»; danach zeigt die Seite «Klartext bereinigen» mit Verweis auf dieses Dokument) | `GET /api/v2/e2e/tenants/<mandant>/archive/status` (als Verwalter): `pending` = 0, `archived` = `candidates`; im Web dieselben Zahlen auf der Seite Verschlüsselung |
| Integritätsprüfung grün | `GET /api/t/<mandant>/audit/verify?full=1` (mit Schlüsseln: `verification_mode` «vollständig») |
| **Sicherung unmittelbar vorher** | CloudNativePG: `kubectl cnpg backup <cluster>` bzw. `pg_dump` als Owner; Erfolg prüfen |
| Signierschlüssel im Job | `ANCHOR_SIGNING_KEY` (neuer Anker nach der Bereinigung), ältere öffentliche Schlüssel in `ANCHOR_PUBLIC_KEYS` (Ankerprüfung) – wie in den API-Pods |

Kein Wartungsfenster nötig: Das Werkzeug sperrt `revisions` für Schreiber (`SHARE ROW EXCLUSIVE`, Lesen läuft weiter),
höchstens 10 s Warten auf die Sperre (`lock_timeout`), dann Abbruch ohne Änderung. Schreibende Anfragen aller Mandanten
warten während des Laufs (Sekunden bis wenige Minuten bei sehr grossen Journalen). Ruhige Zeit wählen.

## 2. Ablauf

1. **Probelauf** (Standard, ändert nichts): `python -m app.purge_archived_revisions --tenant <slug>`

   ```
   Mandant <slug>: Klartext-Kopf Seq 1234
     Kandidaten (Fachobjekte, Seq ≤ Klartext-Kopf): 1180, bereits bereinigt: 0
     zu bereinigen: 1180 (Seq 1–1233)
     Hash-Kette OK, signierte Anker geprüft: 17
   PROBELAUF – nichts geändert. Ausführen mit --execute --approved-by "…" (nach Sicherung).
   ```
   Exit 2 + `VERWEIGERT: …` bei: Mandant unbekannt, Modus `plain`/`migrating`, Revision ohne Archiv-Eintrag (App:
   Archivierung fortsetzen), Archiv ungültig (Signatur/Zuordnung), Klartext ≠ beim Hochladen geprüft, Hash-Kette oder
   Anker fehlerhaft (zuerst klären, nicht bereinigen), Trigger fehlt/aus (`python -m app.migrate`), Verbindung nicht
   Owner von `revisions`.
2. **Sicherung** (s. oben) – nach dem Probelauf, unmittelbar vor dem Ausführen.
3. **Ausführen**:
   `python -m app.purge_archived_revisions --tenant <slug> --execute --approved-by "<Name Inhaber>, <Datum>, <Ticket>"`
   Alles in einer Transaktion: Sperre, Prüfung wie im Probelauf, nur der Trigger `fzb_revisions_no_change` wird für
   diese Transaktion abgeschaltet (transaktionale DDL: andere Sitzungen sehen ihn nie aus; bei Fehler/Abbruch stellt
   der Rollback ihn wieder her), Platzhalter + `payload_sha256` setzen, Trigger an und kontrollieren, Kette erneut
   prüfen, Journal-Eintrag `tenant_crypto`/`archive` Aktion `purge` (Akteur `system:archive-purge`, Freigabe im Inhalt),
   signierter Anker, Prüfstand entwertet. Erneuter Aufruf: «nichts zu bereinigen» (idempotent).
4. **Kontrolle**: Probelauf erneut (zu bereinigen: 0); in der App Integritätsprüfung (mit Schlüsseln «vollständig»,
   ohne «ohne Schlüssel eingeschränkt»), Verlauf einer alten Fahrt öffnen. Sicherheits-Log: Ereignis `archive_purge`.
   Die Ausgabe enthält nur Zähler und Seq-Nummern, nie Inhalte.

## 3. Kubernetes: einmaliger Job

Gleiches Image und gleiche Owner-Verbindung wie der Migrations-Job (`templates/migrate-job.yaml`; Werte für Host,
Datenbank, `sslmode`/CA dort ablesen: `helm template … --show-only templates/migrate-job.yaml`). Kein Helm-Hook,
nicht ins Chart aufnehmen – der Job wird je Lauf von Hand angelegt und danach gelöscht.

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: fahrzeugbuch-purge-<slug>          # je Lauf eindeutig
  namespace: fahrzeugbuch
spec:
  backoffLimit: 0                          # nie automatisch wiederholen
  activeDeadlineSeconds: 1800
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        app.kubernetes.io/name: fahrzeugbuch
        app.kubernetes.io/component: migrate   # gleiche Netz-Regeln wie der Migrations-Job
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: purge
          image: <gleiches Image wie die API-Pods, mit Digest>
          args: [python, -m, app.purge_archived_revisions, --tenant, <slug>]
          # Ausführen (2. Job, nach Probelauf + Sicherung):
          # args: [python, -m, app.purge_archived_revisions, --tenant, <slug>, --execute,
          #        --approved-by, "<Name Inhaber>, <Datum>, <Ticket>"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
                            capabilities: {drop: [ALL]}}
          env:
            - name: MIGRATION_DATABASE_URL     # Owner-Rolle, ohne Passwort
              value: "postgresql+psycopg://<owner>@<host>:5432/<db>?sslmode=verify-full&sslrootcert=/etc/fahrzeugbuch/db-ca/ca.crt"
            - name: MIGRATION_DATABASE_PASSWORD_FILE
              value: /run/secrets/purge/owner-password
            - name: ANCHOR_SIGNING_KEY_FILE
              value: /run/secrets/purge/ANCHOR_SIGNING_KEY
            - name: ANCHOR_PUBLIC_KEYS         # wie config.ANCHOR_PUBLIC_KEYS der API (falls gesetzt)
              value: ""
          volumeMounts:
            - {name: secrets, mountPath: /run/secrets/purge, readOnly: true}
            - {name: db-ca, mountPath: /etc/fahrzeugbuch/db-ca, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: secrets
          projected:
            defaultMode: 0440
            sources:
              - secret: {name: fahrzeugbuch-db, items: [{key: owner-password, path: owner-password}]}
              - secret: {name: fahrzeugbuch-app, items: [{key: ANCHOR_SIGNING_KEY, path: ANCHOR_SIGNING_KEY}]}
        - name: db-ca
          secret: {secretName: pg-main-ca-copy}
        - name: tmp
          emptyDir: {}
```

```bash
kubectl -n fahrzeugbuch apply -f purge-dry-run.yaml
kubectl -n fahrzeugbuch wait --for=condition=complete --timeout=30m job/fahrzeugbuch-purge-<slug> || true
kubectl -n fahrzeugbuch logs job/fahrzeugbuch-purge-<slug>        # Zusammenfassung prüfen
kubectl -n fahrzeugbuch delete job fahrzeugbuch-purge-<slug>
# Sicherung, dann derselbe Job mit --execute --approved-by "…" (anderer Name), Logs ablegen (Ticket)
```

Labels: `app.kubernetes.io/instance: <release>` ergänzen, falls Netzwerk-Regeln des Clusters darauf filtern. Mit
PgBouncer: Host direkt auf die Primary (`<cluster>-rw`, wie `database.migrationHost`) – die Sperre und die
transaktionale DDL brauchen eine echte Sitzung.

Docker Compose (Dienst `migrate` hat die Owner-Verbindung; Signierschlüssel aus der Shell-Umgebung durchreichen, nicht
auf die Kommandozeile schreiben):

```bash
docker compose run --rm -e ANCHOR_SIGNING_KEY -e ANCHOR_PUBLIC_KEYS migrate \
  python -m app.purge_archived_revisions --tenant <slug>
```

## 4. Danach: Klartext ausserhalb der Tabelle

Die Bereinigung ändert nur die aktuellen Zeilen. Klartext der alten Revisionen (und der vor der Umstellung ersetzten
Belegdateien) bleibt in:

- **Freien Datenbankseiten** bis zum Überschreiben: `VACUUM FULL revisions;` als Owner (sperrt die Tabelle exklusiv –
  Wartungsfenster) bzw. `pg_repack`; SQLite: `VACUUM`.
- **Datenbank-Sicherungen und WAL-/PITR-Archiv** (Barman-Cloud, `pg_dump`-Dateien): nach Aufbewahrungsplan auslaufen
  lassen; nicht vorzeitig löschen, solange sie die Wiederherstellung absichern. Eine Wiederherstellung aus einer
  älteren Sicherung bringt den Klartext zurück → danach Bereinigung erneut ausführen.
- **S3-Altversionen** der Belegdateien (Bucket-Versionierung): Altversionen der umgestellten Belege löschen bzw. per
  Lifecycle-Regel (`NoncurrentVersionExpiration`) auslaufen lassen; Replikate ebenso.
- **Dateisystem-Ablage** (PVC): ersetzte Dateien liegen ggf. noch in freien Blöcken/Snapshots – Snapshots nach Plan
  auslaufen lassen.

## 5. Rückweg

Kein Rückweg über das Werkzeug. Rollback nur per Sicherung aus Schritt 2 (dann ist der Klartext wieder da). Nach einer
Bereinigung kein Image vor Alembic 0009 mehr einsetzen: es kennt die Platzhalter nicht und meldet die Revisionen als
verändert.
