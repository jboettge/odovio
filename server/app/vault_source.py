"""Datenquelle verschlüsselter Fahrzeugbücher (Variante B): dieselbe Schnittstelle wie app.source.DbSource, aber die
Einträge kommen über die Metadaten-Spalten (vehicle_id, maintenance_id, period, month, deleted …) aus der DB und
werden mit app.vault im Speicher entschlüsselt. Filter auf Inhalte (Datum, Jahr) laufen nach dem Entschlüsseln.

Abbildung der Klartext-Semantik:
- Zeitraum der Fahrten: Vorauswahl über `period` (lokaler Monat, Metadatum) mit einem Tag Rand, dann exakt nach
  lokalem Startdatum (APP_TIMEZONE) wie DbSource.
- Monatsabschluss: jeder nicht stornierte trip_period-Umschlag gilt als abgeschlossen (wie die Monatssperre,
  app.e2e_sync.closed_month) und erscheint mit Status «closed»; Fahrten eines abgeschlossenen Monats erscheinen als
  «locked» (im Klartext setzt der Server den Status beim Abschluss). Ohne Anker im Inhalt: erster signierter Anker
  ab der Revision des Abschlusses (der Sync setzt ihn beim Anlegen, main.post_sync).
- Orte/Kunden/Steuerparameter ohne lesbaren Inhalt (Freigabe-Empfänger ohne read) fehlen in Nachschlagelisten;
  private Orte ohne priv erscheinen als «Privater Ort» (app.vault).
"""
import datetime as dt

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from . import models
from .e2e_sync import META
from .source import sort_trips
from .stats import VehicleData
from .sync import ENTITIES
from .timeutil import local_date
from .vault import MODEL_ENTITY, Vault

DETAIL_ONLY = ("customer", "purpose_rule", "tax_param", "place", "material_article")


def _months(date_from: dt.date, date_to: dt.date) -> list[str]:
    out, y, m = [], date_from.year, date_from.month
    while (y, m) <= (date_to.year, date_to.month):
        out.append(f"{y:04d}-{m:02d}")
        y, m = (y + 1, 1) if m == 12 else (y, m + 1)
    return out


