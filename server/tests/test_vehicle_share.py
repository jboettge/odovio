"""Fahrzeug teilen (docs/FAHRZEUG-TEILEN.md): Einladungen (QR), Fahrzeugfreigaben, Fahrzeug-Scope.

Szenario: Mandant «privat»; Verwalter user-1 (Gruppe …/privat/admin) teilt Fahrzeug A mit Gast (gast-1, kein
Mitglied); Fahrzeug B bleibt privat. IDOR-Tests: fremde Fahrzeuge, Orte, Kunden, Regeln, Belege, Verlauf."""
import datetime as dt
import hashlib
import json
from types import SimpleNamespace

import pytest
from sqlalchemy import select, text

from app import attachments, logfilter, models, security
from app.db import SessionLocal, engine

from .conftest import WEB_CLIENT_ID, T, bearer_token, op, sync, uid

ADMIN = bearer_token(groups=["/fahrzeugbuch/privat/admin"], name="Vera Verwalterin")
WRITER = bearer_token(groups=["/fahrzeugbuch/privat"], sub="user-2", preferred_username="walter")
READER = bearer_token(groups=["/fahrzeugbuch/privat/lesen"], sub="user-3", preferred_username="treuhand")
GUEST = bearer_token(sub="gast-1", groups=[], preferred_username="gast", name="Gast Muster")
GUEST2 = bearer_token(sub="gast-2", groups=[], preferred_username="gast2")
STRANGER = bearer_token(sub="fremd-1", groups=[], preferred_username="fremd")
NOT_SHARED = "Nicht freigegeben (Fahrzeugfreigabe)"
JPEG = b"\xff\xd8\xff\xe0" + b"\x01" * 1500


@pytest.fixture(autouse=True)
def blob_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("ATTACHMENT_DIR", str(tmp_path / "attachments"))
    monkeypatch.delenv("N8N_WEBHOOK_URL", raising=False)
    monkeypatch.delenv("PUBLIC_URL", raising=False)
    attachments.clear_hash_cache()
    yield
    attachments.clear_hash_cache()


def statuses(res):
    return [r["status"] for r in res["results"]]


def errors(res):
    return [r.get("error") for r in res["results"]]


def applied(client, *ops, headers=ADMIN):
    res = sync(client, *ops, headers=headers)
    assert statuses(res) == ["applied"] * len(ops), res
    return res


def invite(client, vid, role="write", headers=ADMIN, expect=201, **body):
    r = client.post(f"{T}/vehicles/{vid}/invites", json={"role": role, **body}, headers=headers)
    assert r.status_code == expect, r.text
    return r.json()


def accept(client, token, headers=GUEST, expect=200):
    r = client.post(f"/api/invites/{token}/accept", headers=headers)
    assert r.status_code == expect, r.text
    return r.json()


def share(client, vid, role="write", headers=GUEST):
    return accept(client, invite(client, vid, role)["token"], headers=headers)


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def trip_data(vid, **kw):
    return {"vehicle_id": vid, "start_at": "2026-11-20T08:00:00+01:00", "end_at": "2026-11-20T08:30:00+01:00",
            "km_start": 10000, "km_end": 10025, "category": "business", "status": "confirmed", **kw}


@pytest.fixture
def world(client):
    """Fahrzeuge A (geteilt) und B, Stammdaten, Fahrten/Tankvorgänge/Wartungen/Belege beider Fahrzeuge."""
    w = SimpleNamespace(a=uid(), b=uid(), place=uid(), customer=uid(), rule=uid(), article=uid(),
                        trip_a=uid(), trip_b=uid(), fuel_a=uid(), fuel_b=uid(), maint_a=uid(), maint_b=uid(),
                        item_a=uid(), mat_a=uid(), att_a=uid(), att_b=uid(), att_odo_b=uid())
    applied(client,
            op("vehicle", w.a, {"name": "Golf", "plate": "ZH 1", "initial_km": 10000, "purchase_price": 30000}),
            op("vehicle", w.b, {"name": "Tesla", "plate": "ZH 2", "initial_km": 5000}),
            op("customer", w.customer, {"name": "Kunde AG"}),
            op("place", w.place, {"name": "Büro Kunde", "kind": "customer", "lat": 47.37, "lon": 8.54,
                                  "customer_id": w.customer}),
            op("purpose_rule", w.rule, {"result_category": "business", "result_purpose": "Kundenbesuch",
                                        "to_place_id": w.place}),
            op("material_article", w.article, {"name": "Öl 5W30", "unit_price": 12.5}))
    applied(client,
            op("trip", w.trip_a, trip_data(w.a, purpose="Geheimes Projekt", customer_id=w.customer,
                                           end_place_id=w.place, start_label="Zuhause", end_label="Kunde AG",
                                           note="Notiz Verwalterin", track_hash="a" * 64)),
            op("trip", w.trip_b, trip_data(w.b, purpose="Fahrt mit B", km_start=5000, km_end=5010)),
            op("fuel", w.fuel_a, {"vehicle_id": w.a, "date": "2026-11-21", "km": 10030, "liters": 40.0,
                                  "price_total": 70.0}),
            op("fuel", w.fuel_b, {"vehicle_id": w.b, "date": "2026-11-21", "km": 5020, "liters": 10.0,
                                  "price_total": 20.0}),
            op("maintenance", w.maint_a, {"vehicle_id": w.a, "date": "2026-11-22", "title": "Service"}),
            op("maintenance", w.maint_b, {"vehicle_id": w.b, "date": "2026-11-22", "title": "Service B"}))
    applied(client,
            op("maintenance_item", w.item_a, {"maintenance_id": w.maint_a, "label": "Öl"}),
            op("maintenance_material", w.mat_a, {"maintenance_id": w.maint_a, "name": "Öl 5W30", "quantity": 4,
                                                 "article_id": w.article}),
            op("attachment", w.att_a, {"fuel_id": w.fuel_a, "kind": "receipt", "sha256": sha(JPEG),
                                       "mime": "image/jpeg", "size": len(JPEG)}),
            op("attachment", w.att_b, {"fuel_id": w.fuel_b, "kind": "receipt", "sha256": sha(JPEG),
                                       "mime": "image/jpeg", "size": len(JPEG)}),
            op("attachment", w.att_odo_b, {"vehicle_id": w.b, "kind": "odometer", "sha256": sha(JPEG),
                                           "mime": "image/jpeg", "size": len(JPEG)}))
    for aid in (w.att_a, w.att_b):
        r = client.put(f"{T}/attachments/{aid}/blob", content=JPEG, headers={**ADMIN, "Content-Type": "image/jpeg"})
        assert r.status_code == 201, r.text
    return w


