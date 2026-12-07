"""Golden-Vektoren der Umschläge (docs/crypto/e2e-records-v1.json, tools/gen_e2e_vectors.py): die Datei muss dem
heutigen Server entsprechen (Teile/Felder aus app.vault.part_fields, Stufen wie app.e2e_migration.expect, Regeln von
app.vault_check). Die App prüft ihren Umschlag-Bau gegen dieselbe Datei (ios/…/E2ERecordsTests.swift).

Neu erzeugen nach bewusster Änderung:  python -m tools.gen_e2e_vectors
"""
import json

from app import crypto_v1 as c
from tools import gen_e2e_vectors as gen


def test_vectors_current():
    assert gen.OUT.read_text(encoding="utf-8") == gen.render(), "python -m tools.gen_e2e_vectors ausführen"
    copy = gen.ROOT / "ios" / "Tests" / "FahrzeugbuchTests" / "vectors" / "e2e-records-v1.json"
    assert copy.read_text(encoding="utf-8") == gen.OUT.read_text(encoding="utf-8")


def test_vectors_open_with_level_keys():
    v = json.loads(gen.OUT.read_text(encoding="utf-8"))
    pk = bytes.fromhex(v["author_ed25519_pk"])
    keys = {k: bytes.fromhex(x) for k, x in v["level_keys"].items()}
    names = {case["name"] for case in v["cases"]}
    assert {"trip_business", "trip_private", "trip_storno", "attachment", "trip_period", "place_private"} <= names
    for case in v["cases"]:
        env = case["envelope"]
        c.verify_record(env, pk)
        content = {}
        for name, part in case["parts"].items():
            assert [w["kid"] for w in env["parts"][name]["wraps"]] == part["kids"]
            for kid in part["kids"]:
                pt = c.open_part(env, name, level_keys={kid: keys[kid]})
                assert pt.decode() == part["plaintext"]
            content.update(json.loads(part["plaintext"]))
        assert content == case["content"]


def test_trip_detail_matches_privacy():
    v = json.loads(gen.OUT.read_text(encoding="utf-8"))
    trip = next(x for x in v["cases"] if x["name"] == "trip_business")
    assert set(trip["parts"]["detail"]["fields"]) <= set(v["trip_detail_fields"])
    assert not set(trip["parts"]["core"]["fields"]) & set(v["trip_detail_fields"])
    private = next(x for x in v["cases"] if x["name"] == "trip_private")
    assert [k.split("/")[1] for k in private["parts"]["detail"]["kids"]] == ["priv"]
