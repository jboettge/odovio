"""Verschlüsselung Variante B, Phase 2a (docs/KONZEPT-E2E.md Kap. 0, docs/KRYPTO-SPEC.md): Schlüsselkennungen,
Mitgliederrollen beliebiger Personen, Zuteilungsregeln und Schlüssel je Anfrage (`Odovio-Keys`).

Modus je Mandant (`mode`): plain | migrating | encrypted. Speichern/Sync verschlüsselter Mandanten: app.e2e_sync,
Umstellung: app.e2e_migration, Umpacken: app.e2e_rewrap (Phase 2b-1); Lesen/Entschlüsseln: app.vault (2b-2).

Mitgliederrollen fremder Personen (Empfänger einer Zuteilung): Mitgliedschaften stehen heute nur in Keycloak
(Token-Gruppen). Für den Aufrufer gilt seine Rolle aus dem Token. Für andere Personen:
  1. Keycloak-Admin-API konfiguriert (KC_ADMIN_*, auch KC_ADMIN_READONLY=1) → Rolle aus den Mandantengruppen;
  2. sonst Rückfall auf das Journal: letzte Revision «membership» der Person (Rolle bzw. entfernt), sonst wer im
     Mandanten schon etwas geschrieben hat und keine Fahrzeugfreigabe hat → Rolle «read» (die echte Rolle ist
     unbekannt; damit gibt es ohne Keycloak keine priv-/shr-Zuteilung an andere Mitglieder).
TODO (Phase 2b / Mitgliedschaften in der DB): Rollen fremder Personen aus einer eigenen, signierten
Mitgliederliste statt aus Keycloak bzw. dem Journal.
"""
import datetime as dt
import json
import re
import time
from dataclasses import dataclass

from fastapi import HTTPException, Request, status
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e_keys, members, models, security, shares
from .audit import SYSTEM_ACTOR_PREFIX
from .auth import TENANT_SLUG, can_write
from .geo import UpstreamError

UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
SUB = r"[A-Za-z0-9._@:+-]{1,255}"
SUB_RE = re.compile(rf"^{SUB}$")
_LEVEL = re.compile(rf"^(?:(read|priv)|veh\.({UUID})|shr\.({UUID})\.({SUB}))$")
_GEN = re.compile(r"^[1-9][0-9]{0,8}$")
MAX_KID = 512


class KidError(ValueError):
    pass


@dataclass(frozen=True)
class Kid:
    tenant: str
    level: str
    gen: int
    kind: str                   # read | priv | veh | shr
    vehicle: str | None = None
    sub: str | None = None      # nur shr

    @property
    def text(self) -> str:
        return f"{self.tenant}/{self.level}/{self.gen}"


def parse_kid(kid: str, tenant: str | None = None) -> Kid:
    """`{tenant}/{level}/{gen}` (Kap. 4); level read | priv | veh.{uuid} | shr.{uuid}.{sub}, gen ≥ 1."""
    if not isinstance(kid, str) or len(kid) > MAX_KID:
        raise KidError("Schlüsselkennung ungültig")
    parts = kid.split("/")
    if len(parts) != 3 or not TENANT_SLUG.match(parts[0]) or not _GEN.match(parts[2]):
        raise KidError("Schlüsselkennung ungültig")
    if tenant is not None and parts[0] != tenant:
        raise KidError("Schlüsselkennung gehört zu einem anderen Mandanten")
    m = _LEVEL.match(parts[1])
    if m is None:
        raise KidError("Schlüsselkennung ungültig")
    plain, veh, shr_v, shr_s = m.groups()
    kind = plain or ("veh" if veh else "shr")
    return Kid(parts[0], parts[1], int(parts[2]), kind, vehicle=veh or shr_v, sub=shr_s)


def now_iso() -> str:
    return dt.datetime.now(dt.UTC).isoformat(timespec="seconds")


