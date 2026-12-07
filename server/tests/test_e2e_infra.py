"""Verschlüsselung Variante B, Phase 2a (docs/KONZEPT-E2E.md Kap. 0, docs/KRYPTO-SPEC.md): Migration 0007,
Server-Schlüssel, Kontoschlüssel, Entsperr-Blobs, Zuteilungen, `Odovio-Keys` je Anfrage, Log-Schwärzung und
`validate_envelope`.

Szenario: Mandant «privat»; Verwalter user-1, Bearbeiter user-2, Leser user-3 (über ein gefälschtes Keycloak-
Verzeichnis, kein Netz), Gast gast-1 mit Freigabe von Fahrzeug A, Fremder fremd-1."""
import datetime as dt
import io
import json
import logging
import os
import time
from types import SimpleNamespace

import pytest
from sqlalchemy import inspect, text
from sqlalchemy.exc import IntegrityError

from app import crypto_v1 as cv
from app import e2e, e2e_keys, members, models, security, vault_check
from app.auth import User
from app.db import SessionLocal, engine
from app.main import Access
from app.migrate import alembic_config, create_schema

from .conftest import T, bearer_token, op, reset_db, sync, uid

ADMIN = bearer_token(groups=["/fahrzeugbuch/privat/admin"], name="Vera Verwalterin")
WRITER = bearer_token(groups=["/fahrzeugbuch/privat"], sub="user-2")
READER = bearer_token(groups=["/fahrzeugbuch/privat/lesen"], sub="user-3")
GUEST = bearer_token(sub="gast-1", groups=[])
STRANGER = bearer_token(sub="fremd-1", groups=[])
SUBS = {"admin": "user-1", "writer": "user-2", "reader": "user-3", "guest": "gast-1", "stranger": "fremd-1"}
HEADERS = {"admin": ADMIN, "writer": WRITER, "reader": READER, "guest": GUEST, "stranger": STRANGER}
MASTER = bytes(range(32))
C = "/api/v2/crypto"
G = f"{C}/tenants/privat/grants"


@pytest.fixture(autouse=True)
def server_master(monkeypatch):
    monkeypatch.setenv("CRYPTO_SERVER_MASTER", cv.b64(MASTER))
    monkeypatch.delenv("ALLOW_UNSUPPORTED_DOWNGRADE", raising=False)
    e2e_keys.reset()
    yield
    e2e_keys.reset()


class FakeKC:
    """Keycloak-Verzeichnis ohne Netz: Gruppenpfad → Mitglieder."""

    def __init__(self, by_role: dict[str, list[str]]):
        self.paths = members.role_paths("privat")
        self.by_path = {self.paths[r]: [{"id": s} for s in subs] for r, subs in by_role.items()}

    def group_id(self, path):
        return path if path in self.by_path else None

    def group_members(self, gid):
        return self.by_path.get(gid, [])


@pytest.fixture
def kc(monkeypatch):
    fake = FakeKC({"admin": ["user-1"], "write": ["user-2"], "read": ["user-3"]})
    monkeypatch.setattr(members, "admin_client", lambda: fake)
    return fake


def put_account(client, who, keys=None, expect=201):
    keys = keys or cv.AccountKeys.generate()
    r = client.put(f"{C}/account", json={"x25519_pk": cv.b64(keys.x25519_pk), "ed25519_pk": cv.b64(keys.ed25519_pk)},
                   headers=HEADERS[who])
    assert r.status_code == expect, r.text
    return keys


def share_vehicle(client, vid, who="guest"):
    inv = client.post(f"{T}/vehicles/{vid}/invites", json={"role": "write"}, headers=ADMIN).json()
    r = client.post(f"/api/invites/{inv['token']}/accept", headers=HEADERS[who])
    assert r.status_code == 200, r.text


@pytest.fixture
def world(client):
    """Konten für alle, Fahrzeuge A (mit Gast geteilt) und B, Stufenschlüssel (Klartext nur im Test)."""
    w = SimpleNamespace(a=uid(), b=uid(), keys={}, lk={})
    for vid, name in ((w.a, "A"), (w.b, "B")):
        res = sync(client, op("vehicle", vid, {"name": name, "plate": "ZH 1", "initial_km": 0}), headers=ADMIN)
        assert res["results"][0]["status"] == "applied"
    share_vehicle(client, w.a)
    for who in ("admin", "writer", "reader", "guest", "stranger"):
        w.keys[who] = put_account(client, who)
    return w


def lk(w, kid):
    return w.lk.setdefault(kid, os.urandom(32))


def grant_item(w, kid, recipient, granter="admin", tenant="privat", hpke=None, signer=None):
    rk = w.keys[recipient]
    sub = SUBS[recipient]
    blob = hpke if hpke is not None else cv.grant_seal(rk.x25519_pk, tenant, kid, sub, lk(w, kid))
    sig = cv.sign((signer or w.keys[granter]).ed25519_seed,
                  cv.grant_sig_input(tenant, kid, sub, rk.x25519_pk, SUBS[granter], blob))
    return {"kid": kid, "recipient_sub": sub, "hpke": cv.b64(blob), "sig": cv.b64(sig)}


def post_grants(client, *items, who="admin", expect=201):
    r = client.post(G, json={"grants": list(items)}, headers=HEADERS[who])
    assert r.status_code == expect, r.text
    return r.json()


def bootstrap(client, w, *levels, gen=1):
    """Verwalter teilt sich die Stufen selbst zu (erste Zuteilung einer Stufe)."""
    post_grants(client, *[grant_item(w, f"privat/{lv}/{gen}", "admin") for lv in levels])


