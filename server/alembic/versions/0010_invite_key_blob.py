"""Verschlüsselung Variante B, Phase 3 (Web): Schlüsselpaket einer Fahrzeug-Einladung.

- Spalte `vehicle_invites.key_blob` (Text, nullable): Schlüsselpaket der Einladung (docs/KRYPTO-SPEC.md Kap. 4.2,
  `nonce ‖ AEAD(IK, KEYS(…))`, b64url). Das Geheimnis IS steht nur im Link nach `#k=` und nie auf dem Server; der
  Server speichert und liefert nur das Chiffrat (Vorschau an die eingeladene Person). NULL = Einladung ohne
  Schlüsselpaket (Klartext-Fahrzeugbuch oder ältere Clients).
Idempotent (vorhandene Spalte → überspringen).

Kompatibel mit dem Code von 0009 (compatible_with_previous): rein additiv, das ältere Image kennt die Spalte nicht
und braucht sie nicht.

Downgrade nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1 (offene verschlüsselte Einladungen verlören ihr Schlüsselpaket).

Revision ID: 0010
Revises: 0009
Create Date: 2026-12-07
"""
import os
from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = '0010'
down_revision: str | None = '0009'
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None
compatible_with_previous = True


def _columns(table: str) -> set[str]:
    return {c['name'] for c in sa.inspect(op.get_bind()).get_columns(table)}


def upgrade() -> None:
    if 'key_blob' not in _columns('vehicle_invites'):
        op.add_column('vehicle_invites', sa.Column('key_blob', sa.Text(), nullable=True))


def downgrade() -> None:
    if os.environ.get("ALLOW_UNSUPPORTED_DOWNGRADE") != "1":
        raise RuntimeError("Downgrade 0010 → 0009 nicht unterstützt (Schlüsselpakete offener Einladungen gingen "
                           "verloren) – erzwingen nur mit ALLOW_UNSUPPORTED_DOWNGRADE=1")
    if 'key_blob' in _columns('vehicle_invites'):
        op.execute('ALTER TABLE vehicle_invites DROP COLUMN "key_blob"')
