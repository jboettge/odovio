"""Maskierung – zentral für `/changes`, `/history` und die Fahrtenbuch-Exporte.

1. Leserolle (z. B. Treuhand): Privatfahrten (Kategorie „private“ oder Privatmodus) behalten nur Zeitpunkte,
   km-Stände, Distanzen, Kategorie und Status; Orte, Zweck, Kunde, Notiz, Track-Hash und Vorschläge werden
   entfernt. Private Orte verlieren Koordinaten und Namen. Die Schreibrolle sieht alles unverändert.
2. Fahrzeug-Scope (Fahrzeugfreigabe, docs/FAHRZEUG-TEILEN.md): fremde Fahrten (`driver_sub` ≠ eigener Nutzer)
   behalten nur Fahrer, Zeit und km-Stände (lückenlose Kette, `TRIP_SHARED_VISIBLE`); alle übrigen Felder → null
   (Positivliste: neue Felder sind automatisch maskiert). Eigene Fahrten ungekürzt (ausser Regel 1).
`view()` vereint beide Regeln.
"""
PRIVATE_PLACE_NAME = "Privater Ort"

TRIP_MASKED = (
    "start_label", "end_label", "start_place_id", "end_place_id", "purpose", "customer_id", "customer_name",
    "note", "track_hash", "suggestion_category", "suggestion_purpose", "suggestion_customer_id",
    "suggestion_confidence", "suggestion_reason", "suggestion_source",
    # Begründungen in Revisionen (Storno/Korrektur im abgeschlossenen Monat)
    "storno_reason", "correction_reason",
)


def is_private(entity: str, data: dict) -> bool:
    if entity == "trip":
        return data.get("category") == "private" or bool(data.get("private_mode"))
    if entity == "place":
        return bool(data.get("private"))
    return False


def mask(entity: str, data: dict, force: bool = False) -> dict:
    """Kopie von `data` ohne private Angaben (force: maskieren, auch wenn dieser Stand nicht privat ist –
    z. B. ältere Revisionen einer inzwischen privaten Fahrt)."""
    if not (force or is_private(entity, data)):
        return data
    out = dict(data)
    if entity == "trip":
        for k in TRIP_MASKED:
            if k in out:
                out[k] = None
    elif entity == "place":
        out.update(lat=None, lon=None, name=PRIVATE_PLACE_NAME)
    return out


# Fremde Fahrt im Fahrzeug-Scope: nur diese Felder bleiben (Metadaten inklusive). `driver_sub` (eigen/fremd im
# Client unterscheidbar) und `source` (im Client nicht optional) zusätzlich zur Liste der Spezifikation.
TRIP_SHARED_VISIBLE = frozenset({
    "id", "vehicle_id", "start_at", "end_at", "km_start", "km_end", "distance_gps", "distance_route", "status",
    "category", "private_mode", "driver_name", "driver_sub", "source", "km_estimated", "deleted",
    "version", "created_by", "updated_by",
})


def is_foreign(entity: str, data: dict, own_sub: str | None) -> bool:
    """Fremde Fahrt aus Sicht eines Nutzers im Fahrzeug-Scope (own_sub None = Mitglied → nie fremd)."""
    return own_sub is not None and entity == "trip" and data.get("driver_sub") != own_sub


def mask_foreign(data: dict) -> dict:
    return {k: (v if k in TRIP_SHARED_VISIBLE else None) for k, v in data.items()}


def view(entity: str, data: dict, *, mask_private: bool = False, own_sub: str | None = None,
         foreign: bool | None = None, force: bool = False) -> dict:
    """Sicht eines Nutzers auf einen Datensatz bzw. Revisionsstand.

    foreign: fremde Fahrt (None → aus `driver_sub` der Daten und `own_sub`; /history entscheidet anhand des
    aktuellen Datensatzes für alle Revisionen). mask_private/force: Privatmaskierung der Leserolle (s. `mask`)."""
    if foreign is None:
        foreign = is_foreign(entity, data, own_sub)
    if foreign and entity == "trip":
        return mask_foreign(data)
    return mask(entity, data, force) if mask_private else data


def hides_trip(category: str | None, private_mode: bool | None, driver_sub: str | None, *,
               mask_private: bool = False, own_sub: str | None = None) -> bool:
    """Exporte (PDF/CSV): Orte, Zweck, Kunde und Notiz einer Fahrt ausblenden? Privatmodus immer, Privatfahrten
    für die Leserolle, fremde Fahrten im Fahrzeug-Scope."""
    return bool(private_mode) or (mask_private and category == "private") or \
        (own_sub is not None and driver_sub != own_sub)
