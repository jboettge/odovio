"""Verschlüsselung Variante B, Phase 2b-1: Speichern und Abgleich verschlüsselter Mandanten
(tenant_crypto.mode «encrypted»; docs/KONZEPT-E2E.md Kap. 0.9, docs/KRYPTO-SPEC.md Kap. 5, docs/KRYPTO-FELDER.md).

Datenhaltung je Eintrag: Metadaten-Spalten im Klartext (`META`, dazu id, tenant_id, version, deleted, last_seq,
created_by/updated_by), vollständiger Umschlag in `env` (kanonisches JSON inkl. wraps), alle übrigen Spalten NULL.
Revision: `data` = kanonischer Umschlag OHNE wraps – genau das geht wie bisher in die Hash-Kette ein (Format von
app.audit unverändert); die wraps stehen veränderlich in `revision_wraps` (Umpacken bricht die Kette nicht).

Push (`apply_ops`, Ops mit `env` statt `data`): Prüfung des Umschlags (app.vault_check: Aufbau, Autor = Aufrufer,
Signatur, Stufen, aktuelle Generation, Zuteilung), id/deleted passend zur Op, Version = aktuelle + 1 (der Server
kann signierte Versionen nicht umnummerieren: veraltete Version → abgelehnt mit aktueller Version, der Client löst
den Konflikt mit seinen Schlüsseln; `base_version` ≠ aktuell bei passender Version → «conflict» wie bisher),
Verweise auf Eltern (Fahrzeug aus dem signierten `vehicle`, maintenance_id/fuel_id aus `meta`, passend zum
Fahrzeug), Fahrzeug-Scope, Monatssperre über die Metadaten (Fahrt: `period`; Abschluss: trip_periods.month).
Pull (`entity_out`): Umschläge mit Metadaten, nie Klartext; Scope-Filter wie bisher über die Metadaten-Spalten.
Maskierung entfällt (Schlüsselstufen); Monats-Korrekturen zählt und begründet der Client im Umschlag.
"""
import functools
import json
import logging

from fastapi import HTTPException, status
from sqlalchemy import null, or_, select
from sqlalchemy.exc import DataError, IntegrityError
from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e, models, schemas, security, shares, vault_check
from .attachments import storage
from .audit import append_revision, canonical
from .db import db_error_code
from .sync import ENTITIES, MIN_REASON, NOT_SHARED, WEB_ONLY, Scope, stamp_author
from .timeutil import current_month

log = logging.getLogger("fahrzeugbuch.e2e")

# Klartext-Metadaten je Typ (Spalten ausser den Grundspalten von models.Synced)
META: dict[str, tuple[str, ...]] = {
    "vehicle": (), "odometer": ("vehicle_id",), "fuel": ("vehicle_id",), "maintenance": ("vehicle_id",),
    "maintenance_item": ("maintenance_id",), "maintenance_material": ("maintenance_id",),
    "material_article": ("vehicle_id",), "attachment": ("vehicle_id", "fuel_id", "maintenance_id", "sha256", "size"),
    "customer": (), "place": (), "trip": ("vehicle_id", "period"), "purpose_rule": (), "tax_param": (),
    "trip_period": ("vehicle_id", "month"),
}
BASE_COLUMNS = frozenset({"id", "tenant_id", "version", "deleted", "last_seq", "created_by", "updated_by", "env"})
# Op-Feld `meta` je Typ (unsigniert, gegen das signierte `vehicle` geprüft); blob_* = SHA-256/Grösse des Chiffrats
OP_META = {"maintenance_item": {"maintenance_id"}, "maintenance_material": {"maintenance_id"},
           "attachment": {"fuel_id", "maintenance_id", "blob_sha256", "blob_size"}}
CIPHER_MIME = "application/octet-stream"
BLOB_OVERHEAD = cv.NONCE_LEN + 16            # Chiffrat einer Belegdatei: Nonce ‖ ct ‖ Tag

NOT_YET = "Noch nicht verfügbar für verschlüsselte Fahrzeugbücher"
MIGRATING_LOCKED = "Fahrzeugbuch wird gerade verschlüsselt – bis zum Abschluss schreibgeschützt"
PLAINTEXT_REJECTED = ("Fahrzeugbuch ist verschlüsselt: Einträge nur als signierter Umschlag (env) senden – "
                      "Klartext (data) wird nicht angenommen")