def active_kids(client, who):
    r = client.get(G, headers=HEADERS[who])
    assert r.status_code == 200, r.text
    return sorted(g["kid"] for g in r.json())


# ---------- Migration 0007 ----------
def test_upgrade_0006_to_0007_tables_and_unique_active_grant():
    from alembic import command
    reset_db()
    try:
        with engine.connect() as conn:
            command.upgrade(alembic_config(conn), "0006")
            conn.commit()
        assert "key_grants" not in inspect(engine).get_table_names()
        create_schema(engine)
        names = set(inspect(engine).get_table_names())
        assert {"account_keys", "account_unlocks", "key_grants", "tenant_crypto"} <= names
        ins = ("INSERT INTO key_grants (id, tenant_id, kid, recipient_sub, hpke, granter_sub, sig, created_at, "
               "revoked_at) VALUES (:id, 1, 't/read/1', 'u', 'h', 'g', 's', '2026-12-06T00:00:00+00:00', :rev)")
        with engine.begin() as conn:
            conn.exec_driver_sql("INSERT INTO tenants (id, slug, name, seq, head_hash) VALUES (1, 't', 't', 0, 'x')")
            conn.execute(text(ins), {"id": "g1", "rev": "2026-12-06T01:00:00+00:00"})   # entzogen
            conn.execute(text(ins), {"id": "g2", "rev": None})                          # aktiv
            conn.exec_driver_sql("INSERT INTO tenant_crypto (tenant_id, gens, updated_at) VALUES (1, '{}', 'x')")
            assert conn.exec_driver_sql("SELECT mode FROM tenant_crypto").scalar() == "plain"
        with pytest.raises(IntegrityError), engine.begin() as conn:
            conn.execute(text(ins), {"id": "g3", "rev": None})                          # zweite aktive
        with engine.connect() as conn, pytest.raises(RuntimeError, match="nicht unterstützt"):
            command.downgrade(alembic_config(conn), "0006")
        assert "key_grants" in inspect(engine).get_table_names()
    finally:
        reset_db()


def test_0007_is_compatible_with_previous():
    from alembic.script import ScriptDirectory

    from app import migrate
    script = ScriptDirectory.from_config(alembic_config())
    assert script.get_revision("0007").module.compatible_with_previous is True
    # 0008 (Umschläge, Phase 2b-1) nicht: ältere Images läsen verschlüsselte Einträge als leeren Klartext
    assert script.get_revision("0008").module.compatible_with_previous is False
    # 0009 (Archiv, Phase 2b-3) rein additiv → der Code von 0008 läuft darauf
    assert script.get_revision("0009").module.compatible_with_previous is True
    # 0010 (Schlüsselpaket der Einladung, Phase 3) rein additiv → der Code von 0009 und 0008 läuft darauf
    assert script.get_revision("0010").module.compatible_with_previous is True
    assert migrate.compatible_previous() == ["0009", "0008"]


# ---------- Server-Schlüssel ----------
def test_server_key_deterministic_from_master(client):
    assert client.get(f"{C}/server-key", headers={"Authorization": ""}).status_code == 401
    r = client.get(f"{C}/server-key")
    assert r.status_code == 200, r.text
    body = r.json()
    today = dt.datetime.now(dt.UTC).date()
    assert body["kid"] == f"srv-{today:%Y%m%d}"
    assert body["previous"]["kid"] == f"srv-{today - dt.timedelta(days=1):%Y%m%d}"
    assert body["not_after"] == f"{today + dt.timedelta(days=1)}T00:00:00Z"
    sk = cv.hkdf(MASTER, cv.T("odovio-v1 server-key", today.isoformat()))
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    assert cv.unb64(body["pk"]) == X25519PrivateKey.from_private_bytes(sk).public_key().public_bytes_raw()
    assert set(e2e_keys.private_keys()) == {body["kid"], body["previous"]["kid"]}
    # zweiter Abruf (anderer Worker mit gleichem Geheimnis) → gleicher Schlüssel
    e2e_keys.reset()
    assert client.get(f"{C}/server-key").json() == body


def test_server_key_without_master_random_and_single_warning(monkeypatch, caplog):
    monkeypatch.delenv("CRYPTO_SERVER_MASTER")
    e2e_keys.reset()
    with caplog.at_level(logging.WARNING, logger="fahrzeugbuch.e2e"):
        a = e2e_keys.public_info()
        assert e2e_keys.public_info() == a
        e2e_keys.private_keys()
    assert [r.getMessage() for r in caplog.records if r.name == "fahrzeugbuch.e2e"].__len__() == 1
    e2e_keys.reset()
    assert e2e_keys.public_info()["pk"] != a["pk"]        # anderer Prozess → anderer Schlüssel


@pytest.mark.parametrize("bad", ["kurz", cv.b64(bytes(31)), cv.b64(bytes(32)) + "=", "!" * 43])
def test_server_key_invalid_master_aborts(monkeypatch, bad):
    monkeypatch.setenv("CRYPTO_SERVER_MASTER", bad)
    e2e_keys.reset()
    with pytest.raises(e2e_keys.ServerKeyError, match="32 Byte"):
        e2e_keys.init()


