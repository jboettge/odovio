"""Verschlüsselung Variante B, Phase 2b-1: Umstellung eines Klartext-Fahrzeugbuchs (app.e2e_migration) – Start,
Schreibschutz während der Umstellung, Export, Batch mit Stufenregeln, Austausch der Belegdatei, Abschluss/Abbruch;
danach Sync mit Umschlägen, Integrität und die bewusst verbleibenden Klartext-Revisionen (docs/KONZEPT-E2E.md 0.8)."""
import hashlib
import json
import os

import pytest
from sqlalchemy import select

from app import crypto_v1 as cv
from app import e2e_sync, models
from app.db import SessionLocal
from app.vault import KEYS_MISSING

from .conftest import T, op, sync, uid
from .test_e2e_infra import (  # noqa: F401  (Fixtures)
    ADMIN,
    GUEST,
    WRITER,
    bootstrap,
    kc,
    server_master,
    vault,
    world,
)
from .test_e2e_sync import ADMIN_WEB, CORE_ONLY, LAST, MONTH, M, eop, kid, make, one, rejected, verify

JPEG = b"\xff\xd8\xff\xe0" + os.urandom(500)


def trip(vid, day, **kw):
    return {"vehicle_id": vid, "start_at": f"{LAST}-{day:02d}T08:00:00+01:00",
            "end_at": f"{LAST}-{day:02d}T09:00:00+01:00", "km_start": 100 * day, "km_end": 100 * day + 20,
            "category": "business", "purpose": "Kundentermin", "status": "confirmed", **kw}


@pytest.fixture
def plain(request, client, monkeypatch, tmp_path):
    """Klartext-Bestand aller Typen; Fahrt des Gasts (Freigabe A), Privatfahrt, privater Ort, Beleg mit Datei,
    abgeschlossener Monat LAST für A."""
    monkeypatch.setenv("ATTACHMENT_DIR", str(tmp_path / "attachments"))
    w = request.getfixturevalue("vault")
    A, B = w.a, w.b
    ids = w.ids = {k: uid() for k in ("place", "customer", "rule", "tax", "art_a", "art", "odo", "maint", "item",
                                      "mat", "fuel", "att", "trip", "private", "guest")}
    res = sync(client, op("place", ids["place"], {"name": "Zuhause", "kind": "home", "private": True}),
               op("customer", ids["customer"], {"name": "Muster AG"}),
               op("purpose_rule", ids["rule"], {"result_category": "business"}),
               op("material_article", ids["art_a"], {"name": "Öl 5W30", "vehicle_id": A}),
               op("material_article", ids["art"], {"name": "Scheibenwischer"}),
               op("odometer", ids["odo"], {"vehicle_id": B, "date": f"{LAST}-02", "km": 5000}),
               op("maintenance", ids["maint"], {"vehicle_id": A, "date": f"{LAST}-03", "title": "Service"}),
               op("maintenance_item", ids["item"], {"maintenance_id": ids["maint"], "label": "Öl"}),
               op("maintenance_material", ids["mat"], {"maintenance_id": ids["maint"], "name": "Öl", "quantity": 4}),
               op("fuel", ids["fuel"], {"vehicle_id": A, "date": f"{LAST}-04", "km": 900, "liters": 40,
                                        "price_total": 80}),
               op("attachment", ids["att"], {"fuel_id": ids["fuel"], "kind": "receipt", "mime": "image/jpeg",
                                             "sha256": hashlib.sha256(JPEG).hexdigest(), "size": len(JPEG)}),
               op("trip", ids["trip"], trip(A, 5)),
               op("trip", ids["private"], trip(A, 6, category="private", purpose=None)),
               headers=ADMIN)
    assert {r["status"] for r in res["results"]} == {"applied"}, res
    assert sync(client, op("tax_param", ids["tax"], {"year": 2026, "scope": "tenant", "key": "km_rate",
                                                     "value": 0.7}), headers=ADMIN_WEB)["results"][0]["status"] == \
        "applied"
    assert sync(client, op("trip", ids["guest"], trip(A, 7)), headers=GUEST)["results"][0]["status"] == "applied"
    r = client.put(f"{T}/attachments/{ids['att']}/blob", content=JPEG,
                   headers={**ADMIN, "Content-Type": "image/jpeg"})
    assert r.status_code == 201, r.text
    r = client.post(f"{T}/vehicles/{A}/periods/{LAST}/close", json={"force": True, "reason": "Abschluss im Test"},
                    headers=ADMIN)
    assert r.status_code == 200, r.text
    w.period = r.json()["period"]["id"]
    return w