ENVELOPE_REJECTED = "Fahrzeugbuch ist nicht verschlüsselt: Einträge im Klartext (data) senden, nicht als Umschlag"


# ---------- Modus ----------
def require_plain(mode: str) -> None:
    """Endpunkte, die Inhalte lesen oder schreiben (Berichte, PDF, Statistik, Aktivität, Verlauf, Web-Ansichten,
    KI, Monatsabschluss): verschlüsselt → 501 (Phase 2b-2), während der Umstellung → 423."""
    if mode == e2e.MIGRATING:
        raise HTTPException(status.HTTP_423_LOCKED, MIGRATING_LOCKED)
    if mode == e2e.ENCRYPTED:
        raise HTTPException(status.HTTP_501_NOT_IMPLEMENTED, NOT_YET)


def require_not_migrating(mode: str) -> None:
    if mode == e2e.MIGRATING:
        raise HTTPException(status.HTTP_423_LOCKED, MIGRATING_LOCKED)


def check_ops_mode(mode: str, ops: list[schemas.SyncOp]) -> None:
    """Ganze Anfrage ablehnen, wenn die Ops nicht zum Modus passen (nie halb Klartext, halb Umschlag)."""
    require_not_migrating(mode)
    if mode == e2e.ENCRYPTED:
        if any(o.env is None or o.data for o in ops):
            security.event("e2e_plaintext_rejected", status=409, reason="plaintext_op")
            raise HTTPException(status.HTTP_409_CONFLICT, PLAINTEXT_REJECTED)
    elif any(o.env is not None or o.meta is not None for o in ops):
        raise HTTPException(status.HTTP_409_CONFLICT, ENVELOPE_REJECTED)


# ---------- Umschläge ----------
def is_envelope(data) -> bool:
    return isinstance(data, dict) and data.get("v") == 1 and isinstance(data.get("parts"), dict)


def strip(env: dict) -> dict:
    """Umschlag ohne wraps (revisions.data, Hash-Kette)."""
    return {**env, "parts": {n: {k: v for k, v in p.items() if k != "wraps"} for n, p in env["parts"].items()}}


def wraps_of(env: dict) -> dict:
    return {n: p.get("wraps", []) for n, p in env["parts"].items()}


@functools.cache
def content_columns(entity: str) -> tuple[str, ...]:
    """Inhaltsspalten (bei verschlüsselten Einträgen NULL)."""
    model = ENTITIES[entity][0]
    return tuple(c.key for c in model.__table__.columns if c.key not in BASE_COLUMNS and c.key not in META[entity])


def clear_content(obj, entity: str, new: bool) -> None:
    """Inhalt leeren. Neue Objekte: null() statt None, sonst setzte SQLAlchemy die Spalten-Defaults ein."""
    for c in content_columns(entity):
        if new:
            setattr(obj, c, null())
        elif getattr(obj, c) is not None:
            setattr(obj, c, None)


def store_revision(db: Session, tenant: models.Tenant, user, entity: str, entity_id: str, env: dict, action: str,
                   **kw) -> models.Revision:
    """Revision eines Umschlags: data = ohne wraps (gehasht), wraps in revision_wraps. Aufrufer hält die
    Mandantensperre."""
    rev = append_revision(db, tenant, entity=entity, entity_id=entity_id, version=env["version"], action=action,
                          data=strip(env), user=user, **kw)
    db.add(models.RevisionWraps(tenant_id=tenant.id, seq=rev.seq, wraps=canonical(wraps_of(env))))
    return rev


def entity_out(entity: str, row) -> dict:
    """Pull/Export eines verschlüsselten Eintrags: Metadaten + Umschlag (nie Klartext)."""
    out = {"id": row.id, "version": row.version, "deleted": row.deleted, "env": json.loads(row.env),
           "created_by": row.created_by, "updated_by": row.updated_by}
    for c in META[entity]:
        out[f"blob_{c}" if c in ("sha256", "size") else c] = getattr(row, c)
    return out