class VaultSource:
    encrypted = True

    def __init__(self, db: Session, vault: Vault):
        self.db, self.vault, self.tenant_id = db, vault, vault.tenant_id
        self._closed: set[tuple[str, str]] | None = None

    # ---------- Laden ----------
    def load(self, entity: str, *where) -> list:
        """Einträge eines Typs (Metadaten-Filter `where`) → losgelöste, entschlüsselte Objekte."""
        model = ENTITIES[entity][0]
        cols = [model.id, model.version, model.deleted, model.last_seq, model.created_by, model.updated_by, model.env,
                *(getattr(model, c) for c in META[entity])]
        rows = self.db.execute(select(*cols).where(model.tenant_id == self.tenant_id, *where))
        out = [self.vault.row(self.db, entity, r) for r in rows]
        if entity == "trip":
            closed = self.closed_months()
            for t in out:
                if (t.vehicle_id, t.period) in closed:
                    t.status = "locked"
        elif entity == "trip_period":
            for p in out:
                self._period_view(p)
        return out

    def _of(self, model, *where) -> list:
        return self.load(MODEL_ENTITY[model], *where)

    @staticmethod
    def readable(entity: str, obj) -> bool:
        """Inhalt lesbar (privater Ort ohne priv: als «Privater Ort» lesbar wie privacy.mask)."""
        if not obj.vault_masked:
            return True
        return (entity == "place" and obj.private is True) or entity not in DETAIL_ONLY

    def closed_months(self) -> set[tuple[str, str]]:
        if self._closed is None:
            p = models.TripPeriod
            self._closed = {tuple(r) for r in self.db.execute(select(p.vehicle_id, p.month).where(
                p.tenant_id == self.tenant_id, p.deleted.is_(False), p.env.is_not(None))).all()}
        return self._closed

    def _period_view(self, p) -> None:
        p.status = "closed"
        if p.anchor_seq is not None:
            return
        r = models.Revision
        first = self.db.scalar(select(func.min(r.seq)).where(r.tenant_id == self.tenant_id,
                                                             r.entity == "trip_period", r.entity_id == p.id))
        if first is not None:
            p.anchor_seq = self.db.scalar(select(func.min(models.Anchor.seq)).where(
                models.Anchor.tenant_id == self.tenant_id, models.Anchor.seq >= first))

    # ---------- Stammdaten, Einträge ----------
    def vehicle(self, vid: str):
        rows = self._of(models.Vehicle, models.Vehicle.id == vid)
        return rows[0] if rows else None

    def vehicles(self, scope: frozenset[str] | None = None) -> list:
        where = [models.Vehicle.deleted.is_(False)]
        if scope is not None:
            where.append(models.Vehicle.id.in_(sorted(scope)))
        return sorted(self._of(models.Vehicle, *where), key=lambda v: (v.name is None, v.name or "", v.id))

    def vehicle_data(self, vid: str, *, allow_deleted: bool = False, date_from: dt.date | None = None,
                     date_to: dt.date | None = None, children: bool = True) -> VehicleData | None:
        """Wie stats.load_vehicle (gleiche Auswahl, Datum nach dem Entschlüsseln gefiltert)."""
        v = self.vehicle(vid)
        if v is None or (v.deleted and not allow_deleted):
            return None

        def rows(model):
            return [x for x in self._of(model, model.vehicle_id == vid, model.deleted.is_(False))
                    if (date_from is None or x.date >= date_from) and (date_to is None or x.date <= date_to)]

        maint = rows(models.Maintenance)

        def load_children(model) -> dict[str, list]:
            out: dict[str, list] = {m.id: [] for m in maint}
            if maint and children:
                items = self._of(model, model.maintenance_id.in_(list(out)), model.deleted.is_(False))
                for c in sorted(items, key=lambda x: (x.position or 0, x.id)):
                    out[c.maintenance_id].append(c)
            return out

        trip_km = None
        if date_from is None and date_to is None:
            kms = [k for t in self._of(models.Trip, models.Trip.vehicle_id == vid, models.Trip.deleted.is_(False))
                   for k in (t.km_start, t.km_end) if k is not None]
            trip_km = max(kms) if kms else None
        return VehicleData(v, rows(models.OdometerReading), rows(models.FuelEntry), maint,
                           load_children(models.MaintenanceItem), load_children(models.MaintenanceMaterial),
                           trip_km=trip_km)

    def current_km_by_vehicle(self, scope: frozenset[str] | None = None) -> dict[str, int]:
        out: dict[str, int] = {}

        def add(vid, km):
            if km is not None:
                out[vid] = max(out.get(vid, km), km)
        for model in (models.OdometerReading, models.FuelEntry, models.Maintenance, models.Trip):
            where = [model.deleted.is_(False)] + ([model.vehicle_id.in_(sorted(scope))] if scope is not None else [])
            for x in self._of(model, *where):
                for km in ((x.km_start, x.km_end) if model is models.Trip else (x.km,)):
                    add(x.vehicle_id, km)
        return out

    def dated_ids(self, model, vid: str) -> list[tuple[str, dt.date]]:
        return [(x.id, x.date) for x in self._of(model, model.vehicle_id == vid)]

    def rows_by_ids(self, model, ids) -> list:
        if not ids:
            return []
        entity = MODEL_ENTITY[model]
        return [x for x in self._of(model, model.id.in_(sorted(ids))) if self.readable(entity, x)]

    def get(self, model, eid: str):
        rows = self.rows_by_ids(model, [eid])
        return rows[0] if rows else None

    def places(self) -> dict:
        return {p.id: p for p in self._of(models.Place) if self.readable("place", p)}

    def customers(self) -> dict:
        return {c.id: c for c in self._of(models.Customer) if self.readable("customer", c)}

    def tax_params(self, year: int) -> list:
        return [p for p in self._of(models.TaxParam, models.TaxParam.deleted.is_(False))
                if self.readable("tax_param", p) and p.year is not None and p.year <= year]

    # ---------- Fahrten, Monatsabschlüsse ----------
    def _trips(self, vid: str, months: list[str], include_deleted: bool = False) -> list:
        t = models.Trip
        where = [t.vehicle_id == vid, t.period.in_(months)] + ([] if include_deleted else [t.deleted.is_(False)])
        return self._of(t, *where)

    def trips_between(self, vid: str, date_from: dt.date, date_to: dt.date, include_deleted: bool = False) -> list:
        months = _months(date_from - dt.timedelta(days=1), date_to + dt.timedelta(days=1))
        return sort_trips(x for x in self._trips(vid, months, include_deleted)
                          if date_from <= local_date(x.start_at) <= date_to)

    def previous_trip(self, vid: str, before: dt.date):
        """Letzte Fahrt vor `before`: Monate absteigend (Metadatum period), nach dem ersten Treffer noch einen
        Monat weiter (Rand der Monatszuordnung)."""
        t = models.Trip
        periods = list(self.db.scalars(select(t.period).distinct().where(
            t.tenant_id == self.tenant_id, t.vehicle_id == vid, t.deleted.is_(False), t.period.is_not(None),
            t.period <= f"{before:%Y-%m}").order_by(t.period.desc())))
        found, hit = [], None
        for i, month in enumerate(periods):
            found += [x for x in self._trips(vid, [month]) if local_date(x.start_at) < before]
            if found and hit is None:
                hit = i
            if hit is not None and i > hit:
                break
        return sort_trips(found)[-1] if found else None

    def closed_period(self, vid: str, month: str):
        p = models.TripPeriod
        rows = self._of(p, p.vehicle_id == vid, p.month == month, p.deleted.is_(False))
        return rows[0] if rows else None

    def periods(self, vid: str) -> list:
        p = models.TripPeriod
        return self._of(p, p.vehicle_id == vid, p.deleted.is_(False))

    # ---------- Journal ----------
    def revision_data(self, revs, tolerant: bool = False) -> list[dict]:
        out = self.vault.revision_data(self.db, revs)
        return [d if isinstance(d, dict) or not tolerant else {} for d in out]
