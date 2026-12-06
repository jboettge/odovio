"""Verschlüsselung Variante B, Phase 2b-1: Sync verschlüsselter Mandanten (app.e2e_sync), Belegdateien als Chiffrat,
Umpacken (app.e2e_rewrap), Integritätsprüfung ohne Schlüssel, 428 für Auswertungen ohne Schlüssel.

Szenario wie test_e2e_infra («privat»: Verwalter user-1, Bearbeiter user-2, Leser user-3, Gast gast-1 mit
Freigabe von Fahrzeug A); das Fahrzeugbuch wird im Fixture `enc` über die Umstellung (app.e2e_migration)
verschlüsselt. Umschläge baut der Test mit app.crypto_v1 (Stufenschlüssel nur im Test bekannt)."""
import hashlib
import json
import os

import pytest
from sqlalchemy import select, update
from sqlalchemy.orm import object_session

from app import crypto_v1 as cv
from app import e2e_sync, models
from app.db import SessionLocal
from app.timeutil import current_month
from app.vault import KEYS_MISSING
from app.vault_guard import PlaintextWrite

from .conftest import T, bearer_token, op, uid, web_headers
from .test_e2e_infra import (  # noqa: F401  (Fixtures)
    ADMIN,
    GUEST,
    HEADERS,
    READER,
    SUBS,
    WRITER,
    grant_item,
    kc,
    keys_header,
    lk,
    post_grants,
    server_master,
    vault,
    world,
)

M = "/api/v2/e2e/tenants/privat/migration"
R = "/api/v2/e2e/tenants/privat/rewrap"
ADMIN_WEB = web_headers(groups=["/fahrzeugbuch/privat/admin"])
CORE_ONLY = {"vehicle", "odometer", "fuel", "maintenance", "maintenance_item", "maintenance_material", "attachment",
             "trip_period"}
DETAIL_ONLY = {"customer", "purpose_rule", "tax_param", "place"}


def month_before(month: str, n: int = 1) -> str:
    y, m = map(int, month.split("-"))
    i = y * 12 + m - 1 - n
    return f"{i // 12}-{i % 12 + 1:02d}"


MONTH = current_month()
LAST, PAST = month_before(MONTH), month_before(MONTH, 2)


def kid(level: str, gen: int = 1) -> str:
    return f"privat/{level}/{gen}"


def make(w, typ, rid=None, version=1, who="admin", vehicle="A", period=None, deleted=False, core=None,
         detail=None, deks=None, seed=None):
    """Umschlag mit den Standardstufen je Typ (core: veh des Fahrzeugs; detail: read, Artikel mit Fahrzeug +veh)."""
    vid = {"A": w.a, "B": w.b}.get(vehicle, vehicle)
    if typ in DETAIL_ONLY:
        vid = None
    if typ == "vehicle":
        rid = rid or vid
    if typ == "trip" and period is None:
        period = MONTH
    if core is None and (typ in CORE_ONLY or typ == "trip"):
        core = [kid(f"veh.{vid}")]
    if detail is None and typ not in CORE_ONLY:
        detail = [kid("read")] + ([kid(f"veh.{vid}")] if typ == "material_article" and vid else [])
    parts, wraps = {}, {}
    for name, kids in (("core", core), ("detail", detail)):
        if kids is not None:
            parts[name] = json.dumps({"part": name, "typ": typ}).encode()
            wraps[name] = [("lk", k, lk(w, k)) for k in kids]
    return cv.seal_record(tenant="privat", typ=typ, rid=rid or uid(), version=version, deleted=deleted,
                          vehicle=vid, period=period, parts=parts, wraps=wraps, author=SUBS[who],
                          author_seed=seed or w.keys[who].ed25519_seed, deks=deks)


def eop(env, action=None, base=None, meta=None, reason=None, op_id=None, rid=None):
    out = {"op_id": op_id or uid(), "entity": env["type"], "id": rid or env["id"],
           "action": action or ("delete" if env["deleted"] else "upsert"), "base_version": base, "env": env,
           "client_ts": "2026-11-25T10:00:00+01:00"}
    if meta is not None:
        out["meta"] = meta
    if reason is not None:
        out["reason"] = reason
    return out


def push(client, *ops, who="admin", headers=None, expect=200):
    r = client.post(f"{T}/sync", json={"ops": list(ops)}, headers=headers or HEADERS[who])
    assert r.status_code == expect, r.text
    return r.json()