# ---------- Einladungen ----------
def test_invite_accept_flow(client, world):
    w = world
    inv = invite(client, w.a, "write")
    token = inv["token"]
    assert len(token) == 43 and set(token) <= set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    assert inv["url"] == f"https://www.odovio.ch/einladung/{token}"
    assert inv["role"] == "write" and inv["vehicle"] == {"id": w.a, "name": "Golf", "plate": "ZH 1"}
    expires = dt.datetime.fromisoformat(inv["expires_at"])
    assert dt.timedelta(days=6, hours=23) < expires - dt.datetime.now(dt.UTC) <= dt.timedelta(days=7)
    # nur der Hash ist gespeichert – der Token steht nirgends in der DB (auch nicht im Journal)
    with SessionLocal() as s:
        row = s.get(models.VehicleInvite, inv["id"])
        assert row.token_hash == sha(token.encode())
        revs = [r.data for r in s.scalars(select(models.Revision).where(models.Revision.entity == "vehicle_share"))]
    assert revs and all(token not in r and row.token_hash not in r for r in revs)
    listed = client.get(f"{T}/vehicles/{w.a}/invites", headers=ADMIN).json()
    assert listed == [{"id": inv["id"], "role": "write", "created_at": listed[0]["created_at"],
                       "expires_at": inv["expires_at"], "created_by": "jakob"}]

    prev = client.get(f"/api/invites/{token}", headers=GUEST).json()
    assert prev == {"id": inv["id"], "tenant": {"slug": "privat", "name": "privat"},
                    "vehicle": {"id": w.a, "name": "Golf", "plate": "ZH 1"}, "role": "write",
                    "expires_at": inv["expires_at"], "already": None, "key_blob": None}
    assert accept(client, token) == {"tenant": "privat", "vehicle_id": w.a, "role": "write"}
    # einmalig
    assert client.get(f"/api/invites/{token}", headers=GUEST).status_code == 404
    accept(client, token, expect=404)
    assert client.get(f"{T}/vehicles/{w.a}/invites", headers=ADMIN).json() == []

    me = client.get("/api/me", headers=GUEST).json()
    assert me["tenants"] == []
    assert me["shared_vehicles"] == [{"tenant": "privat", "tenant_name": "privat", "vehicle_id": w.a,
                                      "vehicle_name": "Golf", "role": "write"}]
    assert client.get("/api/me", headers=ADMIN).json()["shared_vehicles"] == []
    shares = client.get(f"{T}/vehicles/{w.a}/shares", headers=ADMIN).json()
    assert [(x["user_name"], x["role"]) for x in shares] == [("Gast Muster", "write")]
    assert client.get(f"{T}/vehicles/{w.b}/shares", headers=ADMIN).json() == []

    # Journal (Aktivität des Mandanten) + Integrität: vehicle_share ist bekannter Journal-Typ
    items = client.get(f"{T}/activity", headers=ADMIN).json()["items"]
    texts = [i["summary"] for i in items if i["entity"] == "vehicle_share"]
    assert texts == ["Fahrzeug geteilt mit Gast Muster (Bearbeiten)", "Einladung zum Teilen erstellt (Bearbeiten)"]
    assert all(i["vehicle_id"] == w.a for i in items if i["entity"] == "vehicle_share")
    shared_by = [i for i in items if i["entity"] == "vehicle_share"][0]
    assert shared_by["actor_name"] == "gast"
    audit = client.get(f"{T}/audit/verify?full=1", headers=ADMIN).json()
    assert audit["ok"], audit


def test_invite_url_from_public_url(client, world, monkeypatch):
    monkeypatch.setenv("PUBLIC_URL", "https://fzb.example.org/")
    inv = invite(client, world.a)
    assert inv["url"] == f"https://fzb.example.org/einladung/{inv['token']}"
    monkeypatch.setenv("PUBLIC_URL", "http://unsicher.example.org")      # nur https
    assert invite(client, world.a)["url"].startswith("https://www.odovio.ch/einladung/")


