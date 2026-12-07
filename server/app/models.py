import datetime as dt
import uuid

from sqlalchemy import Boolean, Date, Float, ForeignKey, Index, Integer, String, Text, UniqueConstraint, false, text
from sqlalchemy.orm import Mapped, mapped_column

from .db import Base

GENESIS = "0" * 64


def new_id() -> str:
    return str(uuid.uuid4())


def content_column(*args, **kw):
    """Inhaltsspalte eines synchronisierten Objekts: in der DB nullable (Alembic 0008), weil verschlüsselte Mandanten
    nur Metadaten + Umschlag (`env`) speichern und Inhaltsspalten leer lassen. Pflichtfelder im Klartext-Modus prüft
    weiterhin das Schema (app.schemas) vor dem Schreiben."""
    return mapped_column(*args, nullable=True, **kw)


class Tenant(Base):
    """Mandant. `seq`/`head_hash` = Stand der Revisionskette."""

    __tablename__ = "tenants"

    id: Mapped[int] = mapped_column(primary_key=True)
    slug: Mapped[str] = mapped_column(String(64), unique=True)
    name: Mapped[str] = mapped_column(String(100))
    seq: Mapped[int] = mapped_column(Integer, default=0)
    head_hash: Mapped[str] = mapped_column(String(64), default=GENESIS)


class Synced:
    """Gemeinsame Spalten aller synchronisierten Objekte (IDs vom Client, UUID)."""

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_id)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    version: Mapped[int] = mapped_column(Integer, default=0)
    deleted: Mapped[bool] = mapped_column(Boolean, default=False)
    last_seq: Mapped[int] = mapped_column(Integer, default=0, index=True)
    # Server setzt beide aus dem Token (Anzeigename, Client-Werte ignoriert); nicht Teil des Revisions-
    # Snapshots (Hash-Kette/verify_state unverändert) – der Urheber steht ohnehin in revisions.actor_name.
    created_by: Mapped[str | None] = mapped_column(String(100))
    updated_by: Mapped[str | None] = mapped_column(String(100))
    # Verschlüsselter Mandant (Alembic 0008, docs/KRYPTO-FELDER.md): vollständiger Umschlag (kanonisches JSON inkl.
    # wraps); Inhaltsspalten dann NULL, nur Metadaten (vehicle_id, Elternverweise, period/month) im Klartext.
    # Klartext-Mandanten: immer NULL.
    env: Mapped[str | None] = mapped_column(Text)


class Vehicle(Synced, Base):
    __tablename__ = "vehicles"

    name: Mapped[str] = content_column(String(100))
    make: Mapped[str | None] = mapped_column(String(100))
    model: Mapped[str | None] = mapped_column(String(100))
    plate: Mapped[str | None] = mapped_column(String(30))
    fuel_type: Mapped[str] = content_column(String(20), default="benzin")
    initial_km: Mapped[int] = content_column(Integer, default=0)
    # Fahrtenbuch/Steuer (nachgerüstet, nullable; None → Default in der Logik: private / flat)
    purchase_price: Mapped[float | None] = mapped_column(Float)          # Kaufpreis exkl. MWST
    ownership: Mapped[str | None] = mapped_column(String(20))            # private | business
    private_use_method: Mapped[str | None] = mapped_column(String(20))   # flat | effective
    annual_fixed_costs: Mapped[float | None] = mapped_column(Float)      # Versicherung, Steuer, Leasing, AfA
    # Fahrzeug-Identifizierungsnummer (Alembic 0005, nullable; normalisiert: 17 Zeichen ohne I/O/Q)
    vin: Mapped[str | None] = mapped_column(String(17))


class OdometerReading(Synced, Base):
    __tablename__ = "odometer_readings"

    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    date: Mapped[dt.date] = content_column(Date)
    km: Mapped[int] = content_column(Integer)
    note: Mapped[str | None] = mapped_column(Text)


class FuelEntry(Synced, Base):
    __tablename__ = "fuel_entries"

    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    date: Mapped[dt.date] = content_column(Date)
    km: Mapped[int] = content_column(Integer)
    liters: Mapped[float] = content_column(Float)
    price_total: Mapped[float] = content_column(Float)
    full_tank: Mapped[bool] = content_column(Boolean, default=True)
    station: Mapped[str | None] = mapped_column(String(100))
    note: Mapped[str | None] = mapped_column(Text)

    @property
    def price_per_liter(self) -> float:
        return round(self.price_total / self.liters, 3) if self.liters else 0.0


