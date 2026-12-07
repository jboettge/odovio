"""Lesen verschlüsselter Fahrzeugbücher (Variante B, Phase 2b-2; docs/KONZEPT-E2E.md 0.9, docs/KRYPTO-FELDER.md).

`Vault` prüft Umschläge und entschlüsselt sie im Speicher mit den Stufenschlüsseln der Anfrage (`Odovio-Keys`,
app.e2e.request_keys). Je Eintrag: Signatur mit dem öffentlichen Kontoschlüssel des Autors (je Anfrage
zwischengespeichert), Umschlag passt zur Zeile (Typ, id, Version, deleted, Mandant), dann jeder Teil, für den ein
Schlüssel vorliegt. Inhalt eines Teils = JSON-Objekt der Felder wie im Klartext-Sync (KRYPTO-FELDER.md §5);
nur bekannte Felder werden übernommen, Metadaten (Fahrzeug, Elternverweise, Monat) kommen aus Zeile bzw. Umschlag.

Ergebnis: losgelöste Objekte – transiente ORM-Instanzen, die nie einer Session hinzugefügt werden (die Modelle haben
keine Relationen, also auch keine Kaskade), bzw. Dicts für Revisionen. Klartext lebt nur im Speicher der Anfrage;
der Zwischenspeicher (Einträge je (Typ, id, Version), Revisionen je seq) gehört zur Vault-Instanz der Anfrage.
Zusätzlich verhindert app.vault_guard jedes Schreiben von Inhaltsspalten verschlüsselter Mandanten.

Fehlende Schlüssel je Teil (Regel, konsistent mit den heutigen Rollen und Freigaben):
- Ohne `Odovio-Keys` → 428 (KEYS_MISSING), nie stillschweigend leere Daten.
- Ein Wrap des Teils gehört zu einer Stufe, die dem Benutzer nach Rolle/Freigabe zusteht (read: Mitglied, priv:
  Mitglied ab Bearbeiten, veh.{v}: Mitglied oder Freigabe von v, shr.{v}.{s}: Mitglied ab Bearbeiten oder die
  Person s mit Freigabe von v), aber der Schlüssel fehlt in der Anfrage → 428, wenn er ihm zugeteilt ist (App/Web
  entsperren), sonst 403 (KEYS_NOT_GRANTED: ein Verwalter muss zuteilen).
- Sonst steht ihm der Teil nicht zu → Felder des Teils None (= heutige Maskierung: Leserolle ohne priv,
  Freigabe-Empfänger bei fremden Fahrten bzw. Stammdaten). Ein privater Ort (nur priv) erscheint wie
  privacy.mask als «Privater Ort»; Orte/Kunden ganz ohne lesbaren Inhalt liefert die Quelle nicht (app.vault_source).
- Fehlt `core` (Fahrzeugschlüssel) bei einem Eintrag ausserhalb der eigenen Freigabe: kommt nicht vor, die Quelle
  lädt im Fahrzeug-Scope nur Einträge freigegebener Fahrzeuge.
Prüfung fehlgeschlagen (Signatur, Umschlag passt nicht, Inhalt kein gültiges JSON/Typ) → 409 ohne Teilergebnis.
Nie geloggt: Schlüssel, Klartext.

Bereinigte Revisionen aus der Klartext-Zeit (Platzhalter in revisions.data, Phase 2b-3): Inhalt aus dem
verschlüsselten Archiv (revision_archive, app.archive_check) – gleiche Schlüsselregeln je Teil; Ergebnis = die
ursprünglichen Daten der Revision (unverändert wie vor der Bereinigung).
"""
import datetime as dt
import functools
import json

from fastapi import HTTPException, status
from sqlalchemy import Boolean, Date, Float, Integer, String, Text, select
from sqlalchemy.orm import Session

from . import archive_check, e2e, models, privacy, security, vault_check
from . import crypto_v1 as cv
from .audit import PURGED_DATA
from .auth import can_write
from .e2e_sync import META, is_envelope
from .sync import ENTITIES, REVISION_META

