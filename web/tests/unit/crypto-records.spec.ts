// @vitest-environment node
// Einträge ↔ Umschläge (src/crypto/records.ts, src/crypto/engine.ts) gegen die Regeln des Servers
// (server/app/vault_check.py, e2e_sync.py, docs/KRYPTO-FELDER.md): Teile je Typ, Stufen je Teil, Metadaten,
// Version = aktuelle + 1, Op ohne Klartext, Signatur prüfbar, Öffnen mit fehlenden Teilen.
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { SyncOp } from '../../src/api/types'
import * as v1 from '../../src/crypto/v1'
import { decryptFile, encryptFile, envPeriod, envVehicle, levelsFor, openRow, sealContent, splitParts, zurichMonth, TRIP_DETAIL, type LevelContext } from '../../src/crypto/records'

const T = 'muster-ag'
const V = '11111111-1111-4111-8111-111111111111'
const SUB = 'u-jakob'
const lk = (level: string) => ({ kid: `${T}/${level}/1`, key: new Uint8Array(32).fill(level.length) })
const KEYS = ['read', 'priv', `veh.${V}`, `shr.${V}.u-mia`]
const ctx = (over: Partial<LevelContext> = {}): LevelContext => ({ sub: SUB, scoped: false, holds: () => true, isShareRecipient: () => false, ...over })

// Schlüssel-Sitzung für engine.encryptOps (ohne Server)
const seed = new Uint8Array(32).fill(7)
vi.mock('../../src/crypto/session', () => ({
  identity: () => ({ sub: SUB, seed }),
  levelKey: (_t: string, level: string) => (KEYS.includes(level) ? lk(level) : null),
  holds: (_t: string, level: string) => KEYS.includes(level),
  bootstrapLevels: vi.fn(async () => 1),
  levelKeys: () => new Map(KEYS.map((l) => [lk(l).kid, lk(l).key])),
}))

describe('Aufteilung und Stufen (KRYPTO-FELDER Kap. 3)', () => {
  it('Fahrt: Details im Teil detail (fehlende Felder null), Rest in core', () => {
    const p = splitParts('trip', { vehicle_id: V, start_at: '2026-01-02T08:00:00+01:00', purpose: 'Kunde', km_start: 1 })
    expect(Object.keys(p).sort()).toEqual(['core', 'detail'])
    expect(p.core).toEqual({ vehicle_id: V, start_at: '2026-01-02T08:00:00+01:00', km_start: 1 })
    expect(p.detail!.purpose).toBe('Kunde')
    for (const k of TRIP_DETAIL) expect(k in p.detail!).toBe(true)
  })

  it('einteilige Typen', () => {
    expect(Object.keys(splitParts('fuel', { liters: 1 }))).toEqual(['core'])
    expect(Object.keys(splitParts('customer', { name: 'x' }))).toEqual(['detail'])
  })

  it('Fahrt: read bzw. priv, shr für Fahrer mit Freigabe, Fahrzeug-Scope nur eigene shr-Stufe', () => {
    expect(levelsFor('trip', { category: 'business' }, V, ctx())).toEqual({ core: [`veh.${V}`], detail: ['read'] })
    expect(levelsFor('trip', { category: 'private' }, V, ctx())).toEqual({ core: [`veh.${V}`], detail: ['priv'] })
    expect(levelsFor('trip', { private_mode: true }, V, ctx()).detail).toEqual(['priv'])
    expect(levelsFor('trip', { category: 'business', driver_sub: 'u-mia' }, V, ctx({ isShareRecipient: () => true })).detail).toEqual(['read', `shr.${V}.u-mia`])
    expect(levelsFor('trip', { driver_sub: 'u-mia' }, V, ctx({ sub: 'u-mia', scoped: true })).detail).toEqual([`shr.${V}.u-mia`])
    expect(() => levelsFor('trip', {}, null, ctx())).toThrow(v1.CryptoError)
  })

  it('Ort, Artikel, Stammdaten', () => {
    expect(levelsFor('place', { private: true }, null, ctx())).toEqual({ detail: ['priv'] })
    expect(levelsFor('place', {}, null, ctx())).toEqual({ detail: ['read'] })
    expect(levelsFor('material_article', {}, V, ctx())).toEqual({ detail: ['read', `veh.${V}`] })
    expect(levelsFor('material_article', {}, null, ctx())).toEqual({ detail: ['read'] })
    expect(levelsFor('tax_param', {}, null, ctx())).toEqual({ detail: ['read'] })
    expect(levelsFor('odometer', {}, V, ctx())).toEqual({ core: [`veh.${V}`] })
  })

  it('Metadaten: Fahrzeug über Eltern, Monat in Europe/Zurich', () => {
    const parent = (e: 'maintenance' | 'fuel', id: string) => (id === 'm1' || id === 'f1' ? V : null)
    expect(envVehicle('vehicle', V, {}, parent)).toBe(V)
    expect(envVehicle('maintenance_item', 'x', { maintenance_id: 'm1' }, parent)).toBe(V)
    expect(envVehicle('attachment', 'x', { fuel_id: 'f1' }, parent)).toBe(V)
    expect(envVehicle('customer', 'x', { vehicle_id: V }, parent)).toBeNull()
    expect(zurichMonth('2026-01-31T23:30:00Z')).toBe('2026-02')
    expect(zurichMonth('2026-07-31T21:59:00Z')).toBe('2026-07')
    expect(envPeriod('trip', { start_at: '2026-03-31T22:30:00Z' }, null)).toBe('2026-04')
    expect(envPeriod('trip_period', { month: '2026-02' }, null)).toBe('2026-02')
    expect(envPeriod('fuel', {}, null)).toBeNull()
  })
})