def test_invite_validation_and_permissions(client, world):
    w = world
    for body in ({"role": "admin"}, {"role": "write", "days": 8}, {"role": "read", "days": 0}, {}):
        r = client.post(f"{T}/vehicles/{w.a}/invites", json=body, headers=ADMIN)
        assert r.status_code == 422, body
    assert invite(client, w.a, "read", days=1)["role"] == "read"
    for h in (WRITER, READER, GUEST, STRANGER):            # nur Verwalter
        invite(client, w.a, headers=h, expect=403)
        assert client.get(f"{T}/vehicles/{w.a}/invites", headers=h).status_code == 403
        assert client.get(f"{T}/vehicles/{w.a}/shares", headers=h).status_code == 403
    invite(client, uid(), expect=404)                      # unbekanntes Fahrzeug
    invite(client, "kein-uuid", expect=404)
    # Fahrzeug eines anderen Mandanten
    fid = uid()
    r = client.post("/api/t/firma/sync", headers=bearer_token(groups=["/fahrzeugbuch/firma"], sub="user-9"),
                    json={"ops": [op("vehicle", fid, {"name": "Firmenwagen"})]})
    assert r.status_code == 200
    invite(client, fid, expect=404)
    # stornierte Fahrzeuge lassen sich nicht teilen
    applied(client, op("vehicle", w.b, action="delete"))
    invite(client, w.b, expect=404)
    # Admin-Token aus der App genügt (kein Web-Zwang); Web ebenso
    invite(client, w.a, headers=bearer_token(groups=["/fahrzeugbuch/privat/admin"], azp=WEB_CLIENT_ID))


def test_invalid_expired_revoked_tokens_same_404(client, world):
    w = world
    expired, revoked = invite(client, w.a), invite(client, w.a)
    with engine.begin() as conn:
        conn.execute(text("UPDATE vehicle_invites SET expires_at = :t WHERE id = :i"),
                     {"t": "2026-01-01T00:00:00+00:00", "i": expired["id"]})
    assert client.delete(f"{T}/vehicles/{w.a}/invites/{revoked['id']}", headers=ADMIN).status_code == 204
    assert client.delete(f"{T}/vehicles/{w.a}/invites/{revoked['id']}", headers=ADMIN).status_code == 204
    assert client.delete(f"{T}/vehicles/{w.b}/invites/{revoked['id']}", headers=ADMIN).status_code == 404
    assert client.delete(f"{T}/vehicles/{w.a}/invites/{uid()}", headers=ADMIN).status_code == 404
    bogus = "A" * 43
    details = set()
    for token in (expired["token"], revoked["token"], bogus, "zu-kurz", "A" * 44, "x" * 42 + "%21"):
        for r in (client.get(f"/api/invites/{token}", headers=GUEST),
                  client.post(f"/api/invites/{token}/accept", headers=GUEST)):
            assert r.status_code == 404, (token, r.text)
            details.add(r.json()["detail"])
    assert details == {"Einladung ungültig oder abgelaufen"}
    assert client.get(f"{T}/vehicles/{w.a}/invites", headers=ADMIN).json() == []
    # stornierte Fahrzeuge: offene Einladung wird ungültig
    inv = invite(client, w.b)
    applied(client, op("vehicle", w.b, action="delete"))
    assert client.get(f"/api/invites/{inv['token']}", headers=GUEST).status_code == 404
    acts = [i["summary"] for i in client.get(f"{T}/activity", headers=ADMIN).json()["items"]
            if i["entity"] == "vehicle_share"]
    assert acts.count("Einladung zum Teilen widerrufen") == 1


def test_member_gets_409_and_role_update(client, world):
    w = world
    inv = invite(client, w.a)
    assert client.get(f"/api/invites/{inv['token']}", headers=WRITER).json()["already"] == "member"
    r = client.post(f"/api/invites/{inv['token']}/accept", headers=WRITER)
    assert r.status_code == 409 and r.json()["detail"] == "Bereits Mitglied dieses Fahrzeugbuchs"
    assert client.get(f"/api/invites/{inv['token']}", headers=GUEST).status_code == 200   # nicht verbraucht
    accept(client, inv["token"])
    # zweite Einladung (Lesen) für denselben Nutzer: Rolle aktualisiert, keine zweite Freigabe
    inv2 = invite(client, w.a, "read")
    assert client.get(f"/api/invites/{inv2['token']}", headers=GUEST).json()["already"] == "shared"
    assert accept(client, inv2["token"])["role"] == "read"
    shares = client.get(f"{T}/vehicles/{w.a}/shares", headers=ADMIN).json()
    assert [x["role"] for x in shares] == ["read"]
    summaries = [i["summary"] for i in client.get(f"{T}/activity", headers=ADMIN).json()["items"]]
    assert "Freigabe für Gast Muster: Lesen" in summaries


def test_accept_rate_limited(client, world, monkeypatch):
    monkeypatch.setenv("RATE_INVITE", "3")
    for _ in range(3):
        assert client.post(f"/api/invites/{'B' * 43}/accept", headers=GUEST2).status_code == 404
    r = client.post(f"/api/invites/{'B' * 43}/accept", headers=GUEST2)
    assert r.status_code == 429 and "Retry-After" in r.headers


def test_invalid_tokens_count_for_brute_force(client, world, monkeypatch):
    from fastapi.testclient import TestClient

    from app.main import app
    monkeypatch.setenv("BRUTE_403_THRESHOLD", "3")
    c = TestClient(app, client=("203.0.113.77", 40000))
    for i in range(3):
        assert c.get(f"/api/invites/{str(i) * 43}", headers=GUEST2).status_code == 404
    assert c.get("/api/me", headers=GUEST2).status_code == 429