KEYS_MISSING = "Schlüssel fehlen – bitte in der App/im Web entsperren"
KEYS_NOT_GRANTED = "Schlüssel für diese Daten nicht zugeteilt – bitte einen Verwalter um die Zuteilung bitten"
UNVERIFIABLE = "Verschlüsselter Eintrag nicht prüfbar – Integritätsprüfung ausführen"
MODEL_ENTITY = {model: entity for entity, (model, _, _) in ENTITIES.items()}


def keys_missing() -> HTTPException:
    return HTTPException(status.HTTP_428_PRECONDITION_REQUIRED, KEYS_MISSING)


class Unverifiable(Exception):
    """Umschlag/Inhalt eines Eintrags ungültig (→ 409, Meldung ohne Inhalte)."""


def _conflict(entity: str, eid: str, why: str) -> HTTPException:
    security.event("e2e_unverifiable", status=409, reason=why)
    return HTTPException(status.HTTP_409_CONFLICT, f"{UNVERIFIABLE} ({entity} {eid}: {why})")


@functools.cache
def part_fields(entity: str) -> dict[str, frozenset[str]]:
    """Felder je Teil (KRYPTO-FELDER.md §3): Fahrt detail = TRIP_FOREIGN_MASKED, core = übrige Felder; Typen mit
    nur einem Teil: alle Felder. Begründungen (storno_reason, correction_reason) stehen wie im Klartext nur in
    Revisionen und gehören zum Teil mit den übrigen Feldern (Fahrt: detail)."""
    fields = frozenset(ENTITIES[entity][1].model_fields) | frozenset(REVISION_META)
    parts = vault_check.TYPES[entity][0]
    if parts == {"core", "detail"}:
        detail = frozenset(privacy.TRIP_FOREIGN_MASKED)
        return {"core": fields - detail, "detail": detail}
    return {next(iter(parts)): fields}


PARENT_FIELDS = frozenset({"vehicle_id", "maintenance_id", "fuel_id", "month"})


@functools.cache
def required(entity: str) -> frozenset[str]:
    """Pflichtfelder des Schemas, die im Inhalt stehen müssen (Elternverweise/Monat kommen aus den Metadaten)."""
    fields = ENTITIES[entity][1].model_fields
    return frozenset(k for k, f in fields.items() if f.is_required()) - PARENT_FIELDS


@functools.cache
def _defaults(entity: str) -> tuple:
    return tuple((k, f) for k, f in ENTITIES[entity][1].model_fields.items() if not f.is_required())


def defaults(entity: str) -> dict:
    """Schema-Defaults für Felder, die im Inhalt fehlen (wie beim Klartext-Sync über das Schema)."""
    return {k: f.get_default(call_default_factory=True) for k, f in _defaults(entity)}


_PY = ((Boolean, (bool,)), (Integer, (int,)), (Float, (int, float)), (String, (str,)), (Text, (str,)))


@functools.cache
def column_types(model) -> dict[str, object]:
    """Spalte → erwartete Python-Typen bzw. "date" (Inhalt aus dem Umschlag wird vor der Übernahme geprüft)."""
    out: dict[str, object] = {}
    for c in model.__table__.columns:
        if isinstance(c.type, Date):
            out[c.key] = "date"
            continue
        out[c.key] = next((py for sa_type, py in _PY if isinstance(c.type, sa_type)), None)
    return out


def _coerce(model, key: str, value):
    expected = column_types(model).get(key)
    if value is None or expected is None:
        return value
    if expected == "date":
        if not isinstance(value, str):
            raise Unverifiable("Inhalt ungültig")
        try:
            return dt.date.fromisoformat(value)
        except ValueError:
            raise Unverifiable("Inhalt ungültig") from None
    if isinstance(value, bool) and bool not in expected:
        raise Unverifiable("Inhalt ungültig")
    if not isinstance(value, expected):
        raise Unverifiable("Inhalt ungültig")
    return value