def status_of(res) -> list[str]:
    return [x["status"] for x in res["results"]]


def one(client, *ops, **kw) -> dict:
    res = push(client, *ops, **kw)
    assert len(res["results"]) == 1
    return res["results"][0]


def rejected(client, op_, match, **kw) -> dict:
    r = one(client, op_, **kw)
    assert r["status"] == "rejected" and match in (r["error"] or ""), r
    return r


def verify(client) -> dict:
    r = client.get(f"{T}/audit/verify", params={"full": 1}, headers=ADMIN)
    assert r.status_code == 200, r.text
    return r.json()


def encrypt_tenant(client, w) -> None:
    """Umstellung mit den bestehenden Fahrzeugen A/B (je Version 1) bis «encrypted»."""
    r = client.post(f"{M}/start", headers=ADMIN)
    assert r.status_code == 200, r.text
    items = [{"entity": "vehicle", "id": v, "env": make(w, "vehicle", vehicle=v)} for v in (w.a, w.b)]
    r = client.post(f"{M}/batch", json={"items": items}, headers=ADMIN)
    assert r.status_code == 200 and r.json() == {"converted": 2, "unchanged": 0}, r.text
    r = client.post(f"{M}/finish", headers=ADMIN)
    assert r.status_code == 200 and r.json()["mode"] == "encrypted", r.text


@pytest.fixture
def enc(request, client, monkeypatch, tmp_path):
    """Verschlüsseltes Fahrzeugbuch; Bearbeiter hält read/priv/veh.A/veh.B, Leser read/veh.A/veh.B."""
    monkeypatch.setenv("ATTACHMENT_DIR", str(tmp_path / "attachments"))
    w = request.getfixturevalue("vault")
    A, B = w.a, w.b
    post_grants(client, *[grant_item(w, kid(lv), "writer") for lv in ("read", "priv", f"veh.{A}", f"veh.{B}")],
                *[grant_item(w, kid(lv), "reader") for lv in ("read", f"veh.{A}", f"veh.{B}")])
    encrypt_tenant(client, w)
    return w


# ---------- Push/Pull ----------
def test_push_pull_every_entity_type(enc, client):
    w, A = enc, enc.a
    mid, fid, aid = uid(), uid(), uid()
    blob = os.urandom(120)
    sha = hashlib.sha256(blob).hexdigest()
    envs = {
        "vehicle": make(w, "vehicle", version=2),
        "odometer": make(w, "odometer"),
        "fuel": make(w, "fuel", rid=fid),
        "maintenance": make(w, "maintenance", rid=mid),
        "maintenance_item": make(w, "maintenance_item"),
        "maintenance_material": make(w, "maintenance_material"),
        "material_article": make(w, "material_article"),
        "attachment": make(w, "attachment", rid=aid),
        "customer": make(w, "customer"),
        "place": make(w, "place", detail=[kid("priv")]),
        "purpose_rule": make(w, "purpose_rule"),
        "tax_param": make(w, "tax_param"),
        "trip": make(w, "trip", detail=[kid("priv"), kid(f"shr.{A}.gast-1")]),
        "trip_period": make(w, "trip_period", period=LAST),
    }
    metas = {"maintenance_item": {"maintenance_id": mid}, "maintenance_material": {"maintenance_id": mid},
             "attachment": {"fuel_id": fid, "blob_sha256": sha, "blob_size": len(blob)}}
    res = push(client, *[eop(e, meta=metas.get(t), base=1 if t == "vehicle" else None) for t, e in envs.items()],
               headers=ADMIN_WEB)
    assert status_of(res) == ["applied"] * len(envs), res
    assert [r["version"] for r in res["results"]] == [2] + [1] * (len(envs) - 1)
    ch = client.get(f"{T}/changes", headers=ADMIN).json()
    from app.sync import CHANGE_KEYS
    for typ, env in envs.items():
        items = {x["id"]: x for x in ch[CHANGE_KEYS[typ]]}
        got = items[env["id"]]
        assert got["env"] == env and got["version"] == env["version"] and got["deleted"] is False
        allowed = {"id", "version", "deleted", "env", "created_by", "updated_by", *e2e_sync.META[typ]}
        allowed = {f"blob_{c}" if c in ("sha256", "size") else c for c in allowed}
        assert set(got) == allowed, typ            # nie Klartext-Felder
    trips = {x["id"]: x for x in ch["trips"]}
    assert trips[envs["trip"]["id"]]["period"] == MONTH and trips[envs["trip"]["id"]]["vehicle_id"] == A
    att = {x["id"]: x for x in ch["attachments"]}[aid]
    assert (att["fuel_id"], att["blob_sha256"], att["blob_size"], att["vehicle_id"]) == (fid, sha, len(blob), A)
    assert {x["id"]: x for x in ch["maintenance_items"]}[envs["maintenance_item"]["id"]]["maintenance_id"] == mid
    assert {x["id"]: x for x in ch["trip_periods"]}[envs["trip_period"]["id"]]["month"] == LAST
    with SessionLocal() as db:
        trip = db.get(models.Trip, envs["trip"]["id"])
        assert trip.start_at is None and trip.category is None and trip.driver_sub is None
        assert json.loads(trip.env) == envs["trip"]
        rev = db.scalar(select(models.Revision).where(models.Revision.seq == trip.last_seq,
                                                      models.Revision.tenant_id == trip.tenant_id))
        assert rev.action == "create" and "wraps" not in rev.data
        assert json.loads(rev.data) == e2e_sync.strip(envs["trip"])          # gehasht: Umschlag ohne wraps
        wraps = json.loads(db.get(models.RevisionWraps, (trip.tenant_id, rev.seq)).wraps)
        assert wraps == e2e_sync.wraps_of(envs["trip"])
        assert db.get(models.Vehicle, A).name is None
    assert verify(client)["ok"]