def test_tokens_redacted_in_logs():
    token = "Q" * 43
    assert logfilter.redact(f"/api/invites/{token}/accept") == "/api/invites/***/accept"
    assert logfilter.redact(f"/einladung/{token}") == "/einladung/***"
    assert token not in security.log_path(f"/api/invites/{token}?x=1")
    import logging
    rec = logging.LogRecord("uvicorn.access", logging.INFO, "", 0, '%s - "%s %s HTTP/%s" %d',
                            ("1.2.3.4", "GET", f"/einladung/{token}?a=b", "1.1", 200), None)
    logfilter.StripQueryFilter().filter(rec)
    assert token not in rec.getMessage()


# ---------- Fahrzeug-Scope: Lesen ----------
def test_scope_changes_filtered_and_masked(client, world):
    w = world
    share(client, w.a)
    own = uid()
    applied(client, op("trip", own, trip_data(w.a, km_start=10025, km_end=10040, purpose="Eigene Fahrt",
                                              start_label="Bahnhof", note="meine Notiz",
                                              start_at="2026-11-23T08:00:00+01:00",
                                              end_at="2026-11-23T08:30:00+01:00")), headers=GUEST)
    ch = client.get(f"{T}/changes?since=0", headers=GUEST).json()
    assert [v["id"] for v in ch["vehicles"]] == [w.a]
    for key in ("places", "customers", "purpose_rules", "material_articles", "tax_params"):
        assert ch[key] == [], key
    trips = {t["id"]: t for t in ch["trips"]}
    assert set(trips) == {w.trip_a, own}
    foreign, mine = trips[w.trip_a], trips[own]
    for k in ("purpose", "customer_id", "customer_name", "start_label", "end_label", "start_place_id",
              "end_place_id", "note", "track_hash", "split_of", "suggestion_purpose", "suggestion_customer_id"):
        assert foreign[k] is None, k
    assert foreign["driver_name"] == "jakob" and foreign["driver_sub"] == "user-1"
    assert (foreign["km_start"], foreign["km_end"], foreign["category"], foreign["status"]) == \
        (10000, 10025, "business", "confirmed")
    assert foreign["start_at"] == "2026-11-20T08:00:00+01:00" and foreign["version"] == 1
    assert foreign["source"] == "manual" and foreign["private_mode"] is False and foreign["km_estimated"] is False
    assert mine["purpose"] == "Eigene Fahrt" and mine["note"] == "meine Notiz" and mine["driver_sub"] == "gast-1"
    assert mine["driver_name"] == "gast"
    assert [x["id"] for x in ch["fuel"]] == [w.fuel_a]
    assert [x["id"] for x in ch["maintenance"]] == [w.maint_a]
    assert [x["id"] for x in ch["maintenance_items"]] == [w.item_a]
    assert [x["id"] for x in ch["maintenance_materials"]] == [w.mat_a]
    assert [x["id"] for x in ch["attachments"]] == [w.att_a]
    # Mitglied sieht weiterhin alles ungekürzt
    full = client.get(f"{T}/changes?since=0", headers=ADMIN).json()
    assert {t["id"]: t for t in full["trips"]}[w.trip_a]["purpose"] == "Geheimes Projekt"
    assert {t["id"]: t for t in full["trips"]}[own]["purpose"] == "Eigene Fahrt"
    assert len(full["places"]) == 1 and len(full["attachments"]) == 3


def test_scope_changes_paging_and_cursor(client, world):
    w = world
    share(client, w.a)
    for i in range(5):
        applied(client, op("odometer", uid(), {"vehicle_id": w.b, "date": "2026-11-24", "km": 5100 + i}),
                op("odometer", uid(), {"vehicle_id": w.a, "date": "2026-11-24", "km": 10100 + i}))
    seen, since, pages = [], 0, 0
    while True:
        ch = client.get(f"{T}/changes?since={since}&limit=3", headers=GUEST).json()
        seen += [x["vehicle_id"] for x in ch["odometer"]]
        seen += [x["id"] for x in ch["places"]]
        since, pages = ch["cursor"], pages + 1
        if not ch["has_more"]:
            break
    assert seen == [w.a] * 5 and pages > 1
    tenant_seq = client.get(f"{T}/changes?since={since}", headers=ADMIN).json()["cursor"]
    assert since == tenant_seq


def test_scope_reports(client, world):
    w = world
    share(client, w.a)
    own = uid()
    applied(client, op("trip", own, trip_data(w.a, km_start=10025, km_end=10040, purpose="Eigene Fahrt",
                                              start_at="2026-11-23T08:00:00+01:00",
                                              end_at="2026-11-23T08:30:00+01:00")), headers=GUEST)
    assert [v["id"] for v in client.get(f"{T}/vehicles", headers=GUEST).json()] == [w.a]
    assert client.get(f"{T}/vehicles/{w.a}/stats", headers=GUEST).status_code == 200
    for path in (f"vehicles/{w.b}/stats", f"vehicles/{w.b}/report.pdf", f"vehicles/{w.b}/logbook.pdf?month=2026-11",
                 f"vehicles/{w.b}/trips.csv",
                 f"vehicles/{uid()}/stats"):
        assert client.get(f"{T}/{path}", headers=GUEST).status_code == 404, path
    assert client.get(f"{T}/vehicles/{w.a}/report.pdf", headers=GUEST).status_code == 200
    csv = client.get(f"{T}/vehicles/{w.a}/trips.csv?from=2026-11-01&to=2026-11-30", headers=GUEST).text
    assert "Eigene Fahrt" in csv and "Geheimes Projekt" not in csv and "Kunde AG" not in csv
    assert "Zuhause" not in csv and "Notiz Verwalterin" not in csv and "jakob" in csv
    assert "Geheimes Projekt" in client.get(f"{T}/vehicles/{w.a}/trips.csv?from=2026-11-01&to=2026-11-30",
                                            headers=ADMIN).text
    from .test_trips import pdf_text
    pdf = client.get(f"{T}/vehicles/{w.a}/logbook.pdf?month=2026-11", headers=GUEST)
    assert pdf.status_code == 200
    body = pdf_text(pdf.content)
    assert "Eigene Fahrt" in body and "Geheimes Projekt" not in body and "Notiz Verwalterin" not in body
    assert "Geheimes Projekt" in pdf_text(client.get(f"{T}/vehicles/{w.a}/logbook.pdf?month=2026-11",
                                                     headers=ADMIN).content)


