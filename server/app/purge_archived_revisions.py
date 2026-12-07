"""Klartext-Revisionen eines verschlüsselten Mandanten durch Platzhalter ersetzen, nachdem die Admin-App sie
verschlüsselt archiviert hat (Variante B, Phase 2b-3; docs/KONZEPT-E2E.md 0.8, Betrieb: docs/BETRIEB-ARCHIV.md).

NUR für den Betrieb, einmalig je Mandant, mit ausdrücklicher Freigabe des Inhabers – nie über die API:

    python -m app.purge_archived_revisions --tenant <slug>                      # Probelauf (Standard)
    python -m app.purge_archived_revisions --tenant <slug> --execute --approved-by "Name, Datum, Ticket"

Verbindung: MIGRATION_DATABASE_URL (Owner der Tabelle revisions, wie app.migrate), sonst DATABASE_URL. Die
App-Rolle kann das nicht (kein UPDATE auf revisions, nicht Owner → Trigger nicht abschaltbar) – geprüft wird das
vorab (PostgreSQL: pg_has_role auf den Owner von revisions).

Ablauf in EINER Transaktion (alles oder nichts):
  1. PostgreSQL: lock_timeout 10 s, `LOCK TABLE revisions IN SHARE ROW EXCLUSIVE MODE` – andere Sitzungen lesen
     weiter, schreiben (INSERT/UPDATE/DELETE) aber erst nach dem Commit; Mandantenzeile FOR UPDATE.
     SQLite: BEGIN IMMEDIATE (ein Schreiber).
  2. Verweigern (Exit 2, nichts geändert), wenn: Mandant unbekannt, Modus nicht «encrypted» (plain/migrating),
     kein Klartext-Kopf, Trigger fzb_revisions_no_change fehlt/ist aus, eine Kandidat-Revision ohne Archiv-Eintrag,
     Archiv nicht passend/Signatur ungültig, Klartext ≠ dem beim Hochladen geprüften (data_sha256), Hash-Kette oder
     signierte Anker fehlerhaft.
  3. Probelauf: Zusammenfassung, Rollback.
  4. Ausführen: Trigger nur für diese Transaktion aus (PostgreSQL `ALTER TABLE revisions DISABLE TRIGGER
     fzb_revisions_no_change` – transaktionale DDL: andere Sitzungen sehen ihn nie abgeschaltet, ein Fehler stellt
     ihn per Rollback wieder her; nur dieser eine Trigger, nicht session_replication_role, das alle Trigger und
     Fremdschlüssel abschalten würde und Superuser braucht. SQLite: DROP/CREATE des UPDATE-Triggers in derselben
     Transaktion). Je Kandidat `data` = {"archive": true, "purged": true}, `payload_sha256` = SHA-256 der bisherigen
     Hash-Eingabe (app.audit.hash_payload). Trigger wieder an und Kontrolle (pg_trigger.tgenabled = 'O').
  5. Kontrolle: Kette ohne Schlüssel erneut prüfen (bereinigte Revisionen über das Archiv), kein Klartext mehr unter
     den Kandidaten.
  6. Journal «tenant_crypto»/archive, Aktion «purge» (normal angehängt, Akteur system:archive-purge, Freigabe im
     Inhalt), signierter Anker (wenn ANCHOR_SIGNING_KEY gesetzt), Prüfstand entwertet (nächste Prüfung voll).
  7. Commit; Sicherheits-Log «archive_purge». Ausgabe nur Zähler und Seq-Nummern, nie Inhalte.
Danach bleibt Klartext in Sicherungen, WAL-Archiven und freien Datenbankseiten bis VACUUM (s. Betriebsdoku).
"""
import argparse
import hashlib
import os
import sys
from dataclasses import dataclass, field

from sqlalchemy import Engine, create_engine, event, func, select, text, update
from sqlalchemy.orm import Session
from sqlalchemy.pool import NullPool

from . import archive_check, e2e, models, security
from .audit import (
    PURGED_DATA,
    SYSTEM_ACTOR_PREFIX,
    append_revision,
    canonical,
    hash_payload,
    sqlite_trigger_sql,
    verify_chain,
)
from .auth import User
from .integrity import maybe_anchor, verify_anchors

