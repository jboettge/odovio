"""Verschlüsselung Variante B, Phase 2b-3: Klartext-Revisionen verschlüsselt archivieren (app.e2e_archive) und
durch Platzhalter ersetzen (app.purge_archived_revisions, DB-Owner) – danach Verlauf/Berichte aus dem Archiv,
Integritätsprüfung ohne Schlüssel (eingeschränkt) und mit Schlüsseln (vollständig), kein Klartext mehr im Journal.

Bestand wie test_e2e_read (`rich`: alle Typen im Klartext, dann Umstellung mit echtem Inhalt). Archiv-Umschläge baut
der Test wie ein Client aus dem Export (`fields`, `expect`) mit app.crypto_v1."""
import hashlib
import json

import pytest
from sqlalchemy import select, text, update

from app import crypto_v1 as cv
from app import models
from app.archive_check import FULL, LIMITED, PURGED_DATA
from app.db import SessionLocal, engine
from app.purge_archived_revisions import Refused, main, purge
from app.sync import ENTITIES

from .conftest import IS_PG, T, op, sync, uid
from .test_e2e_infra import (  # noqa: F401  (Fixtures)
    ADMIN,
    GUEST,
    READER,
    SUBS,
    WRITER,
    grant_item,
    kc,
    lk,
    post_grants,
    server_master,
    vault,
    world,
)
from .test_e2e_migration import plain  # noqa: F401  (Fixture plain)
from .test_e2e_read import ROLES, key_pairs, migrate, rich, views, with_keys  # noqa: F401  (Fixture rich)
from .test_e2e_sync import M, kid, verify
from .test_trips import pdf_text

A = "/api/v2/e2e/tenants/privat/archive"
SECRETS = ("Kundentermin", "Muster AG", "Zuhause", "Besprechung", "Scheibenwischer", "Öl 5W30", "Zürich")


# ---------- Hilfen ----------
def admin_keys(w) -> dict:
    return with_keys(ADMIN, "admin", w.pairs["admin"])


def export_all(client, limit=7) -> list[dict]:
    out, cursor = [], 0
    while True:
        r = client.get(f"{A}/export", params={"cursor": cursor, "limit": limit}, headers=ADMIN)
        assert r.status_code == 200, r.text
        page = r.json()
        out += page["items"]
        cursor = page["cursor"]
        if not page["has_more"]:
            return out


def archive_env(w, item, who="admin", fields=None, levels=None, parts_of=None, **override) -> dict:
    """Archiv-Umschlag wie ein Client: Teile laut expect.parts mit den Wert-Texten aus `fields`."""
    exp = {**item["expect"], **override}
    fields = fields or item["fields"]
    parts_of = parts_of or exp["parts"]
    parts, wraps = {}, {}
    for name, names in parts_of.items():
        parts[name] = json.dumps({k: fields[k] for k in names}, ensure_ascii=False).encode()
        wraps[name] = [("lk", kid(lv), lk(w, kid(lv))) for lv in (levels or exp["levels"])[name]]
    return cv.seal_record(tenant="privat", typ=exp["type"], rid=exp["id"], version=exp["version"],
                          deleted=exp["deleted"], vehicle=exp["vehicle"], period=exp["period"], parts=parts,
                          wraps=wraps, author=SUBS[who], author_seed=w.keys[who].ed25519_seed)


def batch(client, w, *items, headers=None, expect=200):
    r = client.post(f"{A}/batch", json={"items": list(items)}, headers=headers or admin_keys(w))
    assert r.status_code == expect, r.text
    return r.json()


def archive_all(client, w) -> list[dict]:
    rows = export_all(client)
    items = [{"seq": it["seq"], "env": archive_env(w, it)} for it in rows]
    for i in range(0, len(items), 200):
        assert batch(client, w, *items[i:i + 200])["archived"] == len(items[i:i + 200])
    return rows


def tenant_id() -> int:
    with SessionLocal() as db:
        return db.scalar(select(models.Tenant.id).where(models.Tenant.slug == "privat"))


