"""Verschlüsselung Variante B, Phase 3 (Web): Stand des Mandanten (`/status`), offene Zuteilungen
(`/pending-grants`) und das Schlüsselpaket einer Fahrzeug-Einladung (`vehicle_invites.key_blob`, Alembic 0010).

Szenario wie test_e2e_sync (Fixture `enc`): «privat» verschlüsselt; Verwalter user-1, Bearbeiter user-2 (read/
priv/veh.A/veh.B), Leser user-3 (read/veh.A/veh.B), Gast gast-1 mit Freigabe von Fahrzeug A (veh.A, shr.A.gast-1)."""
import os

from app import crypto_v1 as cv

from .conftest import T, op, sync, uid
from .test_e2e_infra import (  # noqa: F401  (Fixtures)
    ADMIN,
    GUEST,
    HEADERS,
    READER,
    STRANGER,
    WRITER,
    C,
    grant_item,
    kc,
    lk,
    post_grants,
    server_master,
    vault,
    world,
)
from .test_e2e_sync import enc, kid  # noqa: F401  (Fixture)

S = f"{C}/tenants/privat/status"
P = f"{C}/tenants/privat/pending-grants"


# ---------- /status ----------
def test_status_plain(client):
    r = client.get(S, headers=ADMIN)
    assert r.status_code == 200, r.text
    assert r.json() == {"mode": "plain", "gens": {}}


def test_status_encrypted_and_scope(request, client):
    w = request.getfixturevalue("enc")
    A, B = w.a, w.b
    full = {"read": 1, "priv": 1, f"veh.{A}": 1, f"veh.{B}": 1, f"shr.{A}.gast-1": 1}
    for who in (ADMIN, WRITER, READER):
        r = client.get(S, headers=who)
        assert r.status_code == 200 and r.json() == {"mode": "encrypted", "gens": full}, r.text
    # Gast (Fahrzeug-Scope A): nur veh.A und die eigene shr-Stufe
    r = client.get(S, headers=GUEST)
    assert r.json() == {"mode": "encrypted", "gens": {f"veh.{A}": 1, f"shr.{A}.gast-1": 1}}
    assert client.get(S, headers=STRANGER).status_code in (403, 404)


# ---------- /pending-grants ----------
def test_pending_grants_plain_and_forbidden(request, client):
    request.getfixturevalue("world")
    request.getfixturevalue("kc")
    r = client.get(P, headers=ADMIN)
    assert r.status_code == 200 and r.json() == {"mode": "plain", "recipients": [], "without_keys": [],
                                                 "new_levels": []}, r.text
    for who in (WRITER, READER, GUEST):
        assert client.get(P, headers=who).status_code == 403