describe('Umschlag versiegeln und öffnen', () => {
  const content = { vehicle_id: V, start_at: '2026-01-05T07:00:00+01:00', category: 'business', purpose: 'Montage', km_start: 10, km_end: 20 }
  const seal = (levels: Record<string, string[]>) =>
    sealContent({ tenant: T, entity: 'trip', id: 't1', version: 3, deleted: false, content, vehicle: V, period: '2026-01', levelKey: (l) => (KEYS.includes(l) ? lk(l) : null), levels, author: SUB, authorSeed: seed })

  it('signiert, Wraps mit aktuellen kids, Teile öffnen sich mit den Stufenschlüsseln', async () => {
    const env = await seal({ core: [`veh.${V}`], detail: ['read'] })
    expect(env).toMatchObject({ v: 1, tenant: T, type: 'trip', id: 't1', version: 3, deleted: false, vehicle: V, period: '2026-01', author: SUB })
    expect(env.parts.core!.wraps.map((w) => w.kid)).toEqual([`${T}/veh.${V}/1`])
    await v1.verifyRecord(env, await v1.ed25519PublicKey(seed))
    const all = new Map(KEYS.map((l) => [lk(l).kid, lk(l).key]))
    const { record, missing } = await openRow('trip', { id: 't1', version: 3, deleted: false, env, vehicle_id: V, period: '2026-01' }, all)
    expect(missing).toEqual([])
    expect(record).toMatchObject({ purpose: 'Montage', km_end: 20, vehicle_id: V, version: 3 })
  })

  it('fehlender Schlüssel beim Versiegeln → Fehler ohne Inhalt', async () => {
    await expect(seal({ core: [`veh.${V}`], detail: ['shr.x.y'] })).rejects.toThrow(/Schlüssel fehlt \(shr\)/)
  })

  it('ohne detail-Schlüssel: Fahrtdetails null, Kernfelder lesbar (wie Maskierung)', async () => {
    const env = await seal({ core: [`veh.${V}`], detail: ['priv'] })
    const onlyVeh = new Map([[lk(`veh.${V}`).kid, lk(`veh.${V}`).key]])
    const { record, missing } = await openRow('trip', { id: 't1', version: 3, deleted: false, env }, onlyVeh)
    expect(missing).toEqual(['detail'])
    expect(record.purpose).toBeNull()
    expect(record.km_end).toBe(20)
  })

  it('Belegdatei: n ‖ ct ‖ tag, Prüfsumme/Grösse des Chiffrats, Kontext Mandant + Beleg', async () => {
    const data = new TextEncoder().encode('%PDF-1.4 Beleg')
    const f = await encryptFile(T, 'a1', data)
    expect(f.blobSize).toBe(data.length + 12 + 16)
    expect(f.blobSha256).toMatch(/^[0-9a-f]{64}$/)
    expect(new TextDecoder().decode(await decryptFile(T, 'a1', f.fileKey, f.cipher))).toBe('%PDF-1.4 Beleg')
    await expect(decryptFile(T, 'a2', f.fileKey, f.cipher)).rejects.toThrow(v1.CryptoError)
  })
})

