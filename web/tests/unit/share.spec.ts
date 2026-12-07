// Fahrzeug teilen (docs/FAHRZEUG-TEILEN.md): Fahrzeug-Scope im Client, Gating, Maskierung fremder Fahrten,
// Einladungs-Token nur im sessionStorage, QR-Code lokal, API-Endpunkte gemäss Vertrag.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createApp, h, nextTick } from 'vue'
import type { Me, Vehicle } from '../../src/api/types'
import { gate } from '../../src/lib/roles'
import { foreignTripLabel, isForeignTrip } from '../../src/lib/privacy'
import { clearInviteToken, INVITE_KEY, INVITE_SECRET_KEY, isInviteToken, readInviteSecret, readInviteToken, saveInviteSecret, saveInviteToken, secretFromHash } from '../../src/lib/invite'
import { qrPath, qrSvg } from '../../src/lib/qr'
import { routes } from '../../src/router'

const ME: Me = {
  sub: 'u-mia',
  name: 'Mia Brunner',
  tenants: [{ slug: 'eigenes', role: 'admin' }],
  shared_vehicles: [
    { tenant: 'privat', tenant_name: 'Familie Muster', vehicle_id: 'v1', vehicle_name: 'Skoda Octavia', role: 'write' },
    { tenant: 'privat', tenant_name: 'Familie Muster', vehicle_id: 'v2', vehicle_name: 'Toyota Corolla', role: 'read' },
    // Mitglied dieses Fahrzeugbuchs: Mitgliedschaft gilt, kein eigener Eintrag
    { tenant: 'eigenes', tenant_name: 'Eigenes', vehicle_id: 'v9', vehicle_name: 'VW Golf', role: 'read' },
  ],
}

describe('Fahrzeug-Scope (Session)', () => {
  beforeEach(() => {
    vi.resetModules()
    window.sessionStorage.clear()
  })

  it('geteilte Fahrzeuge, Scope, Rolle je Fahrzeug', async () => {
    const s = await import('../../src/store/session')
    s.session.me = ME
    expect(s.sharedVehicles.value.map((x) => x.vehicle_id)).toEqual(['v1', 'v2'])
    expect(s.selectTenant('eigenes')).toBe(true)
    expect(s.scoped.value).toBe(false)
    expect(s.vehicleRole('v1')).toBe('admin')
    expect(s.selectTenant('privat')).toBe(true)
    expect(s.scoped.value).toBe(true)
    expect(s.tenantName.value).toBe('Familie Muster')
    expect(s.role.value).toBe('write') // höchste Freigabe-Rolle (Gating), je Fahrzeug:
    expect(s.vehicleRole('v1')).toBe('write')
    expect(s.vehicleRole('v2')).toBe('read')
    expect(s.vehicleRole('fremd')).toBeNull()
    expect(s.selectTenant('unbekannt')).toBe(false)
  })

  it('nur ein geteiltes Fahrzeug: wird vorausgewählt', async () => {
    const s = await import('../../src/store/session')
    s.session.me = { sub: 'u-nora', name: 'Nora', tenants: [], shared_vehicles: [ME.shared_vehicles![0]!] }
    s.session.tenant = null
    s.pickDefaultTenant()
    expect(s.session.tenant).toBe('privat')
    expect(s.scoped.value).toBe(true)
    // ältere Server ohne shared_vehicles
    s.session.me = { sub: 'u', name: 'X', tenants: [] }
    s.pickDefaultTenant()
    expect(s.session.tenant).toBeNull()
  })

  it('Freigabe aufgeben: Konto neu laden, Ziel je übrige Freigaben', async () => {
    const leave = vi.fn(async () => undefined)
    const me = vi.fn()
    vi.doMock('../../src/api/endpoints', () => ({ endpoints: { leaveShare: leave, me } }))
    const s = await import('../../src/store/session')
    s.session.me = { ...ME, tenants: [] }
    s.selectTenant('privat')
    me.mockResolvedValueOnce({ ...ME, tenants: [], shared_vehicles: [ME.shared_vehicles![1]!] })
    expect(await s.leaveShare('privat', 'v1')).toBe('/fahrzeuge/v2')
    expect(leave).toHaveBeenCalledWith('privat', 'v1')
    me.mockResolvedValueOnce({ ...ME, tenants: [], shared_vehicles: [] })
    expect(await s.leaveShare('privat', 'v2')).toBe('/')
    expect(s.session.tenant).toBeNull()
    vi.doUnmock('../../src/api/endpoints')
  })
})