def test_pending_grants_encrypted(request, client):
    w, fake = request.getfixturevalue("enc"), request.getfixturevalue("kc")
    A, B = w.a, w.b
    # Bearbeiter fehlt shr.A.gast-1 (Mitglied ab Bearbeiten); Leser ist vollständig (priv nicht berechtigt)
    r = client.get(P, headers=ADMIN)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["mode"] == "encrypted" and body["new_levels"] == [] and body["without_keys"] == []
    assert [(x["sub"], x["kids"]) for x in body["recipients"]] == [("user-2", [kid(f"shr.{A}.gast-1")])]
    assert body["recipients"][0]["x25519_pk"] == cv.b64(w.keys["writer"].x25519_pk)

    # neues Mitglied ohne Kontoschlüssel → «noch nicht eingerichtet»
    fake.by_path[fake.paths["read"]].append({"id": "user-9"})
    # Freigabe von B an fremd-1 (hat Kontoschlüssel): veh.B zuteilbar, shr.B.fremd-1 noch anzulegen
    inv = client.post(f"{T}/vehicles/{B}/invites", json={"role": "write"}, headers=ADMIN).json()
    assert client.post(f"/api/invites/{inv['token']}/accept", headers=STRANGER).status_code == 200
    body = client.get(P, headers=ADMIN).json()
    assert body["without_keys"] == [{"sub": "user-9", "name": None}]
    assert body["new_levels"] == [f"shr.{B}.fremd-1"]
    got = {x["sub"]: x["kids"] for x in body["recipients"]}
    assert got == {"user-2": [kid(f"shr.{A}.gast-1")], "fremd-1": [kid(f"veh.{B}")]}

    # Verwalter erledigt alles (Bootstrap der neuen Stufe, dann Zuteilungen) → nichts mehr offen ausser user-9
    post_grants(client, grant_item(w, kid(f"shr.{B}.fremd-1"), "admin"))
    body = client.get(P, headers=ADMIN).json()
    got = {x["sub"]: x["kids"] for x in body["recipients"]}
    assert got == {"user-2": sorted([kid(f"shr.{A}.gast-1"), kid(f"shr.{B}.fremd-1")]),
                   "fremd-1": sorted([kid(f"shr.{B}.fremd-1"), kid(f"veh.{B}")])}
    post_grants(client, grant_item(w, kid(f"shr.{A}.gast-1"), "writer"),
                grant_item(w, kid(f"shr.{B}.fremd-1"), "writer"),
                grant_item(w, kid(f"shr.{B}.fremd-1"), "stranger"), grant_item(w, kid(f"veh.{B}"), "stranger"))
    body = client.get(P, headers=ADMIN).json()
    assert body["recipients"] == [] and body["new_levels"] == []
    assert body["without_keys"] == [{"sub": "user-9", "name": None}]


# ---------- Schlüsselpaket der Einladung ----------
def _invite(client, vid):
    r = client.post(f"{T}/vehicles/{vid}/invites", json={"role": "read"}, headers=ADMIN)
    assert r.status_code == 201, r.text
    return r.json()


def test_invite_key_blob_roundtrip(client):
    vid = uid()
    assert sync(client, op("vehicle", vid, {"name": "Golf", "initial_km": 0}),
                headers=ADMIN)["results"][0]["status"] == "applied"
    inv = _invite(client, vid)
    url = f"{T}/vehicles/{vid}/invites/{inv['id']}/key-blob"
    secret, lk_ = os.urandom(32), os.urandom(32)
    blob = cv.b64(cv.invite_seal(secret, "privat", inv["id"], [(f"privat/veh.{vid}/1", lk_)]))

    # ohne Paket: Vorschau mit id, key_blob null
    prev = client.get(f"/api/invites/{inv['token']}", headers=GUEST).json()
    assert prev["id"] == inv["id"] and prev["key_blob"] is None

    assert client.put(url, json={"key_blob": blob}, headers=WRITER).status_code == 403
    assert client.put(url, json={"key_blob": "!" * 50}, headers=ADMIN).status_code == 422
    assert client.put(url, json={"key_blob": blob, "x": 1}, headers=ADMIN).status_code == 422
    assert client.put(url, json={"key_blob": blob}, headers=ADMIN).status_code == 204
    assert client.put(url, json={"key_blob": blob}, headers=ADMIN).status_code == 204      # Wiederholung
    other = cv.b64(cv.invite_seal(secret, "privat", inv["id"], [(f"privat/veh.{vid}/1", os.urandom(32))]))
    assert client.put(url, json={"key_blob": other}, headers=ADMIN).status_code == 409
    bad = f"{T}/vehicles/{vid}/invites/{uid()}/key-blob"
    assert client.put(bad, json={"key_blob": blob}, headers=ADMIN).status_code == 404

    prev = client.get(f"/api/invites/{inv['token']}", headers=GUEST).json()
    assert prev["key_blob"] == blob
    # nur das Geheimnis aus dem Link öffnet das Paket
    assert cv.invite_open(secret, "privat", prev["id"], cv.unb64(prev["key_blob"])) == [
        (f"privat/veh.{vid}/1", lk_)]

    assert client.post(f"/api/invites/{inv['token']}/accept", headers=GUEST).status_code == 200
    assert client.put(url, json={"key_blob": blob}, headers=ADMIN).status_code == 409        # verbraucht
