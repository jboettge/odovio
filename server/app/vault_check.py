"""Prüfung eines Umschlags (docs/KRYPTO-SPEC.md Kap. 5/7, docs/KRYPTO-FELDER.md) vor dem Speichern – genutzt vom
Sync verschlüsselter Mandanten (app.e2e_sync), der Umstellung (app.e2e_migration) und dem Umpacken (app.e2e_rewrap).

`validate_envelope(db, access, env, typ)` prüft ohne Schlüssel: Aufbau und Kodierung, Mandant, Autor = Aufrufer,
Signatur mit dem hinterlegten ed25519_pk des Autors, Metadaten `vehicle`/`period` je Typ, Wraps: nur Stufenschlüssel
dieses Mandanten in der für Typ und Teil erlaubten Stufe, in der aktuellen Generation der Stufe (tenant_crypto.gens)
und nur solche, die der Autor selbst zugeteilt hat. Kein `acct:`-Wrap (Variante A).
Fehler → EnvelopeError mit deutscher Meldung, nie mit Schlüssel- oder Klartext-Inhalten.

Typnamen: wie der Sync (`odometer`, `fuel`, …) und zusätzlich wie KRYPTO-FELDER.md (`odometer_reading`,
`fuel_entry`) – welche Schreibweise gilt, entscheidet Phase 2b; `env["type"]` muss exakt `typ` sein.
"""
import re

from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e

UUID_RE = re.compile(rf"^{e2e.UUID}$")
PERIOD_RE = re.compile(r"^\d{4}-(0[1-9]|1[0-2])$")
FIELDS = {"v", "tenant", "type", "id", "version", "deleted", "vehicle", "period", "parts", "author", "sig"}
OPTIONAL = {"vehicle", "period"}
PART_FIELDS = {"n", "ct", "wraps"}
MAX_CT = 512 * 1024
MAX_WRAPS = 16
WRAP_CT_LEN = cv.KEY_LEN + 16

_CORE_ONLY = ("vehicle", "odometer", "odometer_reading", "fuel", "fuel_entry", "maintenance", "maintenance_item",
              "maintenance_material", "attachment", "trip_period")
# Typ → (Teile, vehicle: required | optional | none, period nötig)
TYPES: dict[str, tuple[frozenset[str], str, bool]] = {
    "trip": (frozenset({"core", "detail"}), "required", True),
    **{t: (frozenset({"core"}), "required", t == "trip_period") for t in _CORE_ONLY},
    "material_article": (frozenset({"detail"}), "optional", False),
    **{t: (frozenset({"detail"}), "none", False) for t in ("customer", "purpose_rule", "tax_param", "place")},
}


class EnvelopeError(ValueError):
    pass


def _fail(msg: str):
    raise EnvelopeError(msg)


def _b64(value, what: str, length: int | None = None, minimum: int = 0, maximum: int | None = None) -> bytes:
    try:
        raw = cv.unb64(value)
    except cv.CryptoError:
        raise EnvelopeError(f"{what}: Kodierung ungültig") from None
    if (length is not None and len(raw) != length) or len(raw) < minimum or (maximum and len(raw) > maximum):
        _fail(f"{what}: Länge ungültig")
    return raw


def _structure(env, typ: str, slug: str) -> tuple[frozenset[str], str, bool]:
    if not isinstance(env, dict) or not FIELDS - OPTIONAL <= set(env) <= FIELDS:
        _fail("Umschlag: Felder ungültig")
    if typ not in TYPES or env["type"] != typ:
        _fail("Umschlag: Typ ungültig")
    if type(env["v"]) is not int or env["v"] != 1:
        _fail("Umschlag: Version der Suite ungültig")
    if env["tenant"] != slug:
        _fail("Umschlag: falscher Mandant")
    if not isinstance(env["id"], str) or not UUID_RE.match(env["id"]):
        _fail("Umschlag: id ungültig")
    if type(env["version"]) is not int or env["version"] < 0:
        _fail("Umschlag: version ungültig")
    if type(env["deleted"]) is not bool:
        _fail("Umschlag: deleted ungültig")
    return TYPES[typ]


def _metadata(env: dict, typ: str, vehicle_rule: str, needs_period: bool, scope) -> str | None:
    vehicle, period = env.get("vehicle"), env.get("period")
    if vehicle is not None and (not isinstance(vehicle, str) or not UUID_RE.match(vehicle)):
        _fail("Umschlag: vehicle ungültig")
    if vehicle_rule == "required" and vehicle is None:
        _fail("Umschlag: vehicle fehlt")
    if vehicle_rule == "none" and vehicle is not None:
        _fail("Umschlag: vehicle nicht erlaubt")
    if typ == "vehicle" and vehicle != env["id"]:
        _fail("Umschlag: vehicle muss der eigenen id entsprechen")
    if scope is not None and vehicle not in scope:
        _fail("Umschlag: Fahrzeug nicht freigegeben")
    if needs_period:
        if not isinstance(period, str) or not PERIOD_RE.match(period):
            _fail("Umschlag: period fehlt oder ungültig (YYYY-MM)")
    elif period is not None:
        _fail("Umschlag: period nicht erlaubt")
    return vehicle