PG_TRIGGER = "fzb_revisions_no_change"
SQLITE_TRIGGER = "fzb_revisions_no_update"
ACTOR = f"{SYSTEM_ACTOR_PREFIX}archive-purge"
MAX_LISTED = 10


class Refused(RuntimeError):
    """Bereinigung verweigert – nichts geändert."""


@dataclass
class Summary:
    tenant: str
    plain_head: int | None = None
    candidates: int = 0
    already_purged: int = 0
    to_purge: int = 0
    purged: int = 0
    first_seq: int | None = None
    last_seq: int | None = None
    anchors_checked: int = 0
    journal_seq: int | None = None
    dry_run: bool = True
    notes: list[str] = field(default_factory=list)


def owner_engine(url: str) -> Engine:
    """Eigene Engine ohne Pool; SQLite wie app.db (Transaktion sofort mit Schreibsperre)."""
    eng = create_engine(url, poolclass=NullPool, hide_parameters=True)
    if eng.dialect.name == "sqlite":
        @event.listens_for(eng, "connect")
        def _connect(dbapi_conn, _):
            dbapi_conn.isolation_level = None
            dbapi_conn.execute("PRAGMA busy_timeout = 30000")
            dbapi_conn.execute("PRAGMA foreign_keys = ON")

        @event.listens_for(eng, "begin")
        def _begin(conn):
            conn.exec_driver_sql("BEGIN IMMEDIATE")
    return eng


# ---------- Trigger ----------
def _pg_trigger_state(db: Session) -> str | None:
    return db.execute(text("SELECT tgenabled FROM pg_trigger WHERE tgrelid = 'revisions'::regclass "
                           "AND tgname = :n"), {"n": PG_TRIGGER}).scalar()


def _trigger_enabled(db: Session) -> bool:
    if db.get_bind().dialect.name == "postgresql":
        return _pg_trigger_state(db) == "O"
    return db.execute(text("SELECT count(*) FROM sqlite_master WHERE type = 'trigger' AND name = :n"),
                      {"n": SQLITE_TRIGGER}).scalar() == 1


def _disable_trigger(db: Session) -> None:
    if db.get_bind().dialect.name == "postgresql":
        db.execute(text(f"ALTER TABLE revisions DISABLE TRIGGER {PG_TRIGGER}"))
    else:
        db.execute(text(f"DROP TRIGGER {SQLITE_TRIGGER}"))


def _enable_trigger(db: Session) -> None:
    if db.get_bind().dialect.name == "postgresql":
        db.execute(text(f"ALTER TABLE revisions ENABLE TRIGGER {PG_TRIGGER}"))
    else:
        db.execute(text(sqlite_trigger_sql("revisions", "UPDATE")))
    if not _trigger_enabled(db):
        raise RuntimeError("Trigger konnte nicht wieder aktiviert werden – Abbruch (Rollback)")


def _check_owner(db: Session) -> None:
    if db.get_bind().dialect.name != "postgresql":
        return
    ok = db.execute(text("SELECT pg_has_role(current_user, c.relowner, 'USAGE') FROM pg_class c "
                         "WHERE c.oid = 'revisions'::regclass")).scalar()
    if not ok:
        raise Refused("Verbindung ist nicht Owner der Tabelle revisions – MIGRATION_DATABASE_URL (Owner) setzen")


def _lock(db: Session) -> None:
    if db.get_bind().dialect.name == "postgresql":
        db.execute(text("SET LOCAL lock_timeout = '10s'"))
        db.execute(text("LOCK TABLE revisions IN SHARE ROW EXCLUSIVE MODE"))


# ---------- Prüfung ----------
def _sample(seqs: list) -> str:
    return ", ".join(str(s) for s in seqs[:MAX_LISTED]) + (" …" if len(seqs) > MAX_LISTED else "")