class Maintenance(Synced, Base):
    __tablename__ = "maintenance"

    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    date: Mapped[dt.date] = content_column(Date)
    km: Mapped[int | None] = mapped_column(Integer)
    title: Mapped[str] = content_column(String(150))
    cost: Mapped[float | None] = mapped_column(Float)
    note: Mapped[str | None] = mapped_column(Text)
    next_due_km: Mapped[int | None] = mapped_column(Integer)
    next_due_date: Mapped[dt.date | None] = mapped_column(Date)


class MaintenanceItem(Synced, Base):
    __tablename__ = "maintenance_items"

    maintenance_id: Mapped[str] = mapped_column(ForeignKey("maintenance.id"), index=True)
    label: Mapped[str] = content_column(String(200))
    done: Mapped[bool] = content_column(Boolean, default=False)
    position: Mapped[int] = content_column(Integer, default=0)


class MaintenanceMaterial(Synced, Base):
    """Verbautes Material/Ersatzteil einer Wartung."""

    __tablename__ = "maintenance_materials"

    maintenance_id: Mapped[str] = mapped_column(ForeignKey("maintenance.id"), index=True)
    # Herkunft aus dem Materialstamm (nur Referenz; Werte der Position sind eine Kopie).
    # Kein Fremdschlüssel: Prüfung im Sync, Spalte wird in migrate.create_schema nachgerüstet.
    article_id: Mapped[str | None] = mapped_column(String(36))
    name: Mapped[str] = content_column(String(150))
    part_number: Mapped[str | None] = mapped_column(String(60))
    quantity: Mapped[float] = content_column(Float)
    unit: Mapped[str] = content_column(String(20), default="Stk")
    unit_price: Mapped[float | None] = mapped_column(Float)
    position: Mapped[int] = content_column(Integer, default=0)

    @property
    def total(self) -> float | None:
        return None if self.unit_price is None else self.quantity * self.unit_price


class MaterialArticle(Synced, Base):
    """Materialstamm (mandantenweit). `vehicle_id` = None → für alle Fahrzeuge."""

    __tablename__ = "material_articles"

    name: Mapped[str] = content_column(String(150))
    part_number: Mapped[str | None] = mapped_column(String(60))
    unit: Mapped[str] = content_column(String(20), default="Stk")
    unit_price: Mapped[float | None] = mapped_column(Float)
    category: Mapped[str | None] = mapped_column(String(50))
    vehicle_id: Mapped[str | None] = mapped_column(ForeignKey("vehicles.id"), index=True)
    note: Mapped[str | None] = mapped_column(Text)


class Attachment(Synced, Base):
    """Beleg (Foto/PDF von Zapfsäule, Quittung, Tacho). Metadaten werden synchronisiert (Journal),
    die Datei liegt ausserhalb der DB (ATTACHMENT_DIR/<tenant_id>/<id>) und ist über `sha256`
    an die Revisionskette gebunden. Storno = Soft-Delete, die Datei bleibt erhalten."""

    __tablename__ = "attachments"

    fuel_id: Mapped[str | None] = mapped_column(ForeignKey("fuel_entries.id"), index=True)
    maintenance_id: Mapped[str | None] = mapped_column(ForeignKey("maintenance.id"), index=True)
    vehicle_id: Mapped[str | None] = mapped_column(ForeignKey("vehicles.id"), index=True)
    kind: Mapped[str] = content_column(String(20))
    sha256: Mapped[str] = content_column(String(64))
    mime: Mapped[str] = content_column(String(40))
    size: Mapped[int] = content_column(Integer)
    taken_at: Mapped[str | None] = mapped_column(String(40))
    note: Mapped[str | None] = mapped_column(String(300))


# ---------- Fahrtenbuch ----------
class Customer(Synced, Base):
    __tablename__ = "customers"

    name: Mapped[str] = content_column(String(150))
    ref: Mapped[str | None] = mapped_column(String(50))
    note: Mapped[str | None] = mapped_column(String(500))