def test_scope_tenant_wide_endpoints_forbidden(client, world):
    w = world
    share(client, w.a)
    for method, path in (("get", f"vehicles/{w.a}/trips/check?month=2026-11"),
                         ("get", f"vehicles/{w.b}/trips/check?month=2026-11"),
                         ("get", "activity"), ("get", "members"), ("get", "audit/verify"), ("get", "audit/anchors"),
                         ("get", f"vehicles/{w.a}/year-report"), ("get", f"vehicles/{w.a}/year-report.pdf"),
                         ("get", f"vehicles/{w.a}/invites"), ("get", f"vehicles/{w.a}/shares")):
        r = getattr(client, method)(f"{T}/{path}", headers=GUEST)
        assert r.status_code == 403, path
    r = client.post(f"{T}/vehicles/{w.a}/periods/2026-10/close", json={}, headers=GUEST)
    assert r.status_code == 403
    r = client.post(f"{T}/members", json={"user": "x", "role": "read"},
                    headers=bearer_token(sub="gast-1", groups=[], azp=WEB_CLIENT_ID))
    assert r.status_code == 403
    invite(client, w.a, headers=GUEST, expect=403)
    # anderer Mandant: keine Freigabe → 403 wie bisher
    assert client.get("/api/t/firma/changes", headers=GUEST).status_code == 403
    assert client.get("/api/t/gibtsnicht/changes", headers=GUEST).status_code == 403


def test_scope_history(client, world):
    w = world
    share(client, w.a)
    own = uid()
    applied(client, op("trip", own, trip_data(w.a, km_start=10025, km_end=10040, purpose="Eigene Fahrt",
                                              start_at="2026-11-23T08:00:00+01:00",
                                              end_at="2026-11-23T08:30:00+01:00")), headers=GUEST)
    applied(client, op("trip", w.trip_a, trip_data(w.a, purpose="Geändert geheim", customer_id=w.customer),
                       base=1))
    hist = client.get(f"{T}/history/trip/{w.trip_a}", headers=GUEST).json()
    assert len(hist) == 2
    for r in hist:
        assert r["data"]["purpose"] is None and r["data"]["customer_id"] is None and r["data"]["note"] is None
        assert r["data"]["km_start"] == 10000
    assert client.get(f"{T}/history/trip/{own}", headers=GUEST).json()[0]["data"]["purpose"] == "Eigene Fahrt"
    assert client.get(f"{T}/history/fuel/{w.fuel_a}", headers=GUEST).status_code == 200
    assert client.get(f"{T}/history/vehicle/{w.a}", headers=GUEST).status_code == 200
    assert client.get(f"{T}/history/maintenance_material/{w.mat_a}", headers=GUEST).status_code == 200
    assert client.get(f"{T}/history/attachment/{w.att_a}", headers=GUEST).status_code == 200
    for entity, eid in (("trip", w.trip_b), ("vehicle", w.b), ("fuel", w.fuel_b), ("maintenance", w.maint_b),
                        ("attachment", w.att_b), ("attachment", w.att_odo_b), ("place", w.place),
                        ("customer", w.customer), ("purpose_rule", w.rule), ("material_article", w.article),
                        ("trip", uid())):
        r = client.get(f"{T}/history/{entity}/{eid}", headers=GUEST)
        assert r.status_code == 404, (entity, r.text)
    # Mitglied: ungekürzt; unbekannte ID weiterhin leere Liste
    assert client.get(f"{T}/history/trip/{w.trip_a}", headers=ADMIN).json()[1]["data"]["purpose"] == \
        "Geändert geheim"
    assert client.get(f"{T}/history/trip/{uid()}", headers=ADMIN).json() == []


def test_scope_attachment_blobs(client, world):
    w = world
    share(client, w.a)
    assert client.get(f"{T}/attachments/{w.att_a}/blob", headers=GUEST).content == JPEG
    for aid in (w.att_b, w.att_odo_b, uid()):
        assert client.get(f"{T}/attachments/{aid}/blob", headers=GUEST).status_code == 404
        r = client.put(f"{T}/attachments/{aid}/blob", content=JPEG, headers={**GUEST, "Content-Type": "image/jpeg"})
        assert r.status_code == 404
    # eigener Beleg zum Tankvorgang des geteilten Fahrzeugs: hochladen
    body = b"\xff\xd8\xff\xe0" + b"\x02" * 900
    fid, aid = uid(), uid()
    applied(client, op("fuel", fid, {"vehicle_id": w.a, "date": "2026-11-25", "km": 10050, "liters": 30.0,
                                     "price_total": 55.0}),
            op("attachment", aid, {"fuel_id": fid, "kind": "pump", "sha256": sha(body), "mime": "image/jpeg",
                                   "size": len(body)}), headers=GUEST)
    r = client.put(f"{T}/attachments/{aid}/blob", content=body, headers={**GUEST, "Content-Type": "image/jpeg"})
    assert r.status_code == 201, r.text
    assert client.get(f"{T}/attachments/{aid}/blob", headers=ADMIN).content == body


