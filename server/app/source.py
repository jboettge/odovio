"""Datenzugriff der Auswertungen (Statistik, Fahrzeug-PDF, Fahrtenbuch, CSV, Jahresbericht, Monatsprüfung,
Aktivität, Verlauf) – eine Schnittstelle, zwei Umsetzungen:

- `DbSource` (hier): Klartext-Mandanten, Abfragen direkt in der DB – das bisherige Verhalten.
- `app.vault_source.VaultSource`: verschlüsselte Mandanten (Variante B), lädt Umschläge über die Metadaten-Spalten
  und entschlüsselt im Speicher mit den Schlüsseln der Anfrage (app.vault).

Die Rechen- und Darstellungsfunktionen (stats, trips, report, logbook, tax, activity) bekommen die Quelle als
Parameter `src` (Standard: DbSource) und arbeiten nur mit den gelieferten Objekten; derselbe Code läuft für beide
Modi. Metadaten (vehicle_id, maintenance_id, fuel_id, Revisionen ohne Inhalt, Anker, Belege) liest der Code weiter
direkt aus der DB – sie sind auch bei verschlüsselten Mandanten Klartext.
"""
import datetime as dt
import json

from sqlalchemy import select
from sqlalchemy.orm import Session

from . import models
from .stats import VehicleData, current_km_by_vehicle, load_vehicle
from .sync import closed_period
from .timeutil import TEXT_SLACK, local_date


def parse_ts(v: str) -> dt.datetime:
    return dt.datetime.fromisoformat(v)


def sort_trips(trips) -> list:
    """Chronologisch (Startzeit, dann id) – Grundlage für km-Kette und Berichte."""
    return sorted(trips, key=lambda t: (parse_ts(t.start_at), t.id))


class DbSource:
    """Klartext-Mandant: Inhalte stehen in den Fachtabellen."""

    encrypted = False

    def __init__(self, db: Session, tenant_id: int):
        self.db, self.tenant_id = db, tenant_id

    # ---------- Stammdaten, Einträge ----------
    def vehicle(self, vid: str) -> models.Vehicle | None:
        v = self.db.get(models.Vehicle, vid)
        return v if v is not None and v.tenant_id == self.tenant_id else None

    def vehicles(self, scope: frozenset[str] | None = None) -> list[models.Vehicle]:
        """Nicht stornierte Fahrzeuge, nach Name; im Fahrzeug-Scope nur die freigegebenen."""
        q = select(models.Vehicle).where(models.Vehicle.tenant_id == self.tenant_id,
                                         models.Vehicle.deleted.is_(False))
        if scope is not None:
            q = q.where(models.Vehicle.id.in_(sorted(scope)))
        return list(self.db.scalars(q.order_by(models.Vehicle.name)))

    def vehicle_data(self, vid: str, **kw) -> VehicleData | None:
        return load_vehicle(self.db, self.tenant_id, vid, **kw)

    def current_km_by_vehicle(self, scope: frozenset[str] | None = None) -> dict[str, int]:
        return current_km_by_vehicle(self.db, self.tenant_id)

    def dated_ids(self, model, vid: str) -> list[tuple[str, dt.date]]:
        """(id, Datum) aller Einträge (auch stornierter) eines Fahrzeugs – km-Stände, Tankvorgänge, Wartungen."""
        return list(self.db.execute(select(model.id, model.date).where(model.vehicle_id == vid)))

    def rows_by_ids(self, model, ids) -> list:
        if not ids:
            return []
        return list(self.db.scalars(select(model).where(model.tenant_id == self.tenant_id,
                                                        model.id.in_(sorted(ids)))))

    def get(self, model, eid: str):
        obj = self.db.get(model, eid)
        return obj if obj is not None and obj.tenant_id == self.tenant_id else None

    def places(self) -> dict[str, models.Place]:
        """Orte des Mandanten (auch stornierte: Bezeichnung bleibt für Altfahrten lesbar)."""
        return {p.id: p for p in self.db.scalars(select(models.Place).where(models.Place.tenant_id == self.tenant_id))}

    def customers(self) -> dict[str, models.Customer]:
        return {c.id: c for c in
                self.db.scalars(select(models.Customer).where(models.Customer.tenant_id == self.tenant_id))}

    def tax_params(self, year: int) -> list[models.TaxParam]:
        """Nicht stornierte Steuerparameter mit Jahrgang ≤ year."""
        return list(self.db.scalars(select(models.TaxParam).where(
            models.TaxParam.tenant_id == self.tenant_id, models.TaxParam.year <= year,
            models.TaxParam.deleted.is_(False))))

    # ---------- Fahrten, Monatsabschlüsse ----------
    def trips_between(self, vid: str, date_from: dt.date, date_to: dt.date,
                      include_deleted: bool = False) -> list[models.Trip]:
        """Fahrten mit lokalem Startdatum (APP_TIMEZONE) im Zeitraum, chronologisch. Vorauswahl per Text (Index
        vehicle_id, start_at) mit Rand für beliebige Offsets, dann exakt lokal."""
        t = models.Trip
        q = select(t).where(t.tenant_id == self.tenant_id, t.vehicle_id == vid,
                            t.start_at >= (date_from - TEXT_SLACK).isoformat(),
                            t.start_at < (date_to + dt.timedelta(days=1) + TEXT_SLACK).isoformat())
        if not include_deleted:
            q = q.where(t.deleted.is_(False))
        return sort_trips(x for x in self.db.scalars(q) if date_from <= local_date(x.start_at) <= date_to)

    def previous_trip(self, vid: str, before: dt.date) -> models.Trip | None:
        """Letzte nicht stornierte Fahrt mit lokalem Datum vor `before` (Textsortierung nur grob wegen Offsets →
        Feinsortierung in Python)."""
        t = models.Trip
        q = select(t).where(t.tenant_id == self.tenant_id, t.vehicle_id == vid, t.deleted.is_(False),
                            t.start_at < (before + TEXT_SLACK).isoformat()).order_by(t.start_at.desc()).limit(200)
        prev = sort_trips(x for x in self.db.scalars(q) if local_date(x.start_at) < before)
        return prev[-1] if prev else None

    def closed_period(self, vid: str, month: str) -> models.TripPeriod | None:
        return closed_period(self.db, self.tenant_id, vid, month)

    def periods(self, vid: str) -> list[models.TripPeriod]:
        """Nicht stornierte Monatsabschlüsse eines Fahrzeugs."""
        p = models.TripPeriod
        return list(self.db.scalars(select(p).where(p.tenant_id == self.tenant_id, p.vehicle_id == vid,
                                                    p.deleted.is_(False))))

    # ---------- Journal ----------
    def revision_data(self, revs, tolerant: bool = False) -> list[dict]:
        """Daten je Revision (kanonisches JSON). tolerant: unlesbar/kein Objekt → {} (Aktivitäts-Feed)."""
        out = []
        for r in revs:
            try:
                data = json.loads(r.data)
            except ValueError:
                if not tolerant:
                    raise
                data = {}
            out.append(data if isinstance(data, dict) or not tolerant else {})
        return out
