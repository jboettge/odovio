"""Fahrzeug teilen: Tabellen vehicle_shares (Fahrzeugfreigaben) und vehicle_invites (QR-Einladungen).

Vertrag: docs/FAHRZEUG-TEILEN.md. Freigaben/Einladungen sind keine Fachdaten (nicht synchronisiert, nicht im
Integritätsabgleich Datensatz ↔ Journal); ihre Änderungen stehen als Journal-Einträge (entity «vehicle_share»,
wie «membership») in der Hash-Kette. App-Rolle: SELECT, INSERT, UPDATE wie alle Fachtabellen
(app.migrate.DML_TABLES) – Widerruf/Entzug setzt nur `revoked_at`, nichts wird gelöscht.
Höchstens eine aktive Freigabe je (tenant_id, vehicle_id, user_sub): partieller Unique-Index
(WHERE revoked_at IS NULL, SQLite und PostgreSQL).
Idempotent: Bestände ohne alembic_version legen die Tabellen bereits per create_all an → dann überspringen.

Downgrade wird NICHT unterstützt: Er löscht alle Freigaben, und der Code von 0005 meldete die Journal-Einträge
«vehicle_share» als unbekannten Objekttyp (Integritätsprüfung). Rollback daher nur per Datenbank-Sicherung; für
Tests/Notfälle erzwingbar mit ALLOW_UNSUPPORTED_DOWNGRADE=1.

Revision ID: 0006
Revises: 0005
Create Date: 2026-11-30
"""
import os
from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = '0006'
down_revision: str | None = '0005'
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None
# Läuft der Code der Vorgängerrevision unverändert auf diesem Stand? (Code von 0005 kennt die Journal-Einträge «vehicle_share» nicht: die Integritätsprüfung meldete sie als unbekannten Objekttyp)
# → app.migrate: Readiness/Rollback eines älteren Images
compatible_with_previous = False

SHARES, INVITES = 'vehicle_shares', 'vehicle_invites'
ACTIVE = sa.text('revoked_at IS NULL')


def _tables() -> set[str]:
    return set(sa.inspect(op.get_bind()).get_table_names())


def upgrade() -> None:
    tables = _tables()
    if SHARES not in tables:
        op.create_table(SHARES,
        sa.Column('id', sa.String(length=36), nullable=False),
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('vehicle_id', sa.String(length=36), nullable=False),
        sa.Column('user_sub', sa.String(length=255), nullable=False),
        sa.Column('user_name', sa.String(length=100), nullable=True),
        sa.Column('role', sa.String(length=10), nullable=False),
        sa.Column('created_by', sa.String(length=255), nullable=False),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('revoked_at', sa.String(length=32), nullable=True),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.ForeignKeyConstraint(['vehicle_id'], ['vehicles.id'], ),
        sa.PrimaryKeyConstraint('id')
        )
        op.create_index('ix_vehicle_shares_tenant_id', SHARES, ['tenant_id'], unique=False)
        op.create_index('ix_vehicle_shares_vehicle_id', SHARES, ['vehicle_id'], unique=False)
        op.create_index('ix_vehicle_shares_user_sub', SHARES, ['user_sub'], unique=False)
        op.create_index('uq_vehicle_shares_active', SHARES, ['tenant_id', 'vehicle_id', 'user_sub'], unique=True,
                        sqlite_where=ACTIVE, postgresql_where=ACTIVE)
    if INVITES not in tables:
        op.create_table(INVITES,
        sa.Column('id', sa.String(length=36), nullable=False),
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('vehicle_id', sa.String(length=36), nullable=False),
        sa.Column('token_hash', sa.String(length=64), nullable=False),
        sa.Column('role', sa.String(length=10), nullable=False),
        sa.Column('created_by', sa.String(length=255), nullable=False),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('expires_at', sa.String(length=32), nullable=False),
        sa.Column('used_at', sa.String(length=32), nullable=True),
        sa.Column('used_by', sa.String(length=255), nullable=True),
        sa.Column('revoked_at', sa.String(length=32), nullable=True),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.ForeignKeyConstraint(['vehicle_id'], ['vehicles.id'], ),
        sa.PrimaryKeyConstraint('id'),
        sa.UniqueConstraint('token_hash')
        )
        op.create_index('ix_vehicle_invites_tenant_id', INVITES, ['tenant_id'], unique=False)
        op.create_index('ix_vehicle_invites_vehicle_id', INVITES, ['vehicle_id'], unique=False)


def downgrade() -> None:
    if os.environ.get("ALLOW_UNSUPPORTED_DOWNGRADE") != "1":
        raise RuntimeError("Downgrade 0006 → 0005 nicht unterstützt (Fahrzeugfreigaben gingen verloren, "
                           "Integritätsprüfung meldete die Journal-Einträge vehicle_share) – Rollback per "
                           "Datenbank-Sicherung; erzwingen nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1")
    tables = _tables()
    if INVITES in tables:
        op.drop_table(INVITES)
    if SHARES in tables:
        op.drop_table(SHARES)