# ---------- Kontoschlüssel ----------
def test_account_keys(client):
    assert client.get(f"{C}/account").status_code == 404
    for body in ({"x25519_pk": cv.b64(bytes(31)), "ed25519_pk": cv.b64(bytes(32))},
                 {"x25519_pk": cv.b64(bytes(32)), "ed25519_pk": cv.b64(os.urandom(32))},     # x25519 = 0
                 {"x25519_pk": cv.b64(os.urandom(32)) + "=", "ed25519_pk": cv.b64(os.urandom(32))}):
        assert client.put(f"{C}/account", json=body).status_code in (400, 422)
    assert client.put(f"{C}/account", json={"x25519_pk": cv.b64(os.urandom(32))}).status_code == 422
    keys = put_account(client, "admin")
    put_account(client, "admin", keys, expect=200)                         # gleiche Schlüssel: idempotent
    put_account(client, "admin", cv.AccountKeys.generate(), expect=409)    # Wechsel (noch) nicht
    r = client.get(f"{C}/account", headers=ADMIN)
    assert r.status_code == 200 and r.json()["x25519_pk"] == cv.b64(keys.x25519_pk)
    assert r.json()["sub"] == "user-1"
    assert client.get(f"{C}/account", headers=WRITER).status_code == 404


# ---------- Entsperr-Blobs ----------
def _unlock(keys, method, sub="user-1", cred_id=""):
    secret = os.urandom(32)
    return {"method": method, "cred_id": cred_id,
            "blob": cv.b64(cv.wrap_account(keys.bundle, secret, method, sub, cred_id))}


def test_unlocks(client):
    keys = cv.AccountKeys.generate()
    U = f"{C}/account/unlocks"
    assert client.put(U, json=_unlock(keys, "recovery")).status_code == 409            # erst Konto
    put_account(client, "admin", keys)
    assert client.get(U).json() == []
    assert client.put(U, json={**_unlock(keys, "recovery"), "cred_id": "x"}).status_code == 400
    assert client.put(U, json={**_unlock(keys, "passkey"), "cred_id": ""}).status_code == 400
    assert client.put(U, json={**_unlock(keys, "passkey", cred_id="a/b"), "cred_id": "a/b"}).status_code == 400
    assert client.put(U, json={**_unlock(keys, "recovery"), "blob": cv.b64(os.urandom(91))}).status_code == 400
    assert client.put(U, json={**_unlock(keys, "recovery"), "method": "password"}).status_code == 422
    assert client.put(U, json=_unlock(keys, "recovery")).status_code == 201
    rec2 = _unlock(keys, "recovery")
    assert client.put(U, json=rec2).status_code == 200                                 # ersetzt (genau einer)
    pk = _unlock(keys, "passkey", cred_id="Y3JlZC0x")
    assert client.put(U, json=pk).status_code == 201
    got = client.get(U).json()
    assert [(u["method"], u["cred_id"]) for u in got] == [("passkey", "Y3JlZC0x"), ("recovery", "")]
    assert got[1]["blob"] == rec2["blob"]
    # nur der eigene Benutzer sieht seine Blobs
    assert client.get(U, headers=WRITER).json() == []
    # entfernen: unbekannt → 404, passkey → 204, letzter → 409
    assert client.delete(f"{U}/passkey", params={"cred_id": "nope"}).status_code == 404
    assert client.delete(f"{U}/passkey", params={"cred_id": "Y3JlZC0x"}).status_code == 204
    assert client.delete(f"{U}/passkey", params={"cred_id": "Y3JlZC0x"}).status_code == 404
    assert client.delete(f"{U}/recovery").status_code == 409
    assert client.delete(f"{U}/password").status_code == 422
    with SessionLocal() as db:                    # weich entfernt: Zeile bleibt, Blob geleert
        row = db.query(models.AccountUnlock).filter_by(method="passkey").one()
        assert row.deleted_at is not None and row.blob is None
    assert client.put(U, json=pk).status_code == 201                                   # wiederbelebt
    assert len(client.get(U).json()) == 2


def test_unlock_rate_limit(client, monkeypatch):
    monkeypatch.setenv("RATE_E2E_ACCOUNT", "3")
    put_account(client, "admin")
    codes = [client.put(f"{C}/account/unlocks", json={"method": "recovery", "blob": "x"}).status_code
             for _ in range(3)]
    assert codes == [400, 400, 429]


# ---------- Schlüssel anderer Personen ----------
def test_user_keys_only_with_shared_tenant(world, client, kc):
    for who, target, code in (("admin", "writer", 200), ("admin", "guest", 200), ("guest", "admin", 200),
                              ("writer", "reader", 200), ("stranger", "admin", 404), ("admin", "stranger", 404),
                              ("stranger", "stranger", 200)):
        r = client.get(f"{C}/users/{SUBS[target]}/keys", headers=HEADERS[who])
        assert r.status_code == code, (who, target, r.text)
        if code == 200:
            assert r.json()["ed25519_pk"] == cv.b64(world.keys[target].ed25519_pk)
    assert client.get(f"{C}/users/unbekannt/keys", headers=ADMIN).status_code == 404
    assert client.get(f"{C}/users/a%2Fb/keys", headers=ADMIN).status_code == 404


def test_user_keys_without_keycloak_uses_journal(world, client):
    # ohne Keycloak: user-2 kennt der Server nur, wenn er im Mandanten geschrieben hat
    assert client.get(f"{C}/users/user-2/keys", headers=ADMIN).status_code == 404
    sync(client, op("vehicle", uid(), {"name": "C", "plate": "ZH 2", "initial_km": 0}), headers=WRITER)
    assert client.get(f"{C}/users/user-2/keys", headers=ADMIN).status_code == 200


