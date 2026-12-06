"""odovio-v1 gegen die Testvektoren (docs/crypto/vectors-v1.json) und Negativfälle."""
import json
import pathlib

import pytest

from app import crypto_v1 as c

V = json.loads((pathlib.Path(__file__).resolve().parents[2] / "docs" / "crypto" / "vectors-v1.json").read_text())
X = bytes.fromhex


def test_framing_and_b64():
    t0 = V["T"][0]
    assert c.T(*t0["items"]).hex() == t0["hex"]
    t1 = V["T"][1]
    assert c.T(*[X(i) for i in t1["items_hex"]]).hex() == t1["hex"]
    for case in V["b64"]["valid"]:
        assert c.b64(X(case["hex"])) == case["b64"]
        assert c.unb64(case["b64"]) == X(case["hex"])
    for bad in V["b64"]["invalid"]:
        with pytest.raises(c.CryptoError):
            c.unb64(bad)


def test_primitives():
    k = V["hkdf"][0]
    assert c.hkdf(X(k["ikm"]), X(k["info"])).hex() == k["okm"]
    for a in V["aead"]:
        blob = c.seal(X(a["key"]), X(a["pt"]), X(a["aad"]), X(a["nonce"]))
        assert blob.hex() == a["blob"]
        assert c.open_(X(a["key"]), blob, X(a["aad"])) == X(a["pt"])
        with pytest.raises(c.CryptoError):
            c.open_(X(a["key"]), blob[:-1] + bytes([blob[-1] ^ 1]), X(a["aad"]))
    acct = V["account"]
    ak = c.AccountKeys.from_bundle(X(acct["akb"]))
    assert ak.x25519_pk.hex() == acct["x25519_pk"] and ak.ed25519_pk.hex() == acct["ed25519_pk"]
    assert c.sign(ak.ed25519_seed, X(acct["msg"])).hex() == acct["sig"]
    c.verify(ak.ed25519_pk, X(acct["msg"]), X(acct["sig"]))
    with pytest.raises(c.CryptoError):
        c.verify(ak.ed25519_pk, X(acct["msg"]) + b"!", X(acct["sig"]))


def test_recovery_and_unlock():
    r = V["recovery"]
    assert c.recovery_encode(X(r["rk"])) == r["code"]
    for s in r["decode_ok"]:
        assert c.recovery_decode(s) == X(r["rk"])
    for s in r["decode_fail"]:
        with pytest.raises(c.CryptoError):
            c.recovery_decode(s)
    for u in V["unlock"]:
        args = (X(u["secret"]), u["method"], u["sub"], u["cred_id"])
        assert c.unlock_key(X(u["secret"]), u["method"], u["sub"]).hex() == u["uwk"]
        assert c.wrap_account(X(u["akb"]), *args, nonce=X(u["nonce"])).hex() == u["blob"]
        assert c.unwrap_account(X(u["blob"]), *args) == X(u["akb"])
        with pytest.raises(c.CryptoError):   # anderes Konto
            c.unwrap_account(X(u["blob"]), X(u["secret"]), u["method"], u["sub"] + "x", u["cred_id"])
    assert c.PRF_SALT.hex() == V["prf_salt"]


def test_grant_and_invite():
    g = V["grant"]
    lk = c.grant_open(X(g["recipient_x25519_sk"]), g["tenant"], g["kid"], g["recipient_sub"], X(g["hpke"]))
    assert lk == X(g["lk"])
    with pytest.raises(c.CryptoError):
        c.grant_open(X(g["recipient_x25519_sk"]), g["tenant"], g["kid"] + "x", g["recipient_sub"], X(g["hpke"]))
    si = c.grant_sig_input(g["tenant"], g["kid"], g["recipient_sub"], X(g["recipient_x25519_pk"]), g["granter_sub"],
                           X(g["hpke"]))
    assert si.hex() == g["sig_input"]
    c.verify(X(g["granter_ed25519_pk"]), si, X(g["sig"]))
    i = V["invite"]
    pairs = [(k["kid"], X(k["lk"])) for k in i["keys"]]
    assert c.invite_seal(X(i["secret"]), i["tenant"], i["invite_id"], pairs, X(i["nonce"])).hex() == i["blob"]
    assert c.invite_open(c.unb64(i["secret_b64"]), i["tenant"], i["invite_id"], X(i["blob"])) == pairs
    with pytest.raises(c.CryptoError):
        c.invite_open(X(i["secret"]), i["tenant"], "inv-0002", X(i["blob"]))


def test_record():
    r = V["record"]
    env, pk = r["envelope"], X(r["author_ed25519_pk"])
    assert c.rec_sig_input(env).hex() == r["sig_input"]
    c.verify_record(env, pk)
    lks = {k: X(v) for k, v in r["level_keys"].items()}
    assert c.open_part(env, "core", level_keys=lks).decode() == r["expect"]["core"]
    assert c.open_part(env, "detail", level_keys=lks).decode() == r["expect"]["detail"]
    acct = (r["account_sub"], X(r["account_x25519_sk"]))
    assert c.open_part(env, "detail", account=acct).decode() == r["expect"]["detail"]
    with pytest.raises(c.CryptoError):   # Freigabe-Empfänger ohne Stufe read: core nur mit veh-Schlüssel
        c.open_part(env, "core", account=(r["account_sub"], X(r["account_x25519_sk"])))
    with pytest.raises(c.CryptoError):
        c.verify_record(r["fail_signature"], pk)
    with pytest.raises(c.CryptoError):
        c.open_part(r["fail_open_core"], "core", level_keys=lks)
    # Deterministisch nachbauen (ohne HPKE-Wrap): gleiche Chiffrate
    tenant, veh = env["tenant"], env["vehicle"]
    kid_veh = next(k for k in lks if "/veh." in k)
    again = c.seal_record(tenant=tenant, typ="trip", rid=env["id"], version=3, deleted=False, vehicle=veh,
                          period="2026-12", parts={"core": r["expect"]["core"].encode()},
                          wraps={"core": [("lk", kid_veh, lks[kid_veh])]}, author=env["author"],
                          author_seed=b"\0" * 32, deks={"core": X(r["deks"]["core"])},
                          nonces={"core": c.unb64(env["parts"]["core"]["n"]),
                                  f"core:{kid_veh}": c.unb64(env["parts"]["core"]["wraps"][0]["n"])})
    assert again["parts"]["core"] == env["parts"]["core"]


def test_request_keys():
    q = V["request_keys"]
    keys = {q["srv_kid"]: X(q["server_sk"])}
    got = c.request_keys_open(q["header"], keys, q["tenant"], q["sub"], q["now"])
    assert got == {k["kid"]: X(k["lk"]) for k in q["keys"]}
    for now in q["fail_now"]:
        with pytest.raises(c.CryptoError):
            c.request_keys_open(q["header"], keys, q["tenant"], q["sub"], now)
    with pytest.raises(c.CryptoError):
        c.request_keys_open(q["header"], keys, q["tenant"], q["fail_sub"], q["now"])
    with pytest.raises(c.CryptoError):
        c.request_keys_open("srv-unbekannt." + q["header"].split(".", 1)[1], keys, q["tenant"], q["sub"], q["now"])


def test_roundtrip_random():
    a = c.AccountKeys.generate()
    rk = c.unb64(c.b64(bytes(range(32))))
    blob = c.wrap_account(a.bundle, rk, "recovery", "s")
    assert c.AccountKeys.from_bundle(c.unwrap_account(blob, rk, "recovery", "s")) == a
    assert c.recovery_decode(c.recovery_encode(rk)) == rk
