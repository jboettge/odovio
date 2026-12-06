"""Sperre gegen Klartext in verschlüsselten Fahrzeugbüchern (Variante B, docs/KONZEPT-E2E.md 0.1: «gespeichert wird
nur Chiffrat»).

SQLAlchemy-Ereignis `before_flush` auf allen Sessions: Ein synchronisiertes Objekt (models.Synced), das neu ist oder
geändert wurde, darf keine Inhaltsspalte (app.e2e_sync.content_columns) setzen, wenn
- es einen Umschlag (`env`) trägt, oder
- sein Mandant im Modus `migrating` oder `encrypted` ist (tenant_crypto).
Neue Objekte zählen auch Spalten-Defaults (ein nicht gesetztes Feld mit Default würde beim INSERT geschrieben).
Ebenso: eine neue Revision eines Fachobjekts in einem solchen Mandanten muss einen Umschlag enthalten.
Verstoss → PlaintextWrite (Abbruch des Flush, Anfrage → 500) und Sicherheitsereignis, ohne Inhalte.

Die Entschlüsselungsschicht (app.vault) fügt nie Objekte einer Session hinzu; die Sperre fängt Programmierfehler
(z. B. ein entschlüsseltes Objekt per merge/add) und direkte Zuweisungen an geladene Zeilen ab. Massen-UPDATE per
Core (session.execute(update(…))) läuft nicht über den Flush und ist im Anwendungscode nicht für Fachtabellen im
Einsatz.
"""
import json

from sqlalchemy import event, inspect
from sqlalchemy.orm import Session
from sqlalchemy.sql.elements import Null

from . import e2e, models, security
from .e2e_sync import content_columns, is_envelope
from .sync import ENTITIES

MODEL_ENTITY = {model: entity for entity, (model, _, _) in ENTITIES.items()}
PROTECTED = (e2e.MIGRATING, e2e.ENCRYPTED)


class PlaintextWrite(RuntimeError):
    """Klartext in eine Inhaltsspalte eines verschlüsselten Eintrags/Mandanten."""


def _value_set(state, key: str, column, new: bool) -> bool:
    """Wird die Spalte mit einem Wert ≠ NULL geschrieben?"""
    if key in state.dict:
        value = state.dict[key]
        return value is not None and not isinstance(value, Null)
    return new and (column.default is not None or column.server_default is not None)


def plaintext_columns(obj, entity: str, new: bool) -> list[str]:
    state = inspect(obj)
    table = type(obj).__table__.columns
    return [c for c in content_columns(entity) if _value_set(state, c, table[c], new)]


def _modes(session: Session) -> dict:
    """Modus je Mandant, zwischengespeichert für die laufende Transaktion (Moduswechsel laufen in eigenen
    Transaktionen unter der Mandantensperre, app.e2e_migration)."""
    tx = session.get_transaction()
    cached = session.info.get("fzb_crypto_modes")
    if cached is None or cached[0] is not tx:
        cached = session.info["fzb_crypto_modes"] = (tx, {})
    return cached[1]


def _mode(session: Session, cache: dict, tenant_id) -> str:
    if tenant_id not in cache:
        with session.no_autoflush:
            row = session.get(models.TenantCrypto, tenant_id) if tenant_id is not None else None
        cache[tenant_id] = row.mode if row is not None else e2e.PLAIN
    return cache[tenant_id]


def _violation(what: str) -> PlaintextWrite:
    security.event("e2e_plaintext_write", status=500, reason=what)
    return PlaintextWrite(f"Klartext in verschlüsseltem Fahrzeugbuch verweigert ({what})")


@event.listens_for(Session, "before_flush")
def guard(session: Session, _flush_context, _instances) -> None:
    modes = _modes(session)
    new = set(session.new)
    for obj in new | set(session.dirty):
        if isinstance(obj, models.Revision):
            if obj in new and obj.entity in ENTITIES and _mode(session, modes, obj.tenant_id) in PROTECTED:
                try:
                    ok = is_envelope(json.loads(obj.data))
                except (TypeError, ValueError):
                    ok = False
                if not ok:
                    raise _violation(f"Revision {obj.entity}")
            continue
        entity = MODEL_ENTITY.get(type(obj))
        if entity is None:
            continue
        cols = plaintext_columns(obj, entity, obj in new)
        if not cols:
            continue
        if inspect(obj).dict.get("env") is not None or _mode(session, modes, obj.tenant_id) in PROTECTED:
            raise _violation(f"{entity}: {', '.join(cols[:5])}")