# ---------- Zuteilungen ----------
def test_grants_bootstrap_and_level_policy(world, client, kc):
    w, A, B = world, world.a, world.b
    # nur Verwalter; Leser/Bearbeiter/Gast → 403
    for who in ("writer", "reader", "guest"):
        post_grants(client, grant_item(w, "privat/read/1", "admin", granter=who), who=who, expect=403)
    # erste Zuteilung einer Stufe nur an sich selbst
    r = post_grants(client, grant_item(w, "privat/read/1", "writer"), expect=403)
    assert "zuerst sich selbst" in r["detail"]
    first = [grant_item(w, "privat/read/1", who) for who in ("admin", "writer", "reader")]
    assert post_grants(client, *first) == {"created": 3, "unchanged": 0}
    # Wiederholung: unverändert; abweichend → 409
    assert post_grants(client, *first) == {"created": 0, "unchanged": 3}
    post_grants(client, grant_item(w, "privat/read/1", "admin"), expect=409)
    post_grants(client, grant_item(w, "privat/read/1", "writer", hpke=os.urandom(80)), expect=409)
    # priv: nur ab Bearbeiten
    bootstrap(client, w, "priv")
    post_grants(client, grant_item(w, "privat/priv/1", "writer"))
    assert "nicht berechtigt" in post_grants(client, grant_item(w, "privat/priv/1", "reader"), expect=403)["detail"]
    assert "nicht berechtigt" in post_grants(client, grant_item(w, "privat/priv/1", "guest"), expect=403)["detail"]
    # veh: Mitglieder und Freigabe-Empfänger dieses Fahrzeugs
    bootstrap(client, w, f"veh.{A}", f"veh.{B}")
    post_grants(client, grant_item(w, f"privat/veh.{A}/1", "guest"), grant_item(w, f"privat/veh.{A}/1", "reader"))
    post_grants(client, grant_item(w, f"privat/veh.{B}/1", "guest"), expect=403)
    post_grants(client, grant_item(w, f"privat/veh.{A}/1", "stranger"), expect=403)
    # shr.{v}.{s}: s selbst (mit Freigabe von v) und Mitglieder ab Bearbeiten
    shr = f"privat/shr.{A}.gast-1/1"
    bootstrap(client, w, f"shr.{A}.gast-1", f"shr.{B}.gast-1", f"shr.{A}.gast-2")
    post_grants(client, grant_item(w, shr, "guest"), grant_item(w, shr, "writer"))
    post_grants(client, grant_item(w, shr, "reader"), expect=403)
    post_grants(client, grant_item(w, f"privat/shr.{B}.gast-1/1", "guest"), expect=403)   # keine Freigabe von B
    post_grants(client, grant_item(w, f"privat/shr.{A}.gast-2/1", "guest"), expect=403)   # fremde Person
    with SessionLocal() as db:
        t = db.query(models.Tenant).filter_by(slug="privat").one()
        assert e2e.gens(db, t.id) == {"read": 1, "priv": 1, f"veh.{A}": 1, f"veh.{B}": 1, f"shr.{A}.gast-1": 1,
                                      f"shr.{B}.gast-1": 1, f"shr.{A}.gast-2": 1}
    assert active_kids(client, "guest") == sorted([f"privat/veh.{A}/1", shr])
    assert active_kids(client, "reader") == sorted(["privat/read/1", f"privat/veh.{A}/1"])
    # Empfänger erhält einen öffnebaren Schlüssel
    g = next(x for x in client.get(G, headers=GUEST).json() if x["kid"] == shr)
    assert cv.grant_open(w.keys["guest"].x25519_sk, "privat", shr, "gast-1", cv.unb64(g["hpke"])) == w.lk[shr]


def test_grants_rotation_and_not_held(world, client, kc):
    w = world
    bootstrap(client, w, "read")
    # neue Generation an andere, ohne sie selbst zu halten → 403; an sich selbst (Rotation) → ok
    post_grants(client, grant_item(w, "privat/read/2", "writer"), expect=403)
    post_grants(client, grant_item(w, "privat/read/2", "admin"), grant_item(w, "privat/read/2", "writer"))
    # ältere Generation an neue Mitglieder weiterhin (Verwalter hält sie)
    post_grants(client, grant_item(w, "privat/read/1", "reader"))
    # Generation, die niemand hält (Lücke)
    with SessionLocal() as db:
        t = db.query(models.Tenant).filter_by(slug="privat").one()
        assert e2e.gens(db, t.id)["read"] == 2
    # Verwalter ohne eigene Zuteilung einer bestehenden Stufe (z. B. zweiter Verwalter) → 403
    bootstrap(client, w, "priv")
    with SessionLocal() as db:
        g = db.query(models.KeyGrant).filter_by(kid="privat/priv/1", recipient_sub="user-1").one()
        g.revoked_at = "2026-12-06T00:00:00+00:00"
        db.commit()
    assert "nicht im eigenen Besitz" in post_grants(client, grant_item(w, "privat/priv/1", "writer"),
                                                    expect=403)["detail"]