# ---------- Monatssperre über Metadaten ----------
def closed_month(db: Session, tenant_id: int, vehicle_id: str | None, month: str | None) -> bool:
    """Abschluss vorhanden (Klartext: status closed; verschlüsselt: jeder nicht stornierte Abschluss-Umschlag)?"""
    if not vehicle_id or not month:
        return False
    tp = models.TripPeriod
    return db.scalar(select(tp.id).where(tp.tenant_id == tenant_id, tp.vehicle_id == vehicle_id, tp.month == month,
                                         tp.deleted.is_(False), or_(tp.status == "closed", tp.env.is_not(None)))
                     .limit(1)) is not None


def creator(db: Session, tenant_id: int, entity: str, eid: str) -> str | None:
    """Urheber eines Objekts (Akteur der ersten Revision) – bei Fahrten = Fahrer (driver_sub setzt der Server beim
    Anlegen aus dem Token, im Umschlag ist er nicht lesbar)."""
    r = models.Revision
    return db.scalar(select(r.actor_sub).where(r.tenant_id == tenant_id, r.entity == entity, r.entity_id == eid)
                     .order_by(r.seq).limit(1))


# ---------- Push ----------
class OpError(Exception):
    def __init__(self, message: str, version: int | None = None):
        super().__init__(message)
        self.version = version


def _metadata(db: Session, tenant: models.Tenant, entity: str, env: dict, given: dict) -> dict:
    """Metadaten-Spalten aus dem signierten Umschlag und den (unsignierten, hier geprüften) Elternverweisen."""
    vehicle = env.get("vehicle")
    if entity != "vehicle" and vehicle is not None:
        v = db.get(models.Vehicle, vehicle)
        if v is None or v.tenant_id != tenant.id:
            raise OpError("Übergeordnetes Objekt (vehicle) fehlt")
    allowed = OP_META.get(entity, set())
    if extra := sorted(set(given) - allowed):
        raise OpError(f"meta: {', '.join(extra)} nicht erlaubt")
    out: dict = {}
    if "vehicle_id" in META[entity]:
        out["vehicle_id"] = vehicle
    if entity == "trip":
        out["period"] = env["period"]
    if entity == "trip_period":
        out["month"] = env["period"]
    for fld, model in (("maintenance_id", models.Maintenance), ("fuel_id", models.FuelEntry)):
        if fld not in allowed:
            continue
        pid = given.get(fld)
        if pid is None:
            if entity != "attachment":
                raise OpError(f"meta.{fld} fehlt")
            out[fld] = None
            continue
        p = db.get(model, pid)
        if p is None or p.tenant_id != tenant.id:
            raise OpError(f"Übergeordnetes Objekt ({fld}) fehlt")
        if p.vehicle_id != vehicle:
            raise OpError(f"vehicle passt nicht zu {fld}")
        out[fld] = pid
    if entity == "attachment":
        sha, size = given.get("blob_sha256"), given.get("blob_size")
        if (sha is None) != (size is None):
            raise OpError("meta: blob_sha256 und blob_size nur zusammen")
        out["sha256"], out["size"] = sha, size
    return out


def _scope_rules(db: Session, tenant: models.Tenant, user, scope: Scope, entity: str, obj, vehicle: str) -> None:
    """Fahrzeug-Scope: Schreibrecht für das (neue und bisherige) Fahrzeug; Fahrten nur eigene."""
    if scope.roles.get(vehicle) != "write":
        raise OpError("Nur Lesezugriff auf dieses Fahrzeug")
    if obj is None:
        return
    vids = shares.vehicles_for_write(db, tenant.id, entity, obj, scope.vehicles)
    if vids is None:
        raise OpError(NOT_SHARED)
    if any(scope.roles.get(v) != "write" for v in vids):
        raise OpError("Nur Lesezugriff auf dieses Fahrzeug")
    if entity == "trip" and creator(db, tenant.id, "trip", obj.id) != user.sub:
        raise OpError("Fremde Fahrt: nur lesen")


def _reason(op: schemas.SyncOp) -> None:
    if len((op.reason or "").strip()) < MIN_REASON:
        raise OpError(f"Monat abgeschlossen: Korrektur/Storno nur mit Begründung (reason, mind. {MIN_REASON} "
                      "Zeichen; die Begründung gehört zusätzlich verschlüsselt in den Eintrag)")