def _allowed_levels(typ: str, part: str, kids: list[e2e.Kid], vehicle: str | None) -> None:
    """Stufen je Typ und Teil (KRYPTO-FELDER.md Kap. 3)."""
    kinds = [k.kind for k in kids]
    if part == "core":
        if kinds != ["veh"] or kids[0].vehicle != vehicle:
            _fail("core: nur der Fahrzeugschlüssel dieses Fahrzeugs")
        return
    if typ == "trip":
        main = [k for k in kinds if k in ("read", "priv")]
        shr = [k for k in kids if k.kind == "shr"]
        if len(main) > 1 or len(shr) > 1 or len(main) + len(shr) != len(kids) or not kids:
            _fail("detail: read oder priv, höchstens ein shr")
        if any(k.vehicle != vehicle for k in shr):
            _fail("detail: shr gehört zu einem anderen Fahrzeug")
    elif typ == "place":
        if kinds not in (["read"], ["priv"]):
            _fail("detail: read oder priv")
    elif typ == "material_article":
        if sorted(kinds) not in (["read"], ["read", "veh"]) or any(k.vehicle != vehicle for k in kids
                                                                   if k.kind == "veh"):
            _fail("detail: read, bei Fahrzeugbezug zusätzlich dessen Fahrzeugschlüssel")
    elif kinds != ["read"]:
        _fail("detail: nur read")


def _wraps(part: dict, name: str, slug: str) -> list[e2e.Kid]:
    wraps = part["wraps"]
    if not isinstance(wraps, list) or not 1 <= len(wraps) <= MAX_WRAPS:
        _fail(f"{name}: wraps ungültig")
    kids, seen = [], set()
    for w in wraps:
        if not isinstance(w, dict) or set(w) != {"kid", "n", "ct"}:
            _fail(f"{name}: Wrap ungültig (nur Stufenschlüssel)")
        try:
            k = e2e.parse_kid(w["kid"], slug)
        except e2e.KidError as e:
            raise EnvelopeError(f"{name}: {e}") from None
        if k.text in seen:
            _fail(f"{name}: Wrap doppelt")
        seen.add(k.text)
        _b64(w["n"], f"{name}: Wrap-Nonce", cv.NONCE_LEN)
        _b64(w["ct"], f"{name}: Wrap", WRAP_CT_LEN)
        kids.append(k)
    return kids


def _current_held(name: str, kids: list[e2e.Kid], typ: str, vehicle: str | None, gens: dict, held: set) -> None:
    _allowed_levels(typ, name, kids, vehicle)
    for k in kids:
        if gens.get(k.level) != k.gen:
            _fail(f"{name}: nicht die aktuelle Generation der Stufe")
        if k.text not in held:
            _fail(f"{name}: Schlüssel nicht zugeteilt")


def validate_wraps(db: Session, access, typ: str, name: str, wraps, vehicle: str | None) -> list[e2e.Kid]:
    """Neue wraps eines Teils (Umpacken, app.e2e_rewrap): Aufbau, für Typ/Teil erlaubte Stufen, aktuelle
    Generation, dem Aufrufer zugeteilt – dieselben Regeln wie im Umschlag. Fehler → EnvelopeError."""
    if typ not in TYPES or name not in TYPES[typ][0]:
        _fail("Teil ungültig")
    kids = _wraps({"wraps": wraps}, name, access.tenant.slug)
    _current_held(name, kids, typ, vehicle, e2e.gens(db, access.tenant.id),
                  e2e.held_kids(db, access.tenant.id, access.user.sub))
    return kids


def validate_envelope(db: Session, access, env, typ: str) -> None:
    """Umschlag eines Eintrags prüfen (access: main.Access des Schreibenden). Fehler → EnvelopeError."""
    slug, author = access.tenant.slug, access.user.sub
    parts_needed, vehicle_rule, needs_period = _structure(env, typ, slug)
    vehicle = _metadata(env, typ, vehicle_rule, needs_period, access.vehicle_scope)
    if env["author"] != author:
        _fail("Umschlag: Autor ist nicht der Aufrufer")
    parts = env["parts"]
    if not isinstance(parts, dict) or set(parts) != parts_needed:
        _fail("Umschlag: Teile ungültig")
    gens, held = e2e.gens(db, access.tenant.id), e2e.held_kids(db, access.tenant.id, author)
    for name in sorted(parts):
        part = parts[name]
        if not isinstance(part, dict) or set(part) != PART_FIELDS:
            _fail(f"{name}: Felder ungültig")
        _b64(part["n"], f"{name}: Nonce", cv.NONCE_LEN)
        _b64(part["ct"], f"{name}: Chiffrat", minimum=16, maximum=MAX_CT)
        _current_held(name, _wraps(part, name, slug), typ, vehicle, gens, held)
    sig = _b64(env["sig"], "Signatur", 64)
    key = e2e.account_key(db, author)
    if key is None:
        _fail("Autor hat keine Kontoschlüssel")
    try:
        cv.verify(cv.unb64(key.ed25519_pk), cv.rec_sig_input(env), sig)
    except cv.CryptoError:
        raise EnvelopeError("Signatur ungültig") from None
