"""Verschlüsselung Variante B, Phase 2b-1: Umschläge in den Fachtabellen.

- `env` (Text, nullable) in allen 14 synchronisierten Tabellen: vollständiger Umschlag eines verschlüsselten Eintrags
  (docs/KRYPTO-SPEC.md Kap. 5); Klartext-Mandanten: NULL.
- `trips.period` (String(7), nullable): Monat als Klartext-Metadatum für die Monatssperre (docs/KRYPTO-FELDER.md §1);
  `trip_periods.month` dient bereits als Metadatum.
- Tabelle `revision_wraps` (tenant_id, seq) → wraps einer Revision. `revisions.data` enthält bei verschlüsselten
  Einträgen den kanonischen Umschlag ohne wraps (so gehasht, Format der Hash-Kette unverändert); die wraps müssen
  umpackbar sein, `revisions` ist unveränderlich (Trigger) → eigene, veränderliche Tabelle.
- NOT NULL der Inhaltsspalten aufgehoben (Liste CONTENT): verschlüsselte Einträge lassen sie leer. Pflichtfelder der
  Klartext-Mandanten prüft weiterhin der Code (app.schemas) – dort ändert sich nichts. Metadaten (id, tenant_id,
  version, deleted, last_seq, vehicle_id/maintenance_id der Kind-Tabellen, trip_periods.month) bleiben NOT NULL.
  PostgreSQL: ALTER COLUMN … DROP NOT NULL (nur Katalog). SQLite: kein ALTER COLUMN; der Batch-Neuaufbau der Tabelle
  bricht unter PRAGMA foreign_keys=ON ab, sobald andere Tabellen auf sie verweisen (Review S12). Stattdessen das von
  SQLite dokumentierte Verfahren für Änderungen ohne Auswirkung auf das Dateiformat («removing NOT NULL constraints»,
  sqlite.org/lang_altertable.html Kap. 7): CREATE-TABLE-Text in sqlite_schema per writable_schema anpassen und
  schema_version erhöhen – in derselben Transaktion, ohne Daten zu kopieren.
Idempotent (vorhandene Spalten/Tabelle bzw. bereits nullable → überspringen).

Nicht kompatibel mit dem Code von 0007 (compatible_with_previous = False): ein älteres Image kennte `env` nicht und
läse verschlüsselte Einträge als leere Klartext-Datensätze bzw. nähme Klartext in verschlüsselte Mandanten an.

Downgrade wird NICHT unterstützt: verschlüsselte Einträge bestehen nur aus Umschlag + NULL-Inhalt; ohne `env` wären
sie verloren. Rollback per Datenbank-Sicherung; für Tests/Notfälle erzwingbar mit ALLOW_UNSUPPORTED_DOWNGRADE=1
(entfernt nur revision_wraps, trips.period und env, NOT NULL bleibt aufgehoben).

Revision ID: 0008
Revises: 0007
Create Date: 2026-12-06
"""
import os
import re
from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = '0008'
down_revision: str | None = '0007'
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None
# Läuft der Code der Vorgängerrevision unverändert auf diesem Stand? Nein (s. oben)
compatible_with_previous = False

WRAPS = 'revision_wraps'
CONTENT: dict[str, tuple[str, ...]] = {
    'vehicles': ('name', 'fuel_type', 'initial_km'),
    'odometer_readings': ('date', 'km'),
    'fuel_entries': ('date', 'km', 'liters', 'price_total', 'full_tank'),
    'maintenance': ('date', 'title'),
    'maintenance_items': ('label', 'done', 'position'),
    'maintenance_materials': ('name', 'quantity', 'unit', 'position'),
    'material_articles': ('name', 'unit'),
    'attachments': ('kind', 'sha256', 'mime', 'size'),
    'customers': ('name',),
    'places': ('name', 'kind', 'radius_m', 'private'),
    'trips': ('start_at', 'category', 'status', 'source', 'private_mode', 'km_estimated'),
    'purpose_rules': ('priority', 'result_category', 'auto_confirm', 'origin', 'active'),
    'tax_params': ('year', 'scope', 'key', 'value'),
    'trip_periods': ('status', 'trips_count', 'business_km', 'private_km', 'commute_km', 'field_km', 'corrections'),
}


