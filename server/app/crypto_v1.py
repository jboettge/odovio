"""Krypto-Suite odovio-v1 – Referenz-Implementierung (docs/KRYPTO-SPEC.md).

Reine Funktionen ohne Zustand und ohne I/O. Zufall nur über `os.urandom` bzw. die Bibliothek; für Testvektoren
lassen sich Nonce/Schlüssel explizit übergeben. Fehler → `CryptoError` (ohne Schlüssel- oder Klartext-Inhalte).
"""
from __future__ import annotations

import base64
import hashlib
import os
import re
from dataclasses import dataclass

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes, hpke
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

NONCE_LEN = 12
KEY_LEN = 32
HPKE_ENC_LEN = 32
_SUITE = hpke.Suite(hpke.KEM.X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.AES_256_GCM)


class CryptoError(Exception):
    """Prüfung fehlgeschlagen (Tag, Signatur, Prüfsumme, Länge, Kodierung)."""


# ---------- Kodierung (Kap. 2) ----------
_B64URL = re.compile(r"^[A-Za-z0-9_-]*$")


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def unb64(text: str) -> bytes:
    if not isinstance(text, str) or not _B64URL.match(text) or len(text) % 4 == 1:
        raise CryptoError("Kodierung ungültig")
    out = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    if b64(out) != text:   # nicht-kanonische Endbits
        raise CryptoError("Kodierung ungültig")
    return out


def _bytes(x: bytes | str | int) -> bytes:
    if isinstance(x, bytes):
        return x
    if isinstance(x, bool):
        raise TypeError("bool nicht erlaubt")
    if isinstance(x, int):
        if x < 0:
            raise ValueError("negative Zahl")
        return str(x).encode("ascii")
    return x.encode("utf-8")


def lp(x: bytes | str | int) -> bytes:
    b = _bytes(x)
    return len(b).to_bytes(4, "big") + b


def T(*items: bytes | str | int) -> bytes:  # noqa: N802 – Name wie in der Spezifikation
    return b"".join(lp(i) for i in items)


# ---------- Bausteine (Kap. 1) ----------
def hkdf(ikm: bytes, info: bytes, salt: bytes = b"") -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=KEY_LEN, salt=salt or None, info=info).derive(ikm)


def seal(key: bytes, plaintext: bytes, aad: bytes, nonce: bytes | None = None) -> bytes:
    """AES-256-GCM → nonce ‖ ct ‖ tag."""
    if len(key) != KEY_LEN:
        raise CryptoError("Schlüssellänge ungültig")
    n = nonce if nonce is not None else os.urandom(NONCE_LEN)
    if len(n) != NONCE_LEN:
        raise CryptoError("Nonce-Länge ungültig")
    return n + AESGCM(key).encrypt(n, plaintext, aad)


def open_(key: bytes, blob: bytes, aad: bytes) -> bytes:
    if len(key) != KEY_LEN or len(blob) < NONCE_LEN + 16:
        raise CryptoError("Länge ungültig")
    try:
        return AESGCM(key).decrypt(blob[:NONCE_LEN], blob[NONCE_LEN:], aad)
    except InvalidTag:
        raise CryptoError("Entschlüsselung fehlgeschlagen") from None


def hpke_seal(public_key: bytes, info: bytes, plaintext: bytes) -> bytes:
    """HPKE Base, Single-Shot, aad leer → enc ‖ ct."""
    return _SUITE.encrypt(plaintext, X25519PublicKey.from_public_bytes(public_key), info=info)


def hpke_open(private_key: bytes, info: bytes, blob: bytes) -> bytes:
    if len(blob) < HPKE_ENC_LEN + 16:
        raise CryptoError("Länge ungültig")
    try:
        return _SUITE.decrypt(blob, X25519PrivateKey.from_private_bytes(private_key), info=info)
    except (InvalidTag, ValueError):   # bewusst ohne Details
        raise CryptoError("Entschlüsselung fehlgeschlagen") from None


def sign(seed: bytes, message: bytes) -> bytes:
    return Ed25519PrivateKey.from_private_bytes(seed).sign(message)


