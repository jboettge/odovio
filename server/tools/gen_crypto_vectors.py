"""Testvektoren für odovio-v1 erzeugen (docs/crypto/vectors-v1.json).

Aufruf aus server/:  python -m tools.gen_crypto_vectors
Deterministisch bis auf HPKE (zufälliger Ephemeral-Schlüssel): HPKE-Vektoren sind reine Entschlüsselungs-Vektoren.
"""
import hashlib
import json
import pathlib

from app import crypto_v1 as c

OUT = pathlib.Path(__file__).resolve().parents[2] / "docs" / "crypto" / "vectors-v1.json"


def h(b: bytes) -> str:
    return b.hex()


def det(label: str, n: int = 32) -> bytes:
    """Deterministische Testbytes."""
    out = b""
    i = 0
    while len(out) < n:
        out += hashlib.sha256(f"{label}/{i}".encode()).digest()
        i += 1
    return out[:n]


def main() -> None:
    v: dict = {"suite": "odovio-v1",
               "note": "Bytes als Hex, Felder b64 wie im Protokoll; HPKE-Blobs nur entschlüsseln."}

    v["T"] = [{"items": ["odovio-v1 rec", "t", "trip", 0, 17, ""],
               "hex": h(c.T("odovio-v1 rec", "t", "trip", 0, 17, ""))},
              {"items_hex": [h(b"\x00\xff"), h(b"")], "hex": h(c.T(b"\x00\xff", b""))}]
    v["b64"] = {"valid": [{"hex": h(b), "b64": c.b64(b)} for b in (b"", b"f", b"fo", b"foo", b"\xfb\xff\xfe")],
                "invalid": ["Zg==", "Zg=", "Z", "+/8", "Zh", "ab$c"]}

    ikm, info = det("hkdf-ikm"), b"odovio test info"
    v["hkdf"] = [{"ikm": h(ikm), "salt": "", "info": h(info), "okm": h(c.hkdf(ikm, info))}]

    key, nonce, aad = det("aead-key"), det("aead-nonce", 12), c.T("aad", "x")
    v["aead"] = [{"key": h(key), "nonce": h(nonce), "aad": h(aad), "pt": h(b"odovio"),
                  "blob": h(c.seal(key, b"odovio", aad, nonce))},
                 {"key": h(key), "nonce": h(nonce), "aad": h(b""), "pt": h(b""),
                  "blob": h(c.seal(key, b"", b"", nonce))}]

    acct = c.AccountKeys(det("acct-x"), det("acct-ed"))
    msg = b"odovio sign test"
    v["account"] = {"x25519_sk": h(acct.x25519_sk), "x25519_pk": h(acct.x25519_pk),
                    "ed25519_seed": h(acct.ed25519_seed), "ed25519_pk": h(acct.ed25519_pk),
                    "akb": h(acct.bundle), "msg": h(msg), "sig": h(c.sign(acct.ed25519_seed, msg))}

    rk = det("recovery")
    code = c.recovery_encode(rk)
    variants = [code, code.lower(), code.replace("-", ""), code.replace("-", " ")]
    alt = code.replace("1", "I").replace("0", "O")
    variants.append(alt)
    bad = code[:-1] + ("0" if code[-1] != "0" else "1")
    v["recovery"] = {"rk": h(rk), "code": code, "decode_ok": variants,
                     "decode_fail": [bad, code[:-2], code + "0", "U" + code[1:]]}
    for s in v["recovery"]["decode_ok"]:
        assert c.recovery_decode(s) == rk
    for s in v["recovery"]["decode_fail"]:
        try:
            c.recovery_decode(s)
            raise AssertionError(s)
        except c.CryptoError:
            pass

    sub = "8f1c2e4a-0000-4000-8000-000000000001"
    unl = []
    for method, secret, cred in (("recovery", rk, ""), ("passkey", det("prf-out"), c.b64(det("cred", 16))),
                                 ("device", det("device-secret"), "pair-1")):
        n = det(f"unlock-nonce-{method}", 12)
        unl.append({"method": method, "secret": h(secret), "sub": sub, "cred_id": cred, "nonce": h(n),
                    "uwk": h(c.unlock_key(secret, method, sub)), "akb": h(acct.bundle),
                    "blob": h(c.wrap_account(acct.bundle, secret, method, sub, cred, n))})
    v["unlock"] = unl
    v["prf_salt"] = h(c.PRF_SALT)

    tenant = "familie-muster-7k2q"
    lk_read, lk_veh, lk_priv = det("lk-read"), det("lk-veh"), det("lk-priv")
    veh = "3d6f0b1e-1111-4111-8111-000000000002"
    kid_read, kid_veh, kid_priv = c.kid(tenant, "read", 1), c.kid(tenant, f"veh.{veh}", 1), c.kid(tenant, "priv", 2)

    granter = c.AccountKeys(det("granter-x"), det("granter-ed"))
    gsub = "8f1c2e4a-0000-4000-8000-000000000009"
    gblob = c.grant_seal(acct.x25519_pk, tenant, kid_read, sub, lk_read)
    gsi = c.grant_sig_input(tenant, kid_read, sub, acct.x25519_pk, gsub, gblob)
    v["grant"] = {"tenant": tenant, "kid": kid_read, "recipient_sub": sub, "recipient_x25519_sk": h(acct.x25519_sk),
                  "recipient_x25519_pk": h(acct.x25519_pk), "hpke": h(gblob), "lk": h(lk_read),
                  "granter_sub": gsub, "granter_ed25519_pk": h(granter.ed25519_pk),
                  "sig_input": h(gsi), "sig": h(c.sign(granter.ed25519_seed, gsi))}

    isec, iid = det("invite-secret"), "inv-0001"
    pairs = [(kid_veh, lk_veh), (kid_read, lk_read)]
    v["invite"] = {"secret": h(isec), "secret_b64": c.b64(isec), "tenant": tenant, "invite_id": iid,
                   "keys": [{"kid": k, "lk": h(x)} for k, x in pairs], "nonce": h(det("invite-nonce", 12)),
                   "blob": h(c.invite_seal(isec, tenant, iid, pairs, det("invite-nonce", 12)))}

    core = json.dumps({"km_start": 53410, "km_end": 53423, "driver": "Jakob Muster",
                       "start": "2026-12-05T07:38:00+01:00"}, separators=(",", ":")).encode()
    detail = json.dumps({"purpose": "Kunde Bern", "category": "business"}, separators=(",", ":")).encode()
    rid = "5a0c9d2b-2222-4222-8222-000000000003"
    env = c.seal_record(tenant=tenant, typ="trip", rid=rid, version=3, deleted=False, vehicle=veh, period="2026-12",
                        parts={"core": core, "detail": detail},
                        wraps={"core": [("lk", kid_veh, lk_veh)],
                               "detail": [("lk", kid_read, lk_read), ("acct", sub, acct.x25519_pk)]},
                        author=sub, author_seed=acct.ed25519_seed,
                        deks={"core": det("dek-core"), "detail": det("dek-detail")},
                        nonces={"core": det("n-core", 12), "detail": det("n-detail", 12),
                                f"core:{kid_veh}": det("nw-core", 12), f"detail:{kid_read}": det("nw-detail", 12)})
    tampered = json.loads(json.dumps(env))
    tampered["period"] = "2026-11"
    swapped = json.loads(json.dumps(env))
    swapped["parts"]["core"]["wraps"][0]["ct"] = env["parts"]["detail"]["wraps"][0]["ct"]
    v["record"] = {"author_ed25519_pk": h(acct.ed25519_pk), "level_keys": {kid_veh: h(lk_veh), kid_read: h(lk_read),
                                                                            kid_priv: h(lk_priv)},
                   "account_sub": sub, "account_x25519_sk": h(acct.x25519_sk),
                   "envelope": env, "sig_input": h(c.rec_sig_input(env)),
                   "expect": {"core": core.decode(), "detail": detail.decode()},
                   "deks": {"core": h(det("dek-core")), "detail": h(det("dek-detail"))},
                   "fail_signature": tampered, "fail_open_core": swapped,
                   "note": "detail ist zusätzlich per HPKE an acct:{sub} eingepackt; open mit account_x25519_sk "
                           "muss gelingen; fail_signature: Signatur ungültig; fail_open_core: core mit "
                           "Stufenschlüssel nicht entschlüsselbar"}

    srv_sk = det("server-sk")
    srv_pk = c.X25519PrivateKey.from_private_bytes(srv_sk).public_key().public_bytes_raw()
    now = 1_796_000_000
    hdr = c.request_keys_seal(srv_pk, "srv-20261206", tenant, sub, now + 120, [(kid_read, lk_read), (kid_veh, lk_veh)])
    v["request_keys"] = {"server_sk": h(srv_sk), "server_pk": h(srv_pk), "srv_kid": "srv-20261206",
                         "tenant": tenant, "sub": sub, "now": now, "header": hdr,
                         "keys": [{"kid": kid_read, "lk": h(lk_read)}, {"kid": kid_veh, "lk": h(lk_veh)}],
                         "fail_now": [now + 121, now - 181], "fail_sub": "8f1c2e4a-0000-4000-8000-00000000000f"}

    # Selbstprüfung
    c.verify_record(env, acct.ed25519_pk)
    assert c.open_part(env, "core", level_keys={kid_veh: lk_veh}) == core
    assert c.open_part(env, "detail", account=(sub, acct.x25519_sk)) == detail
    assert c.request_keys_open(hdr, {"srv-20261206": srv_sk}, tenant, sub, now) == {kid_read: lk_read, kid_veh: lk_veh}
    assert c.grant_open(acct.x25519_sk, tenant, kid_read, sub, gblob) == lk_read

    OUT.write_text(json.dumps(v, ensure_ascii=False, indent=2) + "\n")
    print(OUT)


if __name__ == "__main__":
    main()
