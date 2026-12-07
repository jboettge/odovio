"""Golden-Vektoren für Umschläge der Variante B (docs/crypto/e2e-records-v1.json, Kopie für die App-Tests in
ios/Tests/FahrzeugbuchTests/vectors/e2e-records-v1.json – Gleichheit prüft die CI).

Aufruf aus server/:  python -m tools.gen_e2e_vectors

Je Fall: Inhalt (Felder wie im Klartext-Sync), Metadaten, erwartete Teile (Felder je Teil aus app.vault.part_fields,
Stufen nach app.e2e_migration.expect bzw. app.vault_check) und der mit app.crypto_v1.seal_record versiegelte
Umschlag. Deterministisch (feste DEKs/Nonces, Ed25519 ist deterministisch, keine HPKE-Wraps) – tests/test_e2e_vectors.py
erzeugt die Datei neu und vergleicht.

Teil-Klartext = json.dumps(Felder des Teils, sort_keys, separators=(",", ":"), ensure_ascii=False) – so serialisiert
auch die App (E2ERecords.encodePart); der Server liest den Inhalt als JSON (Byte-Gleichheit ist nicht nötig).
"""
import hashlib
import json
import pathlib

from app import crypto_v1 as c
from app import privacy, vault, vault_check

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "docs" / "crypto" / "e2e-records-v1.json"
TENANT = "privat"
AUTHOR = "8f1c2e4a-0000-4000-8000-0000000000a1"
DRIVER = "8f1c2e4a-0000-4000-8000-0000000000d2"
VEH = "0c8f6a52-1d2e-4c3b-9a4f-5e6d7c8b9a01"
FUEL = "1b2c3d4e-5f60-4718-8293-a4b5c6d7e8f9"


def det(label: str, n: int = 32) -> bytes:
    out, i = b"", 0
    while len(out) < n:
        out += hashlib.sha256(f"e2e/{label}/{i}".encode()).digest()
        i += 1
    return out[:n]


def h(b: bytes) -> str:
    return b.hex()


def kid(level: str, gen: int = 1) -> str:
    return c.kid(TENANT, level, gen)


def lk(k: str) -> bytes:
    return det(f"lk/{k}")