class Place(Synced, Base):
    """Bekannter Ort. Wohnort-Koordinaten bleiben auf dem Gerät (Server lehnt sie ab)."""

    __tablename__ = "places"

    name: Mapped[str] = content_column(String(100))
    kind: Mapped[str] = content_column(String(20))
    lat: Mapped[float | None] = mapped_column(Float)
    lon: Mapped[float | None] = mapped_column(Float)
    radius_m: Mapped[int] = content_column(Integer, default=150)
    customer_id: Mapped[str | None] = mapped_column(ForeignKey("customers.id"), index=True)
    default_category: Mapped[str | None] = mapped_column(String(20))
    private: Mapped[bool] = content_column(Boolean, default=False)


class Trip(Synced, Base):
    """Fahrt. Zeitpunkte als ISO-8601-Text (mit Offset) → Snapshots hash-stabil."""

    __tablename__ = "trips"

    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    driver_sub: Mapped[str | None] = mapped_column(String(255))
    driver_name: Mapped[str | None] = mapped_column(String(100))
    start_at: Mapped[str] = content_column(String(40), index=True)
    end_at: Mapped[str | None] = mapped_column(String(40))
    km_start: Mapped[int | None] = mapped_column(Integer)
    km_end: Mapped[int | None] = mapped_column(Integer)
    distance_gps: Mapped[float | None] = mapped_column(Float)
    distance_route: Mapped[float | None] = mapped_column(Float)
    start_place_id: Mapped[str | None] = mapped_column(ForeignKey("places.id"))
    end_place_id: Mapped[str | None] = mapped_column(ForeignKey("places.id"))
    start_label: Mapped[str | None] = mapped_column(String(200))
    end_label: Mapped[str | None] = mapped_column(String(200))
    category: Mapped[str] = content_column(String(20), default="unknown")
    purpose: Mapped[str | None] = mapped_column(String(300))
    customer_id: Mapped[str | None] = mapped_column(ForeignKey("customers.id"))
    # Beim Monatsabschluss eingefroren (Server): Kundenname zum Zeitpunkt des Abschlusses
    customer_name: Mapped[str | None] = mapped_column(String(150))
    status: Mapped[str] = content_column(String(20), default="draft")
    source: Mapped[str] = content_column(String(20), default="manual")
    suggestion_category: Mapped[str | None] = mapped_column(String(20))
    suggestion_purpose: Mapped[str | None] = mapped_column(String(300))
    suggestion_customer_id: Mapped[str | None] = mapped_column(String(36))
    suggestion_confidence: Mapped[float | None] = mapped_column(Float)
    suggestion_reason: Mapped[str | None] = mapped_column(String(300))
    suggestion_source: Mapped[str | None] = mapped_column(String(20))
    track_hash: Mapped[str | None] = mapped_column(String(64))
    split_of: Mapped[str | None] = mapped_column(ForeignKey("trips.id"))
    private_mode: Mapped[bool] = content_column(Boolean, default=False)
    note: Mapped[str | None] = mapped_column(Text)
    # km-Stände geschätzt (GPS) statt abgelesen → Monatscheck meldet die Fahrt
    km_estimated: Mapped[bool] = content_column(Boolean, default=False, server_default=false())
    # Monat (YYYY-MM, lokal) als Klartext-Metadatum verschlüsselter Fahrten für die Monatssperre (Alembic 0008);
    # Klartext-Mandanten: NULL (dort zählt start_at)
    period: Mapped[str | None] = mapped_column(String(7))


class PurposeRule(Synced, Base):
    __tablename__ = "purpose_rules"

    priority: Mapped[int] = content_column(Integer, default=100)
    from_place_id: Mapped[str | None] = mapped_column(ForeignKey("places.id"))
    to_place_id: Mapped[str | None] = mapped_column(ForeignKey("places.id"))
    weekdays: Mapped[str | None] = mapped_column(String(20))
    time_from: Mapped[str | None] = mapped_column(String(5))
    time_to: Mapped[str | None] = mapped_column(String(5))
    vehicle_id: Mapped[str | None] = mapped_column(ForeignKey("vehicles.id"))
    result_category: Mapped[str] = content_column(String(20))
    result_purpose: Mapped[str | None] = mapped_column(String(300))
    result_customer_id: Mapped[str | None] = mapped_column(ForeignKey("customers.id"))
    auto_confirm: Mapped[bool] = content_column(Boolean, default=False)
    origin: Mapped[str] = content_column(String(20), default="user")
    active: Mapped[bool] = content_column(Boolean, default=True)