describe('encryptOps (eine Stelle für alle Schreibwege)', () => {
  type E = typeof import('../../src/crypto/engine')
  let e: E
  const rows = new Map<string, Record<string, unknown>>()
  const stored: string[] = []
  const wctx = (over = {}) => ({
    current: (entity: string, id: string) => rows.get(`${entity}:${id}`),
    parentVehicle: () => V,
    isShareRecipient: () => false,
    scoped: false,
    admin: false,
    userName: 'Jakob Muster',
    file: async (id: string) => (id === 'a-new' ? new Uint8Array([0xff, 0xd8, 0xff, 1, 2, 3]) : null),
    storeCipher: (id: string) => stored.push(id),
    ...over,
  })
  const op = (entity: SyncOp['entity'], id: string, data: Record<string, unknown>, action: SyncOp['action'] = 'upsert', reason?: string): SyncOp => ({
    op_id: `op-${id}-${action}`,
    entity,
    id,
    action,
    base_version: null,
    data,
    client_ts: '2026-01-01T00:00:00+01:00',
    ...(reason ? { reason } : {}),
  })

  beforeEach(async () => {
    e = await import('../../src/crypto/engine')
    rows.clear()
    stored.length = 0
  })

  it('neue Fahrt: Version 1, data leer, Fahrer aus der Anmeldung, Kundenname leer', async () => {
    const { ops } = await e.encryptOps(T, [op('trip', 't1', { vehicle_id: V, start_at: '2026-01-05T07:00:00+01:00', category: 'business', driver_sub: 'jemand', customer_name: 'X' })], wctx())
    const o = ops[0]!
    expect(o.data).toEqual({})
    expect(o.env.version).toBe(1)
    expect(o.env.period).toBe('2026-01')
    const keys = new Map(KEYS.map((l) => [lk(l).kid, lk(l).key]))
    const { record } = await openRow('trip', { id: 't1', version: 1, deleted: false, env: o.env }, keys)
    expect(record).toMatchObject({ driver_sub: SUB, driver_name: 'Jakob Muster', customer_name: null })
  })

  it('Änderung: Version + 1, bisherige Felder bleiben (Fahrer), eingefrorener Name nur beim Abschluss', async () => {
    rows.set('trip:t1', { id: 't1', version: 4, deleted: false, vehicle_id: V, start_at: '2026-01-05T07:00:00+01:00', driver_sub: 'u-lea', driver_name: 'Lea', customer_name: 'Alt', track_hash: 'h' })
    const upd = op('trip', 't1', { vehicle_id: V, start_at: '2026-01-05T07:00:00+01:00', purpose: 'Neu', customer_name: 'Neu' })
    const keys = new Map(KEYS.map((l) => [lk(l).kid, lk(l).key]))
    const a = (await e.encryptOps(T, [upd], wctx())).ops[0]!
    expect(a.env.version).toBe(5)
    const ra = (await openRow('trip', { id: 't1', version: 5, deleted: false, env: a.env }, keys)).record
    expect(ra).toMatchObject({ driver_sub: 'u-lea', driver_name: 'Lea', customer_name: 'Alt', track_hash: 'h', purpose: 'Neu' })
    const b = (await e.encryptOps(T, [upd], wctx({ frozen: new Set([upd.op_id]) }))).ops[0]!
    expect((await openRow('trip', { id: 't1', version: 5, deleted: false, env: b.env }, keys)).record.customer_name).toBe('Neu')
  })

  it('Storno: aktueller Inhalt, deleted, Begründung verschlüsselt im Eintrag (und als reason der Op)', async () => {
    rows.set('fuel:f1', { id: 'f1', version: 2, deleted: false, vehicle_id: V, liters: 40 })
    const o = (await e.encryptOps(T, [op('fuel', 'f1', {}, 'delete', 'Doppelt erfasst laut Beleg')], wctx())).ops[0]!
    expect(o.env).toMatchObject({ deleted: true, version: 3, vehicle: V })
    expect(o.reason).toBe('Doppelt erfasst laut Beleg')
    const keys = new Map(KEYS.map((l) => [lk(l).kid, lk(l).key]))
    expect((await openRow('fuel', { id: 'f1', version: 3, deleted: true, env: o.env }, keys)).record).toMatchObject({ liters: 40, storno_reason: 'Doppelt erfasst laut Beleg' })
  })

  it('Beleg: Datei verschlüsselt, file_key im Umschlag, blob_* und Eltern in meta (unsigniert)', async () => {
    const o = (await e.encryptOps(T, [op('attachment', 'a-new', { fuel_id: 'f1', maintenance_id: null, vehicle_id: V, kind: 'receipt', mime: 'image/jpeg' })], wctx())).ops[0]!
    expect(o.meta).toMatchObject({ fuel_id: 'f1', blob_size: 6 + 28 })
    expect(o.meta!.blob_sha256).toMatch(/^[0-9a-f]{64}$/)
    expect(stored).toEqual(['a-new'])
    const keys = new Map(KEYS.map((l) => [lk(l).kid, lk(l).key]))
    expect(typeof (await openRow('attachment', { id: 'a-new', version: 1, deleted: false, env: o.env }, keys)).record.file_key).toBe('string')
  })

  it('Checkliste: Elternverweis in meta, Fahrzeug der Wartung im Umschlag', async () => {
    const o = (await e.encryptOps(T, [op('maintenance_item', 'i1', { maintenance_id: 'm1', label: 'Öl' })], wctx())).ops[0]!
    expect(o.meta).toEqual({ maintenance_id: 'm1' })
    expect(o.env.vehicle).toBe(V)
  })

  it('Regeln: kein Storno eines Abschlusses, neue Fahrzeuge nur Verwalter', async () => {
    rows.set('trip_period:p1', { id: 'p1', version: 1, deleted: false, vehicle_id: V, month: '2026-01' })
    await expect(e.encryptOps(T, [op('trip_period', 'p1', {}, 'delete')], wctx())).rejects.toThrow(/nicht storniert/)
    const nv = '22222222-2222-4222-8222-222222222222'
    await expect(e.encryptOps(T, [op('vehicle', nv, { name: 'Neu' })], wctx())).rejects.toThrow(/Verwalter/)
  })
})
