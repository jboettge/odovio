# TestFlight – odovio (iOS)

## Ablauf

- Workflow: `.github/workflows/ios-testflight.yml`
- Start: Tag `ios-vX.Y.Z` pushen (Version = Tag) **oder** Actions → *ios-testflight* → *Run workflow* (optional Eingabe «version»).
- Schritte: Secrets prüfen → Xcode 26 → XcodeGen (gepinntes Release-Zip, Version + SHA-256) + `xcodegen generate` → **erst dann** API-Key ablegen, Zertifikat in temporären Schlüsselbund, App-Store-Profil installieren → Archive (Release, **manuell** signiert mit Apple Distribution) → IPA direkt aus dem Archiv → Signaturprüfung → Upload per `xcrun altool` (API-Key).
- Härtung (Review 27.11.2026, X11): Job im Environment `testflight` (Freigabe, s. unten); Checkout mit `persist-credentials: false`; XcodeGen nicht per `brew` (ungepinnt), sondern `xcodegen.zip` von GitHub-Release `2.46.0` (Tag-Commit `8445e778451c7e44237b90281bde622d764b0084`) mit geprüfter SHA-256 – und vor dem Import der Schlüssel ausgeführt; `security import` nur mit `-T /usr/bin/codesign` (ohne `-T /usr/bin/security`, sonst könnte jeder Prozess des Runners den privaten Schlüssel per `security export` auslesen). XcodeGen-Update: Version und SHA-256 im Workflow anpassen (`shasum -a 256 xcodegen.zip`, Release mindestens zwei Wochen alt).
- Build-Nummer: `run_number*10 + run_attempt`. Version: aus dem Tag (`ios-v1.0.0` → 1.0.0); Rückfall `MARKETING_VERSION` in `ios/project.yml`.
- Nach dem Upload ist der Build nach 5–30 min in App Store Connect → TestFlight sichtbar.

## Eingerichtet (25.11.2026)

| Punkt | Stand |
|---|---|
| Bundle-ID | `ch.odovio` (App in App Store Connect angelegt) |
| Team-ID | `Q66V4Q95B4` (`project.yml`, Secret `TEAM_ID`) |
| Secrets | `ASC_ISSUER_ID`, `ASC_KEY_ID`, `ASC_PRIVATE_KEY` (base64), `TEAM_ID`, `DIST_CERT_P12` (base64), `DIST_CERT_PASSWORD`, `ASC_PROFILE` (base64) |
| Capabilities (App ID) | **Associated Domains** (Passkeys `webcredentials:www.odovio.ch`, seit der Verschlüsselung – Profil neu erzeugen, s. «Ende-zu-Ende-Verschlüsselung»). Background Mode `location` ist Info.plist, Mitteilungen nur lokal (kein Push) |
| Anzeigename | `odovio` |
| Privacy-Manifest | `ios/Fahrzeugbuch/PrivacyInfo.xcprivacy`: kein Tracking; erhoben (verknüpft, App-Funktion): genauer Standort, Fotos, Nutzerinhalte, User-ID, Name, E-Mail; UserDefaults (CA92.1), Datei-Zeitstempel (C617.1) |
| Export-Compliance | `ITSAppUsesNonExemptEncryption = NO` (Standardalgorithmen aus CryptoKit, auch für die Ende-zu-Ende-Verschlüsselung – **Owner-Prüfung**, s. «Exportkontrolle») |
| App-Icon | 1024×1024 RGB ohne Alpha ✔ |

## Signierung: eigenes Zertifikat statt Cloud-Signing

**Warum:** Beim Export (`xcodebuild -exportArchive`, auch bei Cloud-Signing) erzwingt Xcode die Designated Requirement
`certificate leaf[subject.CN] = "Apple Distribution: Jakob-Matthias Böttger (Q66V4Q95B4)"`. Der Abgleich mit dem
Umlaut im Zertifikatsnamen schlägt fehl (`codesign`: «does not satisfy its designated Requirement») → Upload
«Invalid Signature» (90035). Der Workflow signiert deshalb beim Archivieren selbst (Standard-Requirement über die
Team-ID, ohne Namen) und packt die IPA direkt aus dem Archiv.

**Einmalig erstellen** (jährlich wiederholen; ohne Mac möglich, z. B. auf der Docker-VM):

1. Schlüssel + CSR erzeugen:
   ```bash
   openssl genrsa -out odovio-dist.key 2048
   openssl req -new -key odovio-dist.key -out odovio-dist.csr -subj "/emailAddress=<deine Apple-ID>/CN=odovio Distribution/C=CH"
   ```
2. developer.apple.com → Certificates → «+» → **Apple Distribution** → `odovio-dist.csr` hochladen → `distribution.cer` laden.
3. `.p12` bauen (Format, das der macOS-Schlüsselbund importiert):
   ```bash
   openssl x509 -inform DER -in distribution.cer -out odovio-dist.pem
   openssl pkcs12 -export -legacy -inkey odovio-dist.key -in odovio-dist.pem -out odovio-dist.p12 -name "odovio Distribution"
   ```
   (Passwort vergeben → Secret `DIST_CERT_PASSWORD`; OpenSSL < 3: ohne `-legacy`.)
4. developer.apple.com → Profiles → «+» → **App Store Connect** → App ID `ch.odovio` → das neue Zertifikat → Name z. B. «odovio App Store» → `.mobileprovision` laden.
5. Secrets setzen:
   ```bash
   base64 -w0 odovio-dist.p12            # → DIST_CERT_P12
   base64 -w0 odovio_App_Store.mobileprovision   # → ASC_PROFILE
   ```
   (macOS: `base64 -i <datei>`.) Danach `odovio-dist.key`/`.p12` sicher ablegen (Passwortmanager) und lokal löschen.

Mit Mac alternativ: Schlüsselbundverwaltung → Zertifikatsassistent → «Zertifikat einer Zertifizierungsinstanz anfordern» (CSR), Zertifikat laden, doppelklicken, im Schlüsselbund mit privatem Schlüssel als `.p12` exportieren.

## CarPlay (nur Fahrt starten/beenden)

- Umsetzung: `ios/Fahrzeugbuch/CarPlay/CarPlaySceneDelegate.swift` – Raster mit zwei Kacheln «Fahrt starten» /
  «Fahrt beenden»; der Titel zeigt den Status («Aufzeichnung seit 14:05 · 12.4 km», alle 30 s nachgeführt).
  «Tanken» wurde entfernt (27.11.2026): CarPlay erlaubt keine Texteingabe, Tanken wird auf dem iPhone erfasst.