# ---------- Fahrzeug-Scope: Schreiben ----------
def test_scope_sync_rules(client, world):
    w = world
    share(client, w.a)
    own = uid()
    res = sync(client, op("trip", own, trip_data(w.a, km_start=10025, km_end=10040, driver_sub="user-1",
                                                 driver_name="Fälschung", start_at="2026-11-23T08:00:00+01:00",
                                                 end_at="2026-11-23T08:30:00+01:00")), headers=GUEST)
    assert statuses(res) == ["applied"]
    with SessionLocal() as s:
        t = s.get(models.Trip, own)
        assert (t.driver_sub, t.driver_name, t.created_by) == ("gast-1", "gast", "gast")
    assert statuses(sync(client, op("trip", own, trip_data(w.a, km_start=10025, km_end=10041, purpose="Neu",
                                                          start_at="2026-11-23T08:00:00+01:00",
                                                          end_at="2026-11-23T08:30:00+01:00"), base=1),
                         headers=GUEST)) == ["applied"]
    ok_fuel, ok_odo, ok_maint, ok_item = uid(), uid(), uid(), uid()
    applied(client,
            op("fuel", ok_fuel, {"vehicle_id": w.a, "date": "2026-11-25", "km": 10050, "liters": 30.0,
                                 "price_total": 55.0}),
            op("odometer", ok_odo, {"vehicle_id": w.a, "date": "2026-11-25", "km": 10050}),
            op("maintenance", ok_maint, {"vehicle_id": w.a, "date": "2026-11-25", "title": "Reifen"}),
            op("maintenance_item", ok_item, {"maintenance_id": w.maint_a, "label": "Luftdruck"}),
            op("maintenance_material", w.mat_a, {"maintenance_id": w.maint_a, "name": "Öl 5W30", "quantity": 5,
                                                 "article_id": w.article}, base=1),
            op("fuel", w.fuel_a, {"vehicle_id": w.a, "date": "2026-11-21", "km": 10030, "liters": 41.0,
                                  "price_total": 71.0}, base=1),
            headers=GUEST)

    fuel_b = {"vehicle_id": w.b, "date": "2026-11-25", "km": 5050, "liters": 1.0, "price_total": 2.0}
    rejected = [
        op("vehicle", w.a, {"name": "Umbenannt"}, base=1),                              # Fahrzeug selbst
        op("vehicle", uid(), {"name": "Neu"}),
        op("place", uid(), {"name": "Ort", "kind": "other"}),
        op("customer", uid(), {"name": "Kunde"}),
        op("purpose_rule", uid(), {"result_category": "business"}),
        op("material_article", uid(), {"name": "Artikel"}),
        op("tax_param", uid(), {"year": 2026, "scope": "tenant", "key": "km_rate", "value": 0.7}),
        op("place", w.place, action="delete"),
        op("trip", uid(), trip_data(w.b)),                                                # fremdes Fahrzeug
        op("trip", uid(), trip_data(uid())),                                              # unbekanntes Fahrzeug
        op("trip", w.trip_b, trip_data(w.a), base=1),                                     # Fahrt von B «holen»
        op("trip", own, trip_data(w.b, start_at="2026-11-23T08:00:00+01:00",
                                  end_at="2026-11-23T08:30:00+01:00"), base=2),               # eigene nach B
        op("trip", uid(), trip_data(w.a, customer_id=w.customer)),                        # Kunde des Eigentümers
        op("trip", uid(), trip_data(w.a, start_place_id=w.place)),                        # Ort des Eigentümers
        op("trip", uid(), trip_data(w.a, split_of=w.trip_a)),                             # fremde Fahrt teilen
        op("fuel", uid(), fuel_b),
        op("fuel", w.fuel_b, fuel_b, base=1),
        op("fuel", w.fuel_b, action="delete"),
        op("maintenance_item", uid(), {"maintenance_id": w.maint_b, "label": "x"}),
        op("maintenance_item", uid(), {"maintenance_id": uid(), "label": "x"}),
        op("maintenance_material", uid(), {"maintenance_id": w.maint_a, "name": "x", "quantity": 1,
                                           "article_id": w.article}),                     # Materialstamm
        op("attachment", uid(), {"fuel_id": w.fuel_b, "kind": "receipt", "sha256": sha(JPEG), "mime": "image/jpeg",
                                 "size": len(JPEG)}),
        op("attachment", uid(), {"fuel_id": w.fuel_a, "maintenance_id": w.maint_b, "kind": "receipt",
                                 "sha256": sha(JPEG), "mime": "image/jpeg", "size": len(JPEG)}),
        op("attachment", w.att_b, action="delete"),
        op("trip_period", uid(), {"vehicle_id": w.a, "month": "2026-10"}),
    ]
    res = sync(client, *rejected, headers=GUEST)
    assert statuses(res) == ["rejected"] * len(rejected), res
    errs = errors(res)
    assert errs[-1] == "trip_period wird nur vom Server geschrieben"
    assert set(errs[:-1]) == {NOT_SHARED}, errs            # keine Auskunft, ob Objekte ausserhalb existieren
    # fremde Fahrt im geteilten Fahrzeug: weder ändern noch stornieren
    res = sync(client, op("trip", w.trip_a, trip_data(w.a), base=1), op("trip", w.trip_a, action="delete"),
               headers=GUEST)
    assert statuses(res) == ["rejected", "rejected"] and set(errors(res)) == {"Fremde Fahrt: nur lesen"}
    # eigene Fahrt stornieren
    assert statuses(sync(client, op("trip", own, action="delete"), headers=GUEST)) == ["applied"]
    # nichts davon hat Daten ausserhalb des Scopes verändert
    full = client.get(f"{T}/changes?since=0", headers=ADMIN).json()
    assert {v["id"]: v["name"] for v in full["vehicles"]} == {w.a: "Golf", w.b: "Tesla"}
    assert len(full["places"]) == 1 and len(full["customers"]) == 1
    assert {t["id"]: t for t in full["trips"]}[w.trip_a]["deleted"] is False
    assert {t["id"]: t for t in full["trips"]}[w.trip_b]["vehicle_id"] == w.b
    assert client.get(f"{T}/audit/verify?full=1", headers=ADMIN).json()["ok"]


