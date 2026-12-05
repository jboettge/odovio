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

Hinweis: `manage-users` erlaubt dem Service-Account Änderungen an allen Benutzern des Realms
(restriktiver: FGAP v2, siehe `setup-client.sh`).