- Fahrzeug: «Fahrzeug für CarPlay» (Einstellungen › Fahrtenbuch › Auto erkennen über › CarPlay), sonst das
  ausdrücklich gewählte Standardfahrzeug bzw. das einzige Fahrzeug. Bei mehreren Fahrzeugen ohne Wahl startet nichts.
- Meldungen in CarPlay kurz («Fahrt gestartet», «Fahrt beendet · 12.4 km», «Kein Standardfahrzeug»); was eine
  Handlung braucht (Tachostand, Bestätigen, Standardfahrzeug wählen), kommt zusätzlich als Mitteilung aufs iPhone.
- Automatik an: Verbinden der odovio-CarPlay-Szene startet eine Fahrt, Trennen beendet die automatisch gestartete
  Fahrt nach 2 min Karenz (Ende = letzter Bewegungspunkt). Die Szene verbindet nur, wenn odovio auf dem
  CarPlay-Bildschirm geöffnet ist bzw. zuletzt war → zuverlässig ergänzend die Kurzbefehle-Automation (unten).
- Kategorie **Driving Task** (`com.apple.developer.carplay-driving-task`). Die Berechtigung vergibt Apple auf Antrag:
  developer.apple.com/contact/carplay → App «odovio», Bundle-ID `ch.odovio`, Kategorie «Driving Task»,
  Begründung: Fahrtenbuch – Fahrt starten/beenden während der Fahrt (gesetzliche Fahrtenbuchführung).
- Bis zur Freischaltung: Entitlement nur in Debug (`project.yml` → `configs.Debug`), testbar im Simulator
  (Xcode → I/O → External Displays → CarPlay). TestFlight-Builds zeigen in CarPlay noch nichts.
- Nach der Freischaltung:
  1. developer.apple.com → Identifiers → `ch.odovio` → Capability «CarPlay Driving Task» aktivieren.
  2. App-Store-Profil neu erzeugen → Secret `ASC_PROFILE` ersetzen.
  3. In `ios/project.yml` `CODE_SIGN_ENTITLEMENTS` von `configs.Debug` nach `base` verschieben.

## Auto-Erkennung (CarPlay / Bluetooth) und Kurzbefehle-Automation

- Einstellung: odovio › Einstellungen › Fahrtenbuch › **Auto erkennen über**: Schalter «CarPlay» und «Bluetooth» unabhängig (auch beide – Autos ohne CarPlay werden dann über das gelernte Bluetooth-Gerät erkannt; beide aus = nur «Bewegung & Fitness»).
  Bluetooth: im Auto «Aktuell verbundenes Gerät als Auto übernehmen» (gelernt werden Name und Port-UID des
  Audio-Ausgangs aus `AVAudioSession.currentRoute`: A2DP/HFP/LE bzw. CarPlay-Audio), mehrere Geräte möglich, je
  Gerät optional ein Fahrzeug (Automatik bucht dann auf dieses Fahrzeug). Abgleich über die Adresse ohne
  Profil-Endung (`-tacl`/`-tsco`), sonst über den Namen, wenn genau ein gelerntes Gerät so heisst.
- Intelligente Erkennung: **Die Fahrt erkennt iOS** (CoreMotion «automotive»); CarPlay, ein gelerntes
  Bluetooth-Gerät oder der Kurzbefehl «Auto verbunden» bestätigen, **dass** man im Auto sitzt (nicht
  Zug/Tram/Bus) und **in welchem** (Fahrzeug der Verbindung). Beide Signale müssen innerhalb von 5 min
  zusammenkommen (`pairingWindow`). Verbinden allein (Auto steht, Radio an) startet keine Fahrt. Trennen bzw.
  «Auto getrennt» = Stopp-Signal mit 2 min Karenz (Tankstopp); fährt das Auto noch, entscheidet die normale
  Stopp-Erkennung.
- Weck-Ereignis (wesentliche Standortänderung, Aufenthalt beendet, bekannter Ort verlassen) → CoreMotion-Historie
  der letzten 60 min (`MotionWake`): Start, wenn in den letzten 5 min eine «im Auto»-Phase (≥ mittlere
  Sicherheit) lag und die letzte Meldung weder «zu Fuss» noch seit ≥ 3 min reines «stillstehend» ist.
  Früher zählte nur die letzte Meldung der letzten 5 min – eine andauernde Fahrt (CoreMotion meldet nur
  Wechsel) oder eine unsichere letzte Meldung verhinderte den Start.
- **Bereitschaft** (`BackgroundStandby`): Meldet iOS «im Auto», aber die Route zeigt (noch) kein Auto, hält die
  App sich höchstens 3 min wach (`CLBackgroundActivitySession` + Standort-Updates, blaue Statusanzeige) und
  liest alle 10 s Route und Bewegung neu; Verbindung da → Start, «zu Fuss» → Ende. Nach einer erfolglosen
  Bereitschaft 15 min Pause (Zug/Bus). Früher: Nachprüfung nach 15/45/90 s per `Task.sleep` – lief im
  Hintergrund nie, weil iOS die App nach dem Wecken nach wenigen Sekunden suspendiert.
- **Gesperrtes iPhone**: Die Mandantendatei hat den Dateischutz «completeUnlessOpen». Weckt iOS die (beendete)
  App bei gesperrtem iPhone, sind die Fahrzeuge nicht lesbar – früher fand die Automatik dann kein Fahrzeug und
  startete nichts (nur `lastError`, unsichtbar). Jetzt merkt sich die App Kennung/Name der Fahrzeuge und das
  Standardfahrzeug in den UserDefaults (`AutomationVehicleCache`); die Fahrt wird wie bisher als ausstehend
  gespeichert und beim Entsperren übernommen. Fehlt ein Fahrzeug trotzdem: Mitteilung (höchstens alle 6 h).
- **Kurzbefehle «Auto verbunden» / «Auto getrennt»** (verlässliches Verbindungssignal – iOS weckt Apps nicht,
  wenn sich ein Bluetooth-Gerät oder CarPlay verbindet, und ein nur zum Freisprechen verbundenes Auto erscheint
  ohne Anruf nicht in `currentRoute.outputs`). Einrichtung (Hinweis auch in der Einstellung): App «Kurzbefehle» ›
  Automation › «+» › **Bluetooth** (das Auto) bzw. **CarPlay** › «Verbindet» › «Sofort ausführen» › Aktion
  **Auto verbunden** (optional Fahrzeug); zweite Automation «Trennt» › **Auto getrennt**.
  «Auto verbunden» merkt sich die Verbindung (UserDefaults, mit Zeitstempel; gilt bis «Auto getrennt», höchstens
  12 h bzw. 2 h ohne erkannte Autofahrt) und startet selbst keine Fahrt – ausser iOS hat in den letzten 5 min
  «im Auto» gemeldet (CoreMotion-Historie wird dafür sofort abgefragt); sonst Bereitschaft bis 3 min, danach
  startet das nächste Weck-Ereignis die Fahrt über diese Verbindung. Ohne Fahrterkennung weiterhin möglich:
  «Verbindet» → **Fahrt starten**, «Trennt» → **Fahrt beenden** (Standardfahrzeug).