def _check_candidates(db: Session, tenant: models.Tenant, todo: list) -> None:
    entries = archive_check.entries(db, tenant.id, [c.seq for c in todo])
    missing = [c.seq for c in todo if c.seq not in entries]
    if missing:
        raise Refused(f"{len(missing)} Revision(en) ohne Archiv-Eintrag (Seq {_sample(missing)}) – zuerst in der "
                      "Admin-App archivieren")
    pks: dict = {}
    bad = []
    for c in todo:
        e = entries[c.seq]
        why = archive_check.keyless_problem(db, tenant.slug, c, e, pks)
        if why is None and (c.data == PURGED_DATA or archive_check.sha256_text(c.data) != e.data_sha256):
            why = "Klartext entspricht nicht dem beim Archivieren geprüften Inhalt"
        if why is not None:
            bad.append(f"{c.seq} ({why})")
    if bad:
        raise Refused(f"{len(bad)} Archiv-Eintrag/-Einträge ungültig: {_sample(bad)}")


def _verify(db: Session, tenant: models.Tenant, summary: Summary, when: str) -> None:
    chain = verify_chain(db, tenant, purged=archive_check.ArchiveVerifier(db, tenant))
    if not chain["ok"]:
        raise Refused(f"Hash-Kette {when} fehlerhaft ab Seq {chain['broken_at']}: {chain['reason']}")
    anchors = verify_anchors(db, tenant)
    if anchors["anchor_problems"]:
        raise Refused(f"Signierte Anker {when} fehlerhaft: {'; '.join(anchors['anchor_problems'][:3])}")
    summary.anchors_checked = anchors["anchors_checked"]


# ---------- Bereinigung ----------
def purge(engine: Engine, slug: str, *, execute: bool = False, approved_by: str | None = None) -> Summary:
    """Prüfen und (execute) bereinigen – s. Moduldoku. Refused → nichts geändert."""
    if execute and not (approved_by or "").strip():
        raise Refused("--approved-by (Freigabe des Inhabers) fehlt")
    summary = Summary(tenant=slug, dry_run=not execute)
    with Session(engine, autoflush=False, expire_on_commit=False) as db:
        _check_owner(db)
        _lock(db)
        tenant = db.scalar(select(models.Tenant).where(models.Tenant.slug == slug).with_for_update())
        if tenant is None:
            raise Refused(f"Mandant {slug} unbekannt")
        mode = e2e.mode(db, tenant.id)
        if mode != e2e.ENCRYPTED:
            raise Refused(f"Mandant ist im Modus «{mode}» – nur verschlüsselte Mandanten (Umstellung abgeschlossen)")
        head = archive_check.plain_head(db, tenant.id)
        if head is None:
            raise Refused("Kein Klartext-Kopf im Journal (tenant_crypto/start)")
        if not _trigger_enabled(db):
            raise Refused(f"Trigger {PG_TRIGGER} fehlt oder ist deaktiviert – zuerst `python -m app.migrate`")
        summary.plain_head = head
        r = models.Revision
        cols = [getattr(r, c) for c in archive_check.HASH_COLUMNS]
        cands = list(db.execute(select(*cols).where(*archive_check.candidate_filter(tenant.id, head))
                                .order_by(r.seq)))
        todo = [c for c in cands if c.payload_sha256 is None]
        summary.candidates, summary.already_purged, summary.to_purge = len(cands), len(cands) - len(todo), len(todo)
        if todo:
            summary.first_seq, summary.last_seq = todo[0].seq, todo[-1].seq
            _check_candidates(db, tenant, todo)
        _verify(db, tenant, summary, "vor der Bereinigung")
        if not todo or not execute:
            if not todo:
                summary.notes.append("nichts zu bereinigen")
            db.rollback()
            return summary

        params = [{"t": tenant.id, "s": c.seq, "p": archive_check.sha256_text(hash_payload(c)),
                   "purged": PURGED_DATA} for c in todo]
        digest = hashlib.sha256(canonical([[c.seq, archive_check.sha256_text(c.data), p["p"]]
                                           for c, p in zip(todo, params, strict=True)]).encode()).hexdigest()
        _disable_trigger(db)
        db.execute(text("UPDATE revisions SET data = :purged, payload_sha256 = :p "
                        "WHERE tenant_id = :t AND seq = :s AND payload_sha256 IS NULL"), params)
        _enable_trigger(db)
        done = db.scalar(select(func.count()).select_from(r).where(
            *archive_check.candidate_filter(tenant.id, head), r.payload_sha256.is_not(None), r.data == PURGED_DATA))
        left = db.scalar(select(func.count()).select_from(r).where(
            *archive_check.candidate_filter(tenant.id, head), r.data != PURGED_DATA))
        if done != len(cands) or left:
            raise RuntimeError(f"Kontrolle fehlgeschlagen ({done} von {len(cands)} bereinigt, {left} Klartext) – "
                               "Rollback")
        _verify(db, tenant, summary, "nach der Bereinigung")
        summary.purged = len(todo)
        version = db.scalar(select(func.count()).select_from(r).where(
            r.tenant_id == tenant.id, r.entity == archive_check.JOURNAL_ENTITY, r.entity_id == "archive")) or 0
        actor = User(sub=ACTOR, name=f"Betrieb (Freigabe: {approved_by.strip()[:200]})"[:255])
        rev = append_revision(db, tenant, entity=archive_check.JOURNAL_ENTITY, entity_id="archive",
                              version=version + 1, action="purge", user=actor, data={
                                  "purged": len(todo), "first_seq": summary.first_seq,
                                  "last_seq": summary.last_seq, "plain_head": head,
                                  "approved_by": approved_by.strip()[:200], "archive_sha256": digest})
        db.flush()
        summary.journal_seq = rev.seq
        maybe_anchor(db, tenant, force=True)
        db.execute(update(models.VerifyCheckpoint).where(models.VerifyCheckpoint.tenant_id == tenant.id)
                   .values(full_at=None, key_id=None, signature=None))
        db.commit()
    security.event("archive_purge", status=200, reason="revisions_purged", tenant=slug, purged=summary.purged,
                   first_seq=summary.first_seq, last_seq=summary.last_seq, warn=True)
    return summary


