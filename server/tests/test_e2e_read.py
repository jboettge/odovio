"""Verschlüsselung Variante B, Phase 2b-2: Lesen verschlüsselter Fahrzeugbücher (app.vault, app.vault_source).

Gleicher Bestand zweimal: erst im Klartext ausgewertet, dann über die Umstellung (app.e2e_migration) mit echtem
Inhalt in Umschlägen (Teile wie docs/KRYPTO-FELDER.md §5, gebaut mit app.crypto_v1) und mit den Stufenschlüsseln
der Anfrage (`Odovio-Keys`) erneut ausgewertet. Erwartet: gleiche Ergebnisse (JSON/CSV gleich, PDFs gleicher Text)
für Verwalter, Leser (Privatmaskierung) und Gast (Freigabe von Fahrzeug A); dazu 428/403 ohne bzw. mit nicht
zugeteilten Schlüsseln, Monatsabschluss mit signiertem trip_period, Sperre gegen Klartext (app.vault_guard) und
Inhaltsspalten weiterhin NULL nach allen Auswertungen."""
import datetime as dt
import difflib
import hashlib
import json
import os
import re
import time

import pytest
from sqlalchemy import func, or_, select

from app import crypto_v1 as cv
from app import models, privacy
from app.db import SessionLocal
from app.e2e_sync import content_columns
from app.sync import ENTITIES
from app.vault import KEYS_MISSING, KEYS_NOT_GRANTED, part_fields
from app.vault_guard import PlaintextWrite

from .conftest import T, op, sync, uid
from .test_e2e_infra import (  # noqa: F401  (Fixtures)
    ADMIN,
    GUEST,
    READER,
    SUBS,
    WRITER,
    grant_item,
    kc,
    keys_header,
    lk,
    post_grants,
    server_master,
    vault,
    world,
)
from .test_e2e_migration import JPEG, export_all, plain  # noqa: F401  (Fixture plain)
from .test_e2e_sync import CORE_ONLY, LAST, MONTH, PAST, M, eop, kid, one, push, verify
from .test_trips import pdf_text

YEAR = int(LAST[:4])


# ---------- Umschläge mit echtem Inhalt ----------
def seal(w, entity: str, data: dict, *, rid: str, version: int = 1, deleted: bool = False, vehicle=None,
         period=None, core=None, detail=None, who: str = "admin") -> dict:
    """Umschlag wie ein Client: Inhalt je Teil = Felder wie im Klartext-Sync (KRYPTO-FELDER.md §5)."""
    parts, wraps = {}, {}
    for name, kids in (("core", core), ("detail", detail)):
        if kids is None:
            continue
        fields = part_fields(entity)[name]
        parts[name] = json.dumps({k: v for k, v in data.items() if k in fields}, sort_keys=True).encode()
        wraps[name] = [("lk", k, lk(w, k)) for k in kids]
    return cv.seal_record(tenant="privat", typ=entity, rid=rid, version=version, deleted=deleted, vehicle=vehicle,
                          period=period, parts=parts, wraps=wraps, author=SUBS[who],
                          author_seed=w.keys[who].ed25519_seed)


def levels(entity: str, exp: dict) -> dict:
    """Stufen wie test_e2e_migration.envelope_for (Regeln von app.e2e_migration.expect)."""
    core = [kid(f"veh.{exp['vehicle']}")] if entity in CORE_ONLY or entity == "trip" else None
    detail = None
    if entity not in CORE_ONLY:
        detail = [kid(exp["detail"])] + ([kid(exp["shr"])] if exp["shr"] else []) + \
            ([kid(f"veh.{exp['vehicle']}")] if exp["veh"] else [])
    return {"core": core, "detail": detail, "vehicle": exp["vehicle"], "period": exp["period"]}


def migrate(client, w) -> None:
    """Umstellung mit echtem Inhalt (Belegdatei als Chiffrat) bis «encrypted»."""
    assert client.post(f"{M}/start", headers=ADMIN).status_code == 200
    items, blobs = [], {}
    for entity, row in export_all(client, limit=100):
        env = seal(w, entity, row, rid=row["id"], version=row["version"], deleted=row["deleted"],
                   **levels(entity, row["expect"]))
        item = {"entity": entity, "id": row["id"], "env": env}
        if entity == "attachment":
            blobs[row["id"]] = cipher = cv.seal(os.urandom(32), JPEG, cv.T("odovio-v1 blob", "privat", row["id"]))
            item["blob"] = {"sha256": hashlib.sha256(cipher).hexdigest(), "size": len(cipher)}
        items.append(item)
    r = client.post(f"{M}/batch", json={"items": items}, headers=ADMIN)
    assert r.status_code == 200 and r.json()["converted"] == len(items), r.text
    for aid, cipher in blobs.items():
        r = client.post(f"{M}/attachments/{aid}/blob", content=cipher, headers=ADMIN)
        assert r.status_code == 200, r.text
    r = client.post(f"{M}/finish", headers=ADMIN)
    assert r.status_code == 200 and r.json()["mode"] == "encrypted", r.text