def test_scope_filter_and_guest_rules(enc, client):
    w, A = enc, enc.a
    shr = kid(f"shr.{A}.gast-1")
    ta, tb = make(w, "trip", detail=[kid("read"), shr]), make(w, "trip", vehicle="B")
    fb, cu = make(w, "fuel", vehicle="B"), make(w, "customer")
    assert status_of(push(client, eop(ta), eop(tb), eop(fb), eop(cu))) == ["applied"] * 4
    ch = client.get(f"{T}/changes", headers=GUEST).json()
    assert [v["id"] for v in ch["vehicles"]] == [A]
    assert [t["id"] for t in ch["trips"]] == [ta["id"]] and ch["fuel"] == [] and ch["customers"] == []
    assert ch["trips"][0]["env"] == ta                   # keine Maskierung: der Gast kann nur shr-Wraps öffnen
    own = make(w, "trip", who="guest", detail=[shr])
    assert one(client, eop(own), who="guest")["status"] == "applied"
    rejected(client, eop(make(w, "trip", who="guest", vehicle="B", detail=[shr])), "nicht freigegeben", who="guest")
    rejected(client, eop(make(w, "trip", who="guest", rid=ta["id"], version=2, detail=[shr])), "Fremde Fahrt",
             who="guest")
    assert one(client, eop(make(w, "trip", who="guest", rid=own["id"], version=2, detail=[shr])),
               who="guest")["status"] == "applied"
    rejected(client, eop(make(w, "customer", who="guest")), "Nicht freigegeben", who="guest")
    rejected(client, eop(make(w, "vehicle", who="guest", version=2)), "Nicht freigegeben", who="guest")
    assert push(client, eop(make(w, "fuel", who="reader")), who="reader", expect=403)
    ids = {t["id"] for t in client.get(f"{T}/changes", headers=ADMIN).json()["trips"]}
    assert {ta["id"], tb["id"], own["id"]} <= ids


def test_versions_conflicts_duplicates_deletes(enc, client):
    w = enc
    t = make(w, "trip")
    assert one(client, eop(t))["version"] == 1
    o2 = eop(make(w, "trip", rid=t["id"], version=2), base=1)
    assert (one(client, o2)["status"], one(client, o2)["status"]) == ("applied", "duplicate")
    stale = rejected(client, eop(make(w, "trip", rid=t["id"], version=2), base=1), "Versionskonflikt")
    assert stale["version"] == 2                                    # Client lädt neu und signiert Version 3
    rejected(client, eop(make(w, "trip", rid=t["id"], version=5)), "Versionskonflikt")
    r = one(client, eop(make(w, "trip", rid=t["id"], version=3), base=1))
    assert (r["status"], r["version"]) == ("conflict", 3)            # angenommen, als Konflikt markiert
    rejected(client, eop(make(w, "trip", rid=t["id"], version=4), action="delete"), "deleted passt nicht")
    rejected(client, eop(make(w, "trip", rid=t["id"], version=4, deleted=True), action="upsert"), "deleted passt")
    assert one(client, eop(make(w, "trip", rid=t["id"], version=4, deleted=True)))["status"] == "applied"
    assert one(client, eop(make(w, "trip", rid=t["id"], version=5, deleted=True)))["status"] == "noop"
    rejected(client, eop(make(w, "trip", deleted=True)), "nicht gefunden")
    rejected(client, eop(make(w, "trip"), rid=uid()), "id passt nicht")
    with SessionLocal() as db:
        row = db.get(models.Trip, t["id"])
        assert (row.version, row.deleted) == (4, True)
        revs = db.scalars(select(models.Revision).where(models.Revision.entity_id == t["id"])
                          .order_by(models.Revision.seq)).all()
        assert [(r.version, r.action, r.conflict) for r in revs] == [
            (1, "create", False), (2, "update", False), (3, "update", True), (4, "delete", False)]
    assert verify(client)["ok"]


