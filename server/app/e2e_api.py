"""API der Verschlüsselung Variante B, Phase 2a (/api/v2/crypto/…): Server-Schlüssel, Kontoschlüssel,
Entsperr-Blobs, öffentliche Schlüssel anderer Personen und Zuteilungen von Stufenschlüsseln.

Der Server sieht nur öffentliche Schlüssel, eingepackte Schlüssel und Signaturen. Fehlermeldungen nennen nie
Schlüsselinhalte. Regeln der Zuteilung: `post_grants` (Doku dort), Rollen fremder Personen: app.e2e.
Rate-Limits je Benutzer (pro Minute): RATE_E2E_ACCOUNT (30, Konto/Entsperr-Blobs schreiben),
RATE_E2E_READ (60, Entsperr-Blobs lesen), RATE_E2E_LOOKUP (120, Schlüssel anderer), RATE_E2E_GRANTS (60).
"""
import json
import re
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e, e2e_keys, intel, members, models, security
from .auth import User, require_user
from .db import get_session

router = APIRouter(prefix="/api/v2/crypto")
DB = Annotated[Session, Depends(get_session)]
CurrentUser = Annotated[User, Depends(require_user)]

B64 = r"^[A-Za-z0-9_-]*$"
UNLOCK_BLOB_LEN = cv.NONCE_LEN + 64 + 16          # nonce ‖ AEAD(UWK, AKB 64 Byte)
GRANT_HPKE_LEN = cv.HPKE_ENC_LEN + cv.KEY_LEN + 16  # enc ‖ AEAD(LK 32 Byte)
MAX_UNLOCKS = 20
MAX_GRANTS = 100
CRED_ID = r"^[A-Za-z0-9_-]{1,255}$"


def _access(tenant: str, request: Request, user: CurrentUser, db: DB):
    """Mandantenzugriff wie überall (main.tenant_access, inkl. `Odovio-Keys`); Import hier wegen Zirkelimport."""
    from .main import tenant_access
    return tenant_access(tenant, request, user, db)


def _rate(user: User, name: str, env: str, default: int) -> None:
    intel.limiter.check(f"{name}:{user.sub}", intel.env_limit(env, default))


def _bytes(value: str, length: int, what: str) -> bytes:
    try:
        raw = cv.unb64(value)
    except cv.CryptoError:
        raw = b""
    if len(raw) != length:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{what} ungültig")
    return raw


def _is_admin(access) -> bool:
    return access.vehicle_scope is None and access.role == "admin"


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


# ---------- Server-Schlüssel (Kap. 6) ----------
class ServerKeyRef(BaseModel):
    kid: str
    pk: str


class ServerKey(ServerKeyRef):
    not_after: str
    previous: ServerKeyRef


@router.get("/server-key", response_model=ServerKey)
def server_key(_: CurrentUser):
    """Öffentlicher X25519-Schlüssel des Servers für `Odovio-Keys` (heute, gültig bis `not_after`) und der von
    gestern (wird weiter angenommen)."""
    return e2e_keys.public_info()


# ---------- Kontoschlüssel (Kap. 3.1) ----------
class AccountIn(Strict):
    x25519_pk: str = Field(max_length=64, pattern=B64)
    ed25519_pk: str = Field(max_length=64, pattern=B64)


class AccountOut(BaseModel):
    sub: str
    x25519_pk: str
    ed25519_pk: str
    created_at: str


def _account_out(a: models.AccountKey) -> dict:
    return {"sub": a.sub, "x25519_pk": a.x25519_pk, "ed25519_pk": a.ed25519_pk, "created_at": a.created_at}


def _not_found(detail: str) -> HTTPException:
    security.mark_probe("unknown_id")
    return HTTPException(status.HTTP_404_NOT_FOUND, detail)


@router.get("/account", response_model=AccountOut)
def get_account(user: CurrentUser, db: DB):
    a = e2e.account_key(db, user.sub)
    if a is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Keine Kontoschlüssel hinterlegt")
    return _account_out(a)