def verify(public_key: bytes, message: bytes, signature: bytes) -> None:
    try:
        Ed25519PublicKey.from_public_bytes(public_key).verify(signature, message)
    except (InvalidSignature, ValueError):
        raise CryptoError("Signatur ungültig") from None


# ---------- Konto (Kap. 3) ----------
@dataclass(frozen=True)
class AccountKeys:
    x25519_sk: bytes
    ed25519_seed: bytes

    @classmethod
    def generate(cls) -> AccountKeys:
        return cls(os.urandom(32), os.urandom(32))

    @classmethod
    def from_bundle(cls, akb: bytes) -> AccountKeys:
        if len(akb) != 64:
            raise CryptoError("Kontoschlüssel ungültig")
        return cls(akb[:32], akb[32:])

    @property
    def bundle(self) -> bytes:
        return self.x25519_sk + self.ed25519_seed

    @property
    def x25519_pk(self) -> bytes:
        return X25519PrivateKey.from_private_bytes(self.x25519_sk).public_key().public_bytes_raw()

    @property
    def ed25519_pk(self) -> bytes:
        return Ed25519PrivateKey.from_private_bytes(self.ed25519_seed).public_key().public_bytes_raw()


CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
_CROCKFORD_IN = {c: i for i, c in enumerate(CROCKFORD)} | {"I": 1, "L": 1, "O": 0}


def recovery_encode(rk: bytes) -> str:
    if len(rk) != 32:
        raise CryptoError("Code ungültig")
    data = rk + hashlib.sha256(rk).digest()[:2]
    bits = int.from_bytes(data, "big") << 3          # 272 Bit → 275 Bit (55 × 5), Null-Bits angehängt
    chars = [CROCKFORD[(bits >> (5 * (54 - i))) & 31] for i in range(55)]
    return "-".join("".join(chars[i:i + 5]) for i in range(0, 55, 5))


def recovery_decode(text: str) -> bytes:
    s = re.sub(r"[\s-]", "", text).upper()
    if len(s) != 55 or any(c not in _CROCKFORD_IN for c in s):
        raise CryptoError("Code falsch")
    bits = 0
    for c in s:
        bits = (bits << 5) | _CROCKFORD_IN[c]
    if bits & 0b111:
        raise CryptoError("Code falsch")
    data = (bits >> 3).to_bytes(34, "big")
    rk, check = data[:32], data[32:]
    if hashlib.sha256(rk).digest()[:2] != check:
        raise CryptoError("Code falsch")
    return rk


def unlock_key(secret: bytes, method: str, sub: str) -> bytes:
    return hkdf(secret, T("odovio-v1 unlock", method, sub))


def wrap_account(akb: bytes, secret: bytes, method: str, sub: str, cred_id: str = "",
                 nonce: bytes | None = None) -> bytes:
    return seal(unlock_key(secret, method, sub), akb, T("odovio-v1 akb", sub, method, cred_id), nonce)


def unwrap_account(blob: bytes, secret: bytes, method: str, sub: str, cred_id: str = "") -> bytes:
    akb = open_(unlock_key(secret, method, sub), blob, T("odovio-v1 akb", sub, method, cred_id))
    if len(akb) != 64:
        raise CryptoError("Kontoschlüssel ungültig")
    return akb


PRF_SALT = hashlib.sha256(b"odovio-v1 prf salt").digest()


# ---------- Stufenschlüssel (Kap. 4) ----------
def kid(tenant: str, level: str, gen: int) -> str:
    if gen < 1:
        raise ValueError("gen ≥ 1")
    return f"{tenant}/{level}/{gen}"


def keys_encode(pairs: list[tuple[str, bytes]]) -> bytes:
    out = b""
    for k, v in pairs:
        if len(v) != KEY_LEN:
            raise CryptoError("Schlüssellänge ungültig")
        out += lp(k) + lp(v)
    return out


def keys_decode(data: bytes) -> list[tuple[str, bytes]]:
    items, i = [], 0
    while i < len(data):
        parts = []
        for _ in range(2):
            if i + 4 > len(data):
                raise CryptoError("Länge ungültig")
            n = int.from_bytes(data[i:i + 4], "big")
            i += 4
            if i + n > len(data):
                raise CryptoError("Länge ungültig")
            parts.append(data[i:i + n])
            i += n
        if len(parts[1]) != KEY_LEN:
            raise CryptoError("Schlüssellänge ungültig")
        items.append((parts[0].decode("utf-8"), parts[1]))
    return items