def _columns(table: str) -> dict[str, dict]:
    return {c['name']: c for c in sa.inspect(op.get_bind()).get_columns(table)}


def _split_top(body: str) -> list[str]:
    """Spaltendefinitionen eines CREATE TABLE an Kommas der obersten Ebene trennen."""
    items, depth, start = [], 0, 0
    for i, ch in enumerate(body):
        if ch == '(':
            depth += 1
        elif ch == ')':
            depth -= 1
        elif ch == ',' and depth == 0:
            items.append(body[start:i])
            start = i + 1
    items.append(body[start:])
    return items


def sqlite_drop_not_null(sql: str, names: set[str]) -> str:
    """CREATE-TABLE-Text ohne NOT NULL bei den Spalten `names` (nur deren Definition, nicht Constraints)."""
    head, sep, rest = sql.partition('(')
    body, tail = rest[:rest.rindex(')')], rest[rest.rindex(')'):]
    out = []
    for item in _split_top(body):
        m = re.match(r'\s*["`\[]?(\w+)["`\]]?\s', item)
        if m and m.group(1) in names:
            item = re.sub(r'\s+NOT\s+NULL\b', '', item, flags=re.I)
        out.append(item)
    return head + sep + ','.join(out) + tail


def _relax_sqlite(conn, todo: dict[str, set[str]]) -> None:
    version = conn.exec_driver_sql('PRAGMA schema_version').scalar()
    conn.exec_driver_sql('PRAGMA writable_schema = ON')
    try:
        for table, names in todo.items():
            sql = conn.exec_driver_sql("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
                                       (table,)).scalar()
            conn.exec_driver_sql("UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = ?",
                                 (sqlite_drop_not_null(sql, names), table))
        conn.exec_driver_sql(f'PRAGMA schema_version = {int(version) + 1}')
    finally:
        conn.exec_driver_sql('PRAGMA writable_schema = OFF')
    for table, names in todo.items():         # Kontrolle (neu geladenes Schema)
        info = {r[1]: r[3] for r in conn.exec_driver_sql(f'PRAGMA table_info("{table}")')}
        if any(info.get(n) for n in names):
            raise RuntimeError(f'0008: NOT NULL in {table} nicht aufgehoben')


def upgrade() -> None:
    conn = op.get_bind()
    tables = set(sa.inspect(conn).get_table_names())
    for table in CONTENT:
        if 'env' not in _columns(table):
            op.add_column(table, sa.Column('env', sa.Text(), nullable=True))
    if 'period' not in _columns('trips'):
        op.add_column('trips', sa.Column('period', sa.String(length=7), nullable=True))
    if WRAPS not in tables:
        op.create_table(WRAPS,
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('seq', sa.Integer(), nullable=False),
        sa.Column('wraps', sa.Text(), nullable=False),
        sa.Column('updated_at', sa.String(length=32), nullable=True),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.PrimaryKeyConstraint('tenant_id', 'seq')
        )
    todo = {}
    for table, names in CONTENT.items():
        cols = _columns(table)
        strict = {n for n in names if n in cols and not cols[n]['nullable']}
        if strict:
            todo[table] = strict
    if not todo:
        return
    if conn.dialect.name == 'sqlite':
        _relax_sqlite(conn, todo)
        return
    for table, names in todo.items():
        for name in sorted(names):
            op.alter_column(table, name, nullable=True)


def downgrade() -> None:
    if os.environ.get("ALLOW_UNSUPPORTED_DOWNGRADE") != "1":
        raise RuntimeError("Downgrade 0008 → 0007 nicht unterstützt (verschlüsselte Einträge gingen verloren) – "
                           "Rollback per Datenbank-Sicherung; erzwingen nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1")
    if WRAPS in set(sa.inspect(op.get_bind()).get_table_names()):
        op.drop_table(WRAPS)
    # Natives DROP COLUMN (SQLite ≥ 3.35) statt Batch-Neuaufbau (Review S12)
    if 'period' in _columns('trips'):
        op.execute('ALTER TABLE trips DROP COLUMN "period"')
    for table in CONTENT:
        if 'env' in _columns(table):
            op.execute(f'ALTER TABLE {table} DROP COLUMN "env"')
