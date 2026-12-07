"""Klartext-Revisionen verschlüsselt archivieren (Variante B, Phase 2b-3; docs/KONZEPT-E2E.md 0.8,
docs/KRYPTO-SPEC.md Kap. 9, docs/KRYPTO-FELDER.md §7). Endpunkte unter /api/v2/e2e/tenants/{t}/archive, nur
Verwalter (nicht im Fahrzeug-Scope), Export/Stapel nur im Modus «encrypted»:

  GET  status  – Klartext-Kopf, Kandidaten, archiviert, offen, bereinigt (app.archive_check.counts).
  GET  export  – noch nicht archivierte Klartext-Revisionen (seq ≤ Klartext-Kopf, nur Fachobjekte; Journal-Einträge
                 bleiben Klartext, s. app.archive_check), seitenweise nach seq (`cursor`, `limit`), je Revision
                 `data` (Werte), `fields` (Feld → kanonischer JSON-Text = Inhalt der Archiv-Teile) und `expect`
                 (Typ, id, Version, deleted, vehicle, period, Felder und Stufen je Teil).
  POST batch   – {items: [{seq, env}]} (≤ 200, alles oder nichts): Archiv-Umschlag je Revision, vom Verwalter
                 signiert. Der Server prüft Aufbau, Zuordnung (Typ rev:{entity}, id {entity_id}@{seq}, Version,
                 deleted, Metadaten, Stufen wie `expect` – exakt, kein zusätzlicher Wrap), aktuelle Generation,
                 Zuteilung, Signatur und – mit den Schlüsseln aus `Odovio-Keys` – öffnet JEDEN Wrap (gleicher DEK)
                 und jeden Teil: die Felder je Teil müssen der Aufteilung entsprechen und zusammengesetzt exakt den
                 gehashten Text von revisions.data ergeben. Gespeichert in revision_archive (ohne wraps; wraps
                 getrennt). Gleicher Umschlag erneut → unverändert; anderer → 409.

Die Bereinigung des Klartexts (Platzhalter in revisions.data) macht NICHT die API, sondern der DB-Owner mit
`python -m app.purge_archived_revisions` (Freigabe des Inhabers, docs/BETRIEB-ARCHIV.md).
Die Schlüssel leben nur für die Anfrage; Meldungen nennen keine Inhalte.
"""
import hashlib
import hmac
import json
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Request, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from . import archive_check, e2e, e2e_api, e2e_sync, models, privacy, security, shares, vault_check
from . import crypto_v1 as cv
from .audit import canonical
from .db import get_session
from .sync import CHANGES_MAX, ENTITIES
from .timeutil import local_month

router = APIRouter(prefix="/api/v2/e2e")
DB = Annotated[Session, Depends(get_session)]
MAX_BATCH = 200
EXPORT_LIMIT = 100


class ArchiveItem(BaseModel):
    model_config = ConfigDict(extra="forbid")
    seq: int = Field(ge=1)
    env: dict


class ArchiveIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    items: list[ArchiveItem] = Field(min_length=1, max_length=MAX_BATCH)


class Archived(ValueError):
    """Revision ist bereits mit einem anderen Umschlag archiviert bzw. bereinigt (→ 409)."""


def _admin(access) -> None:
    if not e2e_api._is_admin(access):
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Verwalter dieses Mandanten")


def _encrypted(db: Session, tenant_id: int, fresh: bool = False) -> int:
    """Modus encrypted und Klartext-Kopf vorhanden → Klartext-Kopf (seq), sonst 409."""
    if e2e.mode(db, tenant_id, fresh=fresh) != e2e.ENCRYPTED:
        raise HTTPException(status.HTTP_409_CONFLICT, "Fahrzeugbuch ist nicht verschlüsselt")
    head = archive_check.plain_head(db, tenant_id)
    if head is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Kein Klartext-Zeitraum (Umstellung ohne Journal)")
    return head


# ---------- Erwartung je Revision ----------
def _levels_of(part: dict) -> set[str]:
    return {w["kid"].split("/")[1] for w in part.get("wraps", []) if isinstance(w, dict) and "/" in w.get("kid", "")}


