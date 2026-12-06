"""Fahrzeug teilen (docs/FAHRZEUG-TEILEN.md): Fahrzeugfreigaben, QR-Einladungen, Fahrzeug-Scope.

Eine aktive Freigabe (`vehicle_shares.revoked_at IS NULL`) gibt einem Nutzer, der nicht Mitglied des Mandanten ist,
Zugriff auf genau dieses Fahrzeug («Fahrzeug-Scope», `main.Access.vehicle_scope`). Die Freigaben werden bei jeder
Anfrage aus der DB gelesen – ein Entzug wirkt sofort (anders als Mitgliedschaften, die im Token stehen).
Freigaben für stornierte Fahrzeuge sind wirkungslos.

Einladungen: Token = 32 Byte Zufall, base64url ohne Padding (43 Zeichen); gespeichert wird nur der SHA-256 (hex).
Einmalig, höchstens 7 Tage gültig, widerrufbar. Link: `{PUBLIC_URL}/einladung/<token>` (PUBLIC_URL aus Env,
Default https://www.odovio.ch).

Journal: jede Änderung an Einladungen/Freigaben als Revision (entity «vehicle_share», `sync.JOURNAL_ONLY`) unter
der Mandantensperre des Aufrufers – nie mit Token.
"""
import datetime as dt
import hashlib
import os
import re
import secrets

from sqlalchemy import func, or_, select
from sqlalchemy.orm import Session

from . import models
from .audit import append_revision
from .auth import ROLE_RANK, User

ENTITY = "vehicle_share"
SHARE_ROLES = ("write", "read")
MAX_DAYS = 7
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
DEFAULT_PUBLIC_URL = "https://www.odovio.ch"

# Fahrzeug-Scope: diese Objekttypen gehören zu einem Fahrzeug (Pull, Verlauf); keine Orte, Kunden, Regeln,
# Steuerparameter, Materialstamm.
SCOPE_READ = frozenset({"vehicle", "trip", "fuel", "odometer", "maintenance", "maintenance_item",
                        "maintenance_material", "attachment", "trip_period"})
# … und diese darf ein Nutzer im Fahrzeug-Scope per Sync schreiben (das Fahrzeug selbst nicht)
SCOPE_WRITE = frozenset({"trip", "fuel", "odometer", "maintenance", "maintenance_item", "maintenance_material",
                         "attachment"})
_BY_VEHICLE = frozenset({"trip", "fuel", "odometer", "maintenance", "trip_period"})
_BY_MAINTENANCE = frozenset({"maintenance_item", "maintenance_material"})


def now_iso() -> str:
    return dt.datetime.now(dt.UTC).isoformat(timespec="seconds")


def public_url() -> str:
    """Basis der Einladungslinks: PUBLIC_URL (https, ohne Leerraum), sonst https://www.odovio.ch."""
    v = (os.environ.get("PUBLIC_URL") or "").strip().rstrip("/")
    ok = v.startswith("https://") and len(v) <= 200 and not any(c.isspace() for c in v)
    return v if ok else DEFAULT_PUBLIC_URL


def new_token() -> str:
    return secrets.token_urlsafe(32)


def token_hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def invite_url(token: str) -> str:
    return f"{public_url()}/einladung/{token}"


def higher(a: str | None, b: str | None) -> str | None:
    return max((r for r in (a, b) if r in ROLE_RANK), key=ROLE_RANK.__getitem__, default=None)


# ---------- Abfragen ----------
def _active_q():
    return (select(models.VehicleShare, models.Vehicle, models.Tenant)
            .join(models.Vehicle, models.Vehicle.id == models.VehicleShare.vehicle_id)
            .join(models.Tenant, models.Tenant.id == models.VehicleShare.tenant_id)
            .where(models.VehicleShare.revoked_at.is_(None), models.Vehicle.deleted.is_(False),
                   models.Vehicle.tenant_id == models.VehicleShare.tenant_id))


def scope_roles(db: Session, tenant_id: int, sub: str) -> dict[str, str]:
    """Aktive Freigaben eines Nutzers in einem Mandanten: {vehicle_id: role}."""
    rows = db.execute(select(models.VehicleShare.vehicle_id, models.VehicleShare.role)
                      .join(models.Vehicle, models.Vehicle.id == models.VehicleShare.vehicle_id)
                      .where(models.VehicleShare.tenant_id == tenant_id, models.VehicleShare.user_sub == sub,
                             models.VehicleShare.revoked_at.is_(None), models.Vehicle.deleted.is_(False),
                             models.Vehicle.tenant_id == tenant_id))
    return {vid: role for vid, role in rows if role in SHARE_ROLES}


def tenant_role(db: Session, slug: str, sub: str) -> str | None:
    """Höchste Rolle aus aktiven Freigaben im Mandanten `slug` (None = keine)."""
    tenant = db.scalar(select(models.Tenant).where(models.Tenant.slug == slug))
    if tenant is None:
        return None
    role = None
    for r in scope_roles(db, tenant.id, sub).values():
        role = higher(role, r)
    return role


def has_any(db: Session, sub: str) -> bool:
    return db.scalar(_active_q().where(models.VehicleShare.user_sub == sub).limit(1)) is not None