- **Erkennungsprotokoll**: Einstellungen › Fahrtenbuch › Auto erkennen über › «Erkennungsprotokoll» (Teilen als
  Text, Löschen). Ringpuffer 300 Einträge, Datei `Application Support/detection-log.json`
  (`completeUntilFirstUserAuthentication`). Protokolliert: App-Start (Vorder-/Hintergrund, Automatik,
  Standort-/Bewegungsberechtigung, gesperrt/vor erster Entsperrung), aktive Weck-Auslöser, jedes Weck-Ereignis
  mit Bewegungs-Zusammenfassung und Entscheid, Audio-Route (Typ + Name, ohne Kennungen) und Geräte-Abgleich,
  jeden Abbruchgrund (Automatik aus, kein Fahrzeugbuch, keine Schreibberechtigung, kein Fahrzeug, Fahrt eben
  beendet – Prüfung nach der Pause nachgeholt, Aufzeichnung läuft bereits), Bereitschaft, Fahrzeugwahl, Start,
  erster GPS-Fix, Stopp-Signale, verworfene zu kurze Fahrten, Abschluss (beendet/zurückgestellt, eingereiht,
  gestartet, Entwurf gespeichert inkl. km-Schätzung, fertig) und Anreicherung (ergänzt, übersprungen,
  nachgeholt). **Keine Koordinaten, Orte oder Adressen** (nur Zeiten und km).
- HFP über `availableInputs` bewusst nicht: verlangt die Kategorie `playAndRecord` (Mikrofon-Session der App,
  kann die Wiedergabe anderer Apps beeinflussen) – stattdessen Kurzbefehl.
- Datenschutz: `currentRoute` braucht keine Berechtigung und keinen Usage-String (kein CoreBluetooth); keine neue
  Required-Reason-API → `PrivacyInfo.xcprivacy` unverändert. Gespeichert werden die gelernten Geräte (Name, UID,
  Fahrzeug), die Kurzbefehl-Verbindung, Fahrzeug-Kennungen/-Namen für die Automatik (UserDefaults) und das
  Erkennungsprotokoll – nichts verlässt das Gerät, ausser der Nutzer teilt das Protokoll.
- Gerätetest (TestFlight): Protokoll löschen → eine Fahrt mit verbundenem Auto (Musik über Bluetooth), iPhone
  gesperrt, App vorher aus dem App-Umschalter **nicht** wegwischen (Force-Quit verhindert das Wecken) → danach
  Protokoll teilen. Erwartet: «App gestartet (im Hintergrund)» bzw. «Geweckt (…)», «Prüfung … Route:
  Bluetooth-Audio (A2DP) «…» – gelerntes Gerät … erkannt», «Fahrt gestartet». Zeigt die Route im Hintergrund
  kein Auto, obwohl verbunden → Kurzbefehle «Auto verbunden»/«Auto getrennt» einrichten und erneut testen.
  Weiter: CarPlay kabelgebunden/kabellos (`.carAudio`), Tankstopp < 2 min und > 2 min, App im Vordergrund und
  Bluetooth verbindet erst nach dem Losfahren.

## Folgefahrten: ein Abschluss blockiert nie eine neue Fahrt (Korrektur nach TestFlight 0.3.0)

- Fehler 0.3.0: «Es wird nur eine Fahrt erkannt; Folgefahrten fehlen, solange die erste nicht bestätigt ist.»
  Ursache war nicht die Bestätigung, sondern der **Abschluss**: `stop()` wartete auf Strassendistanz, Adressen
  und LLM-Vorschlag (Netz) mit nur ~30 s Hintergrundzeit. iOS suspendierte die App mitten im Netzaufruf,
  `isFinishing` blieb `true`, bis die App wieder lief (meist erst beim Öffnen zum Bestätigen) – jeder
  Start in dieser Zeit wurde mit «die vorherige Fahrt wird noch abgeschlossen» verworfen und nie nachgeholt.
- Neu: Beim Stopp wird die Aufzeichnung sofort nach `Tracks/Parked/` verschoben, `active.json` ist frei – eine
  neue Fahrt darf parallel beginnen. Der **Entwurf** wird nur mit lokalen Daten gespeichert (Orte aus der
  Ortsliste, Wohnort-Schutz, km-Schätzung ab dem Ende der vorherigen – auch unbestätigten – Fahrt, Vorschlag
  aus Regel/Kalender/Muster), dann folgt die Mitteilung (je Fahrt eine, Gruppe `fzb-trip`). Die
  **Anreicherung** (Strassendistanz, Adressen, LLM) aktualisiert danach denselben Entwurf – nur solange der
  Nutzer nichts geändert hat. Fällt sie aus (Hintergrund, offline), holt die App sie beim nächsten Öffnen nach
  (Entwürfe ohne Start/Ziel der letzten 14 Tage; höchstens alle 15 min).
- Abschluss-Warteschlange seriell in Startreihenfolge (ältere zuerst, auch nach Neustart aus `Parked/`), nie
  doppelt; Fahrt-ID deterministisch aus Mandant + Fahrzeug + Startzeit (UUID-Format) – eine Wiederholung findet
  bzw. aktualisiert dieselbe Fahrt (Server: Upsert mit gleicher ID), statt sie zu duplizieren.
- Weck-Ereignis in der 2-min-Pause nach einem Stopp wird nicht mehr verworfen, sondern nach der Pause mit der
  Bewegungshistorie nachgeprüft. Das Review hängt während des Bestätigens neu erkannte Fahrten hinten an.
- Gerätetest: Automatik an, Protokoll löschen → drei kurze Fahrten (je > 0,3 km, > 90 s) mit 3–10 min Pause,
  App dazwischen **nicht** öffnen, iPhone gesperrt, idealerweise eine Fahrt im Funkloch/Flugmodus beenden.
  Erwartet: drei Mitteilungen, im Review drei Fahrten in zeitlicher Reihenfolge, km lückenlos (km-Beginn =
  km-Ende der vorherigen). Protokoll: je Fahrt «Fahrt … beendet …, zurückgestellt», «Abschluss eingereiht/
  gestartet», «Entwurf gespeichert: … km … geschätzt», «Abschluss fertig», später «Anreicherung: … ergänzt»
  bzw. nach dem Öffnen «Anreicherung wird nachgeholt» – und nie mehr «die vorherige Fahrt wird noch
  abgeschlossen». Eine Fahrt während laufender Anreicherung bearbeiten → «Anreicherung verworfen …».