def export_all(client, limit=5) -> list[tuple[str, dict]]:
    from app.sync import CHANGE_KEYS
    out, cursor = [], 0
    while True:
        r = client.get(f"{M}/export", params={"cursor": cursor, "limit": limit}, headers=ADMIN)
        assert r.status_code == 200, r.text
        page = r.json()
        out += [(e, row) for e, key in CHANGE_KEYS.items() for row in page[key]]
        cursor = page["cursor"]
        if not page["has_more"]:
            return out


def envelope_for(w, entity, row, **override):
    exp = row["expect"]
    core = [kid(f"veh.{exp['vehicle']}")] if entity in CORE_ONLY or entity == "trip" else None
    detail = None
    if entity not in CORE_ONLY:
        detail = [kid(exp["detail"])] + ([kid(exp["shr"])] if exp["shr"] else []) + \
            ([kid(f"veh.{exp['vehicle']}")] if exp["veh"] else [])
    args = {"rid": row["id"], "version": row["version"], "deleted": row["deleted"], "vehicle": exp["vehicle"],
            "period": exp["period"], "core": core, "detail": detail, **override}
    return make(w, entity, **args)


def item_for(w, entity, row, cipher=None, **override):
    out = {"entity": entity, "id": row["id"], "env": envelope_for(w, entity, row, **override)}
    if cipher is not None:
        out["blob"] = {"sha256": hashlib.sha256(cipher).hexdigest(), "size": len(cipher)}
    return out


def batch(client, *items, expect=200):
    r = client.post(f"{M}/batch", json={"items": list(items)}, headers=ADMIN)
    assert r.status_code == expect, r.text
    return r.json()