def test_grants_validation(world, client, kc):
    w, A = world, world.a
    bootstrap(client, w, "read")
    bad_kids = ["firma/read/1", "privat/read/0", "privat/read/01", "privat/read/x", "privat/foo/1", "privat/read",
                f"privat/veh.{A.upper()}/1", "privat/veh.123/1", f"privat/shr.{A}/1", f"privat/shr.{A}.a/b/1",
                "Privat/read/1", "privat//read/1", "privat/read/1/2"]
    for kid in bad_kids:
        item = grant_item(w, kid, "writer")
        r = client.post(G, json={"grants": [item]}, headers=ADMIN)
        assert r.status_code == 400 and "Schlüsselkennung" in r.json()["detail"], (kid, r.text)
    # Signatur: falscher Schlüssel, verändertes hpke, falscher Empfänger-Schlüssel
    r = post_grants(client, grant_item(w, "privat/read/1", "writer", signer=w.keys["writer"]), expect=400)
    assert r["detail"] == "Zuteilung 1: Signatur ungültig"
    item = grant_item(w, "privat/read/1", "writer")
    blob = bytearray(cv.unb64(item["hpke"]))
    blob[-1] ^= 1
    post_grants(client, {**item, "hpke": cv.b64(bytes(blob))}, expect=400)
    post_grants(client, {**item, "recipient_sub": "user-3"}, expect=400)
    # Längen/Kodierung
    post_grants(client, {**item, "hpke": cv.b64(os.urandom(79))}, expect=400)
    post_grants(client, {**item, "sig": cv.b64(os.urandom(63))}, expect=400)
    post_grants(client, {**item, "sig": item["sig"] + "="}, expect=422)
    post_grants(client, {**item, "extra": 1}, expect=422)
    assert client.post(G, json={"grants": []}, headers=ADMIN).status_code == 422
    post_grants(client, item, item, expect=400)                                 # doppelt im Stapel
    # Empfänger ohne Konto
    with SessionLocal() as db:
        db.query(models.AccountKey).filter_by(sub="user-3").delete()
        db.commit()
    post_grants(client, grant_item(w, "privat/read/1", "reader"), expect=409)
    # alles oder nichts: gültige Zuteilung vor einer ungültigen wird nicht gespeichert
    post_grants(client, item, grant_item(w, "privat/read/1", "stranger"), expect=403)
    assert active_kids(client, "writer") == []
    # Aufrufer ohne Konto
    post_grants(client, item, who="admin")
    with SessionLocal() as db:
        db.query(models.AccountKey).filter_by(sub="user-1").delete()
        db.commit()
    post_grants(client, grant_item(w, "privat/read/1", "guest"), expect=409)


def test_grants_list_and_revoke(world, client, kc):
    w = world
    bootstrap(client, w, "read")
    post_grants(client, grant_item(w, "privat/read/1", "writer"), grant_item(w, "privat/read/1", "reader"))
    assert active_kids(client, "writer") == ["privat/read/1"]
    assert client.get(G, params={"all": 1}, headers=READER).status_code == 403
    assert client.get(G, params={"all": 1}, headers=GUEST).status_code == 403
    every = client.get(G, params={"all": 1}, headers=ADMIN).json()
    assert sorted(g["recipient_sub"] for g in every) == ["user-1", "user-2", "user-3"]
    assert {g["granter_sub"] for g in every} == {"user-1"}
    assert client.get(G, headers=GUEST).json() == []
    assert client.get(G, headers=STRANGER).status_code == 403
    rv = {"kid": "privat/read/1", "recipient_sub": "user-3"}
    assert client.post(f"{G}/revoke", json=rv, headers=WRITER).status_code == 403
    assert client.post(f"{G}/revoke", json=rv, headers=ADMIN).status_code == 204
    assert client.post(f"{G}/revoke", json=rv, headers=ADMIN).status_code == 404
    assert active_kids(client, "reader") == []
    # Neuzuteilung nach Entzug möglich (neue Zeile)
    post_grants(client, grant_item(w, "privat/read/1", "reader"))
    assert active_kids(client, "reader") == ["privat/read/1"]


def test_grants_without_keycloak_journal_fallback(world, client):
    w = world
    bootstrap(client, w, "read", "priv")
    post_grants(client, grant_item(w, "privat/read/1", "writer"), expect=403)       # unbekannt
    sync(client, op("vehicle", uid(), {"name": "C", "plate": "ZH 2", "initial_km": 0}), headers=WRITER)
    post_grants(client, grant_item(w, "privat/read/1", "writer"))                    # Autor → «read»
    post_grants(client, grant_item(w, "privat/priv/1", "writer"), expect=403)       # Rolle unbekannt
    # Gast (Freigabe) gilt nie als Mitglied, auch wenn er geschrieben hat
    post_grants(client, grant_item(w, "privat/read/1", "guest"), expect=403)


def test_grants_keycloak_unavailable(world, client, monkeypatch):
    from app.geo import UpstreamError

    class Down:
        def group_id(self, path):
            raise UpstreamError("down")
    monkeypatch.setattr(members, "admin_client", lambda: Down())
    bootstrap(client, world, "read")
    r = post_grants(client, grant_item(world, "privat/read/1", "writer"), expect=503)
    assert r["detail"] == "Mitgliederverzeichnis nicht erreichbar"


def test_grant_rate_limit(world, client, kc, monkeypatch):
    monkeypatch.setenv("RATE_E2E_GRANTS", "2")
    item = grant_item(world, "privat/read/1", "admin")
    assert [client.post(G, json={"grants": [item]}, headers=ADMIN).status_code for _ in range(3)] == [201, 201, 429]


# ---------- Odovio-Keys je Anfrage ----------
def keys_header(tenant="privat", sub="user-1", pairs=(), exp=None, day="today"):
    info = e2e_keys.public_info()
    ref = info if day == "today" else info["previous"]
    exp = int(time.time()) + 120 if exp is None else exp
    return cv.request_keys_seal(cv.unb64(ref["pk"]), ref["kid"], tenant, sub, exp, list(pairs))