def plaintext_left(tid: int) -> list[str]:
    with SessionLocal() as db:
        datas = db.scalars(select(models.Revision.data).where(models.Revision.tenant_id == tid)).all()
    return [s for s in SECRETS if any(s in d for d in datas)]


def tamper_revision(tid: int, seq: int, **values) -> None:
    """Test als DB-Owner/Superuser: Revision am Trigger vorbei ändern."""
    with engine.begin() as conn:
        if IS_PG:
            conn.exec_driver_sql("ALTER TABLE revisions DISABLE TRIGGER fzb_revisions_no_change")
        else:
            conn.exec_driver_sql("DROP TRIGGER fzb_revisions_no_update")
        conn.execute(update(models.Revision).where(models.Revision.tenant_id == tid, models.Revision.seq == seq)
                     .values(**values))
        if IS_PG:
            conn.exec_driver_sql("ALTER TABLE revisions ENABLE TRIGGER fzb_revisions_no_change")
        else:
            from app.audit import sqlite_trigger_sql
            conn.exec_driver_sql(sqlite_trigger_sql("revisions", "UPDATE"))


def verify_with(client, headers, full=True) -> dict:
    r = client.get(f"{T}/audit/verify", params={"full": 1} if full else {}, headers=headers)
    assert r.status_code == 200, r.text
    return r.json()


@pytest.fixture
def enc(rich, client):  # noqa: F811 – Fixture aus test_e2e_read
    """Verschlüsselter Mandant mit Klartext-Revisionen aus der Zeit vor der Umstellung."""
    migrate(client, rich)
    return rich