def key_pairs(w, *levels_) -> list:
    return [(kid(lv), lk(w, kid(lv))) for lv in levels_]


def with_keys(headers: dict, who: str, pairs) -> dict:
    return {**headers, "Odovio-Keys": keys_header(sub=SUBS[who], pairs=pairs)}


# ---------- Vergleich ----------
_TEXT = re.compile(rb"\((.*?)(?<!\\)\)\s*Tj")
_VOLATILE = re.compile(r"\d{2}\.\d{2}\.\d{4},? \d{2}:\d{2}|[0-9a-f]{12,}|Seite \d+ von \d+|Stand .*|seq \d+")


def pdf_lines(content: bytes) -> list[str]:
    """Textstücke eines PDFs ohne Zeitstempel/Prüfsummen (ändern sich mit der Erzeugung bzw. der Umstellung)."""
    assert content.startswith(b"%PDF")
    text = pdf_text(content).encode("latin-1")
    lines = [_VOLATILE.sub("·", m.decode("latin-1")) for m in _TEXT.findall(text)]
    # Abschnitt Integrität: Anzahl Revisionen/Prüfungsart ändern sich mit der Umstellung (eigene Tests)
    if "Integrit\\344t" in lines:
        i = lines.index("Integrit\\344t")
        j = next(k for k in range(i, len(lines)) if lines[k].startswith("Kettenkopf"))
        lines[i:j + 1] = ["(Integrität)"]
    return lines


def views(client, w, headers: dict, who: str) -> dict:
    """Alle Auswertungen eines Benutzers (Inhalt normalisiert, s. pdf_lines)."""
    A, B, ids = w.a, w.b, w.ids
    out = {}

    def get(path, **params):
        r = client.get(f"{T}{path}", params=params, headers=headers)
        assert r.status_code == 200, (path, r.status_code, r.text)
        return r

    out["vehicles"] = get("/vehicles").json()
    out["stats A"] = get(f"/vehicles/{A}/stats").json()
    out["csv A"] = get(f"/vehicles/{A}/trips.csv").text
    out["logbook A"] = pdf_lines(get(f"/vehicles/{A}/logbook.pdf", month=LAST).content)
    out["history trip"] = get(f"/history/trip/{ids['trip']}").json()
    out["history guest"] = get(f"/history/trip/{ids['guest']}").json()
    if who == "guest":
        return out
    out["check A"] = get(f"/vehicles/{A}/trips/check", month=LAST).json()
    out["stats B"] = get(f"/vehicles/{B}/stats").json()
    out["csv B"] = get(f"/vehicles/{B}/trips.csv").text
    out["year A"] = get(f"/vehicles/{A}/year-report", year=YEAR).json()
    out["year A pdf"] = pdf_lines(get(f"/vehicles/{A}/year-report.pdf", year=YEAR).content)
    out["report A"] = pdf_lines(get(f"/vehicles/{A}/report.pdf").content)
    out["history private"] = get(f"/history/trip/{ids['private']}").json()
    out["history place"] = get(f"/history/place/{ids['place']}").json()
    out["history fuel"] = get(f"/history/fuel/{ids['fuel']}").json()
    out["activity"] = get("/activity", limit=200).json()["items"]
    return out


TECH = {"tenant_crypto"}


def private_place(value):
    if isinstance(value, str):
        return value.replace("Zuhause", "Privater Ort")
    if isinstance(value, list) and value and isinstance(value[0], str):
        return [private_place(v) for v in value]
    return value