## Start im Hintergrund: kein GPS → «zu kurz» (Korrektur nach TestFlight 0.3.1)

- Fehler 0.3.1 (iOS 27.2.1, Automatik an, CarPlay + Bluetooth, Standort «Immer»): Starts mit «App inaktiv» bzw.
  «im Vordergrund» meldeten «erster GPS-Fix nach 0 s»; Starts mit **«App im Hintergrund»** (Weck-Ereignis,
  Audio-Route geändert, teils «Fahrzeugbuch gesperrt») bekamen **keinen einzigen Fix** und wurden nach 24–30 min
  Fahrt als «Fahrt verworfen: zu kurz (0.00 km, 1450 s …)» weggeworfen – Hauptgrund für «gar keine Fahrten mehr».
- Ursache: `TripRecorder` nutzte nur `CLLocationUpdate.liveUpdates` + `CLBackgroundActivitySession`. Beide lassen
  sich nur im Vordergrund verlässlich beginnen; im Hintergrund begonnen kam nichts.
- Neu: Start ausserhalb des Vordergrunds (`applicationState != .active`) → zusätzlich klassische Updates
  (`ClassicLocationSource`: `CLLocationManager`, `allowsBackgroundLocationUpdates`,
  `pausesLocationUpdatesAutomatically = false`, `.automotiveNavigation`, `BestForNavigation`, ohne Distanzfilter,
  blaue Statusanzeige; mit «Immer» und `UIBackgroundModes: location` aus dem Hintergrund erlaubt). Beide Quellen
  laufen in dieselbe Punkt-Verarbeitung; `FixDeduplicator` verwirft gleiche/ältere Fixes (kein Doppelzählen).
  Die klassischen Updates laufen bis zum Stopp. Gleiches für die Bereitschaft (`BackgroundStandby`, grobe
  Genauigkeit, nur zum Wachhalten).
- Wächter (`FixWatchdog`): kein Fix 60 s nach dem Start → Protokoll «Aufzeichnung: kein GPS-Fix 60 s nach dem
  Start – Standort «Immer», genau/ungefähr, App …; n Fix(es) zu ungenau …» und klassische Updates zuschalten
  (auch im Vordergrund); nach 5 min ohne Fix erneut gemeldet. «Erster GPS-Fix» nennt zusätzlich «klassische
  Standort-Updates aktiv».
- Verwerfen (`TripKeepRule`): Mindestwerte (0,3 km / 90 s) nur noch für **reine Bewegungsstarts**. Über CarPlay,
  ein gelerntes Bluetooth-Gerät oder den Kurzbefehl «Auto verbunden» gestartete Fahrten ab 3 min werden nie
  verworfen: ohne Fix als Entwurf mit km aus der km-Kette (`km_estimated`, keine GPS-Distanz), Notiz «ohne GPS
  aufgezeichnet – km prüfen»; mit Fix, aber < 0,3 km: Notiz «GPS unvollständig aufgezeichnet – km prüfen».
  Manuelle Fahrten ohne Fix erhalten dieselbe Notiz. Protokoll: «Fahrt ohne GPS behalten …» bzw. beim Verwerfen
  der Grund («reiner Bewegungsstart …» / «… kürzer als 3 min»).
- Route im Hintergrund: Die App setzt weiterhin **keine** Audio-Kategorie. `ambient` + `mixWithOthers` würde
  dieselben Ausgänge melden wie die Standard-Kategorie (beides reine Wiedergabe-Kategorien) – kein Gewinn. Zeigt
  die Route im Auto «Lautsprecher», ist das Auto nicht als Audio-Ausgang verbunden (nur Freisprechen, verbindet
  später, kein Bluetooth). Die App zählt solche Fahrten (`RouteWithoutCarStats`, 14 Tage, je Fahrt einmal) und
  zeigt ab 3 – solange «Auto verbunden» nicht genutzt wurde – einen Tipp im Protokoll (höchstens 1× täglich),
  in «Auto erkennen über» und oben im Erkennungsprotokoll; der geteilte Protokoll-Kopf nennt die Anzahl.
- Gerätetest: Protokoll löschen, App **nicht** öffnen, iPhone gesperrt, mit dem Auto losfahren (≥ 5 min). Erwartet
  bei Start im Hintergrund: «Aufzeichnung: App im Hintergrund – zusätzlich klassische Standort-Updates gestartet
  (Standort «Immer», genau)», danach «erster GPS-Fix nach … s (klassische Standort-Updates aktiv)» und beim
  Abschluss «Entwurf gespeichert … km … geschätzt» mit plausibler Distanz. Gegenprobe Wächter: Einstellungen ›
  odovio › Standort › «Genauer Standort» aus → Meldung «kein GPS-Fix 60 s … ungefähr … zu ungenau … «Genauer
  Standort» ist aus» (danach wieder einschalten). Bleibt eine über die Auto-Verbindung gestartete Fahrt ≥ 3 min
  trotzdem ohne Fix, erscheint sie als Entwurf «ohne GPS aufgezeichnet – km prüfen» mit der Mitteilung «Fahrt
  ohne GPS erkannt – km prüfen» statt «verworfen: zu kurz».

## Bestätigen: wischen und km rückwärts (Wünsche nach TestFlight 0.3.2)

- **Wischen:** «Fahrten bestätigen» (`TripReviewView`) zeigt die offenen Fahrten als Seiten (chronologisch, später
  erkannte hinten angehängt): seitlich wischen, oben «2 von 5» mit Vor/Zurück (VoiceOver: anpassbares Element,
  nach oben/unten wischen). Eingaben (Kategorie, Zweck, Kunde, km-Stand) gelten **je Fahrt** und bleiben beim
  Wischen erhalten; die Tastatur schliesst beim Seitenwechsel. Bestätigte Fahrten fallen weg, angezeigt wird die
  nächste danach (sonst die letzte davor). «Überspringen» entfällt (Weiter-Pfeil/Wischen).