def test_full_migration(plain, client):
    w, A, ids = plain, plain.a, plain.ids
    st = client.get(M, headers=ADMIN).json()
    assert st["mode"] == "plain" and st["converted"] == {} and sum(st["pending"].values()) == 18
    assert client.post(f"{M}/start", headers=WRITER).status_code == 403
    # neues Fahrzeug ohne Schlüssel → Start verweigert, nennt die fehlende Stufe
    c = uid()
    sync(client, op("vehicle", c, {"name": "C", "initial_km": 0}), headers=ADMIN)
    r = client.post(f"{M}/start", headers=ADMIN)
    assert r.status_code == 409 and r.json()["detail"]["missing"] == [f"veh.{c}"]
    bootstrap(client, w, f"veh.{c}")
    r = client.post(f"{M}/start", headers=ADMIN)
    assert r.status_code == 200 and r.json()["mode"] == "migrating", r.text
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 409

    # schreibgeschützt während der Umstellung (lesen der Belegdatei bleibt möglich: Export)
    r = client.post(f"{T}/sync", json={"ops": [op("customer", uid(), {"name": "X"})]}, headers=ADMIN)
    assert r.status_code == 423
    for path in (f"{T}/changes", f"{T}/vehicles", f"{T}/vehicles/{A}/stats", f"{T}/activity"):
        assert client.get(path, headers=ADMIN).status_code == 423, path
    blob_url = f"{T}/attachments/{ids['att']}/blob"
    assert client.put(blob_url, content=JPEG, headers={**ADMIN, "Content-Type": "image/jpeg"}).status_code == 423
    assert client.get(blob_url, headers=ADMIN).content == JPEG
    assert client.get(f"{M}/export", headers=WRITER).status_code == 403

    rows = export_all(client)
    assert len(rows) == 19
    by_id = {row["id"]: (entity, row) for entity, row in rows}
    assert "env" not in by_id[ids["trip"]][1] and by_id[ids["trip"]][1]["purpose"] == "Kundentermin"
    assert by_id[ids["private"]][1]["expect"] == {"vehicle": A, "period": LAST, "detail": "priv", "shr": None,
                                                  "veh": False}
    assert by_id[ids["guest"]][1]["expect"]["shr"] == f"shr.{A}.gast-1"
    assert by_id[ids["att"]][1]["expect"]["vehicle"] == A and by_id[ids["att"]][1]["blob_present"] is True
    assert by_id[ids["art_a"]][1]["expect"]["veh"] is True and by_id[ids["art"]][1]["expect"]["vehicle"] is None
    assert by_id[ids["place"]][1]["expect"]["detail"] == "priv"
    assert by_id[w.period][1]["expect"]["period"] == LAST

    def item(key, **kw):
        entity, row = by_id[ids.get(key, key)]
        return item_for(w, entity, row, **kw)

    cipher = cv.seal(os.urandom(32), JPEG, cv.T("odovio-v1 blob", "privat", ids["att"]))
    # Ablehnungen (alles oder nichts: der gültige erste Eintrag wird nicht übernommen)
    for bad, match in ((item("private", detail=[kid("read")]), "Privatsphäre"),
                       (item("guest", detail=[kid("read")]), "shr"),
                       (item("trip", period=MONTH), "period"),
                       (item("trip", version=99), "version"),
                       (item("art_a", detail=[kid("read")]), "Fahrzeugschlüssel"),
                       (item("att"), "blob"),
                       (item("odo", vehicle=A, core=[kid(f"veh.{A}")]), "vehicle"),
                       ({**item("customer"), "entity": "place", "id": ids["place"]}, "Typ")):
        r = client.post(f"{M}/batch", json={"items": [item("customer"), bad]}, headers=ADMIN)
        assert r.status_code == 422 and r.json()["detail"].startswith("Eintrag 2:") and match in r.json()["detail"], \
            (match, r.text)
    assert client.get(M, headers=ADMIN).json()["converted"] == {}
    assert client.post(f"{M}/batch", json={"items": [item("customer")]}, headers=WRITER).status_code == 403

    # Abbruch, solange nichts umgestellt ist → wieder Klartext (und Schreiben möglich), dann erneut starten
    assert client.post(f"{M}/abort", headers=ADMIN).json() == {"mode": "plain"}
    assert sync(client, op("customer", uid(), {"name": "Nach Abbruch"}), headers=ADMIN)["results"][0]["status"] \
        == "applied"
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 200
    rows = export_all(client, limit=100)
    by_id = {row["id"]: (entity, row) for entity, row in rows}
    items = [item(k, cipher=cipher) if k == ids["att"] else item(k) for k in by_id]
    first, rest = items[:7], items[7:]
    assert batch(client, *first) == {"converted": 7, "unchanged": 0}
    assert batch(client, *first, *rest) == {"converted": len(rest), "unchanged": 7}
    again = item("customer")
    r = client.post(f"{M}/batch", json={"items": [again]}, headers=ADMIN)
    assert r.status_code == 409                                                # anderer Umschlag
    assert export_all(client) == []

    # Belegdatei noch im Klartext → Abschluss verweigert; Abbruch nicht mehr möglich
    r = client.post(f"{M}/finish", headers=ADMIN)
    assert r.status_code == 409 and r.json()["detail"]["blobs_pending"] == 1 and r.json()["detail"]["pending"] == {}
    r = client.post(f"{M}/abort", headers=ADMIN)
    assert r.status_code == 409 and r.json()["detail"]["converted"]["trip"] == 3
    mb = f"{M}/attachments/{ids['att']}/blob"
    assert client.post(mb, content=os.urandom(len(cipher)), headers=ADMIN).status_code == 422
    assert client.post(f"{M}/attachments/{uid()}/blob", content=cipher, headers=ADMIN).status_code == 404
    assert client.post(mb, content=cipher, headers=ADMIN).json() == {"stored": True, "existing": False}
    assert client.post(mb, content=cipher, headers=ADMIN).json() == {"stored": True, "existing": True}
    r = client.post(f"{M}/finish", headers=ADMIN)
    assert r.status_code == 200 and r.json()["mode"] == "encrypted", r.text
    assert sum(r.json()["converted"].values()) == 20
    assert client.post(f"{M}/abort", headers=ADMIN).status_code == 409
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 409

    # danach: Umschläge im Pull, Chiffrat als Datei, Klartext abgelehnt, Auswertungen ohne Schlüssel 428, Integrität OK
    ch = client.get(f"{T}/changes", headers=ADMIN).json()
    trips = {t["id"]: t for t in ch["trips"]}
    assert trips[ids["trip"]]["env"] == by_id_env(rows, ids["trip"], items) and trips[ids["trip"]]["period"] == LAST
    assert all("purpose" not in t for t in ch["trips"])
    assert client.get(blob_url, headers=ADMIN).content == cipher
    r = client.post(f"{T}/sync", json={"ops": [op("customer", uid(), {"name": "X"})]}, headers=ADMIN)
    assert r.status_code == 409 and r.json()["detail"] == e2e_sync.PLAINTEXT_REJECTED
    r = client.get(f"{T}/vehicles/{A}/stats", headers=ADMIN)
    assert r.status_code == 428 and r.json()["detail"] == KEYS_MISSING
    result = verify(client)
    assert result["ok"] and result["blobs_checked"] == 1, result
    # abgeschlossener Monat aus dem Klartext-Zeitraum sperrt weiter (Metadaten trip_periods.month)
    rejected(client, eop(make(w, "trip", period=LAST)), "Begründung")
    t2 = make(w, "trip", rid=ids["trip"], version=by_id[ids["trip"]][1]["version"] + 1, period=LAST)
    rejected(client, eop(t2, reason="Korrektur nach Umstellung"), "Monat abgeschlossen")
    assert one(client, eop(make(w, "customer", rid=ids["customer"], version=2)))["status"] == "applied"

    with SessionLocal() as db:
        tid = db.scalar(select(models.Tenant.id).where(models.Tenant.slug == "privat"))
        revs = db.scalars(select(models.Revision).where(models.Revision.tenant_id == tid)
                          .order_by(models.Revision.seq)).all()
        crypto = [(r.action, json.loads(r.data)["mode"]) for r in revs if r.entity == "tenant_crypto"]
        assert crypto == [("start", "migrating"), ("abort", "plain"), ("start", "migrating"),
                          ("finish", "encrypted")]
        enc = [r for r in revs if r.action == "encrypt"]
        assert len(enc) == 20 and all("wraps" not in r.data for r in enc)
        # Grenze der Umstellung (Konzept 0.8): frühere Klartext-Revisionen bleiben unverändert im Journal
        old = [r for r in revs if r.entity == "trip" and r.entity_id == ids["trip"] and r.action == "create"]
        assert json.loads(old[0].data)["purpose"] == "Kundentermin"
        row = db.get(models.Trip, ids["trip"])
        assert (row.purpose, row.start_at, row.vehicle_id, row.period) == (None, None, A, LAST)
        att = db.get(models.Attachment, ids["att"])
        assert (att.mime, att.sha256, att.size) == (None, hashlib.sha256(cipher).hexdigest(), len(cipher))
        assert db.get(models.BlobCheck, ids["att"]).sha256 == att.sha256


def by_id_env(rows, rid, items):
    return next(i["env"] for i in items if i["id"] == rid)


def test_activity_label_after_abort(plain, client):
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 200
    assert client.post(f"{M}/abort", headers=ADMIN).status_code == 200
    texts = [i["summary"] for i in client.get(f"{T}/activity", headers=ADMIN).json()["items"][:2]]
    assert texts == ["Verschlüsselung abgebrochen", "Verschlüsselung gestartet"]
    assert verify(client)["ok"]


def test_migration_requires_admin_account_and_plain_mode(request, client):
    request.getfixturevalue("vault")
    assert client.post(f"{M}/finish", headers=ADMIN).status_code == 409             # keine Umstellung
    assert client.post(f"{M}/abort", headers=ADMIN).status_code == 409
    assert client.get(f"{M}/export", headers=ADMIN).status_code == 409
    assert client.post(f"{M}/start", headers=GUEST).status_code == 403
    assert client.get(M, headers=GUEST).status_code == 403
    other = {"Authorization": ADMIN["Authorization"]}
    r = client.post("/api/v2/e2e/tenants/firma/migration/start", headers=other)
    assert r.status_code == 403
