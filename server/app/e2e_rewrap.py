"""Umpacken (rewrap) verschlüsselter Einträge: `POST /api/v2/e2e/tenants/{t}/rewrap` (docs/KONZEPT-E2E.md 0.9,
docs/KRYPTO-FELDER.md §4 – z. B. shr-Wrap einer Privatfahrt entfernen, neue Generation nach einer Rotation).

Ersetzt die wraps eines Teils einer Revision (`revision_wraps`) und – ist es der aktuelle Stand – im Umschlag der
Fachzeile. Inhalt und Signatur bleiben unverändert (wraps sind weder signiert noch gehasht). Geänderte aktuelle
Stände bekommen eine technische Revision «rewrap» (neue seq = last_seq), damit andere Geräte die neuen wraps über
/changes erhalten (s. _publish).

Prüfung (Pflicht, alles oder nichts): die Anfrage bringt per `Odovio-Keys` Stufenschlüssel mit; mit ihnen öffnet der
Server einen bisherigen Wrap (alter DEK) und jeden neuen Wrap (neuer DEK) und verlangt: neuer DEK = alter DEK und
er öffnet das signierte Chiffrat des Teils. So kann niemand – auch kein Verwalter mit DB-Schreibrecht über die API –
Einträge durch fremde Schlüssel ersetzen oder unlesbar machen. Neue wraps folgen den Regeln des Umschlags
(app.vault_check.validate_wraps: erlaubte Stufen, aktuelle Generation, dem Aufrufer zugeteilt).
Die Schlüssel leben nur für die Dauer der Anfrage; Fehlermeldungen nennen keine Schlüsselinhalte.
"""
import hmac
import json
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e, e2e_api, e2e_sync, models, security, vault_check
from .audit import canonical
from .db import get_session
from .sync import ENTITIES

router = APIRouter(prefix="/api/v2/e2e")
DB = Annotated[Session, Depends(get_session)]
MAX_ITEMS = 500


