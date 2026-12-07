"""Verschlüsseltes Archiv der Klartext-Revisionen (Variante B, Phase 2b-3; docs/KONZEPT-E2E.md 0.8,
docs/KRYPTO-SPEC.md Kap. 9, docs/KRYPTO-FELDER.md §7) – gemeinsame Regeln für Hochladen (app.e2e_archive),
Bereinigung (app.purge_archived_revisions), Lesen (app.vault) und Integritätsprüfung (app.integrity).

Begriffe:
- Klartext-Kopf (`plain_head`): Seq der Kette beim Start der Umstellung (Journal «tenant_crypto»/start).
- Kandidaten: Revisionen mit seq ≤ plain_head eines Fachobjekts (Typ in app.sync.ENTITIES). Journal-Einträge
  (membership, vehicle_share, tenant_crypto) bleiben bewusst Klartext: der Server braucht sie ohne Schlüssel
  (Rollen ohne Keycloak, Anzeigenamen von Einladungen, Klartext-Kopf) und sie enthalten keine Fahrzeugbuch-Inhalte.
- Archiv-Umschlag: Typ «rev:{entity}», id «{entity_id}@{seq}», version = Version der Revision, deleted =
  data.deleted; Teile wie der Typ (KRYPTO-FELDER.md §3), Inhalt je Teil = JSON-Objekt {Feld: kanonischer JSON-Text
  des Werts} (Export `fields`), damit der Server den gehashten Text exakt wiederherstellen kann.
- Bereinigt: `revisions.data` = PURGED_DATA, `payload_sha256` gesetzt (nur der DB-Owner, Trigger kurz aus).

Prüfung bereinigter Revisionen (ArchiveVerifier):
- ohne Schlüssel: Platzhalter unverändert, Verkettung prev_hash (Aufrufer), Archiv-Eintrag vorhanden und passend
  (Typ, id@seq, Version, Mandant), Signatur des Archiv-Umschlags gültig (Kontoschlüssel des Verwalters). Der
  gespeicherte `hash` wird übernommen – ohne Inhalt nicht nachrechenbar.
- mit Schlüsseln (Odovio-Keys, app.vault): Archiv entschlüsseln, gehashten Text exakt wiederherstellen, SHA-256 =
  data_sha256 des Archivs und = payload_sha256, Kettenhash = SHA-256(prev_hash ‖ "\\n" ‖ Hash-Eingabe) – volle Stärke.
"""
import hashlib
import json

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from . import crypto_v1 as cv
from . import e2e, models, privacy, vault_check
from .audit import PURGED_DATA, canonical, hash_payload
from .sync import ENTITIES

PREFIX = "rev:"
JOURNAL_ENTITY = "tenant_crypto"
FULL, LIMITED = "vollständig", "ohne Schlüssel eingeschränkt"
CHUNK = 500


def archive_type(entity: str) -> str:
    return f"{PREFIX}{entity}"


def archive_id(entity_id: str, seq: int) -> str:
    return f"{entity_id}@{seq}"


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


# ---------- Kandidaten ----------
def plain_head(db: Session, tenant_id: int) -> int | None:
    """Seq des Klartext-Kopfs der letzten (abgeschlossenen) Umstellung, sonst None."""
    r = models.Revision
    data = db.scalar(select(r.data).where(r.tenant_id == tenant_id, r.entity == JOURNAL_ENTITY,
                                          r.action == "start").order_by(r.seq.desc()).limit(1))
    if data is None:
        return None
    try:
        seq = json.loads(data)["plain_head"]["seq"]
    except (ValueError, KeyError, TypeError):
        return None
    return seq if isinstance(seq, int) and not isinstance(seq, bool) else None


def candidate_filter(tenant_id: int, head: int) -> list:
    r = models.Revision
    return [r.tenant_id == tenant_id, r.seq <= head, r.entity.in_(sorted(ENTITIES))]