def same_history(plain_revs: list, enc_revs: list) -> None:
    """Verschlüsselt: Klartext-Revisionen unverändert, dazu die Umstellungsrevision «encrypt» mit dem
    entschlüsselten letzten Stand."""
    assert enc_revs[:len(plain_revs)] == plain_revs
    extra = enc_revs[len(plain_revs):]
    assert [r["action"] for r in extra] == ["encrypt"]
    last, data = plain_revs[-1]["data"], extra[0]["data"]
    if last.get("name") == privacy.PRIVATE_PLACE_NAME:
        # privater Ort für den Leser: ohne Schlüssel priv bleibt der ganze Inhalt verborgen (Klartext: nur
        # Name/Koordinaten maskiert)
        last = {**dict.fromkeys(last), "id": last.get("id"), "name": last["name"], "private": True,
                "deleted": last.get("deleted")}
    assert {k: v for k, v in data.items() if k in last} == {k: v for k, v in last.items() if k in data}
    assert extra[0]["version"] == plain_revs[-1]["version"]


def compare(before: dict, after: dict) -> None:
    assert before.keys() == after.keys()
    for key in before:
        if key.startswith("history"):
            same_history(before[key], after[key])
        elif key == "activity":
            plain_items = [i for i in before[key] if i["entity"] not in TECH]
            enc_items = [i for i in after[key] if i["entity"] not in TECH]
            assert enc_items == plain_items
        elif isinstance(before[key], list) and before[key] and isinstance(before[key][0], str):
            diff = "\n".join(difflib.unified_diff(before[key], after[key], lineterm="", n=1))
            assert after[key] == before[key], f"{key}:\n{diff}"
        else:
            assert after[key] == before[key], key


@pytest.fixture
def rich(request, client):
    """Bestand aus test_e2e_migration.plain, dazu Fahrten mit Kunde/Ort im laufenden Monat, Leser mit Schlüsseln."""
    w = request.getfixturevalue("plain")
    A, ids = w.a, w.ids
    ids["named"] = uid()
    res = sync(client, op("trip", ids["named"], {
        "vehicle_id": A, "start_at": f"{MONTH}-01T07:00:00+01:00", "end_at": f"{MONTH}-01T07:30:00+01:00",
        "km_start": 2000, "km_end": 2042, "category": "business", "purpose": "Besprechung", "status": "confirmed",
        "customer_id": ids["customer"], "start_place_id": ids["place"], "end_label": "Zürich"}), headers=ADMIN)
    assert res["results"][0]["status"] == "applied", res
    post_grants(client, *[grant_item(w, kid(lv), "reader") for lv in ("read", f"veh.{A}", f"veh.{w.b}")])
    w.pairs = {
        "admin": key_pairs(w, "read", "priv", f"veh.{A}", f"veh.{w.b}", f"shr.{A}.gast-1"),
        "reader": key_pairs(w, "read", f"veh.{A}", f"veh.{w.b}"),
        "guest": key_pairs(w, f"veh.{A}", f"shr.{A}.gast-1"),
    }
    return w


ROLES = (("admin", ADMIN), ("reader", READER), ("guest", GUEST))


def test_encrypted_reads_equal_plain(rich, client):
    w = rich
    before = {who: views(client, w, h, who) for who, h in ROLES}
    # Plausibilität des Klartexts: Leser sieht die Privatfahrt maskiert, Gast nur Fahrzeug A
    assert "Kundentermin" in before["admin"]["csv A"] and "Muster AG" in before["admin"]["csv A"]
    assert [v["id"] for v in before["guest"]["vehicles"]] == [w.a]
    migrate(client, w)
    with SessionLocal() as db:
        opened_before = db.scalar(select(func.count()).select_from(models.Revision))
    after = {who: views(client, w, with_keys(h, who, w.pairs[who]), who) for who, h in ROLES}
    # bewusste Abweichung: privater Ort (nur Stufe priv) bleibt für den Leser verborgen – im Klartext lösten
    # Fahrtenbuch/CSV den Ortsnamen auch für die Leserolle auf (Sync maskierte ihn schon), verschlüsselt fehlt
    # dem Leser der Schlüssel: «Privater Ort» wie privacy.mask
    before["reader"] = {k: private_place(v) for k, v in before["reader"].items()}
    for who, _ in ROLES:
        compare(before[who], after[who])
    # nur gelesen: keine Revision, kein Klartext in Inhaltsspalten
    with SessionLocal() as db:
        assert db.scalar(select(func.count()).select_from(models.Revision)) == opened_before
        for entity, (model, _, _) in ENTITIES.items():
            cols = [getattr(model, c) for c in content_columns(entity)]
            if not cols:
                continue
            leaked = db.scalar(select(func.count()).select_from(model).where(
                model.env.is_not(None), or_(*[c.is_not(None) for c in cols])))
            assert leaked == 0, entity
    assert verify(client)["ok"]