# ---------- Hochladen ----------
def test_archive_upload(enc, client):
    w = enc
    st = client.get(f"{A}/status", headers=ADMIN).json()
    assert st["mode"] == "encrypted" and st["archived"] == 0 and st["purged"] == 0
    assert st["candidates"] == st["pending"] > 15
    assert client.get(f"{A}/status", headers=WRITER).status_code == 403
    assert client.get(f"{A}/export", headers=READER).status_code == 403
    rows = export_all(client)
    assert len(rows) == st["candidates"]
    assert {r["entity"] for r in rows} <= set(ENTITIES) and all(r["seq"] <= st["plain_head"] for r in rows)
    by = {(r["entity"], r["entity_id"]): r for r in rows}
    ids, A_ = w.ids, w.a
    trip = by[("trip", ids["trip"])]
    assert trip["data"]["purpose"] == "Kundentermin" and trip["fields"]["purpose"] == '"Kundentermin"'
    assert trip["expect"]["type"] == "rev:trip" and trip["expect"]["id"] == f"{ids['trip']}@{trip['seq']}"
    assert trip["expect"]["levels"] == {"core": [f"veh.{A_}"], "detail": ["read"]}
    assert "purpose" in trip["expect"]["parts"]["detail"] and "km_start" in trip["expect"]["parts"]["core"]
    assert by[("trip", ids["private"])]["expect"]["levels"]["detail"] == ["priv"]
    assert by[("trip", ids["guest"])]["expect"]["levels"]["detail"] == ["read", f"shr.{A_}.gast-1"]
    assert by[("place", ids["place"])]["expect"]["levels"] == {"detail": ["priv"]}
    assert by[("material_article", ids["art_a"])]["expect"]["levels"] == {"detail": ["read", f"veh.{A_}"]}
    odo = by[("odometer", ids["odo"])]
    first = {"seq": odo["seq"], "env": archive_env(w, odo)}

    # Ablehnungen (alles oder nichts; der gültige erste Eintrag wird nicht übernommen)
    forged = {**trip["fields"], "purpose": json.dumps("Fälschung", ensure_ascii=False)}
    other = by[("customer", ids["customer"])]
    moved = {"core": trip["expect"]["parts"]["core"] + ["purpose"],
             "detail": [k for k in trip["expect"]["parts"]["detail"] if k != "purpose"]}
    bad_sig = archive_env(w, other)
    bad_sig["sig"] = cv.b64(cv.sign(w.keys["writer"].ed25519_seed, cv.rec_sig_input(bad_sig)))
    priv = by[("trip", ids["private"])]
    cases = (
        ({"seq": other["seq"], "env": archive_env(w, other, fields={**other["fields"], "name": '"X"'})},
         422, "Inhalt stimmt nicht"),
        ({"seq": trip["seq"], "env": archive_env(w, trip, fields=forged)}, 422, "Inhalt stimmt nicht"),
        ({"seq": other["seq"], "env": bad_sig}, 422, "Signatur ungültig"),
        ({"seq": trip["seq"], "env": archive_env(w, trip, parts_of=moved)}, 422, "Aufteilung"),
        ({"seq": priv["seq"], "env": archive_env(w, priv, levels={"core": [f"veh.{A_}"], "detail": ["read"]})},
         422, "Stufen"),
        ({"seq": other["seq"], "env": archive_env(w, other, id=f"{ids['customer']}@{other['seq'] + 1}")},
         422, "id"),
        ({"seq": other["seq"], "env": archive_env(w, other, type="customer")}, 422, "Typ"),
        ({"seq": other["seq"], "env": archive_env(w, other, version=other["version"] + 1)}, 422, "version"),
        ({"seq": st["plain_head"] + 1, "env": archive_env(w, other)}, 422, "keine archivierbare"),
    )
    for bad, code, match in cases:
        r = client.post(f"{A}/batch", json={"items": [first, bad]}, headers=admin_keys(w))
        assert r.status_code == code and r.json()["detail"].startswith("Eintrag 2:") and match in r.json()["detail"], \
            (match, r.text)
    # Wrap einer Stufe ohne Schlüssel in der Anfrage → 422; ohne Odovio-Keys 428; Nicht-Verwalter 403
    r = client.post(f"{A}/batch", json={"items": [first]},
                    headers=with_keys(ADMIN, "admin", key_pairs(w, "read")))
    assert r.status_code == 422 and "nicht mitgeschickt" in r.json()["detail"]
    assert client.post(f"{A}/batch", json={"items": [first]}, headers=ADMIN).status_code == 428
    post_grants(client, grant_item(w, kid("read"), "writer"))
    r = client.post(f"{A}/batch", json={"items": [first]}, headers=with_keys(WRITER, "writer", key_pairs(w, "read")))
    assert r.status_code == 403
    r = client.post(f"{A}/batch", json={"items": [first, first]}, headers=admin_keys(w))
    assert r.status_code == 422 and "doppelt" in r.json()["detail"]
    assert client.get(f"{A}/status", headers=ADMIN).json()["archived"] == 0

    # positiv, idempotent, anderer Umschlag → 409
    first = {"seq": trip["seq"], "env": archive_env(w, trip)}
    assert batch(client, w, first) == {"archived": 1, "unchanged": 0}
    assert batch(client, w, first) == {"archived": 0, "unchanged": 1}
    r = client.post(f"{A}/batch", json={"items": [{"seq": trip["seq"], "env": archive_env(w, trip)}]},
                    headers=admin_keys(w))
    assert r.status_code == 409
    assert len(export_all(client)) == len(rows) - 1
    with SessionLocal() as db:
        entry = db.get(models.RevisionArchive, (tenant_id(), trip["seq"]))
        rev = db.scalar(select(models.Revision).where(models.Revision.tenant_id == entry.tenant_id,
                                                      models.Revision.seq == trip["seq"]))
        assert entry.data_sha256 == hashlib.sha256(rev.data.encode()).hexdigest() and entry.archived_by == "user-1"
        assert "wraps" not in entry.env and "Kundentermin" not in entry.env + entry.wraps
        assert set(json.loads(entry.wraps)) == {"core", "detail"}
    archive_all(client, w)
    st = client.get(f"{A}/status", headers=ADMIN).json()
    assert st["pending"] == 0 and st["archived"] == st["candidates"]
    assert verify(client)["ok"]