describe('Gating im Fahrzeug-Scope', () => {
  const ctx = { authenticated: true, role: 'write' as const, tenant: 'privat', scoped: true }
  it('nur Fahrzeugseiten und Übersicht, keine Mandantenbereiche', () => {
    expect(gate({ minRole: 'read', scope: true }, ctx)).toBe('ok')
    expect(gate({ minRole: 'read' }, ctx)).toBe('forbidden')
    expect(gate({ minRole: 'write', scope: false }, ctx)).toBe('forbidden')
    expect(gate({ minRole: 'read' }, { ...ctx, scoped: false })).toBe('ok')
    expect(gate({}, ctx)).toBe('ok') // Konto
  })

  it('Routen: Fahrzeugseiten im Scope, Monatsabschluss/Stammdaten/Aktivität nicht, Einladung öffentlich', () => {
    const flat = routes.flatMap((r) => [{ ...r, merged: r.meta ?? {} }, ...(r.children ?? []).map((c) => ({ ...c, path: `${r.path}/${c.path}`, merged: { ...r.meta, ...c.meta } }))])
    const meta = (p: string) => flat.find((r) => r.path === p)?.merged
    for (const p of ['/fahrzeuge/:vid/', '/fahrzeuge/:vid/fahrten', '/fahrzeuge/:vid/tanken', '/fahrzeuge/:vid/wartungen', '/fahrzeuge/:vid/kilometerstaende', '/fahrzeuge/:vid/berichte', '/uebersicht']) {
      expect(meta(p)?.scope, p).toBe(true)
    }
    for (const p of ['/fahrzeuge/:vid/monatsabschluss', '/aktivitaet', '/integritaet', '/stammdaten/orte', '/verwaltung/mitglieder']) {
      expect(Boolean(meta(p)?.scope), p).toBe(false)
    }
    expect(meta('/einladung/:token?')?.public).toBe(true)
  })
})

describe('Fremde Fahrten', () => {
  it('nur im Scope und nur wenn nicht selbst gefahren', () => {
    expect(isForeignTrip({ driver_sub: 'u-jakob' }, 'u-mia', true)).toBe(true)
    expect(isForeignTrip({ driver_sub: null }, 'u-mia', true)).toBe(true)
    expect(isForeignTrip({ driver_sub: 'u-mia' }, 'u-mia', true)).toBe(false)
    expect(isForeignTrip({ driver_sub: 'u-jakob' }, 'u-mia', false)).toBe(false)
    expect(isForeignTrip({ driver_sub: null }, null, true)).toBe(true)
    expect(foreignTripLabel({ driver_name: 'Jakob Muster' })).toBe('Fahrt von Jakob Muster')
    expect(foreignTripLabel({ driver_name: null })).toBe('Fahrt von Unbekannt')
  })
})