def _period_rules(db: Session, tenant: models.Tenant, op: schemas.SyncOp, env: dict, obj) -> None:
    """Wie der Klartext-Sync, aber nur über Metadaten: eine Fahrt in einem abgeschlossenen Monat ist gesperrt
    (nur Storno mit Begründung); neue bzw. in einen abgeschlossenen Monat verschobene Fahrten nur mit Begründung.
    Abschlüsse (trip_period) schreibt im verschlüsselten Mandanten der Client: nur abgelaufene Monate, Fahrzeug und
    Monat unveränderlich, kein Storno."""
    deleting = env["deleted"]
    if op.entity == "trip":
        old = obj is not None and closed_month(db, tenant.id, obj.vehicle_id, obj.period)
        if old and not deleting:
            raise OpError("Monat abgeschlossen")
        if old or closed_month(db, tenant.id, env["vehicle"], env["period"]):
            _reason(op)
    elif op.entity == "trip_period":
        if deleting:
            raise OpError("Monatsabschluss kann nicht storniert werden")
        if obj is None:
            if env["period"] >= current_month():
                raise OpError("Nur abgelaufene Monate können abgeschlossen werden")
            if closed_month(db, tenant.id, env["vehicle"], env["period"]):
                raise OpError("Monat bereits abgeschlossen")
        elif (obj.vehicle_id, obj.month) != (env["vehicle"], env["period"]):
            raise OpError("Monatsabschluss: Fahrzeug und Monat unveränderlich")


def _blob_rules(db: Session, tenant: models.Tenant, obj, meta: dict) -> None:
    """Wie Klartext: ist die (verschlüsselte) Datei hochgeladen, sind Prüfsumme/Grösse festgeschrieben."""
    if obj is not None and obj.sha256 is not None and (obj.sha256, obj.size) != (meta["sha256"], meta["size"]) \
            and storage().exists(tenant.id, obj.id):
        raise OpError("Datei bereits hochgeladen: blob_sha256/blob_size unveränderlich (neuen Beleg anlegen)")


def _duplicate(db: Session, tenant: models.Tenant, user, op: schemas.SyncOp, scope: Scope | None,
               base: dict) -> dict | None:
    model = ENTITIES[op.entity][0]
    dup = db.scalar(select(models.Revision).where(models.Revision.tenant_id == tenant.id,
                                                  models.Revision.op_id == op.op_id))
    if dup is None:
        return None
    if (dup.entity, dup.entity_id) != (op.entity, op.id):
        raise OpError("op_id bereits verwendet (anderes Objekt)")
    obj = db.get(model, op.id)
    same = obj is not None and obj.tenant_id == tenant.id
    if scope is not None and (not same or dup.actor_sub != user.sub):
        raise OpError(NOT_SHARED)
    return {**base, "status": "duplicate", "version": obj.version if same else dup.version}


def _apply(db: Session, tenant: models.Tenant, access, op: schemas.SyncOp, scope: Scope | None) -> dict:
    model = ENTITIES[op.entity][0]
    user = access.user
    base = {"op_id": op.op_id, "entity": op.entity, "id": op.id}
    if op.entity in WEB_ONLY and not user.web:
        security.event("web_only_violation", status=200, reason=f"sync {op.entity}")
        raise OpError(WEB_ONLY[op.entity])
    if scope is not None and op.entity not in shares.SCOPE_WRITE:
        raise OpError(NOT_SHARED)
    if (dup := _duplicate(db, tenant, user, op, scope, base)) is not None:
        return dup
    env = op.env
    try:
        vault_check.validate_envelope(db, access, env, op.entity)
    except vault_check.EnvelopeError as e:
        security.event("e2e_envelope_rejected", status=200, reason=str(e)[:120])
        raise OpError(str(e)) from None
    deleting = op.action == "delete"
    if env["id"] != op.id:
        raise OpError("Umschlag: id passt nicht zur Op")
    if env["deleted"] != deleting:
        raise OpError("Umschlag: deleted passt nicht zur Aktion")
    obj = db.get(model, op.id)
    if obj is not None and obj.tenant_id != tenant.id:
        raise OpError("ID bereits vergeben")
    if obj is not None and obj.env is None:
        raise OpError("Eintrag liegt noch im Klartext vor (Umstellung unvollständig)")
    if obj is None and deleting:
        raise OpError("Objekt nicht gefunden")
    if scope is not None:
        _scope_rules(db, tenant, user, scope, op.entity, obj, env["vehicle"])
    current = obj.version if obj is not None else 0
    if obj is not None and obj.deleted and deleting:
        return {**base, "status": "noop", "version": current}
    if env["version"] != current + 1:
        raise OpError(f"Versionskonflikt: Umschlag mit Version {env['version']}, erwartet {current + 1} – neu laden "
                      "und neu signieren", version=current)
    conflict = obj is not None and op.base_version is not None and op.base_version != current
    meta = _metadata(db, tenant, op.entity, env, op.meta.model_dump(exclude_none=True) if op.meta else {})
    _period_rules(db, tenant, op, env, obj)
    if op.entity == "attachment":
        _blob_rules(db, tenant, obj, meta)
    created = obj is None
    if created:
        obj = model(id=op.id, tenant_id=tenant.id, version=0, deleted=False, last_seq=0)
        clear_content(obj, op.entity, new=True)
        db.add(obj)
    for k, v in meta.items():
        setattr(obj, k, v)
    obj.deleted, obj.version, obj.env = env["deleted"], env["version"], canonical(env)
    stamp_author(obj, user, created=created)
    action = "delete" if deleting else "create" if created else "update"
    rev = store_revision(db, tenant, user, op.entity, op.id, env, action, client_ts=op.client_ts, op_id=op.op_id,
                         conflict=conflict)
    obj.last_seq = rev.seq
    db.flush()
    return {**base, "status": "conflict" if conflict else "applied", "version": obj.version}