def _request(header):
    from starlette.requests import Request
    hdrs = [] if header is None else [(b"odovio-keys", header.encode())]
    return Request({"type": "http", "method": "GET", "path": "/", "headers": hdrs, "query_string": b""})


def load(header, sub="user-1", role="admin", member=True):
    with SessionLocal() as db:
        t = db.query(models.Tenant).filter_by(slug="privat").one()
        req = _request(header)
        e2e.load_request_keys(req, db, t, sub, role, member)
        return e2e.request_keys(req)


def test_request_keys_filtering(world, client, kc):
    w, A = world, world.a
    bootstrap(client, w, "read", f"veh.{A}")
    post_grants(client, grant_item(w, f"privat/veh.{A}/1", "guest"))
    read, veh = lk(w, "privat/read/1"), lk(w, f"privat/veh.{A}/1")
    pairs = [("privat/read/1", read), (f"privat/veh.{A}/1", veh), ("firma/read/1", os.urandom(32)),
             ("privat/priv/1", os.urandom(32)), ("kaputt", os.urandom(32)), ("privat/read/2", os.urandom(32))]
    assert load(None) == {}
    # Verwalter: gehaltene kids + Bootstrap (Stufe priv noch ohne Zuteilung); fremder Mandant, kaputte kid und
    # nicht gehaltene neue Generation einer bestehenden Stufe fallen weg
    assert load(keys_header(pairs=pairs)) == {"privat/read/1": read, f"privat/veh.{A}/1": veh,
                                              "privat/priv/1": pairs[3][1]}
    # Gast: nur seine Zuteilung, kein Bootstrap
    got = load(keys_header(sub="gast-1", pairs=pairs), sub="gast-1", role="write", member=False)
    assert got == {f"privat/veh.{A}/1": veh}
    # Bearbeiter (Mitglied, nicht Verwalter): ohne Zuteilung nichts
    assert load(keys_header(sub="user-2", pairs=pairs), sub="user-2", role="write") == {}
    # Schlüssel von gestern wird angenommen
    assert load(keys_header(pairs=pairs[:1], day="previous")) == {"privat/read/1": read}


@pytest.mark.parametrize("case", ["expired", "too_far", "wrong_tenant", "wrong_sub", "unknown_srv", "garbage",
                                  "no_dot", "huge", "old_srv"])
def test_request_keys_invalid(world, client, case):
    now = int(time.time())
    header = {
        "expired": lambda: keys_header(exp=now - 5),
        "too_far": lambda: keys_header(exp=now + 400),
        "wrong_tenant": lambda: keys_header(tenant="firma"),
        "wrong_sub": lambda: keys_header(sub="user-2"),
        "unknown_srv": lambda: "srv-19990101." + keys_header().split(".", 1)[1],
        "garbage": lambda: e2e_keys.public_info()["kid"] + ".!!!",
        "no_dot": lambda: "abc",
        "huge": lambda: keys_header() + "A" * 20000,
        "old_srv": lambda: keys_header().replace(e2e_keys.public_info()["kid"], "srv-20000101", 1),
    }[case]()
    with pytest.raises(Exception) as exc:
        load(header)
    assert getattr(exc.value, "status_code", None) == 400 and exc.value.detail == e2e.KEYS_INVALID
    r = client.get(f"{T}/vehicles", headers={**ADMIN, "Odovio-Keys": header})
    assert r.status_code == 400 and r.json() == {"detail": e2e.KEYS_INVALID}


def test_request_keys_http_routes(world, client, kc):
    bootstrap(client, world, "read")
    good = keys_header(pairs=[("privat/read/1", lk(world, "privat/read/1"))])
    assert client.get(f"{T}/vehicles", headers={**ADMIN, "Odovio-Keys": good}).status_code == 200
    assert client.get(G, headers={**ADMIN, "Odovio-Keys": good}).status_code == 200
    # Gast im Fahrzeug-Scope: eigener Header gilt, fremder (sub) nicht
    gh = keys_header(sub="gast-1")
    assert client.get(f"{T}/vehicles", headers={**GUEST, "Odovio-Keys": gh}).status_code == 200
    assert client.get(f"{T}/vehicles", headers={**GUEST, "Odovio-Keys": good}).status_code == 400


def test_request_keys_never_logged(world, client, kc, caplog):
    """Header-Wert erscheint in keinem Log (allgemein, Sicherheits-Log als JSON, Zugriffslog) – gültig wie ungültig."""
    bootstrap(client, world, "read")
    good = keys_header(pairs=[("privat/read/1", lk(world, "privat/read/1"))])
    bad = keys_header(exp=int(time.time()) - 5)
    sec_buf = io.StringIO()
    sec = logging.StreamHandler(sec_buf)
    sec.setFormatter(security.JsonFormatter())
    sec_logger = logging.getLogger("fahrzeugbuch.security")
    sec_logger.addHandler(sec)
    try:
        with caplog.at_level(logging.DEBUG):
            for h in (good, bad, good + "x", "srv-x." + good.split(".", 1)[1]):
                for path in (f"{T}/vehicles", G, f"{T}/does-not-exist", f"{T}/sync"):
                    client.get(path, headers={**ADMIN, "Odovio-Keys": h})
                    r = client.post(path, json={"ops": "x"}, headers={**ADMIN, "Odovio-Keys": h})
                    assert h not in r.text
            # Zugriffslog (uvicorn.access) über den Filter
            from app.logfilter import StripQueryFilter
            rec = logging.LogRecord("uvicorn.access", logging.INFO, "", 0, '%s - "%s %s HTTP/%s" %d',
                                    ("1.2.3.4", "GET", f"{T}/vehicles", "1.1", 200), None)
            StripQueryFilter().filter(rec)
            logging.getLogger("uvicorn.access").handle(rec)
    finally:
        sec_logger.removeHandler(sec)
    logged = caplog.text + sec_buf.getvalue() + "".join(json.dumps(getattr(r, "security", {})) for r in caplog.records)
    assert "e2e_keys_rejected" in sec_buf.getvalue()
    for h in (good, bad):
        for piece in (h, h.split(".", 1)[1], h.split(".", 1)[1][:40]):
            assert piece not in logged
    assert cv.b64(lk(world, "privat/read/1")) not in logged