def test_keys_missing_or_not_granted(rich, client):
    w, A = rich, rich.a
    migrate(client, w)
    url = f"{T}/vehicles/{A}/trips.csv"
    r = client.get(url, headers=ADMIN)
    assert r.status_code == 428 and r.json()["detail"] == KEYS_MISSING
    # zugeteilt, aber nicht mitgeschickt (veh.A fehlt) → 428 statt leerer Daten
    r = client.get(url, headers=with_keys(ADMIN, "admin", key_pairs(w, "read")))
    assert r.status_code == 428 and r.json()["detail"] == KEYS_MISSING
    # Verwalter ohne priv im Header: Privatfahrt zusteht ihm → 428 (nicht stillschweigend maskiert)
    r = client.get(url, headers=with_keys(ADMIN, "admin", key_pairs(w, "read", f"veh.{A}")))
    assert r.status_code == 428
    # Bearbeiter ohne Zuteilung: Stufen stehen ihm zu, sind aber nicht zugeteilt → 403
    post_grants(client, grant_item(w, kid("read"), "writer"))
    r = client.get(url, headers=with_keys(WRITER, "writer", key_pairs(w, "read")))
    assert r.status_code == 403 and r.json()["detail"] == KEYS_NOT_GRANTED
    # Leser: priv steht ihm nicht zu → maskiert, kein Fehler
    r = client.get(url, headers=with_keys(READER, "reader", w.pairs["reader"]))
    assert r.status_code == 200 and "Kundentermin" in r.text


def test_month_close_encrypted(rich, client):
    """Server prüft und schlägt vor, der Client signiert den trip_period und schickt ihn per Sync; die Sperre gilt
    danach über die Metadaten (period), Fahrten erscheinen als gesperrt."""
    w, B = rich, rich.b
    migrate(client, w)
    admin = with_keys(ADMIN, "admin", w.pairs["admin"])
    trips = []
    for day, (a, b) in enumerate(((0, 12), (12, 40)), start=3):
        data = {"vehicle_id": B, "start_at": f"{PAST}-{day:02d}T08:00:00+01:00",
                "end_at": f"{PAST}-{day:02d}T09:00:00+01:00", "km_start": a, "km_end": b, "category": "business",
                "purpose": f"Termin {day}", "status": "confirmed", "end_label": "Bern"}
        trips.append((uid(), data))
    for rid, data in trips:
        env = seal(w, "trip", data, rid=rid, vehicle=B, period=PAST, core=[kid(f"veh.{B}")], detail=[kid("read")])
        assert one(client, eop(env))["status"] == "applied"
    url = f"{T}/vehicles/{B}/periods/{PAST}/close"
    r = client.post(url, json={}, headers=ADMIN)
    assert r.status_code == 428
    r = client.post(url, json={}, headers=admin)
    assert r.status_code == 200, r.text
    prop = r.json()
    assert prop["sign_required"] is True and prop["gaps"] == [] and prop["mismatches"] == []
    period = prop["period"]
    assert (period["month"], period["status"], period["km_start"], period["km_end"], period["trips_count"]) == \
        (PAST, "closed", 0, 40, 2)
    assert prop["locked_trips"] == 2 and prop["forced"] is False
    with SessionLocal() as db:
        assert db.scalar(select(func.count()).select_from(models.TripPeriod).where(
            models.TripPeriod.month == PAST)) == 0                       # Vorschlag schreibt nichts
    check = client.get(f"{T}/vehicles/{B}/trips/check", params={"month": PAST}, headers=admin).json()
    assert check["closed"] is False
    pid = uid()
    env = seal(w, "trip_period", period, rid=pid, vehicle=B, period=PAST, core=[kid(f"veh.{B}")])
    assert one(client, eop(env))["status"] == "applied"
    check = client.get(f"{T}/vehicles/{B}/trips/check", params={"month": PAST}, headers=admin).json()
    assert check["closed"] is True
    r = client.post(url, json={}, headers=admin)
    assert r.status_code == 409
    csv_text = client.get(f"{T}/vehicles/{B}/trips.csv", headers=admin).text
    assert csv_text.count(";abgeschlossen;") == 2
    # Sperre über die Metadaten: Änderung ohne Begründung abgelehnt
    rid, data = trips[0]
    env = seal(w, "trip", {**data, "purpose": "geändert"}, rid=rid, version=2, vehicle=B, period=PAST,
               core=[kid(f"veh.{B}")], detail=[kid("read")])
    res = one(client, eop(env, base=1))
    assert res["status"] == "rejected" and "Monat abgeschlossen" in res["error"], res
    # Anker nach dem Abschluss (wie im Klartext)
    anchors = client.get(f"{T}/audit/anchors", headers=ADMIN).json()
    assert anchors and verify(client)["ok"]