def counts(db: Session, tenant_id: int) -> dict:
    """Kandidaten, archiviert, offen (noch nicht archiviert, nicht bereinigt), bereinigt."""
    head = plain_head(db, tenant_id)
    if head is None:
        return {"plain_head": None, "candidates": 0, "archived": 0, "pending": 0, "purged": 0}
    r, a = models.Revision, models.RevisionArchive
    where = candidate_filter(tenant_id, head)
    total = db.scalar(select(func.count()).select_from(r).where(*where)) or 0
    archived = db.scalar(select(func.count()).select_from(r).join(
        a, (a.tenant_id == r.tenant_id) & (a.seq == r.seq)).where(*where)) or 0
    purged = db.scalar(select(func.count()).select_from(r).where(*where, r.payload_sha256.is_not(None))) or 0
    return {"plain_head": head, "candidates": total, "archived": archived, "pending": total - archived,
            "purged": purged}


# ---------- Teile ----------
def split(entity: str, keys) -> dict[str, list[str]]:
    """Felder je Teil des Archiv-Umschlags: Fahrt detail = Felder aus TRIP_FOREIGN_MASKED (auch Begründungen),
    core = übrige (auch `deleted`); einteilige Typen: alle Felder im einen Teil."""
    parts = vault_check.TYPES[entity][0]
    keys = sorted(keys)
    if parts == {"core", "detail"}:
        return {"core": [k for k in keys if k not in privacy.TRIP_FOREIGN_MASKED],
                "detail": [k for k in keys if k in privacy.TRIP_FOREIGN_MASKED]}
    return {next(iter(parts)): keys}


def field_texts(data_text: str) -> dict[str, str]:
    """Export: Feld → kanonischer JSON-Text des Werts (Inhalt der Archiv-Teile, s. Moduldoku)."""
    return {k: canonical(v) for k, v in json.loads(data_text).items()}


def rebuild(parts: dict[str, dict]) -> str:
    """Gehashter Text aus den entschlüsselten Teilen: kanonisches JSON-Objekt aus Feldname und Wert-Text
    (entspricht app.audit.canonical des Originals, wenn jeder Wert-Text kanonisch ist)."""
    fields: dict[str, str] = {}
    for content in parts.values():
        if not isinstance(content, dict) or any(not isinstance(v, str) for v in content.values()):
            raise ValueError("Teil: Werte müssen JSON-Texte sein")
        if fields.keys() & content.keys():
            raise ValueError("Teile überschneiden sich")
        fields.update(content)
    return "{" + ",".join(f"{canonical(k)}:{fields[k]}" for k in sorted(fields)) + "}"


def decode(parts: dict[str, dict]) -> dict:
    """Teile → Felder mit Werten (für die Anzeige)."""
    out = {}
    for content in parts.values():
        for k, text in content.items():
            out[k] = json.loads(text)
    return out


# ---------- Prüfung ohne Schlüssel ----------
def load_entry_env(entry: models.RevisionArchive, with_wraps: bool = False) -> dict:
    env = json.loads(entry.env)
    if with_wraps:
        wraps = json.loads(entry.wraps)
        env = {**env, "parts": {n: {**p, "wraps": wraps.get(n, [])} for n, p in env["parts"].items()}}
    return env


def keyless_problem(db: Session, slug: str, rev, entry, pks: dict) -> str | None:
    """Archiv-Eintrag passt zur Revision und ist gültig signiert (ohne Schlüssel prüfbar)."""
    if entry is None:
        return "kein Archiv-Eintrag"
    try:
        env = load_entry_env(entry)
        same = (env.get("v") == 1 and env.get("tenant") == slug and env.get("type") == archive_type(rev.entity)
                and env.get("id") == archive_id(rev.entity_id, rev.seq) and env.get("version") == rev.version
                and isinstance(env.get("parts"), dict))
    except (ValueError, TypeError, AttributeError):
        return "Archiv-Umschlag unlesbar"
    if not same or (entry.entity, entry.entity_id) != (rev.entity, rev.entity_id):
        return "Archiv-Umschlag gehört zu einer anderen Revision"
    author = env.get("author")
    if author not in pks:
        key = e2e.account_key(db, author) if isinstance(author, str) else None
        pks[author] = cv.unb64(key.ed25519_pk) if key is not None else None
    if pks[author] is None:
        return "Archiv: Autor ohne Kontoschlüssel"
    try:
        cv.verify_record(env, pks[author])
    except (cv.CryptoError, KeyError, TypeError, ValueError):
        return "Archiv: Signatur ungültig"
    return None