def test_archive_requires_encrypted_mode(rich, client):  # noqa: F811
    w = rich
    assert client.get(f"{A}/status", headers=ADMIN).json()["mode"] == "plain"
    assert client.get(f"{A}/export", headers=ADMIN).status_code == 409
    body = {"items": [{"seq": 1, "env": {}}]}
    assert client.post(f"{A}/batch", json=body, headers=admin_keys(w)).status_code == 409
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 200
    assert client.get(f"{A}/export", headers=ADMIN).status_code == 409                  # Umstellung läuft
    assert client.get(f"{A}/status", headers=GUEST).status_code == 403


# ---------- Bereinigung, danach Lesen und Prüfen ----------
def test_purge_then_read_and_verify(enc, client, capsys):
    w = enc
    tid = tenant_id()
    before = {who: views(client, w, with_keys(h, who, w.pairs[who]), who) for who, h in ROLES}
    rows = archive_all(client, w)
    head = rows[-1]["seq"]
    assert set(plaintext_left(tid)) == set(SECRETS)

    s = purge(engine, "privat")                                       # Probelauf (Standard)
    assert s.dry_run and s.to_purge == len(rows) and s.purged == 0
    assert set(plaintext_left(tid)) == set(SECRETS)
    with pytest.raises(Refused, match="approved-by"):
        purge(engine, "privat", execute=True)
    s = purge(engine, "privat", execute=True, approved_by="Inhaber, 07.12.2026, Test")
    assert s.purged == len(rows) and s.journal_seq is not None and s.last_seq <= head

    # kein Klartext des Fahrzeugbuchs mehr im Journal; Platzhalter + payload_sha256
    assert plaintext_left(tid) == []
    with SessionLocal() as db:
        revs = db.scalars(select(models.Revision).where(models.Revision.tenant_id == tid,
                                                        models.Revision.seq <= head)).all()
        purged = [r for r in revs if r.entity in ENTITIES]
        assert purged and all(r.data == PURGED_DATA and len(r.payload_sha256) == 64 for r in purged)
        assert all(r.payload_sha256 is None for r in revs if r.entity not in ENTITIES)   # Journal bleibt
        journal = db.scalar(select(models.Revision).where(models.Revision.tenant_id == tid,
                                                          models.Revision.action == "purge"))
        assert journal.entity == "tenant_crypto" and journal.actor_sub == "system:archive-purge"
        assert json.loads(journal.data)["purged"] == len(rows)
    assert client.get(f"{A}/status", headers=ADMIN).json()["purged"] == len(rows)
    assert export_all(client) == []
    assert purge(engine, "privat", execute=True, approved_by="erneut").notes == ["nichts zu bereinigen"]

    # Verlauf, Berichte, Aktivität: wie vor der Bereinigung (Inhalt aus dem Archiv)
    after = {who: views(client, w, with_keys(h, who, w.pairs[who]), who) for who, h in ROLES}
    for who, _ in ROLES:
        for key in before[who]:
            if key == "activity":
                assert [i for i in after[who][key] if i["entity"] != "tenant_crypto"] == \
                    [i for i in before[who][key] if i["entity"] != "tenant_crypto"]
            elif (who, key) == ("reader", "history place"):
                # privater Ort ohne Stufe priv: ganzer Inhalt verborgen (Klartext maskierte nur Name/Koordinaten) –
                # wie bei den Umschlägen ab der Umstellung (test_e2e_read.same_history)
                for b, a in zip(before[who][key], after[who][key], strict=True):
                    plain_part = {k: v for k, v in b.items() if k != "data"}
                    assert {k: v for k, v in a.items() if k != "data"} == plain_part
                    if b["seq"] > rows[-1]["seq"]:
                        assert a["data"] == b["data"]
                        continue
                    assert a["data"] == {**dict.fromkeys(b["data"]), "name": "Privater Ort", "private": True,
                                         "deleted": b["data"]["deleted"]}, (a["data"], b["data"])
            else:
                assert after[who][key] == before[who][key], (who, key)
    items = client.get(f"{T}/activity", headers=admin_keys(w)).json()["items"]
    assert items[0]["summary"] == "Klartext-Journal verschlüsselt archiviert"
    members = client.get(f"{T}/members", headers=ADMIN).json()["members"]
    assert all(not m["id"].startswith("system:") for m in members)
    r = client.get(f"{T}/history/trip/{w.ids['trip']}", headers=ADMIN)
    assert r.status_code == 428                                           # ohne Schlüssel nie Platzhalter

    # Prüfung: ohne Schlüssel eingeschränkt, mit Schlüsseln vollständig (auch inkrementell)
    res = verify(client)
    assert res["ok"] and res["purged"] == len(rows) and res["purged_verified"] == 0
    assert res["verification_mode"] == LIMITED
    res = verify_with(client, admin_keys(w))
    assert res["ok"] and res["purged_verified"] == len(rows) and res["verification_mode"] == FULL
    res = verify_with(client, admin_keys(w), full=False)
    assert res["ok"] and res["incremental_from"] is not None and res["verification_mode"] == FULL
    res = verify_with(client, with_keys(READER, "reader", w.pairs["reader"]))    # ohne priv: nicht alle
    assert res["ok"] and 0 < res["purged_verified"] < len(rows) and res["verification_mode"] == LIMITED
    report = client.get(f"{T}/vehicles/{w.a}/report.pdf", headers=admin_keys(w))
    assert report.status_code == 200
    assert f"Davon {len(rows)} Revisionen" in pdf_text(report.content)    # Integritätsvermerk nennt das Archiv

    # CLI: Probelauf ohne Änderungen, Exit 0
    assert main(["--tenant", "privat"]) == 0
    assert "nichts zu bereinigen" in capsys.readouterr().out