def apply_ops(db: Session, tenant: models.Tenant, access, ops: list[schemas.SyncOp]) -> list[dict]:
    """Ops eines verschlüsselten Mandanten (Aufrufer: Mandantenzeile gesperrt, Modus geprüft). Je Op ein Savepoint;
    Ablehnungen verwerfen nur die Op (wie app.sync.apply_ops)."""
    scope = Scope(dict(access.share_roles)) if access.vehicle_scope is not None else None
    results = []
    for op in ops:
        sp = db.begin_nested()
        try:
            results.append(_apply(db, tenant, access, op, scope))
            sp.commit()
        except OpError as e:
            sp.rollback()
            results.append({"op_id": op.op_id, "entity": op.entity, "id": op.id, "status": "rejected",
                            "error": str(e), "version": e.version})
        except (IntegrityError, DataError) as e:
            sp.rollback()
            log.warning("Sync-Op %s verworfen (%s)", op.op_id, db_error_code(e))
            results.append({"op_id": op.op_id, "entity": op.entity, "id": op.id, "status": "rejected",
                            "error": "Datenbankfehler"})
    return results


# ---------- Integritätsprüfung (ohne Schlüssel) ----------
def envelope_problem(db: Session, entity: str, row, rev, author_keys: dict) -> str | None:
    """Datensatz mit Umschlag gegen seine letzte Revision: Umschlag ohne wraps = revisions.data, Version/deleted/
    Metadaten passend, Inhaltsspalten leer, Signatur gültig (öffentlicher Kontoschlüssel des Autors)."""
    try:
        env = json.loads(row.env)
        same = rev.version == row.version and json.loads(rev.data) == strip(env)
        version, deleted = env.get("version"), env.get("deleted")
    except (ValueError, TypeError, KeyError, AttributeError):
        return "Umschlag unlesbar"
    if not same or version != row.version or deleted is not row.deleted:
        return f"weicht von Revision {rev.seq} ab"
    if env.get("id") != row.id or env.get("type") != entity:
        return "Umschlag gehört zu einem anderen Eintrag"
    if any(getattr(row, c) is not None for c in content_columns(entity) if c in row._fields):
        return "Klartext neben dem Umschlag"
    vehicle, period = env.get("vehicle"), env.get("period")
    if ("vehicle_id" in META[entity] and row.vehicle_id != vehicle) or (entity == "vehicle" and vehicle != row.id) \
            or (entity == "trip" and row.period != period) or (entity == "trip_period" and row.month != period):
        return "Metadaten weichen vom Umschlag ab"
    author = env.get("author")
    if author not in author_keys:
        key = e2e.account_key(db, author) if isinstance(author, str) else None
        author_keys[author] = cv.unb64(key.ed25519_pk) if key is not None else None
    if author_keys[author] is None:
        return "Autor ohne Kontoschlüssel"
    try:
        cv.verify_record(env, author_keys[author])
    except (cv.CryptoError, KeyError, TypeError, ValueError):
        return "Signatur ungültig"
    return None