def test_guard_blocks_plaintext(rich, client):
    """app.vault_guard: kein Klartext in Inhaltsspalten/Revisionen eines verschlüsselten Fahrzeugbuchs – weder neu,
    noch geändert, noch über ein (z. B. entschlüsseltes) losgelöstes Objekt per merge."""
    from app.audit import append_revision
    from app.auth import User
    w = rich
    migrate(client, w)
    user = User(sub="user-1", name="v")
    with SessionLocal() as db:
        tenant = db.scalar(select(models.Tenant).where(models.Tenant.slug == "privat"))
        attempts = [
            lambda: db.add(models.Customer(id=uid(), tenant_id=tenant.id, version=1, deleted=False, last_seq=0,
                                           name="Klartext")),
            lambda: setattr(db.get(models.Trip, w.ids["trip"]), "purpose", "Klartext"),
            lambda: db.merge(models.Trip(id=w.ids["trip"], tenant_id=tenant.id, purpose="Klartext")),
            lambda: append_revision(db, tenant, entity="customer", entity_id=uid(), version=1, action="create",
                                    data={"name": "Klartext"}, user=user),
        ]
        for attempt in attempts:
            with pytest.raises(PlaintextWrite):
                attempt()
                db.flush()
            db.rollback()
        # Metadaten bleiben schreibbar (setzt der Sync aus dem Umschlag)
        db.get(models.Trip, w.ids["trip"]).period = LAST
        db.commit()
    env = seal(w, "customer", {"name": "Neu"}, rid=uid(), detail=[kid("read")])
    assert one(client, eop(env))["status"] == "applied"
    assert verify(client)["ok"]


@pytest.mark.skipif(not os.environ.get("FZB_BENCH"), reason="Messung: FZB_BENCH=1")
def test_benchmark_year_report(rich, client):
    """5'000 Fahrten + 1'000 Tankvorgänge (Fahrzeug B, Vorjahr) verschlüsselt → Jahresbericht, CSV, Statistik.
    Gemessen (SQLite, Entwicklungsrechner): s. docs/KONZEPT-E2E.md 0.9."""
    w, B = rich, rich.b
    migrate(client, w)
    year = YEAR - 1
    ops, km, first = [], 0, dt.date(year, 1, 1)
    for i in range(5000):
        d = first + dt.timedelta(days=i * 365 // 5000)
        start = f"{d.isoformat()}T{6 + i % 14:02d}:00:00+01:00"
        data = {"vehicle_id": B, "start_at": start, "end_at": start, "km_start": km, "km_end": km + 15,
                "category": ("business", "private", "commute")[i % 3], "purpose": "Fahrt", "status": "confirmed"}
        km += 15
        ops.append(eop(seal(w, "trip", data, rid=uid(), vehicle=B, period=d.isoformat()[:7],
                            core=[kid(f"veh.{B}")], detail=[kid("priv" if i % 3 == 1 else "read")])))
    for i in range(1000):
        data = {"vehicle_id": B, "date": f"{year}-{1 + i % 12:02d}-{1 + i % 28:02d}", "km": i * 70,
                "liters": 40.0, "price_total": 80.0}
        ops.append(eop(seal(w, "fuel", data, rid=uid(), vehicle=B, core=[kid(f"veh.{B}")])))
    for i in range(0, len(ops), 500):
        push(client, *ops[i:i + 500])
    admin = with_keys(ADMIN, "admin", w.pairs["admin"])
    for path, params in ((f"/vehicles/{B}/year-report", {"year": year}), (f"/vehicles/{B}/trips.csv", {}),
                         (f"/vehicles/{B}/stats", {})):
        t0 = time.perf_counter()
        r = client.get(f"{T}{path}", params=params, headers=admin)
        took = time.perf_counter() - t0
        assert r.status_code == 200, r.text
        print(f"{path}: {took:.2f} s")
        assert took < 3, (path, took)