class WrapIn(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    kid: str = Field(max_length=e2e.MAX_KID)
    n: str = Field(max_length=64)
    ct: str = Field(max_length=128)


class RewrapItem(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    seq: int = Field(ge=1)
    part: Literal["core", "detail"]
    wraps: list[WrapIn] = Field(min_length=1, max_length=vault_check.MAX_WRAPS)


class RewrapIn(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    items: list[RewrapItem] = Field(min_length=1, max_length=MAX_ITEMS)


class RewrapOut(BaseModel):
    rewrapped: int
    current: int          # davon aktueller Stand eines Eintrags (Umschlag der Fachzeile ebenfalls ersetzt)


def _fail(i: int, code: int, msg: str) -> HTTPException:
    return HTTPException(code, f"Eintrag {i + 1}: {msg}")


def _dek(keys: dict[str, bytes], wraps: list[dict], aad) -> bytes | None:
    """DEK aus dem ersten Wrap, dessen Stufenschlüssel die Anfrage mitbringt."""
    for w in wraps:
        lk = keys.get(w.get("kid"))
        if lk is None:
            continue
        try:
            return cv.open_(lk, cv.unb64(w["n"]) + cv.unb64(w["ct"]), aad(w["kid"]))
        except (cv.CryptoError, KeyError, TypeError):
            return None
    return None


def _rewrap_one(db: Session, access, keys: dict[str, bytes], i: int, item: RewrapItem) -> tuple | None:
    tenant = access.tenant
    rev = db.scalar(select(models.Revision).where(models.Revision.tenant_id == tenant.id,
                                                  models.Revision.seq == item.seq))
    stored = db.get(models.RevisionWraps, (tenant.id, item.seq))
    if rev is None or stored is None or rev.entity not in ENTITIES:
        raise _fail(i, status.HTTP_404_NOT_FOUND, "Revision ohne Umschlag")
    env = json.loads(rev.data)
    if item.part not in env.get("parts", {}):
        raise _fail(i, status.HTTP_422_UNPROCESSABLE_CONTENT, "Teil nicht im Umschlag")
    new = [w.model_dump() for w in item.wraps]
    try:
        vault_check.validate_wraps(db, access, rev.entity, item.part, new, env.get("vehicle"))
    except vault_check.EnvelopeError as e:
        raise _fail(i, status.HTTP_422_UNPROCESSABLE_CONTENT, str(e)) from None

    def aad(kid: str) -> bytes:
        return cv.dek_aad(env["tenant"], env["type"], env["id"], env["version"], item.part, kid)
    old_wraps = json.loads(stored.wraps)
    old = _dek(keys, old_wraps.get(item.part, []), aad)
    if old is None:
        raise _fail(i, status.HTTP_403_FORBIDDEN, "Bisherigen Schlüssel nicht mitgeschickt (Odovio-Keys)")
    for w in new:
        if w["kid"] not in keys:
            raise _fail(i, status.HTTP_403_FORBIDDEN, "Neuen Schlüssel nicht mitgeschickt (Odovio-Keys)")
        dek = _dek(keys, [w], aad)
        if dek is None or not hmac.compare_digest(dek, old):
            security.event("e2e_rewrap_rejected", status=422, reason="dek_mismatch")
            raise _fail(i, status.HTTP_422_UNPROCESSABLE_CONTENT, "Neuer Wrap enthält nicht den Inhaltsschlüssel")
    part = env["parts"][item.part]
    try:
        cv.open_(old, cv.unb64(part["n"]) + cv.unb64(part["ct"]),
                 cv.rec_aad(env["tenant"], env["type"], env["id"], env["version"], item.part))
    except (cv.CryptoError, KeyError, TypeError):
        raise _fail(i, status.HTTP_422_UNPROCESSABLE_CONTENT, "Inhaltsschlüssel passt nicht zum Eintrag") from None
    old_wraps[item.part] = new
    stored.wraps, stored.updated_at = canonical(old_wraps), e2e.now_iso()
    row = db.get(ENTITIES[rev.entity][0], rev.entity_id)
    if row is None or row.tenant_id != tenant.id or row.last_seq != item.seq or row.env is None:
        return None
    current = json.loads(row.env)
    current["parts"][item.part]["wraps"] = new
    row.env = canonical(current)
    return rev.entity, row


def _publish(db: Session, access, touched: dict) -> None:
    """Aktuelle Stände mit neuen wraps an die anderen Geräte verteilen: je Eintrag eine Journal-Revision «rewrap»
    (gleiche Version, data = Umschlag ohne wraps wie bisher, neue wraps in revision_wraps) und last_seq = deren seq,
    damit /changes den Eintrag ab dem bisherigen Cursor erneut liefert. Inhalt und Signatur bleiben unverändert;
    Auswertungen (Bericht, Aktivität) blenden die technische Revision aus (app.report.TECHNICAL_ACTIONS)."""
    for entity, row in touched.values():
        rev = e2e_sync.store_revision(db, access.tenant, access.user, entity, row.id, json.loads(row.env), "rewrap")
        row.last_seq = rev.seq


@router.post("/tenants/{tenant}/rewrap", response_model=RewrapOut)
def rewrap(req: RewrapIn, request: Request, access: e2e_api.TenantAccess, db: DB):
    """wraps von Revisionsteilen ersetzen (Mitglieder ab Bearbeiten, nicht im Fahrzeug-Scope; nur verschlüsselte
    Fahrzeugbücher). Alles oder nichts; Prüfung mit den Schlüsseln aus `Odovio-Keys` (s. Moduldoku)."""
    if access.vehicle_scope is not None or not access.writable:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Nur für Mitglieder mit Schreibrecht")
    e2e_api._rate(access.user, "e2e-rewrap", "RATE_E2E_REWRAP", 30)
    db.scalar(select(models.Tenant).where(models.Tenant.id == access.tenant.id)
              .with_for_update().execution_options(populate_existing=True))
    if e2e.mode(db, access.tenant.id, fresh=True) != e2e.ENCRYPTED:
        raise HTTPException(status.HTTP_409_CONFLICT, "Fahrzeugbuch ist nicht verschlüsselt")
    keys = e2e.request_keys(request)
    if not keys:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Schlüssel fehlen (Header Odovio-Keys)")
    seen, current, touched = set(), 0, {}
    for i, item in enumerate(req.items):
        if (item.seq, item.part) in seen:
            raise _fail(i, status.HTTP_422_UNPROCESSABLE_CONTENT, "doppelt im Stapel")
        seen.add((item.seq, item.part))
        hit = _rewrap_one(db, access, keys, i, item)
        if hit is not None:
            current += 1
            touched[(hit[0], hit[1].id)] = hit
    _publish(db, access, touched)
    db.commit()
    security.event("e2e_rewrap", status=200, reason="rewrap", count=len(req.items), current=current)
    return {"rewrapped": len(req.items), "current": current}