def test_closed_month_rules(enc, client):
    w = enc
    tp = make(w, "trip_period", period=PAST)
    assert one(client, eop(tp))["status"] == "applied"
    rejected(client, eop(make(w, "trip_period", period=PAST)), "bereits abgeschlossen")
    rejected(client, eop(make(w, "trip_period", period=MONTH)), "abgelaufene")
    rejected(client, eop(make(w, "trip_period", rid=tp["id"], version=2, period=LAST)), "unveränderlich")
    assert one(client, eop(make(w, "trip_period", rid=tp["id"], version=2, period=PAST)))["status"] == "applied"
    rejected(client, eop(make(w, "trip_period", rid=tp["id"], version=3, period=PAST, deleted=True)), "storniert")
    # Fahrt im abgeschlossenen Monat: anlegen nur mit Begründung, ändern nie, stornieren mit Begründung
    t = make(w, "trip", period=PAST)
    rejected(client, eop(t), "Begründung")
    assert one(client, eop(t, reason="Nachtrag vergessen"))["status"] == "applied"
    rejected(client, eop(make(w, "trip", rid=t["id"], version=2, period=PAST), reason="Korrektur km-Stand"),
             "Monat abgeschlossen")
    rejected(client, eop(make(w, "trip", rid=t["id"], version=2, period=MONTH), reason="Monat verschoben"),
             "Monat abgeschlossen")
    rejected(client, eop(make(w, "trip", rid=t["id"], version=2, period=PAST, deleted=True)), "Begründung")
    assert one(client, eop(make(w, "trip", rid=t["id"], version=2, period=PAST, deleted=True),
                           reason="Doppelt erfasst"))["status"] == "applied"
    # offene Fahrt in einen abgeschlossenen Monat verschieben: nur mit Begründung
    o = make(w, "trip")
    assert one(client, eop(o))["status"] == "applied"
    rejected(client, eop(make(w, "trip", rid=o["id"], version=2, period=PAST)), "Begründung")
    assert one(client, eop(make(w, "trip", rid=o["id"], version=2, period=PAST),
                           reason="Datum korrigiert"))["status"] == "applied"
    # anderer Monat bzw. anderes Fahrzeug: frei
    assert one(client, eop(make(w, "trip", period=LAST)))["status"] == "applied"
    assert one(client, eop(make(w, "trip", period=PAST, vehicle="B")))["status"] == "applied"