def shared_vehicles(db: Session, user: User) -> list[dict]:
    """Für /api/me: aktive Freigaben in Mandanten, in denen der Nutzer NICHT Mitglied ist."""
    out = []
    for share, vehicle, tenant in db.execute(_active_q().where(models.VehicleShare.user_sub == user.sub)):
        if tenant.slug in user.tenants:
            continue
        out.append({"tenant": tenant.slug, "tenant_name": tenant.name, "vehicle_id": vehicle.id,
                    "vehicle_name": vehicle.name, "role": share.role})
    return sorted(out, key=lambda x: (x["tenant"], (x["vehicle_name"] or "").lower(), x["vehicle_id"]))


def active_share(db: Session, tenant_id: int, vehicle_id: str, sub: str) -> models.VehicleShare | None:
    return db.scalar(select(models.VehicleShare).where(
        models.VehicleShare.tenant_id == tenant_id, models.VehicleShare.vehicle_id == vehicle_id,
        models.VehicleShare.user_sub == sub, models.VehicleShare.revoked_at.is_(None)))


def is_open(inv: models.VehicleInvite, at: str | None = None) -> bool:
    return inv.used_at is None and inv.revoked_at is None and inv.expires_at > (at or now_iso())


def invite_by_token(db: Session, token: str, lock: bool = False) -> models.VehicleInvite | None:
    """Offene Einladung zum Token (sonst None – ungültig, abgelaufen, verbraucht, widerrufen sind gleich)."""
    if not TOKEN_RE.match(token or ""):
        return None
    q = select(models.VehicleInvite).where(models.VehicleInvite.token_hash == token_hash(token))
    if lock:
        q = q.with_for_update().execution_options(populate_existing=True)
    inv = db.scalar(q)
    return inv if inv is not None and is_open(inv) else None


# ---------- Fahrzeug-Scope ----------
def _parent_vehicle(db: Session, tenant_id: int, model, pid: str | None) -> str | None:
    if not pid:
        return None
    p = db.get(model, pid)
    return p.vehicle_id if p is not None and p.tenant_id == tenant_id else None


def linked_vehicles(db: Session, tenant_id: int, entity: str, obj) -> list[str | None]:
    """Fahrzeuge, zu denen ein Objekt (Datensatz oder validierte Daten) gehört. Ein Verweis auf ein fehlendes
    oder fremdes Elternobjekt ergibt None (nie im Scope)."""
    if entity == "vehicle":
        return [obj.id]
    if entity in _BY_VEHICLE:
        return [obj.vehicle_id]
    if entity in _BY_MAINTENANCE:
        return [_parent_vehicle(db, tenant_id, models.Maintenance, obj.maintenance_id)]
    if entity == "attachment":
        out = []
        if obj.vehicle_id is not None:
            out.append(obj.vehicle_id)
        if obj.fuel_id is not None:
            out.append(_parent_vehicle(db, tenant_id, models.FuelEntry, obj.fuel_id))
        if obj.maintenance_id is not None:
            out.append(_parent_vehicle(db, tenant_id, models.Maintenance, obj.maintenance_id))
        return out
    return []


def readable(db: Session, tenant_id: int, entity: str, obj, scope: frozenset[str] | None) -> bool:
    """Lesen im Scope: Objekttyp gehört zu Fahrzeugen und mindestens ein Fahrzeug ist freigegeben
    (wie der Filter von /changes)."""
    if scope is None:
        return True
    return entity in SCOPE_READ and any(v in scope for v in linked_vehicles(db, tenant_id, entity, obj))


def vehicles_for_write(db: Session, tenant_id: int, entity: str, obj, scope: frozenset[str]) -> list[str] | None:
    """Schreiben im Scope: alle Verweise zeigen auf freigegebene Fahrzeuge (mindestens einer) → deren IDs,
    sonst None."""
    vids = linked_vehicles(db, tenant_id, entity, obj)
    if not vids or any(v not in scope for v in vids):
        return None
    return list(dict.fromkeys(vids))


def scope_clause(entity: str, model, tenant_id: int, scope: frozenset[str]):
    """SQL-Bedingung für /changes im Fahrzeug-Scope; None = Objekttyp gar nicht liefern."""
    vids = sorted(scope)
    if entity == "vehicle":
        return model.id.in_(vids)
    if entity in _BY_VEHICLE:
        return model.vehicle_id.in_(vids)
    maint = select(models.Maintenance.id).where(models.Maintenance.tenant_id == tenant_id,
                                                models.Maintenance.vehicle_id.in_(vids))
    if entity in _BY_MAINTENANCE:
        return model.maintenance_id.in_(maint)
    if entity == "attachment":
        fuel = select(models.FuelEntry.id).where(models.FuelEntry.tenant_id == tenant_id,
                                                 models.FuelEntry.vehicle_id.in_(vids))
        return or_(model.vehicle_id.in_(vids), model.fuel_id.in_(fuel), model.maintenance_id.in_(maint))
    return None


# ---------- Journal ----------
def journal(db: Session, tenant: models.Tenant, user: User, entity_id: str, action: str, data: dict) -> models.Revision:
    """Änderung an Einladung/Freigabe als Revision (Hash-Kette, ohne Token); Aufrufer hält die Mandantensperre."""
    version = db.scalar(select(func.count()).select_from(models.Revision).where(
        models.Revision.tenant_id == tenant.id, models.Revision.entity == ENTITY,
        models.Revision.entity_id == entity_id)) or 0
    return append_revision(db, tenant, entity=ENTITY, entity_id=entity_id, version=version + 1, action=action,
                           data=data, user=user)