def grant_seal(recipient_x25519_pk: bytes, tenant: str, key_id: str, recipient_sub: str, lk: bytes) -> bytes:
    return hpke_seal(recipient_x25519_pk, T("odovio-v1 grant", tenant, key_id, recipient_sub), lk)


def grant_open(recipient_x25519_sk: bytes, tenant: str, key_id: str, recipient_sub: str, blob: bytes) -> bytes:
    lk = hpke_open(recipient_x25519_sk, T("odovio-v1 grant", tenant, key_id, recipient_sub), blob)
    if len(lk) != KEY_LEN:
        raise CryptoError("Schlüssellänge ungültig")
    return lk


def grant_sig_input(tenant: str, key_id: str, recipient_sub: str, recipient_x25519_pk: bytes, granter_sub: str,
                    hpke_blob: bytes) -> bytes:
    return T("odovio-v1 grant-sig", tenant, key_id, recipient_sub, recipient_x25519_pk, granter_sub, hpke_blob)


def invite_seal(secret: bytes, tenant: str, invite_id: str, pairs: list[tuple[str, bytes]],
                nonce: bytes | None = None) -> bytes:
    ik = hkdf(secret, T("odovio-v1 invite", tenant, invite_id))
    return seal(ik, keys_encode(pairs), T("odovio-v1 invite", tenant, invite_id), nonce)


def invite_open(secret: bytes, tenant: str, invite_id: str, blob: bytes) -> list[tuple[str, bytes]]:
    ik = hkdf(secret, T("odovio-v1 invite", tenant, invite_id))
    return keys_decode(open_(ik, blob, T("odovio-v1 invite", tenant, invite_id)))


# ---------- Einträge (Kap. 5) ----------
def rec_aad(tenant: str, typ: str, rid: str, version: int, part: str) -> bytes:
    return T("odovio-v1 rec", tenant, typ, rid, version, part)


def dek_aad(tenant: str, typ: str, rid: str, version: int, part: str, key_id: str) -> bytes:
    return T("odovio-v1 dek", tenant, typ, rid, version, part, key_id)


def dek_acct_info(tenant: str, typ: str, rid: str, version: int, part: str, sub: str) -> bytes:
    return T("odovio-v1 dek-acct", tenant, typ, rid, version, part, sub)


def rec_sig_input(env: dict) -> bytes:
    items: list[bytes | str | int] = ["odovio-v1 rec-sig", env["tenant"], env["type"], env["id"], env["version"],
                                      "1" if env["deleted"] else "0", env.get("vehicle") or "",
                                      env.get("period") or ""]
    for name in sorted(env["parts"]):
        p = env["parts"][name]
        items += [name, unb64(p["n"]), unb64(p["ct"])]
    return T(*items)


def _check_env(env: dict) -> None:
    if env.get("v") != 1 or not isinstance(env.get("parts"), dict):
        raise CryptoError("Umschlag ungültig")
    v = env.get("version")
    if not isinstance(v, int) or isinstance(v, bool) or v < 0:
        raise CryptoError("Umschlag ungültig")


def seal_record(*, tenant: str, typ: str, rid: str, version: int, deleted: bool, vehicle: str | None,
                period: str | None, parts: dict[str, bytes], wraps: dict[str, list], author: str,
                author_seed: bytes, deks: dict[str, bytes] | None = None,
                nonces: dict[str, bytes] | None = None) -> dict:
    """parts: Name → Klartext (UTF-8-JSON). wraps: Name → Liste von ("lk", kid, LK) bzw. ("acct", sub, x25519_pk)."""
    env: dict = {"v": 1, "tenant": tenant, "type": typ, "id": rid, "version": version, "deleted": deleted,
                 "vehicle": vehicle, "period": period, "parts": {}, "author": author}
    for name, pt in parts.items():
        dek = (deks or {}).get(name) or os.urandom(KEY_LEN)
        blob = seal(dek, pt, rec_aad(tenant, typ, rid, version, name), (nonces or {}).get(name))
        wl = []
        for w in wraps.get(name, []):
            if w[0] == "lk":
                _, key_id, lk = w
                wn = (nonces or {}).get(f"{name}:{key_id}")
                wb = seal(lk, dek, dek_aad(tenant, typ, rid, version, name, key_id), wn)
                wl.append({"kid": key_id, "n": b64(wb[:NONCE_LEN]), "ct": b64(wb[NONCE_LEN:])})
            elif w[0] == "acct":
                _, sub, pk = w
                info = dek_acct_info(tenant, typ, rid, version, name, sub)
                wl.append({"kid": f"acct:{sub}", "hpke": b64(hpke_seal(pk, info, dek))})
            else:
                raise ValueError("Wrap-Art unbekannt")
        env["parts"][name] = {"n": b64(blob[:NONCE_LEN]), "ct": b64(blob[NONCE_LEN:]), "wraps": wl}
    env["sig"] = b64(sign(author_seed, rec_sig_input(env)))
    return env


