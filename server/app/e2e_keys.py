"""Prozess-Schlüssel des Servers für `Odovio-Keys` (docs/KRYPTO-SPEC.md Kap. 6, Variante B).

Täglich wechselnder X25519-Schlüssel, deterministisch aus dem Geheimnis CRYPTO_SERVER_MASTER (32 Byte, b64url ohne
Padding; auch als CRYPTO_SERVER_MASTER_FILE):
    sk  = HKDF(ikm = master, salt = "", info = T("odovio-v1 server-key", "YYYY-MM-DD"))   (Datum UTC)
    kid = "srv-YYYYMMDD"
Angenommen werden der Schlüssel von heute und von gestern (Clients mit kurz vor Mitternacht geholtem Schlüssel).
Alle Worker und Pods leiten so denselben Schlüssel ab.

Ohne CRYPTO_SERVER_MASTER: zufälliges Geheimnis je Prozess und eine Warnung im Log – nur für Entwicklung mit
EINEM Worker. Mehrere Worker (WEB_CONCURRENCY > 1) oder Pods brauchen das Geheimnis, sonst kennt ein anderer
Worker den veröffentlichten Schlüssel nicht (Anfrage → 400). Ungültiger Wert → Start bricht ab (`init`).
Schlüssel stehen nur im Speicher, nie im Log.
"""
import datetime as dt
import logging
import os
import threading
from functools import lru_cache

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

from . import crypto_v1 as cv

log = logging.getLogger("fahrzeugbuch.e2e")

ENV = "CRYPTO_SERVER_MASTER"
_lock = threading.Lock()
_random_master: bytes | None = None


class ServerKeyError(RuntimeError):
    pass


def _master() -> bytes:
    global _random_master
    raw = (os.environ.get(ENV) or "").strip()
    if raw:
        try:
            master = cv.unb64(raw)
        except cv.CryptoError:
            master = b""
        if len(master) != cv.KEY_LEN:
            raise ServerKeyError(f"{ENV} muss 32 Byte (Base64url ohne Padding) sein")
        return master
    with _lock:
        if _random_master is None:
            _random_master = os.urandom(cv.KEY_LEN)
            log.warning("%s fehlt: zufälliger Server-Schlüssel je Prozess – nur für Entwicklung mit einem Worker "
                        "(mehrere Worker/Pods: %s setzen)", ENV, ENV)
        return _random_master


def init() -> None:
    """Beim Start: Konfiguration prüfen (ungültig → Abbruch, fehlend → einmalige Warnung)."""
    _master()


def reset() -> None:
    """Tests: zwischengespeicherte Schlüssel und Zufallsgeheimnis verwerfen."""
    global _random_master
    with _lock:
        _random_master = None
    _derive.cache_clear()


def kid_for(day: dt.date) -> str:
    return f"srv-{day:%Y%m%d}"


@lru_cache(maxsize=8)
def _derive(master: bytes, day: dt.date) -> tuple[bytes, bytes]:
    sk = cv.hkdf(master, cv.T("odovio-v1 server-key", day.isoformat()))
    pk = X25519PrivateKey.from_private_bytes(sk).public_key().public_bytes_raw()
    return sk, pk


def _today(now: dt.datetime | None = None) -> dt.date:
    return (now or dt.datetime.now(dt.UTC)).astimezone(dt.UTC).date()


def private_keys(now: dt.datetime | None = None) -> dict[str, bytes]:
    """srv_kid → X25519-Privatschlüssel (heute und gestern) für crypto_v1.request_keys_open."""
    master, day = _master(), _today(now)
    return {kid_for(d): _derive(master, d)[0] for d in (day, day - dt.timedelta(days=1))}


def public_info(now: dt.datetime | None = None) -> dict:
    """Antwort von GET /api/v2/crypto/server-key: aktueller Schlüssel (bis Tagesende UTC) und der vorherige."""
    master, day = _master(), _today(now)
    prev = day - dt.timedelta(days=1)
    not_after = dt.datetime.combine(day + dt.timedelta(days=1), dt.time(), dt.UTC)
    return {"kid": kid_for(day), "pk": cv.b64(_derive(master, day)[1]),
            "not_after": not_after.isoformat().replace("+00:00", "Z"),
            "previous": {"kid": kid_for(prev), "pk": cv.b64(_derive(master, prev)[1])}}