def test_cors_allows_odovio_keys(client, monkeypatch):
    monkeypatch.setenv("CORS_ORIGINS", "https://app.example.test")
    r = client.options(f"{T}/vehicles", headers={"Origin": "https://app.example.test",
                                                  "Access-Control-Request-Method": "GET",
                                                  "Access-Control-Request-Headers": "authorization,odovio-keys"})
    assert r.status_code == 204 and "Odovio-Keys" in r.headers["access-control-allow-headers"]


# ---------- validate_envelope ----------
@pytest.fixture
def vault(world, client, kc):
    """Stufen read, priv, veh.A, shr.A.gast-1 an Verwalter und Gast; Access-Objekte für die Prüfung."""
    w, A = world, world.a
    bootstrap(client, w, "read", "priv", f"veh.{A}", f"veh.{w.b}", f"shr.{A}.gast-1")
    post_grants(client, grant_item(w, f"privat/veh.{A}/1", "guest"), grant_item(w, f"privat/shr.{A}.gast-1/1", "guest"))
    with SessionLocal() as db:
        t = db.query(models.Tenant).filter_by(slug="privat").one()
        db.expunge(t)
    w.tenant = t
    w.admin = Access(t, "admin", User(sub="user-1", name="v", tenants={"privat": "admin"}))
    w.guest = Access(t, "write", User(sub="gast-1", name="g"), vehicle_scope=frozenset({A}),
                     share_roles={A: "write"})
    return w


def envelope(w, typ="trip", who="admin", core=None, detail=None, vehicle="A", period="2026-12", rid=None,
             tenant="privat", author=None, seed=None, version=1, deleted=False):
    vehicle = {"A": w.a, "B": w.b}.get(vehicle, vehicle)
    parts, wraps = {}, {}
    if core is not None:
        parts["core"], wraps["core"] = b'{"km":1}', [("lk", k, lk(w, k)) for k in core]
    if detail is not None:
        parts["detail"], wraps["detail"] = b'{"note":"x"}', [("lk", k, lk(w, k)) for k in detail]
    return cv.seal_record(tenant=tenant, typ=typ, rid=rid or uid(), version=version, deleted=deleted,
                          vehicle=vehicle, period=period, parts=parts, wraps=wraps, author=author or SUBS[who],
                          author_seed=seed or w.keys[who].ed25519_seed)


def check(w, env, typ="trip", access=None):
    with SessionLocal() as db:
        vault_check.validate_envelope(db, access or w.admin, env, typ)


def bad(w, env, match, typ="trip", access=None):
    with pytest.raises(vault_check.EnvelopeError, match=match):
        check(w, env, typ, access)


def test_validate_envelope_positive(vault):
    w, A = vault, vault.a
    veh, read, priv, shr = f"privat/veh.{A}/1", "privat/read/1", "privat/priv/1", f"privat/shr.{A}.gast-1/1"
    check(w, envelope(w, core=[veh], detail=[read]))
    check(w, envelope(w, core=[veh], detail=[priv, shr]))
    check(w, envelope(w, core=[veh], detail=[read], deleted=True, version=7))
    check(w, envelope(w, "vehicle", core=[veh], vehicle=A, period=None, rid=A), "vehicle")
    for typ in ("fuel", "fuel_entry", "odometer", "maintenance", "maintenance_item", "attachment"):
        check(w, envelope(w, typ, core=[veh], period=None), typ)
    check(w, envelope(w, "trip_period", core=[veh]), "trip_period")
    for typ in ("customer", "purpose_rule", "tax_param"):
        check(w, envelope(w, typ, detail=[read], vehicle=None, period=None), typ)
    check(w, envelope(w, "place", detail=[priv], vehicle=None, period=None), "place")
    check(w, envelope(w, "material_article", detail=[read], vehicle=None, period=None), "material_article")
    check(w, envelope(w, "material_article", detail=[read, veh], period=None), "material_article")
    # Gast (Fahrzeug-Scope): eigene Fahrt mit Fahrzeug- und shr-Schlüssel
    check(w, envelope(w, who="guest", core=[veh], detail=[shr]), access=w.guest)
    # vehicle/period fehlend = null (Kap. 7)
    env = envelope(w, "customer", detail=[read], vehicle=None, period=None)
    del env["vehicle"], env["period"]
    check(w, env, "customer")