def verify_record(env: dict, author_ed25519_pk: bytes) -> None:
    _check_env(env)
    verify(author_ed25519_pk, rec_sig_input(env), unb64(env["sig"]))


def open_part(env: dict, name: str, *, level_keys: dict[str, bytes] | None = None,
              account: tuple[str, bytes] | None = None) -> bytes:
    """Teil entschlüsseln mit einem passenden Stufenschlüssel (kid → LK) oder dem Kontoschlüssel (sub, x25519_sk).
    Die Signatur prüft der Aufrufer vorher (verify_record)."""
    _check_env(env)
    p = env["parts"].get(name)
    if p is None:
        raise CryptoError("Teil fehlt")
    t, typ, rid, ver = env["tenant"], env["type"], env["id"], env["version"]
    dek = None
    for w in p.get("wraps", []):
        k = w.get("kid", "")
        if level_keys and k in level_keys and "ct" in w:
            dek = open_(level_keys[k], unb64(w["n"]) + unb64(w["ct"]), dek_aad(t, typ, rid, ver, name, k))
            break
        if account and k == f"acct:{account[0]}" and "hpke" in w:
            dek = hpke_open(account[1], dek_acct_info(t, typ, rid, ver, name, account[0]), unb64(w["hpke"]))
            break
    if dek is None or len(dek) != KEY_LEN:
        raise CryptoError("Kein passender Schlüssel")
    return open_(dek, unb64(p["n"]) + unb64(p["ct"]), rec_aad(t, typ, rid, ver, name))


# ---------- Schlüssel an den Server (Kap. 6) ----------
def request_keys_info(tenant: str, sub: str, srv_kid: str) -> bytes:
    return T("odovio-v1 request-keys", tenant, sub, srv_kid)


def request_keys_seal(server_pk: bytes, srv_kid: str, tenant: str, sub: str, exp: int,
                      pairs: list[tuple[str, bytes]]) -> str:
    pt = lp(exp) + keys_encode(pairs)
    return f"{srv_kid}.{b64(hpke_seal(server_pk, request_keys_info(tenant, sub, srv_kid), pt))}"


MAX_REQUEST_KEY_TTL = 300


def request_keys_open(header: str, server_keys: dict[str, bytes], tenant: str, sub: str,
                      now: int) -> dict[str, bytes]:
    """Header `Odovio-Keys` → {kid: LK}. server_keys: srv_kid → X25519-Privatschlüssel (aktuell + vorheriger)."""
    srv_kid, sep, blob = header.partition(".")
    if not sep or srv_kid not in server_keys:
        raise CryptoError("Serverschlüssel unbekannt")
    pt = hpke_open(server_keys[srv_kid], request_keys_info(tenant, sub, srv_kid), unb64(blob))
    if len(pt) < 4:
        raise CryptoError("Länge ungültig")
    n = int.from_bytes(pt[:4], "big")
    exp_b = pt[4:4 + n]
    if len(exp_b) != n or not exp_b.isdigit():
        raise CryptoError("Ablauf ungültig")
    exp = int(exp_b)
    if exp < now or exp > now + MAX_REQUEST_KEY_TTL:
        raise CryptoError("Ablauf ungültig")
    return dict(keys_decode(pt[4 + n:]))