class TaxParam(Synced, Base):
    __tablename__ = "tax_params"

    year: Mapped[int] = content_column(Integer)
    scope: Mapped[str] = content_column(String(30))
    key: Mapped[str] = content_column(String(30))
    value: Mapped[float] = content_column(Float)
    source_url: Mapped[str | None] = mapped_column(String(300))
    note: Mapped[str | None] = mapped_column(String(300))


class TripPeriod(Synced, Base):
    """Monatsabschluss je Fahrzeug. Nur serverseitig geschrieben (Journal wie alle Entitäten)."""

    __tablename__ = "trip_periods"
    __table_args__ = (UniqueConstraint("vehicle_id", "month", name="uq_trip_period_month"),)

    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    month: Mapped[str] = mapped_column(String(7))
    status: Mapped[str] = content_column(String(10), default="closed")
    closed_by: Mapped[str | None] = mapped_column(String(255))
    closed_at: Mapped[str | None] = mapped_column(String(32))
    anchor_seq: Mapped[int | None] = mapped_column(Integer)
    km_start: Mapped[int | None] = mapped_column(Integer)
    km_end: Mapped[int | None] = mapped_column(Integer)
    trips_count: Mapped[int] = content_column(Integer, default=0)
    business_km: Mapped[float] = content_column(Float, default=0)
    private_km: Mapped[float] = content_column(Float, default=0)
    commute_km: Mapped[float] = content_column(Float, default=0)
    field_km: Mapped[float] = content_column(Float, default=0)
    note: Mapped[str | None] = mapped_column(String(500))   # Begründung bei erzwungenem Abschluss
    # Korrekturen/Stornos nach dem Abschluss (Summen bleiben der Stand des Abschlusses)
    corrections: Mapped[int] = content_column(Integer, default=0, server_default="0")


class Revision(Base):
    """Append-only Journal (Hash-Kette je Mandant). UPDATE/DELETE per DB-Trigger gesperrt."""

    __tablename__ = "revisions"
    __table_args__ = (
        UniqueConstraint("tenant_id", "seq", name="uq_revision_seq"),
        UniqueConstraint("tenant_id", "op_id", name="uq_revision_op"),
    )

    id: Mapped[int] = mapped_column(primary_key=True)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    seq: Mapped[int] = mapped_column(Integer)
    entity: Mapped[str] = mapped_column(String(32))
    entity_id: Mapped[str] = mapped_column(String(36), index=True)
    version: Mapped[int] = mapped_column(Integer)
    action: Mapped[str] = mapped_column(String(10))  # create | update | delete
    data: Mapped[str] = mapped_column(Text)  # kanonisches JSON, exakt so gehasht
    actor_sub: Mapped[str] = mapped_column(String(255))
    actor_name: Mapped[str | None] = mapped_column(String(255))
    recorded_at: Mapped[str] = mapped_column(String(32))  # UTC ISO-8601 (Text → hash-stabil)
    client_ts: Mapped[str | None] = mapped_column(String(40))
    op_id: Mapped[str | None] = mapped_column(String(64))
    conflict: Mapped[bool] = mapped_column(Boolean, default=False)
    prev_hash: Mapped[str] = mapped_column(String(64))
    hash: Mapped[str] = mapped_column(String(64))
    # Nur bei bereinigten Klartext-Revisionen (Alembic 0009, app.purge_archived_revisions): SHA-256 der exakten
    # kanonischen Hash-Eingabe (app.audit.hash_payload) vor dem Ersetzen von `data` durch den Platzhalter.
    # Nicht Teil der Hash-Kette; nur der DB-Owner setzt sie (die App-Rolle hat kein UPDATE auf revisions).
    payload_sha256: Mapped[str | None] = mapped_column(String(64))


