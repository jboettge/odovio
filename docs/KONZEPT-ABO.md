# Konzept: Abo (App Store / Stripe) mit Anlegen von Mandanten

Stand 06.12.2026 – Entwurf, nichts umgesetzt. Entscheide offen (Kap. 11).
Kundendaten Ende-zu-Ende verschlüsselt: [KONZEPT-E2E.md](KONZEPT-E2E.md) (ersetzt dort die serverseitige Verarbeitung).

## 1. Ziel

- Neue Kundinnen und Kunden schliessen selbst ein Abo ab. Dabei entsteht automatisch ein Fahrzeugbuch (Mandant), die Person ist dort *Verwalten*.
- Bezahlt wird im **App Store** (In-App-Abo) oder im **Web mit Stripe**. Das Abo gilt für den Mandanten, nicht für das Gerät: in App und Web gleich.
- Bestehende Mandanten (UCS-Gruppen, j-mb) laufen unverändert weiter, ohne Abo.
- Revisionssicherheit bleibt: Abo-Ende sperrt das Erfassen, löscht aber nie Daten.

## 2. Rahmenbedingungen App Store (Stand Ende 2026, vor Umsetzung neu prüfen)

| Thema | Folge für odovio |
|---|---|
| 3.1.1: digitale Abos, die in der App freigeschaltet werden, nur per In-App-Kauf | Abo-Abschluss in der App nur über StoreKit |
| 3.1.3(b) Multiplatform: im Web gekaufte Abos dürfen in der App genutzt werden, **wenn** dieselben Abos auch als In-App-Kauf angeboten werden | Stripe allein mit «App nur zum Anmelden» birgt Ablehnungsrisiko (3.1.1). Deshalb beide Kanäle |
| 3.1.3(c) Enterprise: Verkauf direkt an Organisationen/Firmen | Business-Plan darf nur im Web/per Rechnung verkauft werden |
| Hinweis/Link auf günstigeren Web-Kauf | **Schweiz: nicht erlaubt** (nur US- und EU-Storefronts haben Link-Regeln). In der App kein Wort zu Stripe-Preisen |
| 5.1.1(v): Konto in der App erstellbar → Konto in der App löschbar | Funktion «Konto löschen» nötig |
| 4.8 Login-Dienste | Nur eigene Keycloak-Konten → «Mit Apple anmelden» nicht Pflicht. Kommen Google & Co. dazu, wird es Pflicht |
| Familienfreigabe | Aus (Abo gilt für einen Mandanten, nicht für eine Familie im Apple-Sinn) |

Gebühren (ca., vor Entscheid prüfen): Apple 15 % (Small Business Program bzw. ab 2. Abojahr), sonst 30 %. Stripe ca. 3 % + Fixbetrag pro Zahlung.
MWST: Apple rechnet die MWST für App-Store-Verkäufe selbst ab. Bei Stripe ist odovio Verkäufer: MWST-pflichtig ab CHF 100'000 Umsatz weltweit, optional Stripe Tax.

## 3. Pläne (Vorschlag, Preise offen)

| Plan | Kanal | Grenzen | Hinweis |
|---|---|---|---|
| Lokal | gratis | nur dieses iPhone | wie heute, ohne Server |
| Privat | App Store, Stripe | 1 Fahrzeugbuch, 2 Fahrzeuge, 3 Personen | Monat/Jahr |
| Familie | App Store, Stripe | 1 Fahrzeugbuch, 5 Fahrzeuge, 6 Personen | Monat/Jahr |
| Business | nur Stripe/Rechnung (3.1.3(c)) | je Fahrzeug | Firma, Rechnung mit MWST |
| Intern | manuell | unbegrenzt | j-mb-Mandanten, kein Abo |

- Testphase 30 Tage (Apple: Einführungsangebot; Stripe: `trial_period_days`), einmal je Konto.
- Fahrzeug teilen (QR) bleibt ohne eigenes Abo möglich: Eingeladene nutzen das Abo des Eigentümers.