@router.put("/account", response_model=AccountOut)
def put_account(req: AccountIn, user: CurrentUser, db: DB, response: Response):
    """Öffentliche Kontoschlüssel hinterlegen (einmalig; gleiche Schlüssel erneut → 200, andere → 409, Wechsel
    folgt später)."""
    _rate(user, "e2e-account", "RATE_E2E_ACCOUNT", 30)
    x = _bytes(req.x25519_pk, 32, "x25519_pk")
    _bytes(req.ed25519_pk, 32, "ed25519_pk")
    if x == bytes(32):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "x25519_pk ungültig")
    existing = e2e.account_key(db, user.sub)
    if existing is None:
        now = e2e.now_iso()
        try:
            with db.begin_nested():
                db.add(models.AccountKey(sub=user.sub, x25519_pk=req.x25519_pk, ed25519_pk=req.ed25519_pk,
                                         created_at=now, updated_at=now))
            db.commit()
            security.event("e2e_account", status=201, reason="account_key_set")
            response.status_code = status.HTTP_201_CREATED
            return _account_out(e2e.account_key(db, user.sub))
        except IntegrityError:          # parallel angelegt
            db.rollback()
            existing = e2e.account_key(db, user.sub)
    if (existing.x25519_pk, existing.ed25519_pk) != (req.x25519_pk, req.ed25519_pk):
        raise HTTPException(status.HTTP_409_CONFLICT, "Andere Kontoschlüssel bereits hinterlegt")
    return _account_out(existing)


# ---------- Entsperr-Blobs (Kap. 3.3) ----------
Method = Literal["recovery", "passkey", "device"]


class UnlockIn(Strict):
    method: Method
    cred_id: str = Field(default="", max_length=255)
    blob: str = Field(max_length=512, pattern=B64)


class UnlockOut(BaseModel):
    method: str
    cred_id: str
    blob: str
    created_at: str


def _check_cred(method: str, cred_id: str) -> None:
    ok = cred_id == "" if method == "recovery" else bool(re.match(CRED_ID, cred_id))
    if not ok:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "cred_id ungültig")


def _active_unlocks(db: Session, sub: str, lock: bool = False) -> list[models.AccountUnlock]:
    q = select(models.AccountUnlock).where(models.AccountUnlock.sub == sub,
                                           models.AccountUnlock.deleted_at.is_(None))
    if lock:
        q = q.with_for_update().execution_options(populate_existing=True)
    return list(db.scalars(q.order_by(models.AccountUnlock.method, models.AccountUnlock.cred_id)))


def _unlock_out(u: models.AccountUnlock) -> dict:
    return {"method": u.method, "cred_id": u.cred_id, "blob": u.blob, "created_at": u.created_at}


@router.get("/account/unlocks", response_model=list[UnlockOut])
def list_unlocks(user: CurrentUser, db: DB):
    """Eigene Entsperr-Blobs (nur für den angemeldeten Benutzer; `last_used_at` wird nicht gepflegt)."""
    _rate(user, "e2e-read", "RATE_E2E_READ", 60)
    return [_unlock_out(u) for u in _active_unlocks(db, user.sub)]


@router.put("/account/unlocks", response_model=UnlockOut)
def put_unlock(req: UnlockIn, user: CurrentUser, db: DB, response: Response):
    """Entsperr-Blob hinterlegen oder ersetzen (je method + cred_id; recovery genau einer mit cred_id "")."""
    _rate(user, "e2e-account", "RATE_E2E_ACCOUNT", 30)
    _check_cred(req.method, req.cred_id)
    _bytes(req.blob, UNLOCK_BLOB_LEN, "blob")
    if e2e.account_key(db, user.sub) is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Zuerst die Kontoschlüssel hinterlegen")
    active = _active_unlocks(db, user.sub, lock=True)
    row = db.scalar(select(models.AccountUnlock).where(
        models.AccountUnlock.sub == user.sub, models.AccountUnlock.method == req.method,
        models.AccountUnlock.cred_id == req.cred_id).with_for_update())
    now = e2e.now_iso()
    if row is None or row.deleted_at is not None:
        if len(active) >= MAX_UNLOCKS:
            raise HTTPException(status.HTTP_409_CONFLICT, "Zu viele Entsperrwege")
        response.status_code = status.HTTP_201_CREATED
    if row is None:
        row = models.AccountUnlock(id=models.new_id(), sub=user.sub, method=req.method, cred_id=req.cred_id,
                                   created_at=now)
        db.add(row)
    elif row.deleted_at is not None:
        row.created_at, row.deleted_at, row.last_used_at = now, None, None
    row.blob = req.blob
    try:
        db.commit()
    except IntegrityError:              # parallel angelegt
        db.rollback()
        raise HTTPException(status.HTTP_409_CONFLICT, "Gleichzeitige Änderung – bitte wiederholen") from None
    security.event("e2e_account", status=response.status_code or 200, reason="unlock_set", unlock=req.method)
    return _unlock_out(row)