def expect(db: Session, tenant_id: int, rev, data: dict) -> dict:
    """Erwarteter Archiv-Umschlag einer Klartext-Revision: Zuordnung, Metadaten, Felder und Stufen je Teil.
    - vehicle: Fahrzeug des AKTUELLEN Umschlags des Eintrags (heutige Sichtbarkeit: der Verlauf eines Objekts
      folgt dem heutigen Objekt, wie /history im Klartext); period: Monat des historischen Stands (Fahrt:
      lokaler Monat von start_at, Abschluss: month).
    - detail: priv, wenn dieser Stand ODER der heutige Eintrag privat ist (wie privacy.view mit force), sonst read;
      Fahrt zusätzlich shr.{vehicle}.{Fahrer}, wenn der Fahrer eine aktive Freigabe des Fahrzeugs hat;
      Artikel mit Fahrzeug zusätzlich veh.{vehicle}. core: veh.{vehicle}."""
    entity = rev.entity
    row = db.get(ENTITIES[entity][0], rev.entity_id)
    current = json.loads(row.env) if row is not None and row.tenant_id == tenant_id and row.env else {}
    vehicle = current.get("vehicle")
    period = None
    if entity == "trip":
        period = local_month(data["start_at"]) if isinstance(data.get("start_at"), str) else current.get("period")
    elif entity == "trip_period":
        period = data.get("month") if isinstance(data.get("month"), str) else current.get("period")
    names = vault_check.TYPES[entity][0]
    levels: dict[str, list[str]] = {}
    if "core" in names:
        levels["core"] = [f"veh.{vehicle}"]
    if "detail" in names:
        now_private = "priv" in _levels_of(current.get("parts", {}).get("detail", {}))
        detail = ["priv" if now_private or privacy.is_private(entity, data) else "read"]
        driver = data.get("driver_sub") if entity == "trip" else None
        if driver is None and entity == "trip":
            driver = e2e_sync.creator(db, tenant_id, "trip", rev.entity_id)
        if driver and vehicle and shares.active_share(db, tenant_id, vehicle, driver):
            detail.append(f"shr.{vehicle}.{driver}")
        if entity == "material_article" and vehicle is not None:
            detail.append(f"veh.{vehicle}")
        levels["detail"] = detail
    return {"type": archive_check.archive_type(entity), "id": archive_check.archive_id(rev.entity_id, rev.seq),
            "version": rev.version, "deleted": data.get("deleted") is True, "vehicle": vehicle, "period": period,
            "parts": archive_check.split(entity, data), "levels": levels}


# ---------- Prüfung eines Archiv-Umschlags ----------
def _validate(db: Session, access, env, exp: dict, entity: str) -> None:
    """Aufbau, Zuordnung, Metadaten, Stufen (exakt wie erwartet, aktuelle Generation, dem Verwalter zugeteilt),
    Signatur. Fehler → EnvelopeError."""
    fail = vault_check.EnvelopeError
    slug, author = access.tenant.slug, access.user.sub
    if not isinstance(env, dict) or not vault_check.FIELDS - vault_check.OPTIONAL <= set(env) <= vault_check.FIELDS:
        raise fail("Umschlag: Felder ungültig")
    if type(env["v"]) is not int or env["v"] != 1:
        raise fail("Umschlag: Version der Suite ungültig")
    if env["tenant"] != slug:
        raise fail("Umschlag: falscher Mandant")
    if env["type"] != exp["type"]:
        raise fail(f"Umschlag: Typ muss {exp['type']} sein")
    if env["id"] != exp["id"]:
        raise fail("Umschlag: id muss {entity_id}@{seq} sein")
    if type(env["version"]) is not int or env["version"] != exp["version"]:
        raise fail("Umschlag: version muss der Version der Revision entsprechen")
    if type(env["deleted"]) is not bool or env["deleted"] != exp["deleted"]:
        raise fail("Umschlag: deleted passt nicht zur Revision")
    if env.get("vehicle") != exp["vehicle"]:
        raise fail("Umschlag: vehicle passt nicht (Fahrzeug des aktuellen Eintrags)")
    if env.get("period") != exp["period"]:
        raise fail("Umschlag: period passt nicht zur Revision")
    if env["author"] != author:
        raise fail("Umschlag: Autor ist nicht der Aufrufer")
    parts = env["parts"]
    if not isinstance(parts, dict) or set(parts) != set(exp["levels"]):
        raise fail("Umschlag: Teile ungültig")
    gens, held = e2e.gens(db, access.tenant.id), e2e.held_kids(db, access.tenant.id, author)
    for name in sorted(parts):
        part = parts[name]
        if not isinstance(part, dict) or set(part) != vault_check.PART_FIELDS:
            raise fail(f"{name}: Felder ungültig")
        vault_check._b64(part["n"], f"{name}: Nonce", cv.NONCE_LEN)
        vault_check._b64(part["ct"], f"{name}: Chiffrat", minimum=16, maximum=vault_check.MAX_CT)
        kids = vault_check._wraps(part, name, slug)
        vault_check._current_held(name, kids, entity, exp["vehicle"], gens, held)
        if sorted(k.level for k in kids) != sorted(exp["levels"][name]):
            raise fail(f"{name}: Stufen {', '.join(exp['levels'][name])} erwartet (Privatsphäre/Freigabe)")
    sig = vault_check._b64(env["sig"], "Signatur", 64)
    key = e2e.account_key(db, author)
    if key is None:
        raise fail("Autor hat keine Kontoschlüssel")
    try:
        cv.verify(cv.unb64(key.ed25519_pk), cv.rec_sig_input(env), sig)
    except cv.CryptoError:
        raise fail("Signatur ungültig") from None


