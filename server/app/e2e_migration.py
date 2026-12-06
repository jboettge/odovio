"""Umstellung eines Klartext-Fahrzeugbuchs auf Verschlüsselung Variante B (docs/KONZEPT-E2E.md Kap. 0.8).

Ablauf (Verwalter-Client, /api/v2/e2e/tenants/{t}/migration…):
  1. POST start   – Verwalter (nicht im Fahrzeug-Scope) mit Kontoschlüsseln, der die aktuellen Schlüssel aller nötigen
                    Stufen hält (read, priv, veh.{v} je Fahrzeug, shr.{v}.{s} je aktiver Freigabe). Signierter Anker
                    auf den Klartext-Stand, Journal «tenant_crypto», Modus migrating: ab jetzt ist das Fahrzeugbuch
                    schreibgeschützt (Sync/Upload 423, Auswertungen 423) – nur diese Endpunkte schreiben.
  2. GET export   – noch nicht umgestellte Einträge im Klartext (unmaskiert), seitenweise (`cursor`, wie /changes),
                    je Eintrag `expect` (erwartete Metadaten/Stufen des Umschlags); Belegdateien über den bisherigen
                    GET …/attachments/{id}/blob.
  3. POST batch   – Umschläge auf der AKTUELLEN Version (keine neue Version): geprüft wie im Sync
                    (app.vault_check), Metadaten = Klartext, Stufen nach Privatsphäre; Inhalt → NULL, Revision
                    «encrypt» (data = Umschlag ohne wraps). Idempotent (gleicher Umschlag → unverändert).
  4. POST attachments/{id}/blob – Chiffrat der Belegdatei ersetzt die Klartextdatei (nach dem Batch des Belegs).
  5. POST finish  – alles umgestellt (Einträge und vorhandene Dateien) → Journal, Anker, Modus encrypted; sonst 409
                    mit Zählern.  POST abort – nur solange nichts umgestellt ist → zurück auf plain.

Grenzen (s. Konzept 0.8): Die Revisionen des Klartext-Zeitraums bleiben unverändert im Journal (unveränderlich per
Trigger, Teil der Hash-Kette) – die Umstellung verschlüsselt nur den aktuellen Stand. Ersetzte Belegdateien:
Dateisystem = neue Datei + rename (alte Blöcke nicht überschrieben), S3 mit Versionierung = alte Version bleibt.
"""
import hashlib
import json
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Query, Request, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import func, select
from sqlalchemy.orm import Session

from . import e2e, e2e_api, e2e_sync, models, privacy, security, shares, vault_check
from .attachments import StorageError, note_replaced, storage
from .audit import append_revision, canonical
from .db import get_session
from .integrity import maybe_anchor
from .sync import CHANGE_KEYS, CHANGES_LIMIT, CHANGES_MAX, ENTITIES, changes_since, snapshot
from .timeutil import local_month

router = APIRouter(prefix="/api/v2/e2e")
DB = Annotated[Session, Depends(get_session)]
ENTITY, MAX_BATCH = "tenant_crypto", 200
UUID_RE = vault_check.UUID_RE
Entity = Literal["vehicle", "odometer", "fuel", "maintenance", "maintenance_item", "maintenance_material",
                 "material_article", "trip", "place", "customer", "purpose_rule", "tax_param", "trip_period",
                 "attachment"]


class BlobIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    sha256: str = Field(pattern=r"^[0-9a-f]{64}$")
    size: int = Field(ge=1, le=2_000_000_000)


class BatchItem(BaseModel):
    model_config = ConfigDict(extra="forbid")
    entity: Entity
    id: str = Field(max_length=36)
    env: dict
    blob: BlobIn | None = None


class BatchIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    items: list[BatchItem] = Field(min_length=1, max_length=MAX_BATCH)


class Converted(ValueError):
    """Eintrag ist bereits mit einem anderen Umschlag umgestellt (→ 409)."""