class Vault:
    """Entschlüsseln für eine Anfrage (access: main.Access, keys: {kid: LK} aus Odovio-Keys)."""

    def __init__(self, access, keys: dict[str, bytes]):
        self.tenant_id, self.slug = access.tenant.id, access.tenant.slug
        self.sub, self.role = access.user.sub, access.role
        self.scope = access.vehicle_scope
        self.keys = dict(keys)
        self._pks: dict[str, bytes | None] = {}
        self._held: set[str] | None = None
        self.rows: dict[tuple, object] = {}       # (Typ, id, Version) → losgelöstes Objekt
        self.revs: dict[int, dict] = {}           # seq → Daten
        self.opened = 0                           # entschlüsselte Umschläge (Messung)

    def require(self) -> None:
        if not self.keys:
            raise keys_missing()

    # ---------- Schlüssel ----------
    def _entitled(self, kid: str) -> bool:
        """Steht die Stufe dem Benutzer nach Rolle bzw. Freigabe zu (s. Moduldoku)?"""
        try:
            k = e2e.parse_kid(kid, self.slug)
        except e2e.KidError:
            return False
        member, scope = self.scope is None, self.scope or frozenset()
        if k.kind == "read":
            return member
        if k.kind == "priv":
            return member and can_write(self.role)
        if k.kind == "veh":
            return member or k.vehicle in scope
        return (member and can_write(self.role)) or (k.sub == self.sub and k.vehicle in scope)

    def _missing(self, db: Session, kids: list[str]) -> None:
        """Kein Schlüssel für den Teil: zustehend → 428/403, sonst maskieren (Aufrufer)."""
        due = [k for k in kids if self._entitled(k)]
        if not due:
            return
        if self._held is None:
            self._held = e2e.held_kids(db, self.tenant_id, self.sub)
        if any(k in self._held for k in due):
            security.event("e2e_keys_missing", status=428, reason="part")
            raise keys_missing()
        security.event("e2e_keys_missing", status=403, reason="not_granted")
        raise HTTPException(status.HTTP_403_FORBIDDEN, KEYS_NOT_GRANTED)

    def _author_pk(self, db: Session, author) -> bytes:
        if author not in self._pks:
            key = e2e.account_key(db, author) if isinstance(author, str) else None
            self._pks[author] = cv.unb64(key.ed25519_pk) if key is not None else None
        pk = self._pks[author]
        if pk is None:
            raise Unverifiable("Autor ohne Kontoschlüssel")
        return pk

    # ---------- Umschläge ----------
    def open(self, db: Session, entity: str, env: dict) -> tuple[dict, frozenset[str]]:
        """Signatur prüfen, Teile entschlüsseln → (Felder, maskierte Teile). Felder ohne Schlüssel: None."""
        if env.get("tenant") != self.slug or env.get("type") != entity:
            raise Unverifiable("Umschlag gehört nicht zu diesem Eintrag")
        try:
            cv.verify_record(env, self._author_pk(db, env.get("author")))
        except (cv.CryptoError, KeyError, TypeError, ValueError):
            raise Unverifiable("Signatur ungültig") from None
        self.opened += 1
        fields = part_fields(entity)
        out: dict = {}
        masked = set()
        for name, names in fields.items():
            part = env["parts"].get(name)
            if part is None:
                raise Unverifiable("Teil fehlt")
            kids = [w.get("kid", "") for w in part.get("wraps", []) if isinstance(w, dict)]
            kid = next((k for k in kids if k in self.keys), None)
            if kid is None:
                self._missing(db, kids)
                masked.add(name)
                out.update(dict.fromkeys(names))
                if entity == "place" and any(k.split("/")[1:2] == ["priv"] for k in kids):
                    out.update(name=privacy.PRIVATE_PLACE_NAME, private=True)   # wie privacy.mask
                continue
            try:
                data = json.loads(cv.open_part(env, name, level_keys={kid: self.keys[kid]}))
            except (cv.CryptoError, ValueError, UnicodeDecodeError):
                raise Unverifiable("Entschlüsselung fehlgeschlagen") from None
            if not isinstance(data, dict) or any(data.get(k) is None for k in names & required(entity)):
                raise Unverifiable("Inhalt ungültig")
            fallback = defaults(entity)
            out.update({k: data[k] if k in data else fallback.get(k) for k in names})
        return out, frozenset(masked)

    def row(self, db: Session, entity: str, row) -> object:
        """Zeile (id, version, deleted, env, Metadaten) → losgelöstes Objekt des Modells, zwischengespeichert."""
        key = (entity, row.id, row.version)
        hit = self.rows.get(key)
        if hit is not None:
            return hit
        try:
            obj = self._row(db, entity, row)
        except Unverifiable as e:
            raise _conflict(entity, row.id, str(e)) from None
        self.rows[key] = obj
        return obj

    def _row(self, db: Session, entity: str, row) -> object:
        if row.env is None:
            raise Unverifiable("Eintrag ohne Umschlag")
        try:
            env = json.loads(row.env)
        except ValueError:
            raise Unverifiable("Umschlag unlesbar") from None
        if not is_envelope(env) or env.get("id") != row.id or env.get("version") != row.version \
                or env.get("deleted") is not row.deleted:
            raise Unverifiable("Umschlag passt nicht zur Zeile")
        data, masked = self.open(db, entity, env)
        model = ENTITIES[entity][0]
        values = {k: _coerce(model, k, v) for k, v in data.items() if k in column_types(model)}
        values.update(id=row.id, tenant_id=self.tenant_id, version=row.version, deleted=row.deleted,
                      last_seq=row.last_seq, created_by=row.created_by, updated_by=row.updated_by)
        for c in META[entity]:
            if c not in ("sha256", "size"):          # Belege: Prüfsumme/Grösse im Inhalt = Klartextdatei
                values[c] = getattr(row, c)
        obj = model(**values)                        # transient, nie in einer Session
        obj.vault_masked = masked
        return obj

    def revision(self, db: Session, rev, wraps: str | None, archived=None) -> dict:
        """Daten einer Revision wie im Klartext-Journal (Schema-Felder + deleted, Begründungen nur wenn gesetzt).
        Revisionen aus der Klartext-Zeit (vor der Umstellung) bleiben Klartext bzw. kommen nach der Bereinigung
        aus dem verschlüsselten Archiv (`archived`: revision_archive-Zeile)."""
        hit = self.revs.get(rev.seq)
        if hit is not None:
            return hit
        try:
            out = self._revision(db, rev, wraps, archived)
        except Unverifiable as e:
            raise _conflict(rev.entity, rev.entity_id, str(e)) from None
        self.revs[rev.seq] = out
        return out

    def _revision(self, db: Session, rev, wraps: str | None, archived=None) -> dict:
        if rev.data == PURGED_DATA and rev.entity in ENTITIES:
            if archived is None:
                raise Unverifiable("bereinigte Revision ohne Archiv-Eintrag")
            try:
                env = archive_check.load_entry_env(archived, with_wraps=True)
            except (ValueError, TypeError, AttributeError):
                raise Unverifiable("Archiv unlesbar") from None
            return self.archive_parts(db, rev, env, strict=True, display=True)
        try:
            data = json.loads(rev.data)
            stored = json.loads(wraps) if wraps is not None else None
        except ValueError:
            raise Unverifiable("Revision unlesbar") from None
        if not is_envelope(data) or rev.entity not in ENTITIES:
            return data
        if not isinstance(stored, dict):
            raise Unverifiable("Revision ohne wraps")
        env = {**data, "parts": {n: {**p, "wraps": stored.get(n, [])} for n, p in data["parts"].items()}}
        if env.get("id") != rev.entity_id or env.get("version") != rev.version:
            raise Unverifiable("Umschlag passt nicht zur Revision")
        fields, _ = self.open(db, rev.entity, env)
        out = {k: v for k, v in fields.items() if k not in REVISION_META}
        out.update({k: fields[k] for k in REVISION_META if fields.get(k) is not None})
        if "vehicle_id" in META[rev.entity]:
            out["vehicle_id"] = env.get("vehicle")
        if rev.entity == "trip_period":
            out["month"] = env.get("period")
        out["deleted"] = env["deleted"]
        return out

    def revision_data(self, db: Session, revs) -> list[dict]:
        missing = [r.seq for r in revs if r.seq not in self.revs]
        wraps = {}
        for chunk in range(0, len(missing), 500):
            seqs = missing[chunk:chunk + 500]
            wraps |= dict(db.execute(select(models.RevisionWraps.seq, models.RevisionWraps.wraps).where(
                models.RevisionWraps.tenant_id == self.tenant_id, models.RevisionWraps.seq.in_(seqs))).all())
        purged = [r.seq for r in revs if r.seq not in self.revs and r.data == PURGED_DATA]
        archived = archive_check.entries(db, self.tenant_id, purged) if purged else {}
        return [self.revision(db, r, wraps.get(r.seq), archived.get(r.seq)) for r in revs]

    # ---------- Archiv bereinigter Revisionen (Phase 2b-3) ----------
    def archive_parts(self, db: Session, rev, env: dict, *, strict: bool, display: bool = False):
        """Archiv-Umschlag (mit wraps) einer Revision öffnen. Signatur und Zuordnung (Typ rev:{entity},
        id {entity_id}@{seq}, Version) werden geprüft.
        - Prüfung (display False): {Teil: {Feld: JSON-Text}}; fehlt ein Schlüssel, None (strict False) bzw. 428/403.
        - Anzeige (display True): Felder wie das Original; Teile ohne zustehenden Schlüssel → Felder None
          (wie Vault.open), zustehend aber fehlend → 428/403."""
        if env.get("tenant") != self.slug or env.get("type") != archive_check.archive_type(rev.entity) \
                or env.get("id") != archive_check.archive_id(rev.entity_id, rev.seq) \
                or env.get("version") != rev.version:
            raise Unverifiable("Archiv-Umschlag passt nicht zur Revision")
        try:
            cv.verify_record(env, self._author_pk(db, env.get("author")))
        except (cv.CryptoError, KeyError, TypeError, ValueError):
            raise Unverifiable("Archiv: Signatur ungültig") from None
        parts: dict[str, dict] = {}
        masked: list[str] = []
        for name in sorted(env["parts"]):
            part = env["parts"][name]
            kids = [w.get("kid", "") for w in part.get("wraps", []) if isinstance(w, dict)]
            kid = next((k for k in kids if k in self.keys), None)
            if kid is None:
                if not strict:
                    return None
                if display:
                    self._missing(db, kids)
                    masked.append(name)
                    continue
                raise keys_missing()
            try:
                content = json.loads(cv.open_part(env, name, level_keys={kid: self.keys[kid]}))
            except (cv.CryptoError, ValueError, UnicodeDecodeError):
                raise Unverifiable("Archiv: Entschlüsselung fehlgeschlagen") from None
            if not isinstance(content, dict) or any(not isinstance(v, str) for v in content.values()):
                raise Unverifiable("Archiv: Inhalt ungültig")
            parts[name] = content
        self.opened += 1
        if not display:
            return parts
        try:
            out = archive_check.decode(parts)
        except ValueError:
            raise Unverifiable("Archiv: Inhalt ungültig") from None
        fields = part_fields(rev.entity)
        for name in masked:
            out.update({k: None for k in fields.get(name, ()) if k not in out and k not in REVISION_META})
            kids = [w.get("kid", "") for w in env["parts"][name].get("wraps", []) if isinstance(w, dict)]
            if rev.entity == "place" and any(k.split("/")[1:2] == ["priv"] for k in kids):
                out.update(name=privacy.PRIVATE_PLACE_NAME, private=True)     # wie privacy.mask
        if masked and "deleted" not in out:
            out["deleted"] = env.get("deleted")                               # signiertes Metadatum
        return out