def _open_all(env: dict, keys: dict[str, bytes]) -> dict[str, dict]:
    """Jeden Wrap jedes Teils mit den Schlüsseln der Anfrage öffnen (alle müssen denselben DEK liefern – sonst
    bekäme ein Leser über eine andere Stufe Unsinn), dann den Teil. → {Teil: Inhalt}. Fehler → ValueError."""
    out = {}
    t, typ, rid, version = env["tenant"], env["type"], env["id"], env["version"]
    for name, part in env["parts"].items():
        dek = None
        for w in part["wraps"]:
            lk = keys.get(w["kid"])
            if lk is None:
                raise ValueError(f"{name}: Schlüssel {w['kid']} nicht mitgeschickt (Odovio-Keys)")
            try:
                d = cv.open_(lk, cv.unb64(w["n"]) + cv.unb64(w["ct"]), cv.dek_aad(t, typ, rid, version, name,
                                                                                  w["kid"]))
            except cv.CryptoError:
                raise ValueError(f"{name}: Wrap lässt sich nicht öffnen") from None
            if dek is not None and not hmac.compare_digest(d, dek):
                raise ValueError(f"{name}: Wraps enthalten verschiedene Inhaltsschlüssel")
            dek = d
        try:
            pt = cv.open_(dek, cv.unb64(part["n"]) + cv.unb64(part["ct"]), cv.rec_aad(t, typ, rid, version, name))
            content = json.loads(pt)
        except (cv.CryptoError, ValueError, UnicodeDecodeError):
            raise ValueError(f"{name}: Entschlüsselung fehlgeschlagen") from None
        if not isinstance(content, dict):
            raise ValueError(f"{name}: Inhalt ist kein JSON-Objekt")
        out[name] = content
    return out


def _check_content(parts: dict[str, dict], exp: dict, data_text: str) -> None:
    for name, fields in exp["parts"].items():
        if sorted(parts[name]) != fields:
            raise ValueError(f"{name}: Felder entsprechen nicht der Aufteilung")
    try:
        text = archive_check.rebuild(parts)
    except ValueError as e:
        raise ValueError(str(e)) from None
    if not hmac.compare_digest(text.encode(), data_text.encode()):
        raise ValueError("Inhalt stimmt nicht exakt mit der Revision überein")


def _archive_one(db: Session, access, keys: dict[str, bytes], head: int, item: ArchiveItem) -> str:
    tenant = access.tenant
    r = models.Revision
    rev = db.scalar(select(r).where(r.tenant_id == tenant.id, r.seq == item.seq))
    if rev is None or rev.seq > head or rev.entity not in ENTITIES:
        raise ValueError("keine archivierbare Klartext-Revision")
    existing = db.get(models.RevisionArchive, (tenant.id, item.seq))
    if existing is not None:
        env = item.env
        if isinstance(env, dict) and isinstance(env.get("parts"), dict) \
                and json.loads(existing.env) == _strip(env):
            return "unchanged"
        raise Archived("bereits mit anderem Umschlag archiviert")
    if rev.payload_sha256 is not None:
        raise Archived("bereits bereinigt")
    data = json.loads(rev.data)
    exp = expect(db, tenant.id, rev, data)
    try:
        _validate(db, access, item.env, exp, rev.entity)
    except vault_check.EnvelopeError as e:
        security.event("e2e_archive_rejected", status=422, reason=str(e)[:120])
        raise ValueError(str(e)) from None
    try:
        parts = _open_all(item.env, keys)
        _check_content(parts, exp, rev.data)
    except ValueError as e:
        security.event("e2e_archive_rejected", status=422, reason="content")
        raise ValueError(str(e)) from None
    env = item.env
    db.add(models.RevisionArchive(
        tenant_id=tenant.id, seq=rev.seq, entity=rev.entity, entity_id=rev.entity_id,
        env=canonical(_strip(env)), wraps=canonical(e2e_sync.wraps_of(env)),
        data_sha256=hashlib.sha256(rev.data.encode()).hexdigest(), archived_by=access.user.sub,
        created_at=e2e.now_iso()))
    return "archived"