## 4. Zielbild

```
          App (StoreKit 2)                 Web (Stripe Checkout)
                 │  signierte Transaktion          │  Redirect
                 ▼                                 ▼
        ┌──────────────── odovio-Server ─────────────────┐
        │ /api/billing/*  →  Abo (subscriptions)         │
        │                    → Mandant anlegen/sperren   │
        │ Mitgliedschaften (DB) + UCS-Gruppen (Token)    │
        └────────────────────────────────────────────────┘
                 ▲                                 ▲
   App Store Server Notifications V2        Stripe-Webhooks
```

Grundsätze:
- **Der Server entscheidet.** App und Web zeigen nur an, was der Server meldet. Kein Freischalten auf dem Gerät.
- **Ein Abo je Mandant**, eine Zahlungsquelle. Hat ein Mandant ein Apple-Abo, bietet das Web keinen Stripe-Kauf an (und umgekehrt).
- Webhooks bzw. Notifications sind die Wahrheit, Rückmeldungen aus App/Web beschleunigen nur. Täglicher Abgleich gegen Apple/Stripe.

## 5. Identität und Mitgliedschaft

LDAP/UCS für Kunden (Abo legt Gruppen per UDM-REST-API an): verworfen – Kunden in der internen Domäne, Schreibrechte des
Internet-Servers im Firmenverzeichnis, ungeprüfte Keycloak-Clients im Realm `j-mb` wären für Kunden offen.


Heute kommen Mandanten und Rollen aus Keycloak-Gruppen (UCS, Realm `j-mb`). Für Selbstanmeldung von Kunden passt das nicht:
fremde Personen gehören nicht ins UCS, und der LDAP-Gruppen-Mapper (`LDAP_ONLY`) erlaubt keine Gruppen aus der App.

**Vorschlag:**
1. **Eigener Realm `odovio`** in Keycloak für Kunden: Selbstregistrierung, E-Mail-Bestätigung, Passwort-Richtlinie, optional MFA.
   Der Realm `j-mb` wird dort als Identity Provider angebunden («Mit j-mb anmelden»). Der Server kennt weiter nur einen Issuer.
2. **Mitgliedschaften in der odovio-DB** (Tabelle `tenant_members`). Das Token liefert nur noch die Identität (`sub`).
   Die Gruppen-Auswertung bleibt als zweite Quelle für interne Mandanten (`MEMBERSHIP_SOURCE=db|token|both`, Default heute `token`).
3. Mitglieder einladen wie beim Fahrzeug teilen: einmaliger QR-Code/Link, Rolle wählbar. Code und Ablauf aus `shares.py` wiederverwenden.

Hinweis: Wechsel des Issuers ändert die `sub` der bestehenden Benutzer. Übernahme per Zuordnungstabelle (alte `sub` → neue `sub`) beim ersten Login über den j-mb-Identity-Provider.

## 6. Datenmodell (Migration 0007)

| Tabelle | Felder (Auszug) |
|---|---|
| `tenants` (+) | `name`, `owner_sub`, `plan`, `state` (`active`/`readonly`/`archived`), `limits` (JSON), `created_at` |
| `tenant_members` | `tenant_id`, `user_sub`, `user_name`, `role`, `created_by`, `created_at`, `removed_at` |
| `tenant_invites` | wie `vehicle_invites`, ohne `vehicle_id` |
| `subscriptions` | `id` (uuid), `tenant_id` (null bis angelegt), `owner_sub`, `provider` (`apple`/`stripe`/`manual`), `plan`, `status`, `period_end`, `cancel_at_period_end`, `trial_used`, `apple_original_tx_id`, `apple_account_token`, `stripe_customer_id`, `stripe_subscription_id`, `updated_at` |
| `billing_events` | `provider`, `event_id` (unique → idempotent), `type`, `received_at`, `processed_at`, `error` |

Keine Kartendaten, keine Adressen. Von Stripe/Apple nur IDs und Status.
Änderungen an Mitgliedern, Plan und Status werden im Journal des Mandanten protokolliert (wie Mitgliederänderungen heute).