@router.delete("/account/unlocks/{method}", status_code=status.HTTP_204_NO_CONTENT)
def delete_unlock(method: Method, user: CurrentUser, db: DB,
                  cred_id: Annotated[str, Query(max_length=255)] = ""):
    """Entsperrweg entfernen (Blob wird geleert). Den letzten verbleibenden nie (409)."""
    _rate(user, "e2e-account", "RATE_E2E_ACCOUNT", 30)
    active = _active_unlocks(db, user.sub, lock=True)
    row = next((u for u in active if u.method == method and u.cred_id == cred_id), None)
    if row is None:
        raise _not_found("Entsperrweg nicht gefunden")
    if len(active) <= 1:
        raise HTTPException(status.HTTP_409_CONFLICT, "Der letzte Entsperrweg kann nicht entfernt werden")
    row.deleted_at, row.blob = e2e.now_iso(), None
    db.commit()
    security.event("e2e_account", status=204, reason="unlock_delete", unlock=method)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


# ---------- Schlüssel anderer Personen ----------
MAX_LOOKUP_TENANTS = 20


def _related(db: Session, user: User, target: str) -> bool:
    """Teilen Aufrufer und `target` einen Mandanten (Mitglied oder Fahrzeugfreigabe)? Erst die DB (Freigaben,
    Zuteilungen), dann Rollen (Keycloak bzw. Journal, app.e2e.Directory) für höchstens 20 Mandanten."""
    own_shares = select(models.VehicleShare.tenant_id).where(models.VehicleShare.user_sub == user.sub,
                                                             models.VehicleShare.revoked_at.is_(None))
    tenants = list(db.scalars(select(models.Tenant).where(
        models.Tenant.slug.in_(sorted(user.tenants)) | models.Tenant.id.in_(own_shares)).order_by(models.Tenant.id)))
    if not tenants:
        return False
    ids = [t.id for t in tenants]
    if db.scalar(select(models.VehicleShare.id).where(
            models.VehicleShare.tenant_id.in_(ids), models.VehicleShare.user_sub == target,
            models.VehicleShare.revoked_at.is_(None)).limit(1)) is not None:
        return True
    if db.scalar(select(models.KeyGrant.id).where(
            models.KeyGrant.tenant_id.in_(ids), models.KeyGrant.recipient_sub == target,
            models.KeyGrant.revoked_at.is_(None)).limit(1)) is not None:
        return True
    return any(e2e.Directory(db, t).role(target) is not None for t in tenants[:MAX_LOOKUP_TENANTS])


@router.get("/users/{sub}/keys", response_model=AccountOut)
def user_keys(sub: str, user: CurrentUser, db: DB):
    """Öffentliche Kontoschlüssel einer anderen Person (für Zuteilungen) – nur bei gemeinsamem Mandanten."""
    _rate(user, "e2e-lookup", "RATE_E2E_LOOKUP", 120)
    if not e2e.SUB_RE.match(sub):
        raise _not_found("Schlüssel nicht gefunden")
    a = e2e.account_key(db, sub)
    if a is None or (sub != user.sub and not _related(db, user, sub)):
        raise _not_found("Schlüssel nicht gefunden")
    return _account_out(a)


# ---------- Zuteilungen (Kap. 4.1) ----------
class GrantIn(Strict):
    kid: str = Field(max_length=e2e.MAX_KID)
    recipient_sub: str = Field(max_length=255)
    hpke: str = Field(max_length=256, pattern=B64)
    sig: str = Field(max_length=128, pattern=B64)


class GrantsIn(Strict):
    grants: list[GrantIn] = Field(min_length=1, max_length=MAX_GRANTS)


class GrantOut(BaseModel):
    id: str
    kid: str
    recipient_sub: str
    granter_sub: str
    hpke: str
    sig: str
    created_at: str


class GrantsResult(BaseModel):
    created: int
    unchanged: int


class RevokeIn(Strict):
    kid: str = Field(max_length=e2e.MAX_KID)
    recipient_sub: str = Field(max_length=255)


def _grant_out(g: models.KeyGrant) -> dict:
    return {"id": g.id, "kid": g.kid, "recipient_sub": g.recipient_sub, "granter_sub": g.granter_sub,
            "hpke": g.hpke, "sig": g.sig, "created_at": g.created_at}