def test_scope_duplicate_op_of_other_user_not_revealed(client, world):
    w = world
    share(client, w.a)
    o = op("fuel", w.fuel_b, {"vehicle_id": w.b, "date": "2026-11-21", "km": 5020, "liters": 10.0,
                              "price_total": 20.0}, base=1)
    assert statuses(sync(client, o, headers=ADMIN)) == ["applied"]
    res = sync(client, o, headers=GUEST)                   # gleiche op_id: kein «duplicate» mit Version
    assert statuses(res) == ["rejected"] and errors(res) == [NOT_SHARED]


def test_scope_closed_month_rules_apply(client, world):
    w = world
    applied(client, op("trip", w.trip_a, trip_data(w.a, purpose="Geheimes Projekt",
                                                   start_at="2026-10-20T08:00:00+02:00",
                                                   end_at="2026-10-20T08:30:00+02:00"), base=1))
    r = client.post(f"{T}/vehicles/{w.a}/periods/2026-10/close", json={}, headers=ADMIN)
    assert r.status_code == 200, r.text
    share(client, w.a)
    late = uid()
    data = trip_data(w.a, km_start=10025, km_end=10030, start_at="2026-10-21T08:00:00+02:00",
                     end_at="2026-10-21T08:10:00+02:00")
    res = sync(client, op("trip", late, data), headers=GUEST)
    assert statuses(res) == ["rejected"] and "Begründung" in errors(res)[0]
    res = sync(client, op("trip", late, data, reason="Nachtrag vergessene Fahrt"), headers=GUEST)
    assert statuses(res) == ["applied"]
    ch = client.get(f"{T}/changes?since=0", headers=GUEST).json()
    assert [p["month"] for p in ch["trip_periods"]] == ["2026-10"]
    # Storno der fremden Fahrt mit Begründung: Begründung im Verlauf für den Gast maskiert
    applied(client, op("trip", w.trip_a, action="delete", reason="Doppelt erfasst, storniert"))
    hist = client.get(f"{T}/history/trip/{w.trip_a}", headers=GUEST).json()
    assert hist[-1]["action"] == "delete" and "storno_reason" in hist[-1]["data"]
    assert all(r["data"].get("storno_reason") is None and r["data"]["purpose"] is None for r in hist)
    assert client.get(f"{T}/history/trip/{w.trip_a}", headers=ADMIN).json()[-1]["data"]["storno_reason"] == \
        "Doppelt erfasst, storniert"


def test_read_share(client, world):
    w = world
    share(client, w.a, "read")
    assert client.get("/api/me", headers=GUEST).json()["shared_vehicles"][0]["role"] == "read"
    r = client.post(f"{T}/sync", json={"ops": [op("odometer", uid(), {"vehicle_id": w.a, "date": "2026-11-25",
                                                                       "km": 10050})]}, headers=GUEST)
    assert r.status_code == 403
    r = client.put(f"{T}/attachments/{w.att_a}/blob", content=JPEG, headers={**GUEST, "Content-Type": "image/jpeg"})
    assert r.status_code == 403
    ch = client.get(f"{T}/changes?since=0", headers=GUEST).json()
    assert [v["id"] for v in ch["vehicles"]] == [w.a]
    assert {t["id"] for t in ch["trips"]} == {w.trip_a} and ch["trips"][0]["purpose"] is None
    assert client.get(f"{T}/attachments/{w.att_a}/blob", headers=GUEST).status_code == 200


def test_mixed_roles_per_vehicle(client, world):
    """Lesen auf B, Bearbeiten auf A: Schreibrecht gilt je Fahrzeug."""
    w = world
    share(client, w.a, "write")
    share(client, w.b, "read")
    me = client.get("/api/me", headers=GUEST).json()["shared_vehicles"]
    assert sorted((x["vehicle_name"], x["role"]) for x in me) == [("Golf", "write"), ("Tesla", "read")]
    res = sync(client, op("odometer", uid(), {"vehicle_id": w.a, "date": "2026-11-25", "km": 10050}),
               op("odometer", uid(), {"vehicle_id": w.b, "date": "2026-11-25", "km": 5050}), headers=GUEST)
    assert statuses(res) == ["applied", "rejected"] and errors(res)[1] == "Nur Lesezugriff auf dieses Fahrzeug"
    r = client.put(f"{T}/attachments/{w.att_b}/blob", content=JPEG, headers={**GUEST, "Content-Type": "image/jpeg"})
    assert r.status_code == 403
    assert {v["id"] for v in client.get(f"{T}/changes?since=0", headers=GUEST).json()["vehicles"]} == {w.a, w.b}


