// Geteiltes Fahrzeug (Fahrzeug-Scope): fremde Fahrten als «Fahrt von <Name>» ohne Ziel/Zweck, nicht stornierbar;
// eigene Fahrten vollständig und stornierbar (Rolle Bearbeiten).
import { describe, expect, it, vi } from 'vitest'
import { createApp, h, nextTick } from 'vue'
import { createMemoryHistory, createRouter, RouterView } from 'vue-router'

const base = { version: 1, deleted: false, vehicle_id: 'v1', category: 'business', status: 'confirmed', source: 'auto', private_mode: false, start_place_id: null, end_place_id: null, customer_id: null, customer_name: null, note: null, km_estimated: false, distance_gps: null, distance_route: null }
const changes = {
  cursor: 9,
  has_more: false,
  vehicles: [{ id: 'v1', version: 1, deleted: false, name: 'Skoda Octavia', fuel_type: 'benzin', initial_km: 0 }],
  trips: [
    // fremde Fahrt, vom Server maskiert geliefert
    { ...base, id: 't1', driver_sub: 'u-jakob', driver_name: 'Jakob Muster', start_at: '2026-11-21T10:15:00+01:00', end_at: '2026-11-21T11:00:00+01:00', km_start: 100, km_end: 185, start_label: null, end_label: null, purpose: null },
    // eigene Fahrt, ungekürzt
    { ...base, id: 't2', driver_sub: 'u-mia', driver_name: 'Mia Brunner', start_at: '2026-11-23T07:42:00+01:00', end_at: '2026-11-23T08:30:00+01:00', km_start: 185, km_end: 230, start_label: 'Zürich Altstetten', end_label: 'Winterthur', purpose: 'Kundenbesuch Winterthur' },
  ],
}

vi.mock('../../src/api/endpoints', () => ({
  CHANGES_PAGE: 5000,
  endpoints: { changes: vi.fn(async () => ({ ...emptyChanges(), ...changes })), me: vi.fn() },
}))
function emptyChanges() {
  return Object.fromEntries(['vehicles', 'odometer', 'fuel', 'maintenance', 'maintenance_items', 'maintenance_materials', 'material_articles', 'trips', 'places', 'customers', 'purpose_rules', 'tax_params', 'trip_periods', 'attachments'].map((k) => [k, []]))
}

describe('Fahrtentabelle im geteilten Fahrzeug', () => {
  it('fremde Fahrten maskiert und nicht stornierbar, eigene vollständig', async () => {
    const { session } = await import('../../src/store/session')
    const { load } = await import('../../src/store/data')
    session.me = { sub: 'u-mia', name: 'Mia Brunner', tenants: [], shared_vehicles: [{ tenant: 'privat', tenant_name: 'Familie Muster', vehicle_id: 'v1', vehicle_name: 'Skoda Octavia', role: 'write' }] }
    session.tenant = 'privat'
    await load('privat')
    const VehicleTrips = (await import('../../src/views/vehicle/VehicleTrips.vue')).default
    const router = createRouter({ history: createMemoryHistory(), routes: [{ path: '/fahrzeuge/:vid/fahrten', component: VehicleTrips }] })
    await router.push('/fahrzeuge/v1/fahrten')
    const el = document.createElement('div')
    document.body.appendChild(el)
    const app = createApp({ render: () => h(RouterView) }).use(router)
    app.mount(el)
    await router.isReady()
    await new Promise((r) => setTimeout(r, 0))
    await nextTick()
    const rows = [...el.querySelectorAll('tbody tr')].filter((r) => r.querySelector('td'))
    const foreign = rows.find((r) => r.textContent!.includes('Jakob Muster'))!
    const own = rows.find((r) => r.textContent!.includes('Mia Brunner'))!
    expect(foreign.textContent).toContain('Fahrt von Jakob Muster')
    expect(foreign.textContent).not.toContain('Ort unbekannt')
    expect(foreign.querySelector('button[aria-label*="stornieren"]')).toBeNull()
    expect(own.textContent).toContain('Zürich Altstetten → Winterthur')
    expect(own.textContent).toContain('Kundenbesuch Winterthur')
    expect(own.querySelector('button[aria-label*="stornieren"]')).not.toBeNull()
    expect(el.textContent).toContain('Fahrten anderer Personen zeigen nur Fahrer, Zeit und Kilometer')
    app.unmount()
    el.remove()
  })
})