def part_bytes(fields: dict) -> bytes:
    return json.dumps(fields, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


CASES = [
    {"name": "trip_business", "type": "trip", "id": "5a0c1e2d-3f4a-4b5c-8d6e-7f8091a2b3c4", "version": 3,
     "deleted": False, "vehicle": VEH, "period": "2026-11", "driver_sub": DRIVER, "shr": True,
     "content": {"vehicle_id": VEH, "driver_sub": DRIVER, "driver_name": "Anna Muster",
                 "start_at": "2026-11-30T23:30:00+01:00", "end_at": "2026-12-01T00:10:00+01:00",
                 "km_start": 12000, "km_end": 12042, "km_estimated": False, "distance_gps": 41.5,
                 "start_label": "Zürich, Bahnhofstrasse 1", "end_label": "Baden/Dättwil", "category": "business",
                 "purpose": "Kundentermin «Müller»", "customer_id": "6b1d2f3e-4a5b-4c6d-9e7f-8091a2b3c4d5",
                 "status": "confirmed", "source": "auto", "private_mode": False, "note": "Parkhaus 5.50"}},
    {"name": "trip_private", "type": "trip", "id": "5a0c1e2d-3f4a-4b5c-8d6e-7f8091a2b3c5", "version": 1,
     "deleted": False, "vehicle": VEH, "period": "2026-12", "driver_sub": AUTHOR, "shr": False,
     "content": {"vehicle_id": VEH, "driver_sub": AUTHOR, "start_at": "2026-12-05T10:00:00+01:00",
                 "km_start": 12042, "km_end": 12060, "km_estimated": False, "category": "private",
                 "status": "confirmed", "source": "manual", "private_mode": True, "start_label": "Privat"}},
    {"name": "trip_storno", "type": "trip", "id": "5a0c1e2d-3f4a-4b5c-8d6e-7f8091a2b3c6", "version": 2,
     "deleted": True, "vehicle": VEH, "period": "2026-10", "driver_sub": AUTHOR, "shr": False,
     "content": {"vehicle_id": VEH, "driver_sub": AUTHOR, "start_at": "2026-10-01T08:00:00+02:00",
                 "km_start": 11000, "km_end": 11010, "km_estimated": False, "category": "commute",
                 "status": "locked", "source": "manual", "private_mode": False,
                 "storno_reason": "Doppelt erfasst (Import)"}},
    {"name": "vehicle", "type": "vehicle", "id": VEH, "version": 1, "deleted": False, "vehicle": VEH,
     "period": None, "content": {"name": "Škoda Octavia", "make": "Škoda", "plate": "ZH 123 456",
                                 "fuel_type": "diesel", "initial_km": 10000}},
    {"name": "fuel", "type": "fuel", "id": FUEL, "version": 2, "deleted": False, "vehicle": VEH, "period": None,
     "content": {"vehicle_id": VEH, "date": "2026-12-01", "km": 12050, "liters": 42.5, "price_total": 80.25,
                 "full_tank": True, "correction_reason": "Liter korrigiert"}},
    {"name": "attachment", "type": "attachment", "id": "2c3d4e5f-6071-4829-93a4-b5c6d7e8f901", "version": 1,
     "deleted": False, "vehicle": VEH, "period": None,
     "content": {"fuel_id": FUEL, "kind": "receipt", "sha256": hashlib.sha256(b"jpeg").hexdigest(),
                 "mime": "image/jpeg", "size": 4, "taken_at": "2026-12-01T12:00:00+01:00",
                 "file_key": c.b64(det("file-key"))}},
    {"name": "trip_period", "type": "trip_period", "id": "3d4e5f60-7182-4930-a4b5-c6d7e8f90a12", "version": 1,
     "deleted": False, "vehicle": VEH, "period": "2026-11",
     "content": {"vehicle_id": VEH, "month": "2026-11", "status": "closed", "closed_by": "Anna Muster",
                 "closed_at": "2026-12-02T08:00:00+00:00", "anchor_seq": None, "km_start": 11500,
                 "km_end": 12042, "trips_count": 12, "business_km": 300, "private_km": 200.5, "commute_km": 41.5,
                 "field_km": 0, "corrections": 0}},
    {"name": "place_private", "type": "place", "id": "4e5f6071-8293-4a41-b5c6-d7e8f90a1b23", "version": 1,
     "deleted": False, "vehicle": None, "period": None,
     "content": {"name": "Zuhause", "kind": "home", "radius_m": 150, "private": True}},
    {"name": "place", "type": "place", "id": "4e5f6071-8293-4a41-b5c6-d7e8f90a1b24", "version": 4,
     "deleted": False, "vehicle": None, "period": None,
     "content": {"name": "Büro", "kind": "work", "lat": 47.375, "lon": 8.5, "radius_m": 200, "private": False}},
    {"name": "material_article", "type": "material_article", "id": "5f607182-93a4-4b52-86d7-e8f90a1b2c34",
     "version": 1, "deleted": False, "vehicle": VEH, "period": None,
     "content": {"vehicle_id": VEH, "name": "Motoröl 5W-30", "unit": "l", "unit_price": 18.5}},
    {"name": "customer", "type": "customer", "id": "6b1d2f3e-4a5b-4c6d-9e7f-8091a2b3c4d5", "version": 1,
     "deleted": False, "vehicle": None, "period": None,
     "content": {"name": "Müller AG", "ref": "K-17", "note": "Kontakt: Frau Müller"}},
]


def expected_levels(case: dict) -> dict[str, list[str]]:
    """Stufen je Teil nach app.e2e_migration.expect (Privatsphäre, shr, veh bei Artikeln)."""
    typ, content, vehicle = case["type"], case["content"], case["vehicle"]
    parts = vault_check.TYPES[typ][0]
    out: dict[str, list[str]] = {}
    if "core" in parts:
        out["core"] = [kid(f"veh.{vehicle}")]
    if "detail" in parts:
        main = "priv" if privacy.is_private(typ, content) else "read"
        levels = [kid(main)]
        if typ == "trip" and case.get("shr"):
            levels.append(kid(f"shr.{vehicle}.{case['driver_sub']}"))
        if typ == "material_article" and vehicle is not None:
            levels.append(kid(f"veh.{vehicle}"))
        out["detail"] = levels
    return out


def check_server_rules(case: dict, env: dict) -> None:
    """Gleiche Regeln wie app.vault_check (ohne DB): Aufbau, Metadaten, erlaubte Stufen je Teil."""
    typ = case["type"]
    parts_needed, vehicle_rule, needs_period = vault_check._structure(env, typ, TENANT)
    vehicle = vault_check._metadata(env, typ, vehicle_rule, needs_period, None)
    assert set(env["parts"]) == parts_needed
    for name, part in env["parts"].items():
        vault_check._allowed_levels(typ, name, vault_check._wraps(part, name, TENANT), vehicle)
    fields = vault.part_fields(typ)
    every = frozenset().union(*fields.values())
    unknown = set(case["content"]) - every - {"file_key"}
    assert not unknown, f"{case['name']}: Felder nicht im Schema: {sorted(unknown)}"


def build() -> dict:
    author = c.AccountKeys(det("author-x"), det("author-ed"))
    v: dict = {"suite": "odovio-v1", "tenant": TENANT, "author": AUTHOR,
               "author_ed25519_seed": h(author.ed25519_seed), "author_ed25519_pk": h(author.ed25519_pk),
               "trip_detail_fields": sorted(privacy.TRIP_FOREIGN_MASKED),
               "note": "Teile/Stufen je Typ wie app.vault.part_fields/app.e2e_migration.expect; Teil-Klartext = "
                       "JSON mit sortierten Schlüsseln ohne Leerzeichen; DEK/Nonces fest (deks, nonces).",
               "level_keys": {}, "cases": []}
    for case in CASES:
        levels = expected_levels(case)
        fields = vault.part_fields(case["type"])
        parts, wraps, plain = {}, {}, {}
        deks, nonces = {}, {}
        for name, names in fields.items():
            # file_key (Belegschlüssel) steht im Teil der übrigen Felder, ist aber kein Schema-Feld
            sel = {k: v for k, v in case["content"].items() if k in names or (k == "file_key" and name == "core")}
            plain[name] = part_bytes(sel)
            parts[name] = plain[name]
            deks[name] = det(f"{case['name']}/dek/{name}")
            nonces[name] = det(f"{case['name']}/n/{name}", 12)
            wraps[name] = []
            for k in levels[name]:
                v["level_keys"][k] = h(lk(k))
                wraps[name].append(("lk", k, lk(k)))
                nonces[f"{name}:{k}"] = det(f"{case['name']}/n/{name}:{k}", 12)
        env = c.seal_record(tenant=TENANT, typ=case["type"], rid=case["id"], version=case["version"],
                            deleted=case["deleted"], vehicle=case["vehicle"], period=case["period"], parts=parts,
                            wraps=wraps, author=AUTHOR, author_seed=author.ed25519_seed, deks=deks, nonces=nonces)
        check_server_rules(case, env)
        c.verify_record(env, author.ed25519_pk)
        for name, names in fields.items():
            got = c.open_part(env, name, level_keys={levels[name][0]: lk(levels[name][0])})
            assert got == plain[name]
            assert set(json.loads(got)) <= set(names) | {"file_key"}
        v["cases"].append({
            "name": case["name"], "type": case["type"], "id": case["id"], "version": case["version"],
            "deleted": case["deleted"], "vehicle": case["vehicle"], "period": case["period"],
            "driver_sub": case.get("driver_sub"), "content": case["content"],
            "parts": {name: {"fields": sorted(json.loads(plain[name])), "kids": levels[name],
                             "plaintext": plain[name].decode()} for name in fields},
            "deks": {k: h(b) for k, b in deks.items()}, "nonces": {k: h(b) for k, b in nonces.items()},
            "envelope": env,
        })
    v["level_keys"] = dict(sorted(v["level_keys"].items()))
    return v


def render() -> str:
    return json.dumps(build(), ensure_ascii=False, indent=1, sort_keys=True) + "\n"


def main() -> None:
    OUT.write_text(render(), encoding="utf-8")
    copy = ROOT / "ios" / "Tests" / "FahrzeugbuchTests" / "vectors" / "e2e-records-v1.json"
    copy.write_text(OUT.read_text(encoding="utf-8"), encoding="utf-8")
    print(f"{OUT} und {copy} geschrieben")


if __name__ == "__main__":
    main()