# ---------- Hilfen ----------
def _admin(access) -> None:
    if not e2e_api._is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")


def _lock(db: Session, access, expected: str) -> models.Tenant:
    """Mandantenzeile sperren (wie Sync – Moduswechsel und Schreiben serialisiert), Modus frisch prüfen."""
    tenant = db.scalar(select(models.Tenant).where(models.Tenant.id == access.tenant.id)
                       .with_for_update().execution_options(populate_existing=True))
    mode = e2e.mode(db, tenant.id, fresh=True)
    if mode != expected:
        raise HTTPException(status.HTTP_409_CONFLICT, MODE_CONFLICT.get(mode, "Modus unbekannt"))
    return tenant


MODE_CONFLICT = {e2e.PLAIN: "Fahrzeugbuch ist nicht in Umstellung", e2e.MIGRATING: "Umstellung läuft bereits",
                 e2e.ENCRYPTED: "Fahrzeugbuch ist bereits verschlüsselt"}


def _journal(db: Session, tenant: models.Tenant, user, action: str, data: dict) -> models.Revision:
    version = db.scalar(select(func.count()).select_from(models.Revision).where(
        models.Revision.tenant_id == tenant.id, models.Revision.entity == ENTITY)) or 0
    return append_revision(db, tenant, entity=ENTITY, entity_id="mode", version=version + 1, action=action,
                           data=data, user=user)


def _set_mode(db: Session, tenant_id: int, mode: str) -> None:
    crypto = e2e.locked_crypto(db, tenant_id)
    crypto.mode, crypto.updated_at = mode, e2e.now_iso()


def _counts(db: Session, tenant_id: int, converted: bool) -> dict[str, int]:
    out = {}
    for entity, (model, _, _) in ENTITIES.items():
        cond = model.env.is_not(None) if converted else model.env.is_(None)
        n = db.scalar(select(func.count()).select_from(model).where(model.tenant_id == tenant_id, cond))
        if n:
            out[entity] = n
    return out


def required_levels(db: Session, tenant_id: int) -> list[str]:
    """Stufen, deren aktuellen Schlüssel der Verwalter für die Umstellung halten muss."""
    levels = ["read", "priv"]
    levels += [f"veh.{v}" for v in db.scalars(select(models.Vehicle.id).where(models.Vehicle.tenant_id == tenant_id)
                                              .order_by(models.Vehicle.id))]
    levels += [f"shr.{v}.{s}" for v, s in db.execute(
        select(models.VehicleShare.vehicle_id, models.VehicleShare.user_sub).where(
            models.VehicleShare.tenant_id == tenant_id, models.VehicleShare.revoked_at.is_(None))
        .order_by(models.VehicleShare.vehicle_id, models.VehicleShare.user_sub))]
    return list(dict.fromkeys(levels))


def _parent_vehicle(db: Session, tenant_id: int, model, pid: str | None) -> str | None:
    p = db.get(model, pid) if pid else None
    return p.vehicle_id if p is not None and p.tenant_id == tenant_id else None


def expect(db: Session, tenant_id: int, entity: str, row) -> dict:
    """Erwartete Metadaten und Stufen des Umschlags eines Klartext-Eintrags (für Export und Batch-Prüfung)."""
    vehicle = None
    if entity == "vehicle":
        vehicle = row.id
    elif entity in ("maintenance_item", "maintenance_material"):
        vehicle = _parent_vehicle(db, tenant_id, models.Maintenance, row.maintenance_id)
    elif entity == "attachment":
        linked = {v for v in shares.linked_vehicles(db, tenant_id, entity, row) if v is not None}
        vehicle = linked.pop() if len(linked) == 1 else None
    elif entity in e2e_sync.META and "vehicle_id" in e2e_sync.META[entity]:
        vehicle = row.vehicle_id
    period = local_month(row.start_at) if entity == "trip" else row.month if entity == "trip_period" else None
    detail = None
    if "detail" in vault_check.TYPES[entity][0]:
        detail = "priv" if privacy.is_private(entity, snapshot(row, ENTITIES[entity][1])) else "read"
    shr = None
    if entity == "trip" and row.driver_sub and shares.active_share(db, tenant_id, row.vehicle_id, row.driver_sub):
        shr = f"shr.{row.vehicle_id}.{row.driver_sub}"
    return {"vehicle": vehicle, "period": period, "detail": detail, "shr": shr,
            "veh": entity == "material_article" and vehicle is not None}


