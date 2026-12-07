"""Verschlüsselung Variante B, Phase 2b-3: verschlüsseltes Archiv der Klartext-Revisionen.

- Tabelle `revision_archive` (tenant_id, seq) → Archiv-Umschlag einer Klartext-Revision aus der Zeit vor der
  Umstellung (ohne wraps), wraps getrennt (umpackbar), SHA-256 des geprüften Klartexts, Verwalter, Zeitpunkt
  (app.e2e_archive, docs/KRYPTO-FELDER.md §7). App-Rolle: SELECT, INSERT, UPDATE wie alle Fachtabellen
  (app.migrate.DML_TABLES), kein DELETE.
- Spalte `revisions.payload_sha256` (String(64), nullable): nur bei bereinigten Revisionen gesetzt – SHA-256 der
  exakten Hash-Eingabe vor dem Ersetzen von `data` durch den Platzhalter. Setzt ausschliesslich der DB-Owner mit
  `python -m app.purge_archived_revisions` (Trigger kurz deaktiviert, s. dort); die App-Rolle hat kein UPDATE.
  Format der Hash-Kette unverändert.
Idempotent (vorhandene Tabelle/Spalte → überspringen). ADD COLUMN löst die UPDATE-Trigger von revisions nicht aus.

Kompatibel mit dem Code von 0008 (compatible_with_previous): rein additiv; das ältere Image kennt Tabelle und Spalte
nicht und braucht sie nicht. Einschränkung: nach einer Bereinigung (Betrieb, mit Freigabe) meldet ein älteres Image
die bereinigten Revisionen in der Integritätsprüfung als «Inhalt verändert» – nach einer Bereinigung kein Rollback
auf ein Image vor 0009.

Downgrade wird NICHT unterstützt (wie 0007/0008): nach einer Bereinigung liegt der Klartext nur noch im Archiv;
ohne Tabelle/Spalte wären die Revisionen weder lesbar noch prüfbar. Rollback per Datenbank-Sicherung; für
Tests/Notfälle erzwingbar mit ALLOW_UNSUPPORTED_DOWNGRADE=1 (entfernt Tabelle und Spalte).

Revision ID: 0009
Revises: 0008
Create Date: 2026-12-07
"""
import os
from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = '0009'
down_revision: str | None = '0008'
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None
# Läuft der Code der Vorgängerrevision unverändert auf diesem Stand? Ja: nur neue Tabelle/Spalte (s. oben)
compatible_with_previous = True

ARCHIVE = 'revision_archive'


def _columns(table: str) -> set[str]:
    return {c['name'] for c in sa.inspect(op.get_bind()).get_columns(table)}


def upgrade() -> None:
    if 'payload_sha256' not in _columns('revisions'):
        op.add_column('revisions', sa.Column('payload_sha256', sa.String(length=64), nullable=True))
    if ARCHIVE not in set(sa.inspect(op.get_bind()).get_table_names()):
        op.create_table(ARCHIVE,
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('seq', sa.Integer(), nullable=False),
        sa.Column('entity', sa.String(length=32), nullable=False),
        sa.Column('entity_id', sa.String(length=36), nullable=False),
        sa.Column('env', sa.Text(), nullable=False),
        sa.Column('wraps', sa.Text(), nullable=False),
        sa.Column('data_sha256', sa.String(length=64), nullable=False),
        sa.Column('archived_by', sa.String(length=255), nullable=False),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('updated_at', sa.String(length=32), nullable=True),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.PrimaryKeyConstraint('tenant_id', 'seq')
        )


def downgrade() -> None:
    if os.environ.get("ALLOW_UNSUPPORTED_DOWNGRADE") != "1":
        raise RuntimeError("Downgrade 0009 → 0008 nicht unterstützt (Archiv/bereinigte Revisionen gingen verloren) – "
                           "Rollback per Datenbank-Sicherung; erzwingen nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1")
    if ARCHIVE in set(sa.inspect(op.get_bind()).get_table_names()):
        op.drop_table(ARCHIVE)
    if 'payload_sha256' in _columns('revisions'):
        # Natives DROP COLUMN (SQLite ≥ 3.35, kein Batch-Neuaufbau; löst keine UPDATE-Trigger aus)
        op.execute('ALTER TABLE revisions DROP COLUMN "payload_sha256"')