## 7. Abläufe

### 7.1 Web mit Stripe

```mermaid
sequenceDiagram
  participant W as Web
  participant S as odovio-Server
  participant P as Stripe
  W->>S: POST /api/billing/stripe/checkout {plan, name}
  S->>S: subscriptions: pending (owner_sub, plan)
  S->>P: Checkout Session (mode=subscription, client_reference_id=pending-id)
  S-->>W: Checkout-URL
  W->>P: Bezahlen
  P->>S: Webhook checkout.session.completed (signiert)
  S->>S: Mandant anlegen, owner = Verwalten, Abo active
  W->>S: GET /api/billing/status (Polling)
  S-->>W: Mandant bereit → Weiterleitung
```

Weitere Webhooks: `customer.subscription.updated|deleted`, `invoice.paid`, `invoice.payment_failed`.
Kündigen, Zahlungsmittel, Rechnungen: **Stripe Customer Portal** (kein eigener Code).
TWINT: bei Stripe nur für einzelne Zahlungen, nicht für automatisch verlängerte Abos (prüfen). Variante: Jahresabo ohne Verlängerung.

### 7.2 App mit StoreKit 2

```mermaid
sequenceDiagram
  participant A as App
  participant S as odovio-Server
  participant AS as App Store
  A->>S: POST /api/billing/apple/prepare {plan, name}
  S-->>A: appAccountToken (UUID, an owner_sub gebunden)
  A->>AS: Product.purchase(appAccountToken)
  AS-->>A: signierte Transaktion (JWS)
  A->>S: POST /api/billing/apple/transactions {jws}
  S->>S: JWS prüfen (Apple-Zertifikatskette, Bundle-ID, Umgebung, appAccountToken = Benutzer)
  S->>S: Mandant anlegen, Abo active
  AS->>S: App Store Server Notification V2 (Verlängerung, Ablauf, Rückerstattung)
```

- Prüfung mit Apples `app-store-server-library` (Python) und App Store Server API (`Get All Subscription Statuses`) für Abgleich und «Käufe wiederherstellen».
- Eine `originalTransactionId` gehört genau einem Konto. Kauf auf anderem odovio-Konto wiederherstellen → Hinweis statt stiller Übernahme.
- Kündigen/Ändern: Apple-Abo-Verwaltung (`showManageSubscriptions`). Upgrade Privat → Familie in derselben Abo-Gruppe.
- Bestehende Daten «Nur auf diesem iPhone»: nach dem Kauf startet der vorhandene Übertragungs-Assistent in den neuen Mandanten.

### 7.3 Mandant anlegen (gemeinsam)

1. Slug aus Name + Zufallssuffix (`familie-muster-7k2q`), nie vom Client übernommen.
2. `tenants` + `tenant_members` (owner, `admin`) in einer Transaktion. Hash-Kette beginnt mit Genesis.
3. Erste Revision im Journal: «Mandant angelegt, Plan X, Quelle apple/stripe».
4. Idempotent: zweiter Webhook/zweite Transaktion zur gleichen pending-ID legt nichts doppelt an.

## 8. Status → Zugriff

| Abo-Status (Apple/Stripe) | Mandant | Wirkung |
|---|---|---|
| Testphase, aktiv | `active` | voll |
| Zahlung fehlgeschlagen, Kulanzfrist (Apple Billing Grace Period, Stripe Smart Retries) | `active` | voll, Hinweis an Verwalter |
| abgelaufen, gekündigt, Kulanz vorbei | `readonly` | lesen, Berichte, PDF/CSV-Export; kein Erfassen |
| Rückerstattung/Widerruf | `readonly` | wie oben |
| 12 Monate `readonly` | `archived` | nur Export auf Anfrage |
| Plan `manual` | `active` | ohne Ablauf |