describe('Einladungs-Token', () => {
  afterEach(() => window.sessionStorage.clear())
  const TOKEN = 'Ab3_-xYz0123456789abcdefghijABCDEFGHIJKLMNO' // 43 Zeichen base64url

  it('nur plausible Tokens, nur sessionStorage', () => {
    expect(isInviteToken(TOKEN)).toBe(true)
    expect(isInviteToken('kurz')).toBe(false)
    expect(isInviteToken('a/b'.repeat(10))).toBe(false)
    expect(isInviteToken('<script>alert(1)</script>xxxxxxxx')).toBe(false)
    expect(saveInviteToken('../../etc')).toBe(false)
    expect(saveInviteToken(TOKEN)).toBe(true)
    expect(window.sessionStorage.getItem(INVITE_KEY)).toBe(TOKEN)
    expect(window.localStorage.getItem(INVITE_KEY)).toBeNull()
    expect(readInviteToken()).toBe(TOKEN)
    clearInviteToken()
    expect(readInviteToken()).toBeNull()
    window.sessionStorage.setItem(INVITE_KEY, 'manipuliert!')
    expect(readInviteToken()).toBeNull()
  })

  it('Schlüssel-Geheimnis nur aus dem Fragment #k=…, nur sessionStorage, mit dem Token gelöscht', () => {
    expect(secretFromHash(`#k=${TOKEN}`)).toBe(TOKEN)
    expect(secretFromHash(`#x=1&k=${TOKEN}`)).toBe(TOKEN)
    expect(secretFromHash('#k=zu-kurz')).toBeNull()
    expect(secretFromHash('')).toBeNull()
    saveInviteSecret('../../etc')
    expect(readInviteSecret()).toBeNull()
    saveInviteSecret(TOKEN)
    expect(window.sessionStorage.getItem(INVITE_SECRET_KEY)).toBe(TOKEN)
    expect(window.localStorage.getItem(INVITE_SECRET_KEY)).toBeNull()
    expect(readInviteSecret()).toBe(TOKEN)
    clearInviteToken()
    expect(readInviteSecret()).toBeNull()
  })
})

describe('QR-Code', () => {
  it('Zeilenläufe als Rechtecke', () => {
    expect(qrPath([[true, true, false, true], [false, false, false, false], [false, true, true, true]])).toBe('M0 0h2v1h-2zM3 0h1v1h-1zM1 2h3v1h-3z')
    expect(qrPath([[false]])).toBe('')
  })

  it('Einladungslink: Version mit Ruhezone, Positionsmuster an den Ecken', () => {
    const url = `https://www.odovio.ch/einladung/${'A'.repeat(43)}`
    const qr = qrSvg(url)
    expect(qr.size).toBeGreaterThanOrEqual(21 + 8)
    expect(qr.path.length).toBeGreaterThan(100)
    // Positionsmuster: oberste Zeile des Musters bei y = 4 (Ruhezone), 7 Module ab x = 4
    expect(qr.path).toContain('M4 4h7v1h-7z')
    expect(qr.path).not.toMatch(/M\d+ [0-3]h/) // Ruhezone oben frei
  })
})

describe('API-Endpunkte (Vertrag)', () => {
  const calls: { url: string; method: string; body: unknown }[] = []
  beforeEach(() => {
    vi.resetModules()
    calls.length = 0
    vi.stubGlobal('fetch', vi.fn(async (url: string, init: RequestInit) => {
      calls.push({ url, method: init.method ?? 'GET', body: init.body ? JSON.parse(String(init.body)) : null })
      return new Response(init.method === 'DELETE' ? null : '{}', { status: init.method === 'DELETE' ? 204 : 200, headers: { 'Content-Type': 'application/json' } })
    }))
  })
  afterEach(() => vi.unstubAllGlobals())

  it('Pfade, Methoden und Bodies', async () => {
    const { endpoints } = await import('../../src/api/endpoints')
    await endpoints.createInvite('muster-ag', 'v 1', 'read', 3)
    await endpoints.invites('privat', 'v1')
    await endpoints.revokeInvite('privat', 'v1', 'i1')
    await endpoints.shares('privat', 'v1')
    await endpoints.revokeShare('privat', 'v1', 's1')
    await endpoints.leaveShare('privat', 'v1')
    await endpoints.invite('tok_-1', new AbortController().signal)
    await endpoints.acceptInvite('tok_-1')
    expect(calls.map((c) => `${c.method} ${c.url}`)).toEqual([
      'POST /api/t/muster-ag/vehicles/v%201/invites',
      'GET /api/t/privat/vehicles/v1/invites',
      'DELETE /api/t/privat/vehicles/v1/invites/i1',
      'GET /api/t/privat/vehicles/v1/shares',
      'DELETE /api/t/privat/vehicles/v1/shares/s1',
      'DELETE /api/t/privat/vehicles/v1/shares/me',
      'GET /api/invites/tok_-1',
      'POST /api/invites/tok_-1/accept',
    ])
    expect(calls[0]!.body).toEqual({ role: 'read', days: 3 })
  })
})