def test_signature_author_and_format_failures(enc, client):
    w, A = enc, enc.a
    rejected(client, eop(make(w, "trip", who="writer")), "Autor")
    bad = make(w, "trip")
    ct = bytearray(cv.unb64(bad["parts"]["core"]["ct"]))
    ct[0] ^= 1
    bad["parts"]["core"]["ct"] = cv.b64(bytes(ct))
    rejected(client, eop(bad), "Signatur ungültig")
    rejected(client, eop(make(w, "trip", core=[kid(f"veh.{A}", 2)])), "Generation")
    rejected(client, eop(make(w, "trip", who="writer", detail=[kid(f"shr.{A}.gast-1")])), "nicht zugeteilt",
             who="writer")
    rejected(client, eop(make(w, "trip", vehicle=uid(), core=[kid(f"veh.{A}")])), "core")
    rejected(client, eop(make(w, "tax_param")), "Webfrontend")
    # Elternverweise in meta
    m_a, m_b = make(w, "maintenance"), make(w, "maintenance", vehicle="B")
    assert status_of(push(client, eop(m_a), eop(m_b))) == ["applied", "applied"]
    rejected(client, eop(make(w, "maintenance_item")), "meta.maintenance_id fehlt")
    rejected(client, eop(make(w, "maintenance_item"), meta={"maintenance_id": m_b["id"]}), "vehicle passt nicht")
    rejected(client, eop(make(w, "maintenance_item"), meta={"maintenance_id": uid()}), "fehlt")
    rejected(client, eop(make(w, "fuel"), meta={"maintenance_id": m_a["id"]}), "nicht erlaubt")
    rejected(client, eop(make(w, "attachment"), meta={"blob_size": 10}), "nur zusammen")
    assert one(client, eop(make(w, "maintenance_item"), meta={"maintenance_id": m_a["id"]}))["status"] == "applied"
    r = client.post(f"{T}/sync", json={"ops": [eop(make(w, "fuel"), meta={"x": 1})]}, headers=ADMIN)
    assert r.status_code == 422
    # Klartext an ein verschlüsseltes Fahrzeugbuch: ganze Anfrage 409, nichts gespeichert
    plain = op("fuel", uid(), {"vehicle_id": A, "date": "2026-11-01", "km": 1, "liters": 1, "price_total": 1})
    for ops in ([plain], [eop(make(w, "fuel")), plain], [{**eop(make(w, "fuel")), "data": {"km": 1}}]):
        r = client.post(f"{T}/sync", json={"ops": ops}, headers=ADMIN)
        assert r.status_code == 409 and r.json()["detail"] == e2e_sync.PLAINTEXT_REJECTED
    # Umschlag an ein Klartext-Fahrzeugbuch
    other = bearer_token(groups=["/fahrzeugbuch/klartext"])
    r = client.post("/api/t/klartext/sync", json={"ops": [eop(make(w, "fuel"))]}, headers=other)
    assert r.status_code == 409 and r.json()["detail"] == e2e_sync.ENVELOPE_REJECTED
    assert verify(client)["ok"]


# ---------- Belegdateien ----------
def test_encrypted_attachment_blob(enc, client):
    w = enc
    fuel = make(w, "fuel")
    blob = os.urandom(333)
    sha = hashlib.sha256(blob).hexdigest()
    att, bare = make(w, "attachment"), make(w, "attachment")
    meta = {"fuel_id": fuel["id"], "blob_sha256": sha, "blob_size": len(blob)}
    res = push(client, eop(fuel), eop(att, meta=meta), eop(bare, meta={"fuel_id": fuel["id"]}))
    assert status_of(res) == ["applied"] * 3
    url = f"{T}/attachments/{att['id']}/blob"
    octet = {**ADMIN, "Content-Type": "application/octet-stream"}
    assert client.put(url, content=blob, headers={**ADMIN, "Content-Type": "image/jpeg"}).status_code == 415
    assert client.put(url, content=os.urandom(333), headers=octet).status_code == 422
    assert client.put(url, content=blob, headers=octet).status_code == 201
    assert client.put(url, content=blob, headers=octet).status_code == 200            # idempotent
    assert client.put(f"{T}/attachments/{bare['id']}/blob", content=blob, headers=octet).status_code == 409
    r = client.get(url, headers=ADMIN)
    assert r.status_code == 200 and r.content == blob
    assert r.headers["content-type"] == "application/octet-stream" and ".bin" in r.headers["content-disposition"]
    assert client.get(url, headers=GUEST).content == blob                              # Tankvorgang von A: geteilt
    rejected(client, eop(make(w, "attachment", rid=att["id"], version=2),
                         meta={**meta, "blob_sha256": "0" * 64}), "unveränderlich")
    assert one(client, eop(make(w, "attachment", rid=att["id"], version=2), meta=meta))["status"] == "applied"
    result = verify(client)
    assert result["ok"] and result["blobs_checked"] == 1