def _strip(env: dict) -> dict:
    try:
        return e2e_sync.strip(env)
    except (AttributeError, TypeError):
        return env


# ---------- Endpunkte ----------
@router.get("/tenants/{tenant}/archive/status")
def archive_status(access: e2e_api.TenantAccess, db: DB):
    """Stand des Archivs: Modus, Klartext-Kopf, Kandidaten/archiviert/offen/bereinigt (Revisionen)."""
    _admin(access)
    return {"mode": e2e.mode(db, access.tenant.id), **archive_check.counts(db, access.tenant.id)}


@router.get("/tenants/{tenant}/archive/export")
def archive_export(access: e2e_api.TenantAccess, db: DB, cursor: Annotated[int, Query(ge=0)] = 0,
                   limit: Annotated[int, Query(ge=1, le=CHANGES_MAX)] = EXPORT_LIMIT):
    """Noch nicht archivierte Klartext-Revisionen (seq > cursor), weiter mit cursor, solange has_more."""
    _admin(access)
    tenant_id = access.tenant.id
    head = _encrypted(db, tenant_id)
    r, a = models.Revision, models.RevisionArchive
    q = select(r).outerjoin(a, (a.tenant_id == r.tenant_id) & (a.seq == r.seq)).where(
        *archive_check.candidate_filter(tenant_id, head), r.seq > cursor, r.payload_sha256.is_(None),
        a.seq.is_(None)).order_by(r.seq).limit(limit + 1)
    revs = list(db.scalars(q))
    more = len(revs) > limit
    items = []
    for rev in revs[:limit]:
        data = json.loads(rev.data)
        items.append({
            "seq": rev.seq, "entity": rev.entity, "entity_id": rev.entity_id, "version": rev.version,
            "action": rev.action, "actor_sub": rev.actor_sub, "actor_name": rev.actor_name,
            "recorded_at": rev.recorded_at, "client_ts": rev.client_ts, "data": data,
            "fields": archive_check.field_texts(rev.data), "expect": expect(db, tenant_id, rev, data)})
    return {"items": items, "cursor": items[-1]["seq"] if items else cursor, "has_more": more,
            "plain_head": head}


@router.post("/tenants/{tenant}/archive/batch")
def archive_batch(req: ArchiveIn, request: Request, access: e2e_api.TenantAccess, db: DB):
    """Archiv-Umschläge speichern (alles oder nichts; Fehler → 422 «Eintrag i: …», anderer Umschlag → 409).
    Braucht `Odovio-Keys` mit den Schlüsseln aller Wraps (sonst 428)."""
    _admin(access)
    keys = e2e.request_keys(request)
    if not keys:
        raise HTTPException(status.HTTP_428_PRECONDITION_REQUIRED,
                            "Schlüssel fehlen – bitte in der App/im Web entsperren (Odovio-Keys)")
    e2e.locked_crypto(db, access.tenant.id)          # serialisiert Archiv-Stapel eines Mandanten
    head = _encrypted(db, access.tenant.id, fresh=True)
    result = {"archived": 0, "unchanged": 0}
    seen = set()
    for i, item in enumerate(req.items):
        if item.seq in seen:
            raise HTTPException(status.HTTP_422_UNPROCESSABLE_CONTENT, f"Eintrag {i + 1}: doppelt im Stapel")
        seen.add(item.seq)
        try:
            result[_archive_one(db, access, keys, head, item)] += 1
        except ValueError as e:
            db.rollback()
            code = status.HTTP_409_CONFLICT if isinstance(e, Archived) else status.HTTP_422_UNPROCESSABLE_CONTENT
            raise HTTPException(code, f"Eintrag {i + 1}: {e}") from None
    try:
        db.commit()
    except IntegrityError:
        db.rollback()
        raise HTTPException(status.HTTP_409_CONFLICT, "Gleichzeitige Änderung – bitte wiederholen") from None
    security.event("admin_action", status=200, reason="e2e_archive_batch", archived=result["archived"],
                   unchanged=result["unchanged"])
    return result