def _check_policy(env: dict, exp: dict) -> None:
    if env.get("vehicle") != exp["vehicle"]:
        raise ValueError("vehicle passt nicht zum Klartext-Eintrag")
    if env.get("period") != exp["period"]:
        raise ValueError("period passt nicht zum Klartext-Eintrag")
    if exp["detail"] is None:
        return
    levels = {w["kid"].split("/")[1] for w in env["parts"]["detail"]["wraps"]}
    if exp["detail"] not in levels:
        raise ValueError(f"detail: Stufe {exp['detail']} erwartet (Privatsphäre des Eintrags)")
    if exp["shr"] is not None and exp["shr"] not in levels:
        raise ValueError("detail: Wrap für den Fahrer mit Fahrzeugfreigabe (shr) fehlt")
    if exp["veh"] and not any(level.startswith("veh.") for level in levels):
        raise ValueError("detail: Fahrzeugschlüssel fehlt (Artikel mit Fahrzeugbezug)")


# ---------- Endpunkte ----------
@router.get("/tenants/{tenant}/migration")
def migration_status(access: e2e_api.TenantAccess, db: DB):
    """Stand der Umstellung (Mitglieder, nicht im Fahrzeug-Scope): Modus, offene und umgestellte Einträge je Typ."""
    if access.vehicle_scope is not None:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Im geteilten Fahrzeug nicht verfügbar")
    return {"mode": e2e.mode(db, access.tenant.id), "pending": _counts(db, access.tenant.id, False),
            "converted": _counts(db, access.tenant.id, True)}


@router.post("/tenants/{tenant}/migration/start")
def migration_start(access: e2e_api.TenantAccess, db: DB):
    _admin(access)
    user = access.user
    if e2e.account_key(db, user.sub) is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Zuerst die Kontoschlüssel hinterlegen")
    tenant = _lock(db, access, e2e.PLAIN)
    gens, held = e2e.gens(db, tenant.id), e2e.held_kids(db, tenant.id, user.sub)
    missing = [lv for lv in required_levels(db, tenant.id)
               if lv not in gens or f"{tenant.slug}/{lv}/{gens[lv]}" not in held]
    if missing:
        raise HTTPException(status.HTTP_409_CONFLICT, {
            "message": "Zuerst die Schlüssel dieser Stufen erzeugen und sich selbst zuteilen", "missing": missing})
    maybe_anchor(db, tenant, force=True)
    head = {"seq": tenant.seq, "hash": tenant.head_hash}
    _journal(db, tenant, user, "start", {"mode": e2e.MIGRATING, "plain_head": head})
    _set_mode(db, tenant.id, e2e.MIGRATING)
    db.commit()
    security.event("admin_action", status=200, reason="e2e_migration_start", seq=head["seq"])
    return {"mode": e2e.MIGRATING, "plain_head": head, "pending": _counts(db, tenant.id, False)}