describe('Teilen-Dialog', () => {
  beforeEach(() => {
    vi.resetModules()
    HTMLDialogElement.prototype.showModal ??= function (this: HTMLDialogElement) {
      this.setAttribute('open', '')
    }
    HTMLDialogElement.prototype.close ??= function (this: HTMLDialogElement) {
      this.removeAttribute('open')
    }
  })

  it('erstellt Einladung (Rolle, Gültigkeit) und zeigt QR-Code als inline SVG und Link', async () => {
    const created = { id: 'i1', token: 'T'.repeat(43), url: `https://www.odovio.ch/einladung/${'T'.repeat(43)}`, role: 'read', expires_at: '2026-12-03T10:00:00Z', vehicle: { id: 'v1', name: 'Skoda Octavia', plate: null } }
    const createInvite = vi.fn(async () => created)
    vi.doMock('../../src/api/endpoints', () => ({
      endpoints: {
        createInvite,
        invites: vi.fn(async () => [{ id: 'i1', role: 'read', expires_at: '2026-12-03T10:00:00Z' }]),
        shares: vi.fn(async () => [{ id: 's1', user_name: 'Mia Brunner', role: 'write', created_at: '2026-06-01T08:00:00Z' }]),
      },
    }))
    const ShareDialog = (await import('../../src/views/vehicle/ShareDialog.vue')).default
    const el = document.createElement('div')
    document.body.appendChild(el)
    const vehicle = { id: 'v1', name: 'Skoda Octavia' } as unknown as Vehicle
    const app = createApp({ render: () => h(ShareDialog, { open: true, tenant: 'privat', vehicle }) })
    app.mount(el)
    await new Promise((r) => setTimeout(r, 0))
    await nextTick()
    expect(el.textContent).toContain('Mia Brunner')
    expect(el.querySelector('button[aria-label="Freigabe für Mia Brunner entziehen"]')).not.toBeNull()
    expect(el.querySelector('button[aria-label^="Einladung «Lesen»"]')).not.toBeNull()
    ;(el.querySelector('input[type=radio][value=read]') as HTMLInputElement).click()
    const sel = el.querySelector('select') as HTMLSelectElement
    sel.value = '3'
    sel.dispatchEvent(new Event('change'))
    ;(el.querySelector('form') as HTMLFormElement).dispatchEvent(new Event('submit', { cancelable: true }))
    await new Promise((r) => setTimeout(r, 0))
    await nextTick()
    expect(createInvite).toHaveBeenCalledWith('privat', 'v1', 'read', 3)
    const svg = el.querySelector('svg.qr')!
    expect(svg.getAttribute('role')).toBe('img')
    expect(svg.getAttribute('aria-label')).toContain('Skoda Octavia')
    expect(svg.querySelector('path')!.getAttribute('d')!.length).toBeGreaterThan(100)
    expect(el.querySelector('img')).toBeNull() // kein data:-Bild
    expect((el.querySelector('input[readonly]') as HTMLInputElement).value).toBe(created.url)
    expect(el.querySelectorAll('[style]')).toHaveLength(0) // CSP: keine Inline-Styles
    app.unmount()
    el.remove()
    vi.doUnmock('../../src/api/endpoints')
  })
})