# ---------- Mandantenstand ----------
def gens(db: Session, tenant_id: int) -> dict[str, int]:
    row = db.get(models.TenantCrypto, tenant_id)
    return json.loads(row.gens) if row is not None else {}


PLAIN, MIGRATING, ENCRYPTED = "plain", "migrating", "encrypted"


def mode(db: Session, tenant_id: int, fresh: bool = False) -> str:
    """plain | migrating | encrypted (ohne Zeile: plain). fresh: an der Identity-Map vorbei neu lesen (nach dem
    Sperren der Mandantenzeile – Moduswechsel laufen immer unter dieser Sperre, app.e2e_migration)."""
    if fresh:
        value = db.scalar(select(models.TenantCrypto.mode).where(models.TenantCrypto.tenant_id == tenant_id))
        return value or PLAIN
    row = db.get(models.TenantCrypto, tenant_id)
    return row.mode if row is not None else PLAIN


def locked_crypto(db: Session, tenant_id: int) -> models.TenantCrypto:
    """Zeile tenant_crypto des Mandanten (bei Bedarf angelegt) unter Zeilensperre – serialisiert Zuteilungen eines
    Mandanten, ohne die Mandantenzeile (Sync) zu sperren."""
    if db.get(models.TenantCrypto, tenant_id) is None:
        try:
            with db.begin_nested():
                db.add(models.TenantCrypto(tenant_id=tenant_id, mode="plain", gens="{}", updated_at=now_iso()))
        except IntegrityError:      # parallel angelegt
            pass
    return db.scalar(select(models.TenantCrypto).where(models.TenantCrypto.tenant_id == tenant_id)
                     .with_for_update().execution_options(populate_existing=True))


def held_kids(db: Session, tenant_id: int, sub: str) -> set[str]:
    """kids mit aktiver Zuteilung an `sub` in diesem Mandanten."""
    return set(db.scalars(select(models.KeyGrant.kid).where(
        models.KeyGrant.tenant_id == tenant_id, models.KeyGrant.recipient_sub == sub,
        models.KeyGrant.revoked_at.is_(None))))


def account_key(db: Session, sub: str) -> models.AccountKey | None:
    return db.get(models.AccountKey, sub)


# ---------- Rollen beliebiger Personen ----------
class Directory:
    """Rollen im Mandanten für beliebige subs; Keycloak bzw. Journal wird je Instanz (Anfrage) höchstens einmal
    gelesen. Der Aufrufer selbst: Rolle aus dem Token (`own`)."""

    def __init__(self, db: Session, tenant: models.Tenant, own: tuple[str, str | None] | None = None):
        self.db, self.tenant, self.own = db, tenant, own
        self._roles: dict[str, str] | None = None
        self.source = ""

    def role(self, sub: str) -> str | None:
        if self.own is not None and sub == self.own[0]:
            return self.own[1]
        if self._roles is None:
            self._roles = self._load()
        return self._roles.get(sub)

    def roles(self) -> dict[str, str]:
        """Alle Mitglieder mit Rolle (inkl. Aufrufer, falls `own` eine Rolle hat)."""
        if self._roles is None:
            self._roles = self._load()
        out = dict(self._roles)
        if self.own is not None:
            if self.own[1] is None:
                out.pop(self.own[0], None)
            else:
                out[self.own[0]] = self.own[1]
        return out

    def _load(self) -> dict[str, str]:
        kc = members.admin_client()
        if kc is not None:
            try:
                _, ms = members.keycloak_members(kc, self.tenant.slug)
            except (UpstreamError, members.KeycloakDenied) as e:
                raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE,
                                    "Mitgliederverzeichnis nicht erreichbar") from e
            self.source = "keycloak"
            return {uid: m.role for uid, m in ms.items()}
        self.source = "journal"
        return journal_roles(self.db, self.tenant.id)