TenantAccess = Annotated[object, Depends(_access)]


@router.get("/tenants/{tenant}/grants", response_model=list[GrantOut])
def get_grants(access: TenantAccess, db: DB, all_: Annotated[bool, Query(alias="all")] = False):
    """Aktive Zuteilungen an den Aufrufer; `?all=1` (nur Verwalter): alle aktiven des Mandanten."""
    if all_ and not _is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")
    q = select(models.KeyGrant).where(models.KeyGrant.tenant_id == access.tenant.id,
                                      models.KeyGrant.revoked_at.is_(None))
    if not all_:
        q = q.where(models.KeyGrant.recipient_sub == access.user.sub)
    return [_grant_out(g) for g in db.scalars(q.order_by(models.KeyGrant.created_at, models.KeyGrant.id))]


def _fail(i: int, code: int, msg: str) -> HTTPException:
    return HTTPException(code, f"Zuteilung {i + 1}: {msg}")


@router.post("/tenants/{tenant}/grants", response_model=GrantsResult, status_code=status.HTTP_201_CREATED)
def post_grants(req: GrantsIn, access: TenantAccess, db: DB):
    """Stufenschlüssel zuteilen (nur Verwalter; alles oder nichts, in der gegebenen Reihenfolge geprüft):
    - kid `{tenant}/{level}/{gen}` dieses Mandanten; Signatur gültig mit dem ed25519_pk des Aufrufers über
      grant_sig_input(…, x25519_pk des Empfängers aus account_keys, Aufrufer, hpke);
    - der Aufrufer hält den Schlüssel selbst (aktive Zuteilung, auch aus diesem Stapel). Ausnahme «Bootstrap»:
      Zuteilung an sich selbst, wenn es für die Stufe noch keine Zuteilung gibt, bzw. eine neue, höhere Generation,
      wenn er die bisher aktuelle hält (Rotation). Sonst keine neue Zuteilung an sich selbst;
    - der Empfänger ist berechtigt: read → Mitglied; priv → Mitglied ab Bearbeiten; veh.{v} → Mitglied oder
      aktive Freigabe von v; shr.{v}.{s} → s selbst mit aktiver Freigabe von v oder Mitglied ab Bearbeiten;
    - bestehende aktive Zuteilung: gleich → unverändert, sonst 409.
    Entzug dreht keine Schlüssel (Rotation macht später der Client)."""
    if not _is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")
    user, tenant = access.user, access.tenant
    _rate(user, "e2e-grants", "RATE_E2E_GRANTS", 60)
    me = e2e.account_key(db, user.sub)
    if me is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Zuerst die Kontoschlüssel hinterlegen")
    crypto = e2e.locked_crypto(db, tenant.id)
    levels = dict(json.loads(crypto.gens))
    held = e2e.held_kids(db, tenant.id, user.sub)
    directory = e2e.Directory(db, tenant, own=(user.sub, access.role))
    now, created, unchanged, seen = e2e.now_iso(), 0, 0, set()
    for i, g in enumerate(req.grants):
        try:
            k = e2e.parse_kid(g.kid, tenant.slug)
        except e2e.KidError as e:
            raise _fail(i, status.HTTP_400_BAD_REQUEST, str(e)) from None
        if not e2e.SUB_RE.match(g.recipient_sub):
            raise _fail(i, status.HTTP_400_BAD_REQUEST, "Empfänger ungültig")
        if (g.kid, g.recipient_sub) in seen:
            raise _fail(i, status.HTTP_400_BAD_REQUEST, "doppelt im Stapel")
        seen.add((g.kid, g.recipient_sub))
        hpke = _bytes(g.hpke, GRANT_HPKE_LEN, f"Zuteilung {i + 1}: hpke")
        sig = _bytes(g.sig, 64, f"Zuteilung {i + 1}: sig")
        rcpt = me if g.recipient_sub == user.sub else e2e.account_key(db, g.recipient_sub)
        if rcpt is None:
            raise _fail(i, status.HTTP_409_CONFLICT, "Empfänger hat keine Kontoschlüssel")
        try:
            cv.verify(cv.unb64(me.ed25519_pk), cv.grant_sig_input(tenant.slug, g.kid, g.recipient_sub,
                                                                  cv.unb64(rcpt.x25519_pk), user.sub, hpke), sig)
        except cv.CryptoError:
            security.event("e2e_grant_rejected", status=400, reason="signature")
            raise _fail(i, status.HTTP_400_BAD_REQUEST, "Signatur ungültig") from None
        existing = db.scalar(select(models.KeyGrant).where(
            models.KeyGrant.tenant_id == tenant.id, models.KeyGrant.kid == g.kid,
            models.KeyGrant.recipient_sub == g.recipient_sub, models.KeyGrant.revoked_at.is_(None)))
        if existing is not None:         # Wiederholung: gleich → unverändert, sonst Konflikt
            if (existing.hpke, existing.sig, existing.granter_sub) != (g.hpke, g.sig, user.sub):
                raise _fail(i, status.HTTP_409_CONFLICT, "Zuteilung besteht bereits")
            unchanged += 1
            continue
        cur = levels.get(k.level)
        if cur is None or k.gen > cur:       # Bootstrap: erste Stufe bzw. neue Generation
            if g.recipient_sub != user.sub or (cur is not None and f"{tenant.slug}/{k.level}/{cur}" not in held):
                raise _fail(i, status.HTTP_403_FORBIDDEN, "Schlüssel dieser Stufe zuerst sich selbst zuteilen")
            levels[k.level] = k.gen
        elif g.kid not in held:         # hält er ihn, besteht auch die Zuteilung an sich selbst schon (oben)
            raise _fail(i, status.HTTP_403_FORBIDDEN, "Schlüssel nicht im eigenen Besitz")
        if not e2e.entitled(db, tenant.id, directory, k, g.recipient_sub):
            raise _fail(i, status.HTTP_403_FORBIDDEN, "Empfänger für diese Stufe nicht berechtigt")
        db.add(models.KeyGrant(id=models.new_id(), tenant_id=tenant.id, kid=g.kid, recipient_sub=g.recipient_sub,
                               hpke=g.hpke, granter_sub=user.sub, sig=g.sig, created_at=now))
        created += 1
        if g.recipient_sub == user.sub:
            held.add(g.kid)
    crypto.gens = json.dumps(levels, sort_keys=True, separators=(",", ":"))
    crypto.updated_at = now
    try:
        db.commit()
    except IntegrityError:
        db.rollback()
        raise HTTPException(status.HTTP_409_CONFLICT, "Gleichzeitige Änderung – bitte wiederholen") from None
    security.event("admin_action", status=201, reason="grant_create", created=created, unchanged=unchanged)
    return {"created": created, "unchanged": unchanged}