@router.get("/tenants/{tenant}/migration/export")
def migration_export(access: e2e_api.TenantAccess, db: DB, cursor: Annotated[int, Query(ge=0)] = 0,
                     limit: Annotated[int, Query(ge=1, le=CHANGES_MAX)] = CHANGES_LIMIT):
    """Noch nicht umgestellte Einträge im Klartext (Format wie /changes, unmaskiert), weiter mit cursor, solange
    has_more. Je Eintrag `expect`, bei Belegen `blob_present` (Datei gespeichert → im Batch `blob` angeben)."""
    _admin(access)
    tenant = db.get(models.Tenant, access.tenant.id, populate_existing=True)
    if e2e.mode(db, tenant.id) != e2e.MIGRATING:
        raise HTTPException(status.HTTP_409_CONFLICT, "Fahrzeugbuch ist nicht in Umstellung")
    out = changes_since(db, tenant, cursor, limit, pending=True)
    present = None
    for entity, (model, _, _) in ENTITIES.items():
        for item in out[CHANGE_KEYS[entity]]:
            row = db.get(model, item["id"])
            item["expect"] = expect(db, tenant.id, entity, row)
            if entity == "attachment":
                if present is None:
                    try:
                        present = set(storage().fingerprints(tenant.id))
                    except StorageError:
                        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE,
                                            "Belegspeicher nicht erreichbar") from None
                item["blob_present"] = row.id in present
    return out


def _convert(db: Session, access, tenant: models.Tenant, item: BatchItem) -> str:
    model = ENTITIES[item.entity][0]
    row = db.get(model, item.id)
    if row is None or row.tenant_id != tenant.id:
        raise ValueError("Eintrag nicht gefunden")
    env = item.env
    if row.env is not None:
        if isinstance(env, dict) and isinstance(env.get("parts"), dict) \
                and e2e_sync.strip(json.loads(row.env)) == e2e_sync.strip(env):
            return "unchanged"
        raise Converted("bereits mit anderem Umschlag umgestellt")
    try:
        vault_check.validate_envelope(db, access, env, item.entity)
    except vault_check.EnvelopeError as e:
        raise ValueError(str(e)) from None
    if env["id"] != row.id or env["version"] != row.version or env["deleted"] != row.deleted:
        raise ValueError("id/version/deleted müssen dem aktuellen Stand entsprechen")
    exp = expect(db, tenant.id, item.entity, row)
    _check_policy(env, exp)
    if item.entity == "attachment":
        try:
            has_blob = storage().exists(tenant.id, row.id)
        except StorageError:
            raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "Belegspeicher nicht erreichbar") from None
        if has_blob and item.blob is None:
            raise ValueError("blob (SHA-256/Grösse der verschlüsselten Datei) fehlt – Datei ist gespeichert")
        row.sha256, row.size = (item.blob.sha256, item.blob.size) if item.blob else (None, None)
        row.vehicle_id = exp["vehicle"]
    elif item.blob is not None:
        raise ValueError("blob nur bei Belegen")
    if item.entity == "trip":
        row.period = exp["period"]
    e2e_sync.clear_content(row, item.entity, new=False)
    row.env = canonical(env)
    rev = e2e_sync.store_revision(db, tenant, access.user, item.entity, row.id, env, "encrypt")
    row.last_seq = rev.seq
    db.flush()
    return "converted"


@router.post("/tenants/{tenant}/migration/batch")
def migration_batch(req: BatchIn, access: e2e_api.TenantAccess, db: DB):
    """Umschläge zum aktuellen Stand speichern (alles oder nichts; Fehler → 422 «Eintrag i: …»)."""
    _admin(access)
    tenant = _lock(db, access, e2e.MIGRATING)
    result = {"converted": 0, "unchanged": 0}
    seen = set()
    for i, item in enumerate(req.items):
        if (item.entity, item.id) in seen:
            raise HTTPException(status.HTTP_422_UNPROCESSABLE_CONTENT, f"Eintrag {i + 1}: doppelt im Stapel")
        seen.add((item.entity, item.id))
        try:
            result[_convert(db, access, tenant, item)] += 1
        except ValueError as e:
            db.rollback()
            code = status.HTTP_409_CONFLICT if isinstance(e, Converted) else status.HTTP_422_UNPROCESSABLE_CONTENT
            raise HTTPException(code, f"Eintrag {i + 1}: {e}") from None
    db.commit()
    return result


async def _raw_body(request: Request) -> bytes:
    return await request.body()