class RevisionArchive(Base):
    """Verschlüsseltes Archiv einer Klartext-Revision aus der Zeit vor der Umstellung (Alembic 0009,
    app.e2e_archive, docs/KONZEPT-E2E.md 0.8, docs/KRYPTO-FELDER.md §7).

    `env` = Archiv-Umschlag (Typ «rev:{entity}», id «{entity_id}@{seq}») OHNE wraps, signiert vom Verwalter; die
    wraps stehen getrennt in `wraps` (umpackbar wie revision_wraps). `data_sha256` = SHA-256 von revisions.data
    (Klartext), gegen den der Server den entschlüsselten Inhalt beim Hochladen geprüft hat – die Bereinigung
    (app.purge_archived_revisions) ersetzt nur Revisionen, deren data noch genau diesen Hash hat."""

    __tablename__ = "revision_archive"

    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), primary_key=True)
    seq: Mapped[int] = mapped_column(Integer, primary_key=True)
    entity: Mapped[str] = mapped_column(String(32))
    entity_id: Mapped[str] = mapped_column(String(36))
    env: Mapped[str] = mapped_column(Text)                         # kanonisch, ohne wraps
    wraps: Mapped[str] = mapped_column(Text)                       # JSON {Teil: [wrap, …]}
    data_sha256: Mapped[str] = mapped_column(String(64))
    archived_by: Mapped[str] = mapped_column(String(255))
    created_at: Mapped[str] = mapped_column(String(32))
    updated_at: Mapped[str | None] = mapped_column(String(32))     # letztes Umpacken (UTC ISO-8601)


class RevisionWraps(Base):
    """Wraps (eingepackte Datenschlüssel) einer Revision eines verschlüsselten Eintrags (Alembic 0008).

    `revisions.data` enthält den kanonischen Umschlag OHNE wraps (so gehasht); die wraps stehen hier, weil sie
    veränderlich sein müssen (Umpacken: Fahrt wird privat, Schlüsselrotation) und `revisions` unveränderlich ist.
    wraps sind nicht signiert und nicht Teil der Hash-Kette (docs/KRYPTO-SPEC.md Kap. 5)."""

    __tablename__ = "revision_wraps"

    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), primary_key=True)
    seq: Mapped[int] = mapped_column(Integer, primary_key=True)
    wraps: Mapped[str] = mapped_column(Text)                       # JSON {Teil: [wrap, …]}
    updated_at: Mapped[str | None] = mapped_column(String(32))     # letztes Umpacken (UTC ISO-8601)


class Anchor(Base):
    """Signierter Kettenkopf (Ed25519). Macht ein komplettes Neuberechnen der Kette erkennbar,
    solange der Signaturschlüssel nicht in der DB liegt. Append-only wie `revisions`."""

    __tablename__ = "anchors"

    id: Mapped[int] = mapped_column(primary_key=True)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    seq: Mapped[int] = mapped_column(Integer)
    head_hash: Mapped[str] = mapped_column(String(64))
    created_at: Mapped[str] = mapped_column(String(32))
    key_id: Mapped[str] = mapped_column(String(16))
    signature: Mapped[str] = mapped_column(String(128))


class BlobCheck(Base):
    """Persistenter Prüfsummen-Cache der Belegdateien: SHA-256 je Datei-Fingerabdruck
    (Gerät, Inode, Grösse, mtime, ctime). Nach einem Neustart muss nicht jede Datei neu gelesen werden;
    jede Änderung der Datei ändert den Fingerabdruck (ctime lässt sich ohne Root nicht zurücksetzen)."""

    __tablename__ = "blob_checks"

    attachment_id: Mapped[str] = mapped_column(String(36), primary_key=True)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    fingerprint: Mapped[str] = mapped_column(String(200))
    sha256: Mapped[str] = mapped_column(String(64))
    checked_at: Mapped[str] = mapped_column(String(32))