def test_tampering_after_purge(enc, client):
    w = enc
    tid = tenant_id()
    rows = archive_all(client, w)
    purge(engine, "privat", execute=True, approved_by="Test")
    trip = next(r for r in rows if r["entity"] == "trip" and r["entity_id"] == w.ids["trip"])
    other = next(r for r in rows if r["entity"] == "customer")
    # Archiv-Prüfsumme verändert (App-Rolle könnte das): ohne Schlüssel unbemerkt, mit Schlüsseln erkannt
    with SessionLocal() as db:
        db.execute(update(models.RevisionArchive).where(models.RevisionArchive.tenant_id == tid,
                                                        models.RevisionArchive.seq == trip["seq"])
                   .values(data_sha256="0" * 64))
        db.commit()
    assert verify(client)["ok"]
    res = verify_with(client, admin_keys(w))
    assert not res["ok"] and res["broken_at"] == trip["seq"] and "Archiv-Inhalt" in res["reason"]
    # Archiv einer anderen Revision untergeschoben → auch ohne Schlüssel erkannt
    with SessionLocal() as db:
        src = db.get(models.RevisionArchive, (tid, other["seq"]))
        db.execute(update(models.RevisionArchive).where(models.RevisionArchive.tenant_id == tid,
                                                        models.RevisionArchive.seq == trip["seq"])
                   .values(env=src.env, wraps=src.wraps, data_sha256=src.data_sha256))
        db.commit()
    res = verify(client)
    assert not res["ok"] and res["broken_at"] == trip["seq"] and "Archiv" in res["reason"]
    r = client.get(f"{T}/history/trip/{w.ids['trip']}", headers=admin_keys(w))
    assert r.status_code == 409
    # gespeicherter Hash einer bereinigten Revision verändert → Verkettung bzw. Anker brechen
    tamper_revision(tid, other["seq"], hash="f" * 64)
    res = verify(client)
    assert not res["ok"] and not res["chain_ok"]