- **km rückwärts** (`KmChain`, Tests `KmChainTests`): Ist nach offenen Fahrten mit geschätzten km ein
  **abgelesener** Stand bekannt (km-Beginn einer späteren nicht geschätzten Fahrt – auch einer fremden beim
  geteilten Fahrzeug –, km-Stand oder Tankvorgang, deren ganzer Tag zwischen zwei Fahrten liegt), schlägt die App
  rückwärts vor: km-Ende = Stand danach, km-Beginn = km-Ende − Strassendistanz (sonst GPS, gerundet). Ohne Distanz
  nur das km-Ende (Kette endet dort). Am Anfang der Kette Vergleich mit dem Stand davor: Abweichung bis
  max(3 km, 5 %) wird angeglichen (lückenlos), darüber **Konflikt** («Passt nicht zur Kette davor … Lücke/
  Überschneidung … Bitte Tacho prüfen») – dann wird nichts vorbelegt, der Nutzer kann die Rückwärtskette per
  Schalter/Knopf trotzdem übernehmen (die Lücke bleibt sichtbar).
- Nie angefasst: abgelesene, bestätigte und gesperrte Fahrten, Fahrten in abgeschlossenen Monaten, fremde Fahrten,
  Fahrzeuge ohne Schreibrecht. Eine bestätigte, noch geschätzte Fahrt unterbricht die Kette – ausser ihr km-Ende
  passt genau zur Kette (z. B. eben mit dem Vorschlag bestätigt), dann läuft sie über deren km-Beginn weiter (die
  Reihenfolge des Bestätigens spielt so keine Rolle). Vorschläge werden **nicht automatisch gespeichert** (Entscheid: kein stilles
  Umschreiben anderer Entwürfe, laufende Anreicherung würde sonst verworfen, keine zusätzlichen Sync-Ops; die
  Vorschläge rechnen sich bei jeder Änderung neu). Übernommen wird erst beim Bestätigen bzw. Sichern der Fahrt.
- Review: Karte «Vorschlag: 1’004 km → 1’014 km – rückwärts aus abgelesenem Stand vom …». «OK» ohne Eingabe
  übernimmt den Vorschlag, die Fahrt bleibt «geschätzt»; «Als abgelesen übernehmen» setzt den km-Stand Ende ein
  (dann abgelesen). Eingabe eines Stands Ende: km-Beginn wird rückwärts gerechnet (Eingabe − Distanz), wenn die
  Fahrt davor offen ist; nach einer abgelesenen Vorfahrt bleibt die Kette lückenlos (ausser Toleranz → Hinweis,
  km-Beginn unverändert, Schalter «Kilometerstand Beginn rückwärts rechnen»). Formular: ohne Konflikt vorbelegt
  (weiterhin geschätzt, «Tacho abgelesen – Werte stimmen» wie bisher), mit Konflikt Hinweis + «Rückwärtskette
  übernehmen».
- Gerätetest (Lokal- und Servermodus): drei Fahrten automatisch erfassen lassen, in «Fahrten bestätigen» zur
  letzten wischen (Eingaben auf Seite 1 vorher teilweise ausfüllen – müssen beim Zurückwischen noch da sein), dort
  den Tacho eintragen und bestätigen. Zurückwischen: die beiden früheren Fahrten zeigen den Rückwärtsvorschlag mit
  Datum/Zeit der letzten Fahrt; «OK» → km-Kette ohne Lücke bis zur letzten Fahrt (Liste/Monatsprüfung). Gegenprobe
  Konflikt: einen deutlich zu hohen Stand (+50 km) eintragen → Hinweis «Lücke» statt Vorbelegung. Geteiltes
  Fahrzeug: fremde Fahrten erscheinen nicht im Review und bleiben unverändert. VoiceOver: Positionsangabe mit
  nach oben/unten wischen wechselt die Fahrt.

## Laufende Fahrt mit Kilometerstand beenden (Wunsch nach TestFlight 0.3.3)

- **Sichtbar:** Eine laufende Fahrt erscheint in «Fahrten bestätigen» als letzte Seite (chronologisch an ihrer
  Stelle): «Fahrt läuft seit 14:02 · 12,4 km (live)», Fahrzeug, Dauer, Quelle (automatisch/manuell),
  Kilometerstand Beginn (abgelesen bzw. «ca.» = Vorschlag aus einer geschätzten Fahrt). In der Fahrtenliste des
  Fahrzeugs führt die Zeile «Fahrt läuft …» ganz oben direkt dorthin; die Mitteilung «Fahrt beenden?» hat neu die
  Aktion «Mit km-Stand beenden …» (Tippen öffnet ebenfalls diese Seite). Live-Distanz und Dauer laufen mit.
- **Beenden mit Stand:** Feld «Kilometerstand Ende» (Platzhalter/Hinweis «Schätzung: ca. Beginn + GPS» – nur
  Vorschlag, nie als abgelesen übernommen), «Fahrt beenden». Ablauf (`TripCoordinator.finishRunningTrip`,
  `RunningTripEnd`): Stand vor dem Stopp für die Fahrt-ID registrieren → `stop()` → der Abschluss speichert den
  Entwurf und wendet den Stand **im selben Schritt** auf genau diesen Entwurf an (`kmEstimated = false`, km-Beginn
  wie «OK» im Review: rückwärts aus der Eingabe, an den Stand davor angeglichen bzw. bei Konflikt aus der
  Vorwärtskette) – Mitteilung und Anreicherung gehen schon vom abgelesenen Stand aus. Danach wird die Seite zur
  Karte des Entwurfs (Kategorie wählen, OK); frühere offene Fahrten erhalten den Rückwärtsvorschlag ab dieser
  Fahrt. Ohne Eingabe: Fahrt endet wie bisher mit geschätzten km.
- **Prüfung:** Stand < Beginn → «Kleiner als der Kilometerstand Beginn …», Knopf gesperrt. Abweichung zur
  GPS-Distanz (über max(1,5 × GPS, GPS + 10 km) bzw. unter 0,7 × GPS − 2 km; ohne GPS über 1’000 km) nur als
  Hinweis.
- **Rennen:** Endet die Fahrt während der Eingabe automatisch (Stopp-Erkennung, Trennen, CarPlay/Siri), wartet die
  Seite auf genau diesen Entwurf (Fahrt-ID): eine vollständige, plausible Eingabe wird als abgelesen gespeichert,
  sonst ins Feld der Karte übernommen (Hinweis «automatisch beendet … bitte prüfen»). Tippt man «Fahrt beenden»,
  während der Abschluss schon läuft, wird gewartet bzw. der gespeicherte Entwurf ergänzt – nie eine zweite Fahrt.
  Anwenden ist idempotent; ein anderer, bereits abgelesener Stand wird nie überschrieben. Teilung an einer Lücke:
  die Eingabe wandert zur weiterlaufenden Fahrt.