# ---------- Entzug, Aufgeben, Mitgliedschaft ----------
def test_revoke_takes_effect_immediately(client, world):
    w = world
    share(client, w.a)
    assert client.get(f"{T}/changes", headers=GUEST).status_code == 200
    sid = client.get(f"{T}/vehicles/{w.a}/shares", headers=ADMIN).json()[0]["id"]
    assert client.delete(f"{T}/vehicles/{w.b}/shares/{sid}", headers=ADMIN).status_code == 404
    assert client.delete(f"{T}/vehicles/{w.a}/shares/{uid()}", headers=ADMIN).status_code == 404
    assert client.delete(f"{T}/vehicles/{w.a}/shares/{sid}", headers=GUEST).status_code == 403
    assert client.delete(f"{T}/vehicles/{w.a}/shares/{sid}", headers=ADMIN).status_code == 204
    assert client.delete(f"{T}/vehicles/{w.a}/shares/{sid}", headers=ADMIN).status_code == 204   # idempotent
    # dasselbe Token gilt weiter – der Zugriff aber nicht mehr
    for path in ("changes", f"vehicles/{w.a}/stats", f"attachments/{w.att_a}/blob", f"history/trip/{w.trip_a}"):
        assert client.get(f"{T}/{path}", headers=GUEST).status_code == 403, path
    assert client.get("/api/me", headers=GUEST).json()["shared_vehicles"] == []
    assert client.get(f"{T}/vehicles/{w.a}/shares", headers=ADMIN).json() == []
    summaries = [i["summary"] for i in client.get(f"{T}/activity", headers=ADMIN).json()["items"]]
    assert summaries.count("Freigabe für Gast Muster entzogen") == 1
    # neue Einladung → wieder Zugriff (neue Freigabe; die alte bleibt als entzogen erhalten)
    share(client, w.a, "read")
    assert client.get(f"{T}/changes", headers=GUEST).status_code == 200
    with SessionLocal() as s:
        rows = list(s.scalars(select(models.VehicleShare).where(models.VehicleShare.user_sub == "gast-1")))
    assert sorted(r.revoked_at is None for r in rows) == [False, True]


def test_leave_share(client, world):
    w = world
    share(client, w.a)
    assert client.delete(f"{T}/vehicles/{w.b}/shares/me", headers=GUEST).status_code == 404   # nicht freigegeben
    assert client.delete(f"{T}/vehicles/{w.a}/shares/me", headers=GUEST).status_code == 204
    assert client.get(f"{T}/changes", headers=GUEST).status_code == 403
    assert client.delete(f"{T}/vehicles/{w.a}/shares/me", headers=GUEST).status_code == 403
    assert client.delete(f"{T}/vehicles/{w.a}/shares/me", headers=ADMIN).status_code == 404     # Mitglied ohne
    summaries = [i["summary"] for i in client.get(f"{T}/activity", headers=ADMIN).json()["items"]]
    assert "Gast Muster hat die Freigabe aufgegeben" in summaries
    assert client.get(f"{T}/audit/verify?full=1", headers=ADMIN).json()["ok"]


def test_member_with_share_has_full_access(client, world):
    """Wer Mitglied ist, hat vollen Zugriff (kein Scope), auch mit zusätzlicher Freigabe."""
    w = world
    share(client, w.a)
    member = bearer_token(sub="gast-1", groups=["/fahrzeugbuch/privat/lesen"], preferred_username="gast")
    ch = client.get(f"{T}/changes?since=0", headers=member).json()
    assert len(ch["vehicles"]) == 2 and len(ch["places"]) == 1
    assert client.get(f"{T}/activity", headers=member).status_code == 200
    me = client.get("/api/me", headers=member).json()
    assert me["tenants"] == [{"slug": "privat", "role": "read"}] and me["shared_vehicles"] == []


def test_deleted_vehicle_ends_scope(client, world):
    w = world
    share(client, w.a)
    applied(client, op("vehicle", w.a, action="delete"))
    assert client.get(f"{T}/changes", headers=GUEST).status_code == 403
    assert client.get("/api/me", headers=GUEST).json()["shared_vehicles"] == []


def test_geo_and_scan_for_shared_users(client, world, monkeypatch):
    w = world
    monkeypatch.delenv("OSRM_URL", raising=False)
    body = {"points": [{"lat": 47.0, "lon": 8.0, "ts": "2026-11-20T08:00:00+01:00"},
                       {"lat": 47.1, "lon": 8.1, "ts": "2026-11-20T08:10:00+01:00"}]}
    assert client.post("/api/geo/route", json=body, headers=STRANGER).status_code == 403
    assert client.post(f"{T}/trips/suggest", json={}, headers=STRANGER).status_code == 403
    share(client, w.a, headers=STRANGER)
    assert client.post("/api/geo/route", json=body, headers=STRANGER).status_code != 403
    assert client.post(f"{T}/trips/suggest", json={}, headers=STRANGER).status_code != 403
    share(client, w.a, "read", headers=GUEST)
    assert client.post(f"{T}/trips/suggest", json={}, headers=GUEST).status_code == 403


def test_scope_uses_json_journal_entity_only(client, world):
    """Journal-Einträge vehicle_share erscheinen nicht in /changes und brechen die Integritätsprüfung nicht."""
    w = world
    share(client, w.a)
    with SessionLocal() as s:
        revs = list(s.scalars(select(models.Revision).where(models.Revision.entity == "vehicle_share")
                              .order_by(models.Revision.seq)))
    data = [json.loads(r.data) for r in revs]
    assert [d["action"] for d in data] == ["invite", "accept"]
    assert data[1]["user_name"] == "Gast Muster" and data[1]["vehicle_id"] == w.a
    assert client.get(f"{T}/audit/verify", headers=ADMIN).json()["ok"]