class VerifyCheckpoint(Base):
    """Zuletzt bestätigter Prüfstand je Mandant (inkrementelle Integritätsprüfung, Alembic 0004).

    Hash-Kette und Abgleich Datensatz ↔ Journal sind bis `seq` (Kettenkopf `head_hash`) bestätigt; die letzte
    Vollprüfung lief am `full_at` auf dem Stand `full_seq`. Kein Teil des Journals (veränderlich, eine Zeile je
    Mandant); mit ANCHOR_SIGNING_KEY Ed25519-signiert. Fehlend, ungültig oder `full_at` NULL → Vollprüfung.
    `failed_seq`: Stand des letzten Befunds (`verified_at` dann = Zeitpunkt des Befunds) – danach gilt erst wieder
    eine fehlerfreie Vollprüfung mit grösserem Stand oder eine, die nach dem Befund begonnen hat."""

    __tablename__ = "verify_checkpoints"

    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), primary_key=True)
    seq: Mapped[int] = mapped_column(Integer, default=0)
    head_hash: Mapped[str] = mapped_column(String(64), default=GENESIS)
    counts: Mapped[str] = mapped_column(Text, default="{}")   # JSON {Objekttyp: Anzahl Datensätze} bei `seq`
    full_seq: Mapped[int] = mapped_column(Integer, default=0)
    full_at: Mapped[str | None] = mapped_column(String(32))   # UTC ISO-8601
    verified_at: Mapped[str | None] = mapped_column(String(32))
    failed_seq: Mapped[int | None] = mapped_column(Integer)
    key_id: Mapped[str | None] = mapped_column(String(16))
    signature: Mapped[str | None] = mapped_column(String(128))


# ---------- Fahrzeug teilen (Alembic 0006, docs/FAHRZEUG-TEILEN.md) ----------
class VehicleShare(Base):
    """Fahrzeugfreigabe: Zugriff eines Nutzers (auch Nicht-Mitglied) auf genau ein Fahrzeug des Mandanten
    («Fahrzeug-Scope»). Nicht synchronisiert, nicht Teil der Fachdaten; Änderungen stehen als Journal-Eintrag
    (entity «vehicle_share») in der Hash-Kette. Entzug = `revoked_at` setzen (kein physisches Löschen)."""

    __tablename__ = "vehicle_shares"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_id)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    user_sub: Mapped[str] = mapped_column(String(255), index=True)
    user_name: Mapped[str | None] = mapped_column(String(100))
    role: Mapped[str] = mapped_column(String(10))                 # write | read
    created_by: Mapped[str] = mapped_column(String(255))          # sub
    created_at: Mapped[str] = mapped_column(String(32))           # UTC ISO-8601
    revoked_at: Mapped[str | None] = mapped_column(String(32))    # None = aktiv


class VehicleInvite(Base):
    """Einladung (QR-Code) für eine Fahrzeugfreigabe. Nur der SHA-256 des Tokens wird gespeichert;
    einmalig (`used_at`), höchstens 7 Tage gültig (`expires_at`), widerrufbar (`revoked_at`)."""

    __tablename__ = "vehicle_invites"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_id)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    vehicle_id: Mapped[str] = mapped_column(ForeignKey("vehicles.id"), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True)
    role: Mapped[str] = mapped_column(String(10))
    created_by: Mapped[str] = mapped_column(String(255))
    created_at: Mapped[str] = mapped_column(String(32))
    expires_at: Mapped[str] = mapped_column(String(32))
    used_at: Mapped[str | None] = mapped_column(String(32))
    used_by: Mapped[str | None] = mapped_column(String(255))
    revoked_at: Mapped[str | None] = mapped_column(String(32))
    # Schlüsselpaket (Alembic 0010, KRYPTO-SPEC Kap. 4.2): nonce ‖ AEAD(IK, KEYS(…)) als b64url; Geheimnis nur im Link
    key_blob: Mapped[str | None] = mapped_column(Text)


# ---------- Verschlüsselung Variante B, Phase 2a (Alembic 0007, docs/KRYPTO-SPEC.md) ----------
# Nur öffentliche Schlüssel, eingepackte Schlüssel und Signaturen – nie Klartext-Schlüssel. Kodierung b64url (Kap. 2).
class AccountKey(Base):
    """Öffentliche Kontoschlüssel einer Person (Kap. 3.1), je OIDC-`sub` genau einmal (Rotation folgt später)."""

    __tablename__ = "account_keys"

    sub: Mapped[str] = mapped_column(String(255), primary_key=True)
    x25519_pk: Mapped[str] = mapped_column(String(64))
    ed25519_pk: Mapped[str] = mapped_column(String(64))
    created_at: Mapped[str] = mapped_column(String(32))     # UTC ISO-8601
    updated_at: Mapped[str] = mapped_column(String(32))