# ---------- Verweigerungen ----------
def test_purge_refusals(rich, client):  # noqa: F811
    w = rich
    with pytest.raises(Refused, match="unbekannt"):
        purge(engine, "gibtsnicht")
    with pytest.raises(Refused, match="plain"):
        purge(engine, "privat")
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 200
    with pytest.raises(Refused, match="migrating"):
        purge(engine, "privat")
    assert client.post(f"{M}/abort", headers=ADMIN).status_code == 200
    migrate(client, w)
    with pytest.raises(Refused, match="ohne Archiv-Eintrag"):
        purge(engine, "privat")
    assert main(["--tenant", "privat", "--execute", "--approved-by", "x"]) == 2
    rows = archive_all(client, w)
    tid = tenant_id()
    # Archiv passt nicht mehr zum Klartext (Prüfsumme) → verweigert
    with SessionLocal() as db:
        db.execute(update(models.RevisionArchive).where(models.RevisionArchive.tenant_id == tid,
                                                        models.RevisionArchive.seq == rows[0]["seq"])
                   .values(data_sha256="0" * 64))
        db.commit()
    with pytest.raises(Refused, match="Klartext entspricht nicht"):
        purge(engine, "privat", execute=True, approved_by="Test")
    with SessionLocal() as db:
        rev = db.scalar(select(models.Revision).where(models.Revision.tenant_id == tid,
                                                      models.Revision.seq == rows[0]["seq"]))
        db.execute(update(models.RevisionArchive).where(models.RevisionArchive.tenant_id == tid,
                                                        models.RevisionArchive.seq == rows[0]["seq"])
                   .values(data_sha256=hashlib.sha256(rev.data.encode()).hexdigest()))
        db.commit()
    # Hash-Kette vor der Bereinigung gebrochen (gehashtes Feld am Trigger vorbei geändert) → verweigert
    last = rows[-1]
    tamper_revision(tid, last["seq"], actor_name="Fälscher")
    with pytest.raises(Refused, match="Hash-Kette vor der Bereinigung"):
        purge(engine, "privat", execute=True, approved_by="Test")
    assert set(plaintext_left(tid)) == set(SECRETS)
    tamper_revision(tid, last["seq"], actor_name=last["actor_name"])
    assert purge(engine, "privat", execute=True, approved_by="Test").purged == len(rows)
    assert plaintext_left(tid) == []


@pytest.mark.requires_pg
def test_purge_needs_owner(enc, client):
    """App-Rolle (nur DML, kein Owner): Bereinigung verweigert, UPDATE auf revisions nicht erlaubt."""
    from sqlalchemy import create_engine
    from sqlalchemy.exc import ProgrammingError

    from app import migrate
    w = enc
    archive_all(client, w)
    role = f"fzbapp_{uid()[:8]}"
    migrate.setup_app_role(engine, role, "apppw")
    url = engine.url.set(username=role, password="apppw")
    app_engine = create_engine(url)
    try:
        with pytest.raises(Refused, match="nicht Owner"):
            purge(app_engine, "privat", execute=True, approved_by="Test")
        with app_engine.connect() as c, pytest.raises(ProgrammingError):
            c.execute(text("UPDATE revisions SET data = '{}'"))
        with app_engine.connect() as c, pytest.raises(ProgrammingError):
            c.execute(text("ALTER TABLE revisions DISABLE TRIGGER fzb_revisions_no_change"))
    finally:
        app_engine.dispose()
        with engine.begin() as c:
            c.exec_driver_sql(f"DROP OWNED BY {role}")
            c.exec_driver_sql(f"DROP ROLE {role}")
    s = purge(engine, "privat", execute=True, approved_by="Test")
    assert s.purged > 0
    # Trigger danach wieder aktiv: App-seitiges UPDATE als Owner scheitert am Trigger
    with pytest.raises(Exception, match="unveränderlich"), engine.begin() as c:
        c.exec_driver_sql("UPDATE revisions SET actor_name = 'x' WHERE seq = 1")


def test_plain_sync_unaffected_by_archive_tables(client):
    """Klartext-Mandant: Status 0, Sync und Prüfung wie bisher."""
    vid = uid()
    assert sync(client, op("vehicle", vid, {"name": "Golf", "initial_km": 0}))["results"][0]["status"] == "applied"
    st = client.get(f"{A}/status", headers=ADMIN).json()
    assert st == {"mode": "plain", "plain_head": None, "candidates": 0, "archived": 0, "pending": 0, "purged": 0}
    res = client.get(f"{T}/audit/verify", params={"full": 1}).json()
    assert res["ok"] and res["purged"] == 0 and res["verification_mode"] == FULL