@router.post("/tenants/{tenant}/migration/attachments/{aid}/blob")
def migration_blob(aid: str, access: e2e_api.TenantAccess, db: DB, body: Annotated[bytes, Depends(_raw_body)]):
    """Chiffrat einer Belegdatei ersetzt die Klartextdatei (Beleg vorher per Batch umgestellt, blob angegeben).
    Idempotent. Pfad endet auf /blob → Upload-Grenze statt allgemeiner Body-Grenze (main.RequestGuard)."""
    _admin(access)
    tenant = _lock(db, access, e2e.MIGRATING)
    att = db.get(models.Attachment, aid) if UUID_RE.match(aid or "") else None
    if att is None or att.tenant_id != tenant.id:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Beleg nicht gefunden")
    if att.env is None or att.sha256 is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Beleg zuerst per Batch umstellen (mit blob)")
    if len(body) != att.size or hashlib.sha256(body).hexdigest() != att.sha256:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_CONTENT, "Grösse/Prüfsumme stimmt nicht mit blob überein")
    try:
        st = storage()
        if st.exists(tenant.id, att.id) and st.sha256(tenant.id, att.id) == att.sha256:
            return {"stored": True, "existing": True}
        st.replace(tenant.id, att.id, body, e2e_sync.CIPHER_MIME, att.sha256)
    except StorageError:
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "Belegspeicher nicht erreichbar") from None
    note_replaced(db, tenant.id, att.id, att.sha256)
    db.commit()
    return {"stored": True, "existing": False}


def _blob_problems(db: Session, tenant_id: int) -> int:
    """Gespeicherte Belegdateien, die (noch) nicht das Chiffrat aus den Metadaten sind."""
    st = storage()
    present = st.fingerprints(tenant_id)
    bad = 0
    for att in db.scalars(select(models.Attachment).where(models.Attachment.tenant_id == tenant_id)):
        fp = present.get(att.id)
        if fp is not None and (att.sha256 is None or st.sha256(tenant_id, att.id, fp) != att.sha256):
            bad += 1
    return bad


@router.post("/tenants/{tenant}/migration/finish")
def migration_finish(access: e2e_api.TenantAccess, db: DB):
    _admin(access)
    tenant = _lock(db, access, e2e.MIGRATING)
    pending = _counts(db, tenant.id, False)
    try:
        blobs = _blob_problems(db, tenant.id)
    except (StorageError, OSError):
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "Belegspeicher nicht erreichbar") from None
    if pending or blobs:
        raise HTTPException(status.HTTP_409_CONFLICT, {
            "message": "Umstellung unvollständig", "pending": pending, "blobs_pending": blobs})
    converted = _counts(db, tenant.id, True)
    _journal(db, tenant, access.user, "finish", {"mode": e2e.ENCRYPTED, "gens": e2e.gens(db, tenant.id),
                                                 "converted": converted})
    maybe_anchor(db, tenant, force=True)       # schliesst den Klartext-Zeitraum mit einem signierten Anker ab
    _set_mode(db, tenant.id, e2e.ENCRYPTED)
    db.commit()
    security.event("admin_action", status=200, reason="e2e_migration_finish", seq=tenant.seq)
    return {"mode": e2e.ENCRYPTED, "converted": converted, "seq": tenant.seq}


@router.post("/tenants/{tenant}/migration/abort")
def migration_abort(access: e2e_api.TenantAccess, db: DB):
    _admin(access)
    tenant = _lock(db, access, e2e.MIGRATING)
    if converted := _counts(db, tenant.id, True):
        raise HTTPException(status.HTTP_409_CONFLICT, {
            "message": "Abbruch nicht möglich: bereits umgestellte Einträge – Umstellung abschliessen",
            "converted": converted})
    _journal(db, tenant, access.user, "abort", {"mode": e2e.PLAIN})
    _set_mode(db, tenant.id, e2e.PLAIN)
    db.commit()
    security.event("admin_action", status=200, reason="e2e_migration_abort")
    return {"mode": e2e.PLAIN}