def entries(db: Session, tenant_id: int, seqs: list[int]) -> dict[int, models.RevisionArchive]:
    out = {}
    for i in range(0, len(seqs), CHUNK):
        part = seqs[i:i + CHUNK]
        out |= {e.seq: e for e in db.scalars(select(models.RevisionArchive).where(
            models.RevisionArchive.tenant_id == tenant_id, models.RevisionArchive.seq.in_(part)))}
    return out


class ArchiveVerifier:
    """Prüfung bereinigter Revisionen für app.audit.verify_chain (Aufruf je bereinigte Revision mit dem
    erwarteten Vorgänger-Hash) – ohne Schlüssel bzw. mit `vault` (app.vault.Vault mit den Schlüsseln der Anfrage)
    vollständig. Zählt geprüfte (`checked`) und davon mit Schlüsseln vollständig geprüfte (`full`) Revisionen."""

    def __init__(self, db: Session, tenant: models.Tenant, vault=None):
        self.db, self.tenant, self.vault = db, tenant, vault
        self.pks: dict = {}
        self.checked = self.full = 0
        self._cache: dict[int, models.RevisionArchive] = {}

    def _entry(self, seq: int):
        if seq not in self._cache:
            a = models.RevisionArchive
            self._cache = {e.seq: e for e in self.db.scalars(select(a).where(
                a.tenant_id == self.tenant.id, a.seq >= seq, a.seq < seq + CHUNK))}
        return self._cache.get(seq)

    def __call__(self, rev, prev: str) -> str | None:
        if rev.data != PURGED_DATA:
            return "Bereinigte Revision: Platzhalter verändert"
        entry = self._entry(rev.seq)
        if (why := keyless_problem(self.db, self.tenant.slug, rev, entry, self.pks)) is not None:
            return f"Bereinigte Revision: {why}"
        self.checked += 1
        if self.vault is None:
            return None
        from .vault import Unverifiable  # Zirkelimport (vault nutzt dieses Modul)
        try:
            parts = self.vault.archive_parts(self.db, rev, load_entry_env(entry, with_wraps=True), strict=False)
        except (Unverifiable, ValueError, TypeError, KeyError, AttributeError):
            return "Bereinigte Revision: Archiv lässt sich nicht öffnen"
        if parts is None:                    # Schlüssel einer Stufe fehlt → nur ohne Schlüssel geprüft
            return None
        try:
            text = rebuild(parts)
        except ValueError:
            return "Bereinigte Revision: Archiv-Inhalt ungültig"
        payload = hash_payload(rev, text)
        if sha256_text(text) != entry.data_sha256 or sha256_text(payload) != rev.payload_sha256:
            return "Bereinigte Revision: Archiv-Inhalt passt nicht zur Kette"
        if hashlib.sha256(f"{prev}\n{payload}".encode()).hexdigest() != rev.hash:
            return "Bereinigte Revision: Archiv-Inhalt passt nicht zum Kettenhash"
        self.full += 1
        return None

    def verify_all_purged(self, upto: int) -> list[str]:
        """Bereinigte Revisionen bis Seq `upto` (inkrementelle Prüfung: Kette davor bereits bestätigt) mit ihrem
        gespeicherten prev_hash prüfen – mit Schlüsseln vollständig."""
        r = models.Revision
        q = select(*(getattr(r, f) for f in (*HASH_COLUMNS,))).where(
            r.tenant_id == self.tenant.id, r.payload_sha256.is_not(None), r.seq <= upto).order_by(r.seq)
        problems = []
        for rev in self.db.execute(q.execution_options(yield_per=CHUNK)):
            if (why := self(rev, rev.prev_hash)) is not None:
                problems.append(f"Revision {rev.seq}: {why}")
        return problems


HASH_COLUMNS = ("tenant_id", "seq", "entity", "entity_id", "version", "action", "data", "actor_sub", "actor_name",
                "recorded_at", "client_ts", "op_id", "conflict", "prev_hash", "hash", "payload_sha256")


def purged_count(db: Session, tenant_id: int) -> int:
    return db.scalar(select(func.count()).select_from(models.Revision).where(
        models.Revision.tenant_id == tenant_id, models.Revision.payload_sha256.is_not(None))) or 0