- **Verworfen (zu kurz, nur Automatik):** Seite «Fahrt verworfen» mit Erklärung; die Eingabe bleibt und lässt sich
  «Als Kilometerstand speichern» (km-Stand von heute).
- Gilt für manuell, automatisch und über CarPlay gestartete Fahrten und für geteilte Fahrzeuge (eigene Fahrt im
  Fahrzeugbuch des Eigentümers; die Seite erscheint nur im Fahrzeugbuch der Aufzeichnung). Fremde Fahrten nie.
  Entscheid: kein «Beenden und bestätigen» auf der laufenden Seite – die Kategorie wird auf der Karte direkt danach
  gewählt (ein sofortiges Bestätigen würde die Anreicherung mit Adressen/Strassendistanz verwerfen).
- Gerätetest (Lokal- und Servermodus): manuell starten, kurz fahren, Fahrtenliste → «Fahrt läuft …» → Seite mit
  Live-km; Stand < Beginn eintippen (Fehler), dann Tacho eintragen → «Fahrt beenden» → Karte zeigt «km-Stand Ende …
  als abgelesen gespeichert», km-Bereich ohne «ca.»; Review der früheren offenen Fahrt zeigt den Rückwärtsvorschlag.
  Rennen: Automatik-Fahrt, Stand eintippen und Auto trennen/abschliessen (≥ 2 min warten) → Stand ist im Entwurf
  (bzw. im Feld der Karte mit Hinweis). Gegenprobe kurze Automatik-Fahrt (< 0,3 km) → «Fahrt verworfen», «Als
  Kilometerstand speichern». Mitteilung «Fahrt beenden?» (10 min Stillstand, manuelle Fahrt) → «Mit km-Stand
  beenden …» öffnet die Seite. Geteiltes Fahrzeug: im Fahrzeugbuch des Eigentümers dasselbe; im eigenen
  Fahrzeugbuch erscheint die Fahrt nicht.

## Fahrzeug teilen (Servermodus, docs/FAHRZEUG-TEILEN.md)

- **Teilen (Verwalter):** Fahrzeug › Menü (Teilen-Symbol) › «Teilen …»: Rolle («Bearbeiten»/«Nur lesen»),
  Gültigkeit 1–7 Tage → QR-Code (lokal per Core Image) + «Link teilen»/«Link kopieren». Darunter offene
  Einladungen (widerrufen) und Freigaben (entziehen). Der Token ist nur direkt nach dem Erstellen sichtbar.
- **Annehmen:** Fahrzeugliste «+» › «Einladung scannen» (bzw. Einstellungen › Konto, oder «Kein Fahrzeugbuch»):
  QR-Code live (VisionKit) oder aus Foto, https-Link einfügen; App-Link `fahrzeugbuch://einladung/<token>` öffnet
  die Vorschau direkt (nach der Anmeldung). Vorschau → «Annehmen» → «Fahrzeug anzeigen». Lokalmodus: nur Hinweis
  «nur mit Server». Die iPhone-Kamera-App öffnet den QR-Code als Web-Seite (keine Universal Links eingerichtet).
- **Anzeige:** Fahrzeugbuch-Wechsel (oben links) mit Bereich «Geteilte Fahrzeuge» – «Geteilt: <Fahrzeug>
  (<Fahrzeugbuch>)». Technisch ein eigener Mandanten-Store mit Fahrzeug-Scope: ohne Stammdaten, Mitglieder,
  Aktivität, Integritätsprüfung, Monatsabschluss und Jahresbericht; Fahrzeug selbst nicht änderbar. Fremde
  Fahrten «Fahrt von <Name>» nur mit Zeit/km, nicht bearbeit- oder stornierbar, nicht in «Fahrten bestätigen».
  Neue/entzogene Freigaben lädt die App beim Aktivieren (höchstens alle 10 min) bzw. per «Erneut versuchen».
  Mehrere Fahrzeuge desselben Fahrzeugbuchs mit unterschiedlichen Rollen: ein Store (Rolle «write»), Erfassen,
  Aufzeichnen und Tanken für Lese-Fahrzeuge gesperrt (Server prüft zusätzlich je Fahrzeug).
- **Automatik/CarPlay/Bluetooth:** Einstellungen › Fahrtenbuch › Auto erkennen über – geteilte Fahrzeuge mit
  Schreibrecht stehen in den Fahrzeuglisten von «Fahrzeug für CarPlay» und der gelernten Geräte (gespeichert als
  `<mandant>/<fahrzeug-id>`); ebenso im Kurzbefehl «Auto verbunden». Die Fahrt landet im Fahrzeugbuch des
  Eigentümers (im Hintergrund geöffnet, `driver_sub` = ich), auch wenn gerade ein anderes Fahrzeugbuch angezeigt
  wird. Gesperrtes iPhone: Name aus der zwischengespeicherten Freigabeliste. Bisherige Zuordnungen (blosse ID)
  gelten wie bisher für das geöffnete Fahrzeugbuch.
- **Gerätetest:** (1) Verwalter erstellt Einladung «Bearbeiten», zweites Konto scannt → Fahrzeug erscheint unter
  «Geteilte Fahrzeuge»; Fahrt erfassen → beim Verwalter vollständig, beim Gast fremde Fahrten nur km/Zeit.
  (2) Bluetooth-Gerät dem geteilten Fahrzeug zuordnen, eigenes Fahrzeugbuch anzeigen, Fahrt fahren →
  Erkennungsprotokoll «Fahrt gestartet: «…» im Fahrzeugbuch «…»», Fahrt beim Eigentümer. (3) Freigabe entziehen
  → nach Aktivieren der App verschwindet das Fahrzeug. (4) Einladung widerrufen/abgelaufen → «ungültig, abgelaufen,
  bereits verwendet oder widerrufen». (5) Mitglied scannt Einladung → Hinweis «bereits Mitglied».

## Ende-zu-Ende-Verschlüsselung (Variante B, Phase 3 – App)

Stand: Umsetzung ohne Xcode (reine Logik unter Linux mit swift-crypto getestet); UI, Schlüsselbund und Passkeys
erst auf dem Gerät prüfbar. **Owner-Prüfung** für die markierten Punkte (Exportkontrolle, Lücken).

