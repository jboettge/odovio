"""Verschlüsselung Variante B, Phase 2a: Tabellen account_keys, account_unlocks, key_grants, tenant_crypto.

Vertrag: docs/KRYPTO-SPEC.md, docs/KONZEPT-E2E.md Kap. 0. Gespeichert werden nur öffentliche Kontoschlüssel,
eingepackte Schlüssel (Entsperr-Blobs, HPKE-Zuteilungen) und Signaturen – nie Klartext-Schlüssel. Keine Fachdaten
(nicht synchronisiert, nicht im Integritätsabgleich). App-Rolle: SELECT, INSERT, UPDATE wie alle Fachtabellen
(app.migrate.DML_TABLES); Entfernen = Zeitstempel setzen (`deleted_at`, `revoked_at`), nichts wird gelöscht.
Höchstens eine aktive Zuteilung je (tenant_id, kid, recipient_sub): partieller Unique-Index (WHERE revoked_at IS NULL).
Idempotent: Bestände ohne alembic_version legen die Tabellen bereits per create_all an → dann überspringen.
Rein additiv: der Code von 0006 kennt die Tabellen nicht und braucht sie nicht → compatible_with_previous.

Downgrade wird NICHT unterstützt: er löschte alle öffentlichen Kontoschlüssel und Zuteilungen – für bereits
verschlüsselte Mandanten wären die Daten danach unlesbar. Rollback nur per Datenbank-Sicherung; für Tests/Notfälle
erzwingbar mit ALLOW_UNSUPPORTED_DOWNGRADE=1.

Revision ID: 0007
Revises: 0006
Create Date: 2026-12-06
"""
import os
from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = '0007'
down_revision: str | None = '0006'
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None
# Läuft der Code der Vorgängerrevision unverändert auf diesem Stand? Ja: nur neue Tabellen, die er nicht kennt
compatible_with_previous = True

KEYS, UNLOCKS, GRANTS, TCRYPTO = 'account_keys', 'account_unlocks', 'key_grants', 'tenant_crypto'
ACTIVE = sa.text('revoked_at IS NULL')


def _tables() -> set[str]:
    return set(sa.inspect(op.get_bind()).get_table_names())


def upgrade() -> None:
    tables = _tables()
    if KEYS not in tables:
        op.create_table(KEYS,
        sa.Column('sub', sa.String(length=255), nullable=False),
        sa.Column('x25519_pk', sa.String(length=64), nullable=False),
        sa.Column('ed25519_pk', sa.String(length=64), nullable=False),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('updated_at', sa.String(length=32), nullable=False),
        sa.PrimaryKeyConstraint('sub')
        )
    if UNLOCKS not in tables:
        op.create_table(UNLOCKS,
        sa.Column('id', sa.String(length=36), nullable=False),
        sa.Column('sub', sa.String(length=255), nullable=False),
        sa.Column('method', sa.String(length=16), nullable=False),
        sa.Column('cred_id', sa.String(length=255), nullable=False),
        sa.Column('blob', sa.String(length=512), nullable=True),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('last_used_at', sa.String(length=32), nullable=True),
        sa.Column('deleted_at', sa.String(length=32), nullable=True),
        sa.PrimaryKeyConstraint('id'),
        sa.UniqueConstraint('sub', 'method', 'cred_id', name='uq_account_unlocks_cred')
        )
        op.create_index('ix_account_unlocks_sub', UNLOCKS, ['sub'], unique=False)
    if GRANTS not in tables:
        op.create_table(GRANTS,
        sa.Column('id', sa.String(length=36), nullable=False),
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('kid', sa.String(length=512), nullable=False),
        sa.Column('recipient_sub', sa.String(length=255), nullable=False),
        sa.Column('hpke', sa.String(length=256), nullable=False),
        sa.Column('granter_sub', sa.String(length=255), nullable=False),
        sa.Column('sig', sa.String(length=128), nullable=False),
        sa.Column('created_at', sa.String(length=32), nullable=False),
        sa.Column('revoked_at', sa.String(length=32), nullable=True),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.PrimaryKeyConstraint('id')
        )
        op.create_index('ix_key_grants_tenant_id', GRANTS, ['tenant_id'], unique=False)
        op.create_index('ix_key_grants_recipient_sub', GRANTS, ['recipient_sub'], unique=False)
        op.create_index('ix_key_grants_tenant_kid', GRANTS, ['tenant_id', 'kid'], unique=False)
        op.create_index('uq_key_grants_active', GRANTS, ['tenant_id', 'kid', 'recipient_sub'], unique=True,
                        sqlite_where=ACTIVE, postgresql_where=ACTIVE)
    if TCRYPTO not in tables:
        op.create_table(TCRYPTO,
        sa.Column('tenant_id', sa.Integer(), nullable=False),
        sa.Column('mode', sa.String(length=16), server_default='plain', nullable=False),
        sa.Column('gens', sa.Text(), nullable=False),
        sa.Column('updated_at', sa.String(length=32), nullable=False),
        sa.ForeignKeyConstraint(['tenant_id'], ['tenants.id'], ),
        sa.PrimaryKeyConstraint('tenant_id')
        )


def downgrade() -> None:
    if os.environ.get("ALLOW_UNSUPPORTED_DOWNGRADE") != "1":
        raise RuntimeError("Downgrade 0007 → 0006 nicht unterstützt (öffentliche Kontoschlüssel und Zuteilungen "
                           "gingen verloren, verschlüsselte Mandanten wären unlesbar) – Rollback per "
                           "Datenbank-Sicherung; erzwingen nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1")
    tables = _tables()
    for t in (TCRYPTO, GRANTS, UNLOCKS, KEYS):
        if t in tables:
            op.drop_table(t)