class AccountUnlock(Base):
    """Eingepackter Kontoschlüssel (AKB) je Entsperrweg (Kap. 3.3): recovery | passkey | device.
    Entfernen = `deleted_at` setzen und `blob` leeren (die App-Rolle hat kein DELETE); erneutes Hinterlegen belebt
    die Zeile wieder. `last_used_at` wird (noch) nicht gepflegt."""

    __tablename__ = "account_unlocks"
    __table_args__ = (UniqueConstraint("sub", "method", "cred_id", name="uq_account_unlocks_cred"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_id)
    sub: Mapped[str] = mapped_column(String(255), index=True)
    method: Mapped[str] = mapped_column(String(16))            # recovery | passkey | device
    cred_id: Mapped[str] = mapped_column(String(255))          # recovery: ""
    blob: Mapped[str | None] = mapped_column(String(512))      # b64(nonce ‖ AEAD(UWK, AKB)); None = entfernt
    created_at: Mapped[str] = mapped_column(String(32))
    last_used_at: Mapped[str | None] = mapped_column(String(32))
    deleted_at: Mapped[str | None] = mapped_column(String(32))


class KeyGrant(Base):
    """Zuteilung eines Stufenschlüssels (Kap. 4.1), vom Zuteilenden signiert. Entzug = `revoked_at` setzen (kein
    Löschen, keine Rotation); höchstens eine aktive Zuteilung je (Mandant, kid, Empfänger)."""

    __tablename__ = "key_grants"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_id)
    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), index=True)
    kid: Mapped[str] = mapped_column(String(512))
    recipient_sub: Mapped[str] = mapped_column(String(255), index=True)
    hpke: Mapped[str] = mapped_column(String(256))             # b64(enc ‖ ct)
    granter_sub: Mapped[str] = mapped_column(String(255))
    sig: Mapped[str] = mapped_column(String(128))              # b64(Ed25519)
    created_at: Mapped[str] = mapped_column(String(32))
    revoked_at: Mapped[str | None] = mapped_column(String(32))


class TenantCrypto(Base):
    """Verschlüsselungsstand je Mandant: `mode` plain | migrating | encrypted; `gens` = JSON {Stufe: aktuelle gen}
    (höchste zugeteilte Generation je Stufe)."""

    __tablename__ = "tenant_crypto"

    tenant_id: Mapped[int] = mapped_column(ForeignKey("tenants.id"), primary_key=True)
    mode: Mapped[str] = mapped_column(String(16), default="plain", server_default="plain")
    gens: Mapped[str] = mapped_column(Text, default="{}")
    updated_at: Mapped[str] = mapped_column(String(32))


# ---------- zusammengesetzte Indizes ----------
# Pull (`/changes`): je Tabelle WHERE tenant_id = ? AND last_seq > ? ORDER BY last_seq
SYNCED_MODELS = (Vehicle, OdometerReading, FuelEntry, Maintenance, MaintenanceItem, MaintenanceMaterial,
                 MaterialArticle, Attachment, Customer, Place, Trip, PurposeRule, TaxParam, TripPeriod)
for _m in SYNCED_MODELS:
    Index(f"ix_{_m.__tablename__}_tenant_last_seq", _m.tenant_id, _m.last_seq)
Index("ix_revisions_tenant_entity", Revision.tenant_id, Revision.entity, Revision.entity_id)
Index("ix_trips_vehicle_start", Trip.vehicle_id, Trip.start_at)
# letzter Anker je Mandant (maybe_anchor bei jedem Sync), Alembic 0003
Index("ix_anchors_tenant_seq", Anchor.tenant_id, Anchor.seq)
# höchstens eine aktive Freigabe je Fahrzeug und Nutzer (Alembic 0006)
ACTIVE_SHARE = text("revoked_at IS NULL")
Index("uq_vehicle_shares_active", VehicleShare.tenant_id, VehicleShare.vehicle_id, VehicleShare.user_sub, unique=True,
      sqlite_where=ACTIVE_SHARE, postgresql_where=ACTIVE_SHARE)
# höchstens eine aktive Zuteilung je (Mandant, kid, Empfänger); Suche je Stufe (Alembic 0007)
ACTIVE_GRANT = text("revoked_at IS NULL")
Index("uq_key_grants_active", KeyGrant.tenant_id, KeyGrant.kid, KeyGrant.recipient_sub, unique=True,
      sqlite_where=ACTIVE_GRANT, postgresql_where=ACTIVE_GRANT)
Index("ix_key_grants_tenant_kid", KeyGrant.tenant_id, KeyGrant.kid)
