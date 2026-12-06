# Konzept: Ende-zu-Ende-Verschlüsselung der Kundendaten

Stand 06.12.2026 – Entwurf, nichts umgesetzt. Ergänzt [KONZEPT-ABO.md](KONZEPT-ABO.md). Entscheide offen (Kap. 12).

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