- **Konto:** Einstellungen › Verschlüsselung › «Verschlüsselung einrichten» → Code erzeugen (11 × 5 Zeichen,
  Crockford) → Notfallblatt (PDF, «sichern oder drucken») → zwei zufällige Gruppen bestätigen → erst dann
  `PUT /api/v2/crypto/account` und Wiederherstellungs-Blob (`…/account/unlocks`, `recovery`). Ab iOS 18 danach
  «Passkey hinzufügen» (PRF, Relying Party `www.odovio.ch`). Neuer Code: ersetzt den alten Blob.
  Schlüssel nur im Schlüsselbund dieses Geräts (`ch.odovio.e2e`, `WhenUnlockedThisDeviceOnly`, nicht in iCloud),
  Abmelden/Benutzerwechsel löscht sie.
- **Entsperren:** neues Gerät bzw. «Schlüssel von diesem Gerät entfernen» → Hinweis in der Fahrzeugliste bzw.
  Einstellungen › «Entsperren»: Passkey (iOS 18) oder Wiederherstellungscode. 428 eines Inhalte lesenden Endpunkts
  (Berichte, PDF, KI …) blendet das Entsperren automatisch ein.
- **Fahrzeugbücher:** Modus aus dem Sync (Umschläge in `/changes`, 409 «… ist (nicht) verschlüsselt», 423 =
  Umstellung läuft → Banner «schreibgeschützt», Änderungen bleiben in der Outbox). Schloss oben links = verschlüsselt
  (grün: Schlüssel da; orange: gesperrt bzw. «wartet auf Freigabe durch Verwalter»). Verwalter-Geräte teilen
  fehlende Schlüssel automatisch zu (höchstens alle 30 min) und legen Fahrzeugschlüssel neuer Fahrzeuge an.
- **Belege:** Datei wird vor dem Upload mit einem eigenen `file_key` verschlüsselt; der Server sieht nur das
  Chiffrat.
- **Monatsabschluss:** Server liefert den Vorschlag, die App friert Namen ein, sperrt die Fahrten (signierte neue
  Versionen) und sendet den signierten `trip_period`.

### Einrichtung (einmalig, Owner)

1. developer.apple.com → Identifiers → `ch.odovio` → Capability **Associated Domains** aktivieren.
2. App-Store-Profil neu erzeugen (Profiles → «odovio App Store» → Edit/Generate) und als Secret `ASC_PROFILE`
   (base64) ersetzen. Ohne diesen Schritt bricht `ios-testflight.yml` mit «Profil ohne «Associated Domains»» ab
   (Release signiert mit `Fahrzeugbuch.entitlements`).
3. Server: `https://www.odovio.ch/.well-known/apple-app-site-association` muss
   `{"webcredentials":{"apps":["Q66V4Q95B4.ch.odovio"]}}` liefern (HTTPS, ohne Weiterleitung, `application/json`;
   `AASA_APP_IDS` überschreibt, leer = 404). Prüfen: `curl -sI https://www.odovio.ch/.well-known/apple-app-site-association`
   und Apples CDN `https://app-site-association.cdn-apple.com/a/v1/www.odovio.ch` (Aktualisierung bis 24 h).

### Gerätetest

1. Konto A (Verwalter, Fahrzeugbuch im Web verschlüsselt bzw. Umstellung gestartet): während der Umstellung
   Banner «wird gerade verschlüsselt», Fahrt erfassen → bleibt in der Outbox, nach Abschluss übertragen.
2. Einrichtung wie oben; falsche Gruppe → «Gruppe n stimmt nicht»; Notfallblatt drucken/sichern (PDF enthält den
   Code, Datei wird beim Schliessen gelöscht). iOS 18: Passkey hinzufügen → Einstellungen zeigt «Passkeys 1».
3. Sync: Fahrten/Tankungen/Belege anlegen, ändern, stornieren → Web zeigt sie entschlüsselt; Beleg-Foto im Web
   und auf einem zweiten Gerät öffnen.
4. Zweites Gerät (gleiches Konto): «Entsperren» mit Passkey bzw. Code → Einträge erscheinen; falscher Code →
   Fehlermeldung, nichts gespeichert.
5. Konto B (Mitglied «Lesen»/«Schreiben») richtet Verschlüsselung ein → «wartet auf Freigabe»; Verwalter-App
   öffnen/synchronisieren (Zuteilung höchstens alle 30 min, App neu starten erzwingt) → bei B erscheinen die
   Einträge; private Fahrten anderer nur mit Zeit/km, private Orte als «Privater Ort».
6. Berichte/PDF/KI im verschlüsselten Fahrzeugbuch (Header `Odovio-Keys`) → funktionieren; nach «Schlüssel von
   diesem Gerät entfernen» → Entsperren-Blatt erscheint (428).
7. Monat abschliessen → Fahrten gesperrt, Abschluss im Web sichtbar; Änderung einer gesperrten Fahrt → abgelehnt
   (Liste «abgelehnte Änderungen»).
8. Fahrzeug teilen mit Einladung `…#k=…` → Annehmen zeigt «wartet auf Freigabe durch Verwalter» (siehe Lücken).
9. Abmelden → Anmelden mit anderem Konto: keine Schlüssel des ersten Kontos mehr (Schlüsselbund geleert).

### Exportkontrolle (Owner-Prüfung)

Die App verschlüsselt jetzt Nutzdaten selbst – ausschliesslich mit Standardalgorithmen aus CryptoKit (AES-256-GCM,
HKDF-SHA256, X25519/HPKE RFC 9180, Ed25519). Annahme: weiterhin von der Exportdeklaration befreit
(Standardverschlüsselung bzw. Mass-Market, EAR Kategorie 5 Teil 2), daher bleibt `ITSAppUsesNonExemptEncryption
= NO` (`ios/project.yml`). In App Store Connect beim Upload entsprechend «verwendet Standard-Verschlüsselung … nur
befreite Algorithmen» wählen. **Zu klären:** ob zusätzlich der jährliche Self-Classification-Report (US BIS) bzw.
die französische Erklärung nötig ist – bis zur Entscheidung des Eigentümers nichts ändern.

### Bekannte Lücken (Owner-Prüfung)

- **Freigabe-Empfänger (geteiltes Fahrzeug):** keine automatische Zuteilung – die App kennt deren `sub` nicht
  (ShareOut ohne `sub`). Zuteilung durch einen Verwalter im Web bzw. künftige API.
- **Einladungen mit `#k=`:** Geheimnis wird gelesen, nur im Speicher gehalten und nach dem Annehmen verworfen; der
  Server hat (noch) keinen Endpunkt für Einladungs-Schlüsselpakete (KRYPTO-SPEC 4.2). Schlüssel kommen per
  Zuteilung eines Verwalters.
- **Ältere Versionen umschlüsseln (rewrap):** Wird eine Fahrt nachträglich privat, schlüsselt die App nur neue
  Versionen um; frühere Revisionen bleiben mit dem bisherigen Schlüssel lesbar (kein Endpunkt liefert deren Wraps).