# ---------- ohne Schlüssel: 428 / weiterhin verfügbare Endpunkte ----------
def test_content_endpoints_require_keys(enc, client):
    w, A = enc, enc.a
    t = make(w, "trip")
    push(client, eop(t))
    gets = [f"{T}/vehicles", f"{T}/vehicles/{A}/stats", f"{T}/vehicles/{A}/report.pdf",
            f"{T}/vehicles/{A}/trips/check?month={LAST}", f"{T}/vehicles/{A}/logbook.pdf",
            f"{T}/vehicles/{A}/trips.csv", f"{T}/vehicles/{A}/year-report", f"{T}/vehicles/{A}/year-report.pdf",
            f"{T}/history/trip/{t['id']}", f"{T}/activity"]
    for path in gets:
        for who in (ADMIN, GUEST):
            r = client.get(path, headers=who)
            assert r.status_code == 428 and r.json()["detail"] == KEYS_MISSING, (path, r.text)
    r = client.post(f"{T}/vehicles/{A}/periods/{LAST}/close", json={}, headers=ADMIN)
    assert r.status_code == 428 and r.json()["detail"] == KEYS_MISSING
    # KI: Klartext kommt im Body (vom Client entschlüsselt) → kein 501/428 mehr, nur Validierung
    for path in (f"{T}/trips/suggest", f"{T}/scan"):
        assert client.post(path, json={}, headers=ADMIN).status_code in (422, 503), path   # 503: kein LLM
    for path in (f"{T}/audit/verify", f"{T}/audit/anchors", f"{T}/members",
                 "/api/v2/crypto/tenants/privat/grants", "/api/v2/e2e/tenants/privat/migration"):
        assert client.get(path, headers=ADMIN).status_code == 200, path
    me = client.get("/api/me", headers=GUEST).json()
    assert me["shared_vehicles"] == [{"tenant": "privat", "tenant_name": "privat", "vehicle_id": A,
                                      "vehicle_name": None, "role": "write"}]


# ---------- Umpacken ----------
def _wrap(w, env, part, level_kid, dek):
    blob = cv.seal(lk(w, level_kid), dek, cv.dek_aad("privat", env["type"], env["id"], env["version"], part,
                                                     level_kid))
    return {"kid": level_kid, "n": cv.b64(blob[:cv.NONCE_LEN]), "ct": cv.b64(blob[cv.NONCE_LEN:])}


def test_rewrap_verified_with_request_keys(enc, client):
    w, A = enc, enc.a
    read, priv, shr = kid("read"), kid("priv"), kid(f"shr.{A}.gast-1")
    dek = os.urandom(32)
    t = make(w, "trip", detail=[read, shr], deks={"detail": dek})
    push(client, eop(t))
    with SessionLocal() as db:
        seq = db.get(models.Trip, t["id"]).last_seq
    new = [_wrap(w, t, "detail", read, dek)]
    body = {"items": [{"seq": seq, "part": "detail", "wraps": new}]}
    keys = keys_header(pairs=[(read, lk(w, read))])
    assert client.post(R, json=body, headers=ADMIN).status_code == 403                         # ohne Schlüssel
    assert client.post(R, json=body, headers={**GUEST, "Odovio-Keys": keys_header(sub="gast-1")}).status_code == 403
    assert client.post(R, json=body, headers=READER).status_code == 403
    wrong = {"items": [{"seq": seq, "part": "detail", "wraps": [_wrap(w, t, "detail", read, os.urandom(32))]}]}
    r = client.post(R, json=wrong, headers={**ADMIN, "Odovio-Keys": keys})
    assert r.status_code == 422 and "Inhaltsschlüssel" in r.json()["detail"]
    unseen = {"items": [{"seq": seq, "part": "detail", "wraps": [_wrap(w, t, "detail", priv, dek)]}]}
    assert client.post(R, json=unseen, headers={**ADMIN, "Odovio-Keys": keys}).status_code == 403
    level = {"items": [{"seq": seq, "part": "detail", "wraps": [_wrap(w, t, "detail", kid(f"veh.{A}"), dek)]}]}
    pairs = [(read, lk(w, read)), (kid(f"veh.{A}"), lk(w, kid(f"veh.{A}")))]
    r = client.post(R, json=level, headers={**ADMIN, "Odovio-Keys": keys_header(pairs=pairs)})
    assert r.status_code == 422 and "read oder priv" in r.json()["detail"]
    other_part = {"items": [{"seq": seq, "part": "core", "wraps": new}]}
    assert client.post(R, json=other_part, headers={**ADMIN, "Odovio-Keys": keys}).status_code == 422
    cursor = client.get(f"{T}/changes", headers=ADMIN).json()["cursor"]
    assert client.get(f"{T}/changes", params={"since": cursor}, headers=ADMIN).json()["trips"] == []
    r = client.post(R, json=body, headers={**ADMIN, "Odovio-Keys": keys})
    assert r.status_code == 200 and r.json() == {"rewrapped": 1, "current": 1}
    with SessionLocal() as db:
        row = db.get(models.Trip, t["id"])
        assert json.loads(row.env)["parts"]["detail"]["wraps"] == new
        assert json.loads(db.get(models.RevisionWraps, (row.tenant_id, seq)).wraps)["detail"] == new
        # aktueller Stand: technische Revision «rewrap» (gleiche Version, gleicher Umschlag ohne wraps) → last_seq
        assert row.last_seq > seq and row.version == 1
        rev = db.scalar(select(models.Revision).where(models.Revision.tenant_id == row.tenant_id,
                                                      models.Revision.seq == row.last_seq))
        assert (rev.action, rev.entity_id, rev.version) == ("rewrap", t["id"], 1)
        assert json.loads(db.get(models.RevisionWraps, (row.tenant_id, row.last_seq)).wraps)["detail"] == new
    # andere Geräte: ab dem bisherigen Cursor kommt der Eintrag mit den neuen wraps erneut
    again = client.get(f"{T}/changes", params={"since": cursor}, headers=ADMIN).json()["trips"]
    assert [x["id"] for x in again] == [t["id"]] and again[0]["env"]["parts"]["detail"]["wraps"] == new
    pulled = {x["id"]: x for x in client.get(f"{T}/changes", headers=ADMIN).json()["trips"]}[t["id"]]["env"]
    assert cv.open_part(pulled, "detail", level_keys={read: lk(w, read)}) == json.dumps(
        {"part": "detail", "typ": "trip"}).encode()
    assert verify(client)["ok"]                         # Hash-Kette/Signatur unberührt
    # ältere Revision: nur revision_wraps, Fachzeile unverändert
    push(client, eop(make(w, "trip", rid=t["id"], version=2, detail=[read])))
    r = client.post(R, json=body, headers={**ADMIN, "Odovio-Keys": keys})
    assert r.status_code == 200 and r.json() == {"rewrapped": 1, "current": 0}