def journal_roles(db: Session, tenant_id: int) -> dict[str, str]:
    """Rückfall ohne Keycloak (s. Moduldoku): Rolle aus der letzten Revision «membership», sonst Autoren ohne
    Fahrzeugfreigabe als «read»."""
    out: dict[str, str] = {}
    shared = set(db.scalars(select(models.VehicleShare.user_sub).where(models.VehicleShare.tenant_id == tenant_id)))
    for sub in db.scalars(select(models.Revision.actor_sub).where(models.Revision.tenant_id == tenant_id)
                          .where(models.Revision.entity != "membership",
                                 models.Revision.actor_sub.not_like(f"{SYSTEM_ACTOR_PREFIX}%")).distinct()):
        if sub not in shared:
            out[sub] = "read"
    rows = db.execute(select(models.Revision.entity_id, models.Revision.action, models.Revision.data)
                      .where(models.Revision.tenant_id == tenant_id, models.Revision.entity == "membership")
                      .order_by(models.Revision.seq))
    for uid, action, data in rows:
        role = (json.loads(data) or {}).get("role") if action != "delete" else None
        if role in ("read", "write", "admin"):
            out[uid] = role
        else:
            out.pop(uid, None)
    return out


def has_share(db: Session, tenant_id: int, vehicle_id: str, sub: str) -> bool:
    return vehicle_id in shares.scope_roles(db, tenant_id, sub)


def entitled(db: Session, tenant_id: int, directory: Directory, kid: Kid, recipient: str) -> bool:
    """Darf `recipient` den Schlüssel dieser Stufe bekommen (KRYPTO-FELDER.md Kap. 2)?"""
    role = directory.role(recipient)
    if kid.kind == "read":
        return role is not None
    if kid.kind == "priv":
        return can_write(role)
    if kid.kind == "veh":
        return role is not None or has_share(db, tenant_id, kid.vehicle, recipient)
    return can_write(role) or (recipient == kid.sub and has_share(db, tenant_id, kid.vehicle, recipient))


# ---------- Schlüssel je Anfrage (Kap. 6) ----------
HEADER = "odovio-keys"
MAX_HEADER = 16 * 1024
KEYS_INVALID = "Schlüssel-Header ungültig oder abgelaufen"


def request_keys(request: Request) -> dict[str, bytes]:
    """Stufenschlüssel dieser Anfrage {kid: LK} (leer ohne Header); nur im Speicher, endet mit der Anfrage."""
    return getattr(request.state, "e2e_keys", None) or {}


def load_request_keys(request: Request, db: Session, tenant: models.Tenant, sub: str, role: str | None,
                      member: bool) -> None:
    """Header `Odovio-Keys` öffnen (tenant, sub aus dem Token), kids ohne aktive Zuteilung verwerfen (Ausnahme:
    Verwalter beim ersten Schlüssel einer Stufe, «Bootstrap») und an `request.state.e2e_keys` hängen.
    Ungültig/abgelaufen → 400 mit allgemeiner Meldung; der Header wird nie geloggt."""
    raw = request.headers.get(HEADER)
    request.state.e2e_keys = {}
    if raw is None:
        return
    try:
        if len(raw) > MAX_HEADER:
            raise cv.CryptoError("Länge ungültig")
        pairs = cv.request_keys_open(raw, e2e_keys.private_keys(), tenant.slug, sub, int(time.time()))
    except (cv.CryptoError, UnicodeDecodeError, ValueError):
        security.event("e2e_keys_rejected", status=400, reason="request_keys")
        raise HTTPException(status.HTTP_400_BAD_REQUEST, KEYS_INVALID) from None
    held = held_kids(db, tenant.id, sub)
    levels = gens(db, tenant.id)
    keep: dict[str, bytes] = {}
    for key_id, lk in pairs.items():
        try:
            k = parse_kid(key_id, tenant.slug)
        except KidError:
            continue
        if key_id in held or (member and role == "admin" and k.level not in levels):
            keep[key_id] = lk
    request.state.e2e_keys = keep
