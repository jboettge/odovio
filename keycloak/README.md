# Keycloak – Partial Import

Datei: `odovio-partial-import.json` (Realm-unabhängig, kein Secret enthalten).

## Inhalt
- Client `fahrzeugbuch-ios`: public, PKCE S256, Redirect `ch.odovio:/oauth2redirect`, optional `offline_access`, Mapper `groups` (voller Pfad)
- Client `fahrzeugbuch-web`: public, PKCE S256, `https://www.odovio.ch/auth/callback`, **kein** `offline_access`, Mapper `groups`
- Client `fahrzeugbuch-admin-api`: vertraulich, Service-Account mit `realm-management`: view-users, query-users, query-groups, manage-users
- Client-Rolle `fahrzeugbuch-user` (am iOS-Client)
- Gruppen `/fahrzeugbuch` (vererbt Rolle `fahrzeugbuch-user`) → `/fahrzeugbuch/privat` (+ `lesen`, `admin`)

## Import
1. Admin-Konsole → Realm wählen → **Realm settings → Action (oben rechts) → Partial import**
2. Datei wählen, alle Ressourcen anhaken
3. «If a resource exists»: **Skip** (bestehende bleiben unverändert) – **Overwrite** nur bewusst
4. Import

## Danach
- Benutzer den Gruppen zuweisen: `/fahrzeugbuch/<mandant>` (schreiben), `…/lesen`, `…/admin`
- Secret holen: Clients → `fahrzeugbuch-admin-api` → Credentials → Client secret
  → als Key `KC_ADMIN_CLIENT_SECRET` ins K8s-Secret, **danach** in `existingSecretKeys` aufnehmen
- Helm-Werte: `OIDC_ISSUER=https://beid.j-mb.net/realms/j-mb`, `OIDC_CLIENT_ID=fahrzeugbuch-ios`,
  `OIDC_WEB_CLIENT_ID=fahrzeugbuch-web`, `OIDC_REQUIRED_ROLE=fahrzeugbuch-user`,
  `KC_ADMIN_CLIENT_ID=fahrzeugbuch-admin-api`, `KC_ADMIN_REALM=j-mb`, `KC_ADMIN_URL=https://beid.j-mb.net`
- Weitere Mandanten: Gruppe unter `/fahrzeugbuch` mit Untergruppen `lesen`/`admin` anlegen
  (oder `setup-client.sh` mit `TENANTS=…`)

## Bekannte Fallstricke
- **Client-Scopes:** Sobald `optionalClientScopes` im Client steht, vergibt Keycloak keine Realm-Default-Scopes mehr.
  Deshalb stehen `defaultClientScopes` (acr, basic, email, profile, roles, web-origins) explizit in der Datei.
  Ohne `basic` und `roles` fehlen `sub` und `resource_access`, und die Rollenprüfung schlägt fehl.
  Bestehende Clients nachträglich korrigieren: Clients → Client scopes → Add client scope (Default).
  Kein Overwrite-Import, denn der legt die Clients samt Rolle und Gruppen-Zuordnung neu an.
- **LDAP-Gruppen-Mapper:** Steht ein Gruppen-Mapper im Modus `LDAP_ONLY` mit Groups Path `/`, verwaltet LDAP alle
  Top-Level-Gruppen. Dann landen `/fahrzeugbuch/…`-Mitgliedschaften nicht im Token, und die App kann keine Mitglieder
  zuweisen. Abhilfe: eigener Realm für odovio, mit LDAP-Föderation ohne Gruppen-Mapper (oder mit eigenem Groups Path).

Hinweis: `manage-users` erlaubt dem Service-Account Änderungen an allen Benutzern des Realms
(restriktiver: FGAP v2, siehe `setup-client.sh`).

## Betrieb mit UCS-Gruppen (Realm j-mb, LDAP_ONLY-Gruppen-Mapper)
Mandanten-Gruppen in UCS anlegen, flach (`preserve.group.inheritance` aus):

| UCS-Gruppe | Zugriff |
|---|---|
| `odovio` | Anmeldung erlaubt (`OIDC_REQUIRED_ROLE=/odovio`) |
| `fahrzeugbuch-<mandant>` | schreiben |
| `fahrzeugbuch-<mandant>-lesen` | nur lesen |
| `fahrzeugbuch-<mandant>-admin` | verwalten |

Server: `TENANT_GROUP_STYLE=flat`, `KC_ADMIN_READONLY=1`. Mitglieder werden in UMC gepflegt, denn Keycloak schriebe
nur `memberUid` und nicht `uniqueMember`. Die App zeigt die Mitglieder nur an.
Danach sind die lokalen Gruppen `/fahrzeugbuch/…` und die Rollenzuordnung an `/fahrzeugbuch` überflüssig.