def test_validate_envelope_negative(vault):
    w, A, B = vault, vault.a, vault.b
    veh, read, priv, shr = f"privat/veh.{A}/1", "privat/read/1", "privat/priv/1", f"privat/shr.{A}.gast-1/1"
    good = envelope(w, core=[veh], detail=[read])
    bad(w, good, "Typ", typ="fuel")
    bad(w, good, "Typ", typ="unbekannt")
    bad(w, {**good, "extra": 1}, "Felder")
    bad(w, {k: v for k, v in good.items() if k != "sig"}, "Felder")
    bad(w, {**good, "v": True}, "Suite")
    bad(w, {**good, "v": 2}, "Suite")
    bad(w, {**good, "tenant": "firma"}, "Mandant")
    bad(w, {**good, "id": good["id"].upper()}, "id")
    bad(w, {**good, "version": -1}, "version")
    bad(w, {**good, "deleted": 0}, "deleted")
    bad(w, {**good, "period": "2026-13"}, "period")
    bad(w, envelope(w, core=[veh], detail=[read], period=None), "period")
    bad(w, envelope(w, "fuel", core=[veh]), "period nicht erlaubt", typ="fuel")
    bad(w, envelope(w, core=[veh], detail=[read], vehicle=None), "vehicle")
    bad(w, envelope(w, "customer", detail=[read], period=None), "vehicle nicht erlaubt", typ="customer")
    bad(w, envelope(w, "vehicle", core=[veh], period=None), "eigenen id", typ="vehicle")
    # Autor
    bad(w, envelope(w, who="writer", core=[veh], detail=[read]), "Autor")
    # Signatur: verändert, falscher Schlüssel, Autor ohne Konto
    t = dict(good, parts={**good["parts"], "detail": {**good["parts"]["detail"]}})
    ct = bytearray(cv.unb64(t["parts"]["detail"]["ct"]))
    ct[0] ^= 1
    t["parts"]["detail"]["ct"] = cv.b64(bytes(ct))
    bad(w, t, "Signatur ungültig")
    bad(w, {**good, "period": "2026-11"}, "Signatur ungültig")
    bad(w, envelope(w, core=[veh], detail=[read], seed=w.keys["writer"].ed25519_seed), "Signatur ungültig")
    bad(w, {**good, "sig": cv.b64(os.urandom(63))}, "Signatur")
    # Teile und Stufen je Typ
    bad(w, envelope(w, core=[veh]), "Teile")
    bad(w, envelope(w, "fuel", core=[veh], detail=[read], period=None), "Teile", typ="fuel")
    bad(w, envelope(w, core=[read], detail=[read]), "core")
    bad(w, envelope(w, core=[veh, f"privat/veh.{B}/1"], detail=[read]), "core")
    bad(w, envelope(w, core=[f"privat/veh.{B}/1"], detail=[read]), "core")
    bad(w, envelope(w, core=[veh], detail=[read, priv]), "read oder priv")
    bad(w, envelope(w, core=[veh], detail=[veh]), "read oder priv")
    bad(w, envelope(w, core=[veh], detail=[read, f"privat/shr.{B}.gast-1/1"]), "anderen Fahrzeug")
    bad(w, envelope(w, "customer", detail=[priv], vehicle=None, period=None), "nur read", typ="customer")
    bad(w, envelope(w, "place", detail=[read, priv], vehicle=None, period=None), "read oder priv", typ="place")
    bad(w, envelope(w, "material_article", detail=[veh], period=None), "read", typ="material_article")
    # kid: anderer Mandant, nicht zugeteilt, nicht aktuelle Generation
    bad(w, envelope(w, core=[veh], detail=["firma/read/1"]), "anderen Mandanten")
    bad(w, envelope(w, core=[veh], detail=[read], tenant="firma"), "Mandant")
    bad(w, envelope(w, core=[veh], detail=["privat/read/2"]), "Generation")
    bad(w, envelope(w, who="guest", core=[veh], detail=[read]), "nicht zugeteilt", access=w.guest)
    # acct-Wrap (Variante A) nicht erlaubt
    env = cv.seal_record(tenant="privat", typ="trip", rid=uid(), version=1, deleted=False, vehicle=A,
                         period="2026-12", parts={"core": b"{}", "detail": b"{}"},
                         wraps={"core": [("lk", veh, lk(w, veh))],
                                "detail": [("acct", "user-1", w.keys["admin"].x25519_pk)]},
                         author="user-1", author_seed=w.keys["admin"].ed25519_seed)
    bad(w, env, "nur Stufenschlüssel")
    # Wraps: leer, doppelt, falsche Längen
    e = envelope(w, core=[veh], detail=[read])
    e["parts"]["detail"]["wraps"] = []
    bad(w, e, "wraps")
    e["parts"]["detail"]["wraps"] = [good["parts"]["detail"]["wraps"][0]] * 2
    bad(w, e, "doppelt")
    e["parts"]["detail"]["wraps"] = [{**good["parts"]["detail"]["wraps"][0], "n": cv.b64(os.urandom(11))}]
    bad(w, e, "Länge")
    e["parts"]["detail"]["n"] = "!!"
    bad(w, e, "Kodierung")
    # Fahrzeug-Scope: anderes Fahrzeug bzw. Stammdaten
    bad(w, envelope(w, who="guest", core=[f"privat/veh.{B}/1"], detail=[shr], vehicle="B"), "nicht freigegeben",
        access=w.guest)
    bad(w, envelope(w, "customer", who="guest", detail=[read], vehicle=None, period=None), "nicht freigegeben",
        typ="customer", access=w.guest)
    # nach Rotation: alte Generation für neue Einträge nicht mehr
    with SessionLocal() as db:
        row = db.get(models.TenantCrypto, w.tenant.id)
        row.gens = json.dumps({**json.loads(row.gens), "read": 2})
        db.commit()
    bad(w, envelope(w, core=[veh], detail=[read]), "Generation")