def test_rewrap_only_for_encrypted_tenants(request, client):
    w = request.getfixturevalue("vault")
    body = {"items": [{"seq": 1, "part": "detail", "wraps": [{"kid": kid("read"), "n": "AA", "ct": "AA"}]}]}
    r = client.post(R, json=body, headers={**ADMIN, "Odovio-Keys": keys_header(pairs=[(kid("read"),
                                                                                      lk(w, kid("read")))])})
    assert r.status_code == 409


# ---------- Integrität ----------
def test_integrity_detects_envelope_tampering(enc, client):
    w = enc
    t, f = make(w, "trip"), make(w, "fuel")
    push(client, eop(t), eop(f))
    assert verify(client)["ok"]

    def tamper(fn, match):
        with SessionLocal() as db:
            row = db.get(models.Trip, t["id"])
            saved = {c: getattr(row, c) for c in ("env", "period", "start_at")}
            fn(row)
            db.commit()
        result = verify(client)
        assert not result["ok"] and any(match in p for p in result["problems"]), result["problems"]
        with SessionLocal() as db:
            row = db.get(models.Trip, t["id"])
            for c, v in saved.items():
                setattr(row, c, v)
            db.commit()
        assert verify(client)["ok"]

    def swap_ct(row):
        env = json.loads(row.env)
        env["parts"]["detail"]["ct"] = f["parts"]["core"]["ct"]
        row.env = json.dumps(env)

    def resign(row):                    # neu signiert (Schlüssel des Verwalters), aber nicht im Journal
        env = make(w, "trip", rid=t["id"])
        row.env = json.dumps(env)

    tamper(swap_ct, "weicht von Revision")
    tamper(resign, "weicht von Revision")
    def plaintext(row):                 # an der Sperre (app.vault_guard) vorbei, direkt per SQL
        object_session(row).execute(update(models.Trip).where(models.Trip.id == row.id)
                                    .values(start_at="2026-01-01T08:00:00+01:00"))

    with SessionLocal() as db:          # über das ORM verweigert die Sperre den Klartext
        db.get(models.Trip, t["id"]).start_at = "2026-01-01T08:00:00+01:00"
        with pytest.raises(PlaintextWrite):
            db.commit()
    tamper(plaintext, "Klartext neben dem Umschlag")
    tamper(lambda row: setattr(row, "period", PAST), "Metadaten")
    tamper(lambda row: setattr(row, "env", "kaputt"), "unlesbar")