- **Gerät koppeln** (Methode `device`) noch nicht umgesetzt – nur Code und Passkey.
- **Fahrzeugschlüssel anlegen kann nur ein Verwalter** (Bootstrap-Zuteilung an sich selbst). Legt ein
  Nicht-Verwalter ein Fahrzeug an bzw. fehlt ihm `veh.{id}`, wird die Änderung abgelehnt («Schlüssel fehlt») und
  in «abgelehnte Änderungen» gezeigt.
- **Belege ohne `file_key` aus der Zeit vor der Umstellung,** deren Datei noch nicht hochgeladen war: bleiben im
  Upload stehen (Server nimmt nach der Umstellung kein Klartext-Bild mehr an).
- Ein Entsperr-Blatt erscheint nicht über einem bereits offenen Blatt (z. B. Bericht); dann über den Hinweis in der
  Fahrzeugliste entsperren.

### Durch CI (Xcode) zu bestätigende APIs

Unter Linux nicht kompilierbar (AuthenticationServices, Security, SwiftUI):
`ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier:)`,
`createCredentialRegistrationRequest(challenge:name:userID:)`, `createCredentialAssertionRequest(challenge:)`,
`ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest.prf` =
`ASAuthorizationPublicKeyCredentialPRFRegistrationInput.inputValues(_:)`,
`ASAuthorizationPublicKeyCredentialPRFAssertionInput.InputValues(saltInput1:)`,
`ASAuthorizationPublicKeyCredentialPRFAssertionInput(inputValues:perCredentialInputValues:)`,
`ASAuthorizationPlatformPublicKeyCredentialRegistration.prf` (`.first: SymmetricKey?`, `.isSupported`),
`ASAuthorizationPlatformPublicKeyCredentialAssertion.prf` (`.first: SymmetricKey`),
`ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID:)`, `ASAuthorizationError.Code.canceled`
(alle `@available(iOS 18.0, *)` bzw. hinter `#available`), Keychain `SecItemAdd/Update/CopyMatching/Delete`.

## Environment `testflight` und Tag-Schutz (in GitHub einzurichten)

Optional, empfohlen. **Keine neuen Zertifikate oder Schlüssel nötig** – auch nicht, weil das Repo öffentlich ist:
Secrets sind verschlüsselt, in Logs maskiert und für Pull Requests aus Forks nicht verfügbar; starten können den
Workflow nur Personen mit Schreibrecht. Die Einstellungen unten verschieben nur die bestehenden Werte und
verlangen eine Freigabe pro Lauf. Neu erzeugen nur bei Verdacht auf Abfluss oder beim jährlichen Ablauf.

Der Workflow läuft im Environment `testflight`. Solange es in GitHub nicht eingerichtet ist, legt GitHub es beim
ersten Lauf **ohne Schutz** an – die Härtung greift erst mit diesen Einstellungen:

1. Repo → *Settings* → *Environments* → `testflight` (anlegen bzw. öffnen):
   - **Required reviewers**: sich selbst (bzw. eine zweite Person) eintragen; *Prevent self-review* nur, wenn eine
     zweite Person freigibt.
   - **Deployment branches and tags** → *Selected branches and tags* → Regel **Tag** `ios-v*` (für manuelle
     Starts zusätzlich **Branch** `main`).
   - **Environment secrets**: `ASC_ISSUER_ID`, `ASC_KEY_ID`, `ASC_PRIVATE_KEY`, `TEAM_ID`, `DIST_CERT_P12`,
     `DIST_CERT_PASSWORD`, `ASC_PROFILE` hierher verschieben und die gleichnamigen **Repository-Secrets löschen**
     (sonst sind sie weiterhin jedem Workflow zugänglich).
2. Repo → *Settings* → *Rules* → *Rulesets* → *New tag ruleset*: Ziel `ios-v*`, Regeln *Restrict creations*,
   *Restrict updates*, *Restrict deletions*; Bypass nur für Repository-Admins. So kann niemand sonst einen
   Release-Tag setzen oder umhängen.
3. Danach einen Lauf starten: der Job wartet auf «Review deployments» → freigeben.

## Checkliste Nutzer

- [x] Gerät registriert (für Tests auf dem iPhone; für TestFlight nicht mehr nötig).
- [x] API-Key (Rolle Admin) als Secrets.
- [x] **Distribution-Zertifikat + App-Store-Profil** als Secrets hinterlegt (Abschnitt unten). Jährlich erneuern.
- [ ] Optional: Environment `testflight` (Required Reviewers, nur Tag `ios-v*`/`main`, bestehende Secrets verschieben) und Tag-Ruleset `ios-v*` einrichten (Abschnitt oben).
- [x] Ersten Lauf starten und Ergebnis prüfen.
- [ ] App Store Connect → App → **App-Datenschutz** ausfüllen, passend zum Manifest: Genauer Standort, Fotos oder Videos, Sonstige Nutzerinhalte, Benutzer-ID, Name, E-Mail-Adresse – jeweils «mit Identität verknüpft», «nicht für Tracking», Zweck «App-Funktionalität». Datenschutzerklärung-URL (z. B. https://www.odovio.ch/datenschutz) nötig.
- [ ] TestFlight → **Testinformationen**: Beta-Beschreibung, Feedback-E-Mail, Kontakt.
- [ ] Interne Tester (Team-Mitglieder) hinzufügen → sofort verfügbar.
- [ ] Externe Tester: Beta-App-Review nötig. Prüfer können den Modus «Nur auf diesem iPhone» ohne Login nutzen → in den Review-Notizen erwähnen, sonst Demo-Zugang für einen Server angeben.
- [ ] Echte Geräte-Tests (Hintergrund-Aufzeichnung, Automatik, Kurzbefehle, Akku, Kamera-Scan).
- [ ] Verschlüsselung: Capability Associated Domains + neues `ASC_PROFILE`, AASA prüfen, Gerätetest und Exportkontrolle (Abschnitt «Ende-zu-Ende-Verschlüsselung»).

## Entscheide (25.11.2026)

1. Anzeigename `odovio` ✔
2. Identity Provider: Keycloak bleibt. Redirect `ch.odovio:/oauth2redirect` im Client `fahrzeugbuch-ios` eintragen (`keycloak/setup-client.sh` erneut ausführen oder manuell). Mitgliederverwaltung nur im Web.
3. Entwickler-Server unter https://www.odovio.ch → Daten gelten als erhoben (Manifest + App-Datenschutz) ✔
4. Version aus Tag `ios-vX.Y.Z` ✔