def report(s: Summary) -> str:
    lines = [f"Mandant {s.tenant}: Klartext-Kopf Seq {s.plain_head}",
             f"  Kandidaten (Fachobjekte, Seq ≤ Klartext-Kopf): {s.candidates}, bereits bereinigt: {s.already_purged}",
             f"  zu bereinigen: {s.to_purge}" + (f" (Seq {s.first_seq}–{s.last_seq})" if s.to_purge else ""),
             f"  Hash-Kette OK, signierte Anker geprüft: {s.anchors_checked}"]
    if not s.anchors_checked:
        lines.append("  Hinweis: Anker nicht geprüft (ANCHOR_SIGNING_KEY/ANCHOR_PUBLIC_KEYS in dieser Umgebung fehlen)")
    lines += [f"  {n}" for n in s.notes]
    if s.dry_run:
        lines.append("PROBELAUF – nichts geändert. Ausführen mit --execute --approved-by \"…\" (nach Sicherung).")
    elif s.purged:
        lines.append(f"BEREINIGT: {s.purged} Revisionen, Journal Seq {s.journal_seq}. Nächste Integritätsprüfung "
                     "läuft vollständig.")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="python -m app.purge_archived_revisions",
                                description="Klartext-Revisionen nach verschlüsselter Archivierung bereinigen "
                                            "(nur Betrieb, mit Freigabe des Inhabers).")
    p.add_argument("--tenant", required=True, help="Mandant (slug)")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", default=True, help="nur prüfen (Standard)")
    mode.add_argument("--execute", action="store_true", help="bereinigen (braucht --approved-by)")
    p.add_argument("--approved-by", help="Freigabe des Inhabers (Name, Datum, Referenz) – ins Journal")
    args = p.parse_args(sys.argv[1:] if argv is None else argv)
    url = os.environ.get("MIGRATION_DATABASE_URL") or os.environ.get("DATABASE_URL")
    if not url:
        print("MIGRATION_DATABASE_URL (Owner) fehlt", file=sys.stderr)
        return 2
    engine = owner_engine(url)
    try:
        summary = purge(engine, args.tenant, execute=args.execute, approved_by=args.approved_by)
    except Refused as e:
        print(f"VERWEIGERT: {e}", file=sys.stderr)
        return 2
    finally:
        engine.dispose()
    print(report(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