@router.post("/tenants/{tenant}/grants/revoke", status_code=status.HTTP_204_NO_CONTENT)
def revoke_grant(req: RevokeIn, access: TenantAccess, db: DB):
    """Zuteilung entziehen (nur Verwalter). Dreht keine Schlüssel – neue Generation erzeugt später der Client."""
    if not _is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")
    _rate(access.user, "e2e-grants", "RATE_E2E_GRANTS", 60)
    e2e.locked_crypto(db, access.tenant.id)
    g = db.scalar(select(models.KeyGrant).where(
        models.KeyGrant.tenant_id == access.tenant.id, models.KeyGrant.kid == req.kid,
        models.KeyGrant.recipient_sub == req.recipient_sub, models.KeyGrant.revoked_at.is_(None)))
    if g is None:
        raise _not_found("Zuteilung nicht gefunden")
    g.revoked_at = e2e.now_iso()
    db.commit()
    security.event("admin_action", status=204, reason="grant_revoke", target=g.id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


# ---------- Stand des Mandanten und offene Zuteilungen (Phase 3, Web) ----------
class TenantStatus(BaseModel):
    mode: Literal["plain", "migrating", "encrypted"]
    gens: dict[str, int]


@router.get("/tenants/{tenant}/status", response_model=TenantStatus)
def tenant_status(access: TenantAccess, db: DB):
    """Modus und aktuelle Generation je Stufe (Clients: welche Schlüssel braucht ein neuer Eintrag?).
    Fahrzeug-Scope: nur `veh.{v}` der freigegebenen Fahrzeuge und die eigene `shr.{v}.{sub}`."""
    gens = e2e.gens(db, access.tenant.id)
    scope = access.vehicle_scope
    if scope is not None:
        own = {f"veh.{v}" for v in scope} | {f"shr.{v}.{access.user.sub}" for v in scope}
        gens = {level: gen for level, gen in gens.items() if level in own}
    return {"mode": e2e.mode(db, access.tenant.id), "gens": gens}


class PendingRecipient(BaseModel):
    sub: str
    name: str | None
    x25519_pk: str
    kids: list[str]


class PersonRef(BaseModel):
    sub: str
    name: str | None


class PendingGrants(BaseModel):
    mode: Literal["plain", "migrating", "encrypted"]
    recipients: list[PendingRecipient]
    without_keys: list[PersonRef]
    new_levels: list[str]


MAX_PENDING = 500


@router.get("/tenants/{tenant}/pending-grants", response_model=PendingGrants)
def pending_grants(access: TenantAccess, db: DB):
    """Offene Zuteilungen (nur Verwalter): wer ist für eine aktuelle Stufe berechtigt (Regeln wie `post_grants`),
    hat sie aber noch nicht? Je Empfänger mit Kontoschlüsseln die kids, die der Aufrufer selbst hält (er kann sie
    einpacken); Personen ohne Kontoschlüssel unter `without_keys` («noch nicht eingerichtet»). `new_levels`:
    Stufen `shr.{v}.{sub}` aktiver Freigaben verschlüsselter Fahrzeuge, die es noch nicht gibt – der Verwalter legt
    sie an (Bootstrap: Zuteilung an sich selbst) und teilt sie danach zu. Der Client des Verwalters ruft das nach
    dem Entsperren auf und erledigt die Zuteilungen sichtbar automatisch."""
    if not _is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")
    _rate(access.user, "e2e-grants", "RATE_E2E_GRANTS", 60)
    tenant, me = access.tenant, access.user.sub
    mode = e2e.mode(db, tenant.id)
    out: dict = {"mode": mode, "recipients": [], "without_keys": [], "new_levels": []}
    gens = e2e.gens(db, tenant.id)
    if mode == e2e.PLAIN or not gens:
        return out
    held = e2e.held_kids(db, tenant.id, me)
    granted = set(db.execute(select(models.KeyGrant.kid, models.KeyGrant.recipient_sub).where(
        models.KeyGrant.tenant_id == tenant.id, models.KeyGrant.revoked_at.is_(None))).all())
    directory = e2e.Directory(db, tenant, own=(me, access.role))
    share_rows = db.execute(select(models.VehicleShare.vehicle_id, models.VehicleShare.user_sub,
                                   models.VehicleShare.user_name)
                            .join(models.Vehicle, models.Vehicle.id == models.VehicleShare.vehicle_id)
                            .where(models.VehicleShare.tenant_id == tenant.id,
                                   models.VehicleShare.revoked_at.is_(None), models.Vehicle.deleted.is_(False),
                                   models.Vehicle.tenant_id == tenant.id)).all()
    names = {sub: name for sub, (name, _) in members.last_activity(db, tenant.id).items()}
    candidates: dict[str, set[str]] = {}
    for sub in directory.roles():
        candidates.setdefault(sub, set()).update(gens)
    new_levels: set[str] = set()
    for vid, sub, name in share_rows:
        if name and not names.get(sub):
            names[sub] = name
        candidates.setdefault(sub, set()).update(lv for lv in (f"veh.{vid}", f"shr.{vid}.{sub}") if lv in gens)
        if f"veh.{vid}" in gens and f"shr.{vid}.{sub}" not in gens:
            new_levels.add(f"shr.{vid}.{sub}")
    for sub in sorted(candidates):
        if sub == me or not e2e.SUB_RE.match(sub) or len(out["recipients"]) >= MAX_PENDING:
            continue
        kids = []
        for level in sorted(candidates[sub]):
            kid = f"{tenant.slug}/{level}/{gens[level]}"
            if kid not in held or (kid, sub) in granted:
                continue
            if e2e.entitled(db, tenant.id, directory, e2e.parse_kid(kid, tenant.slug), sub):
                kids.append(kid)
        if not kids and not any(lv.endswith(f".{sub}") for lv in new_levels):
            continue
        a = e2e.account_key(db, sub)
        if a is None:
            out["without_keys"].append({"sub": sub, "name": names.get(sub)})
        elif kids:
            out["recipients"].append({"sub": sub, "name": names.get(sub), "x25519_pk": a.x25519_pk, "kids": kids})
    out["new_levels"] = sorted(new_levels)
    return out