- Daten werden **nie automatisch gelöscht** (Aufbewahrungspflicht Geschäftsbücher bis 10 Jahre). Löschen nur auf Antrag des Owners, mit Hinweis.
- Durchsetzung in `tenant_access()`: `readonly` setzt ein Flag `frozen` (Schreiben → `402` mit Text «Abo abgelaufen»). **Nicht** über die Rolle `read`, sonst würden Privatfahrten maskiert.
- Offline-Erfassungen nach Ablauf: Server lehnt ab, die App zeigt sie unter «Abgelehnte Änderungen» und bietet Export an.
- Grenzen (Fahrzeuge, Personen) prüft der Server beim Anlegen. Downgrade über der Grenze: nichts wird entfernt, nur Neues gesperrt.

## 9. Sicherheit und Betrieb

- Webhook-Endpunkte öffentlich, ohne Bearer: Signatur prüfen (Stripe `Stripe-Signature` mit Zeittoleranz, Apple JWS mit Zertifikatskette), Rohdaten-Body, eigenes Rate-Limit, `billing_events` gegen Wiederholung.
- Secrets im K8s-Secret: `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `APPLE_IAP_KEY_ID`, `APPLE_IAP_ISSUER_ID`, `APPLE_IAP_PRIVATE_KEY` (.p8), `APPLE_BUNDLE_ID`.
- Egress aus dem Cluster: `api.stripe.com`, `api.storekit.itunes.apple.com`, `api.storekit-sandbox.itunes.apple.com`.
- Caddy (OPNsense): `/api/billing/*/webhook` wie übrige API, keine Zusatzregeln nötig.
- Metriken: aktive Abos je Plan, fehlgeschlagene Webhooks, Abgleich-Abweichungen. Alarm bei Webhook-Fehlern.
- Datenschutz: Stripe (USA) braucht Auftragsverarbeitung und Erwähnung in der Datenschutzerklärung. Apple ist selbst Verkäufer.
- Konto löschen (App und Web): Abo-Kündigung anstossen bzw. Hinweis (Apple), Keycloak-Konto löschen, Mitgliedschaften entfernen, Mandantendaten gemäss Aufbewahrung behalten oder löschen.

## 10. Umsetzung in Phasen

| Phase | Inhalt | Aufwand (grob) |
|---|---|---|
| 1 | Realm `odovio`, `tenant_members` + Einladungen, `MEMBERSHIP_SOURCE`, Mandant anlegen (manuell), `frozen`-Status | 2–3 Wochen |
| 2 | Stripe: Checkout, Webhooks, Customer Portal, Abo-Seite im Web, Tests mit Stripe CLI | 1–2 Wochen |
| 3 | StoreKit 2 in der App, `/apple/*`-Endpunkte, Server Notifications, Sandbox/TestFlight-Tests | 2 Wochen |
| 4 | Business per Rechnung, Abgleich-Job, Metriken, AGB/Datenschutz, App-Store-Angaben (Abo-Infos, Datenschutz-Label) | 1 Woche |

Phase 2 und 3 vor der ersten App-Store-Einreichung mit Abo **gemeinsam** ausliefern (3.1.3(b)).
Tests: Server mit signierten Test-Fixtures (Stripe-Events, Apple-JWS aus der Sandbox), StoreKit-Konfigurationsdatei in Xcode, E2E im Web gegen Stripe-Testmodus.

## 11. Offene Entscheide (Jakob)

1. **Kanäle:** Stripe + App Store (empfohlen) oder nur einer?
2. **Realm:** eigener Realm `odovio` mit j-mb als Identity Provider (empfohlen) oder alles in `j-mb`?
3. **Mitgliedschaften:** in der DB (empfohlen) oder weiter über Keycloak-Gruppen?
4. **Pläne und Preise**, Testphase ja/nein.
5. **Nach Abo-Ende:** Dauer `readonly` bis `archived`.
6. **Verkäufer:** Firma (b-re.ch?) oder Person – betrifft Apple «Paid Apps Agreement», Stripe-Konto, MWST, AGB.
7. **Business-Plan** per Rechnung (Stripe Invoicing oder bestehende Buchhaltung)?
