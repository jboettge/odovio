/**
 * Verwalter: Fahrzeugbuch verschlüsseln (server/app/e2e_migration.py) und alten Verlauf verschlüsselt archivieren
 * (server/app/e2e_archive.py, KRYPTO-SPEC Kap. 9). Dynamisch geladen; Schlüssel aus ./session.
 *
 * Umstellung: start (fehlen Stufen → erzeugen und sich selbst zuteilen, erneut) → Mitgliedern zuteilen (ohne
 * Kontoschlüssel: «noch nicht eingerichtet», folgt automatisch) → Export seitenweise → Umschläge signieren → Stapel
 * (≤ 200) → Belegdateien verschlüsseln und ersetzen → finish. Wiederaufnehmbar: der Export liefert nur noch nicht
 * umgestellte Einträge. Abbrechen geht, solange nichts umgestellt ist.
 */
import * as s from './session'
import { CryptoError, sealRecord, utf8, type WrapSpec } from './v1'
import { encryptFile, sealContent, type Content } from './records'
import { ApiError } from '../api/client'
import { api } from '../api/endpoints'
import type { ArchivePage, ArchiveStatus, MigrationExpect, MigrationStatus } from '../api/crypto'
import type { EntityName } from '../api/types'
import { CHANGE_KEYS } from '../api/types'

const enc = encodeURIComponent
const M = (t: string) => `/api/v2/e2e/tenants/${enc(t)}/migration`
const A = (t: string) => `/api/v2/e2e/tenants/${enc(t)}/archive`
const BATCH = 200
const ENTITIES = Object.keys(CHANGE_KEYS) as EntityName[]

export interface Progress {
  phase: 'start' | 'grants' | 'convert' | 'files' | 'finish' | 'archive' | 'done'
  done: number
  total: number
  note?: string
}
export type OnProgress = (p: Progress) => void

export interface MigrationResult {
  converted: number
  granted: string[]
  waiting: string[]
}

export function migrationStatus(tenant: string): Promise<MigrationStatus> {
  return api.get<MigrationStatus>(M(tenant))
}

export const sum = (o: Record<string, number> | undefined) => Object.values(o ?? {}).reduce((a, b) => a + b, 0)

async function start(tenant: string): Promise<void> {
  try {
    await api.post(`${M(tenant)}/start`)
  } catch (e) {
    const missing = e instanceof ApiError && e.status === 409 ? (e.detailObject?.missing as string[] | undefined) : undefined
    if (!missing?.length) throw e
    // Stufen erzeugen (Generation 1) und sich selbst zuteilen; bestehende fremde Stufen kann nur deren Halter teilen
    const st = s.tenantInfo(tenant)?.status ?? (await s.loadTenant(tenant)).status
    const fresh = missing.filter((lv) => !(lv in st.gens))
    if (fresh.length !== missing.length) throw new CryptoError('Schlüssel einer Stufe fehlen dir – ein anderer Verwalter muss sie zuteilen')
    await s.bootstrapLevels(tenant, fresh)
    await api.post(`${M(tenant)}/start`)
  }
}

const RECORD_META = new Set(['id', 'version', 'deleted', 'created_by', 'updated_by', 'created_at', 'updated_at', 'last_seq', 'expect', 'blob_present'])

function levelsOf(entity: EntityName, exp: MigrationExpect): Record<string, string[]> {
  const out: Record<string, string[]> = {}
  const detailOnly = ['material_article', 'customer', 'purpose_rule', 'tax_param', 'place'].includes(entity)
  if (!detailOnly) out.core = [`veh.${exp.vehicle}`]
  if (exp.detail) {
    out.detail = [exp.detail]
    if (exp.shr) out.detail.push(exp.shr)
    if (exp.veh && exp.vehicle) out.detail.push(`veh.${exp.vehicle}`)
  }
  return out
}

interface Item {
  entity: EntityName
  id: string
  env: unknown
  blob?: { sha256: string; size: number }
}

/** Umschlag eines Klartext-Eintrags auf seiner aktuellen Version (keine neue Version). */
async function envelopeFor(tenant: string, entity: EntityName, row: Record<string, unknown>, files: Map<string, Uint8Array<ArrayBuffer>>): Promise<Item> {
  const exp = row.expect as MigrationExpect
  const content: Content = {}
  for (const [k, v] of Object.entries(row)) if (!RECORD_META.has(k)) content[k] = v
  const id = row.id as string
  const item: Item = { entity, id, env: null }
  if (entity === 'attachment' && row.blob_present) {
    const res = await api.blob(`/api/t/${enc(tenant)}/attachments/${enc(id)}/blob`)
    const file = await encryptFile(tenant, id, new Uint8Array(await res.blob.arrayBuffer()))
    content.file_key = file.fileKey
    item.blob = { sha256: file.blobSha256, size: file.blobSize }
    files.set(id, file.cipher)
  }
  const { sub, seed } = s.identity()
  item.env = await sealContent({
    tenant,
    entity,
    id,
    version: row.version as number,
    deleted: row.deleted === true,
    content,
    vehicle: exp.vehicle,
    period: exp.period,
    levels: levelsOf(entity, exp),
    levelKey: (level) => s.levelKey(tenant, level),
    author: sub,
    authorSeed: seed,
  })
  return item
}

async function uploadCipher(tenant: string, id: string, cipher: Uint8Array<ArrayBuffer>): Promise<void> {
  const blob = new Blob([cipher], { type: 'application/octet-stream' })
  for (let attempt = 0; ; attempt++) {
    try {
      await api.request('POST', `${M(tenant)}/attachments/${enc(id)}/blob`, { upload: { data: blob, type: 'application/octet-stream' } })
      return
    } catch (e) {
      if (attempt >= 2) throw e
    }
  }
}

/** Ganze Umstellung (wiederaufnehmbar). */
export async function migrate(tenant: string, onProgress: OnProgress, signal?: AbortSignal): Promise<MigrationResult> {
  await s.loadTenant(tenant)
  let status = await migrationStatus(tenant)
  if (status.mode === 'encrypted') return { converted: sum(status.converted), granted: [], waiting: [] }
  if (status.mode === 'plain') {
    onProgress({ phase: 'start', done: 0, total: 1 })
    await start(tenant)
    status = await migrationStatus(tenant)
  }
  await s.loadTenant(tenant)
  onProgress({ phase: 'grants', done: 0, total: 1 })
  const grants = await s.grantPending(tenant)
  const total = sum(status.pending) + sum(status.converted)
  let done = sum(status.converted)
  onProgress({ phase: 'convert', done, total })
  // Seiten vom Anfang: der Export liefert nur noch nicht umgestellte Einträge
  for (;;) {
    if (signal?.aborted) throw new DOMException('Abgebrochen', 'AbortError')
    const page = await api.get<Record<string, unknown>>(`${M(tenant)}/export`, { cursor: 0, limit: 1000 })
    const items: Item[] = []
    const files = new Map<string, Uint8Array<ArrayBuffer>>()
    for (const entity of ENTITIES) {
      for (const row of (page[CHANGE_KEYS[entity]] ?? []) as Record<string, unknown>[]) items.push(await envelopeFor(tenant, entity, row, files))
    }
    if (!items.length) break
    // Eltern vor Kindern: Reihenfolge wie ENTITIES; Belege einzeln (Stapel, dann sofort die Datei)
    const plain = items.filter((i) => !files.has(i.id))
    for (let i = 0; i < plain.length; i += BATCH) {
      const chunk = plain.slice(i, i + BATCH)
      await api.post(`${M(tenant)}/batch`, { items: chunk })
      done += chunk.length
      onProgress({ phase: 'convert', done, total })
    }
    for (const item of items.filter((x) => files.has(x.id))) {
      await api.post(`${M(tenant)}/batch`, { items: [item] })
      await uploadCipher(tenant, item.id, files.get(item.id)!)
      done++
      onProgress({ phase: 'files', done, total })
    }
    if (!page.has_more) break
  }
  onProgress({ phase: 'finish', done, total })
  const fin = await api.post<{ converted: Record<string, number> }>(`${M(tenant)}/finish`)
  onProgress({ phase: 'done', done: total, total })
  return { converted: sum(fin.converted), granted: grants.granted.map((g) => g.name), waiting: grants.waiting }
}

export function abortMigration(tenant: string): Promise<unknown> {
  return api.post(`${M(tenant)}/abort`)
}

// ---------- Archiv ----------
export function archiveStatus(tenant: string): Promise<ArchiveStatus> {
  return api.get<ArchiveStatus>(`${A(tenant)}/status`)
}

/** Klartext-Revisionen als Archiv-Umschläge hochladen (Teil-Inhalt = {Feld: JSON-Text}, Stufen exakt wie erwartet). */
export async function archive(tenant: string, onProgress: OnProgress, signal?: AbortSignal): Promise<number> {
  await s.loadTenant(tenant)
  const st = await archiveStatus(tenant)
  const total = st.pending + st.archived
  let done = st.archived
  let archived = 0
  const { sub, seed } = s.identity()
  onProgress({ phase: 'archive', done, total })
  for (;;) {
    if (signal?.aborted) throw new DOMException('Abgebrochen', 'AbortError')
    const page = await api.get<ArchivePage>(`${A(tenant)}/export`, { cursor: 0, limit: BATCH })
    if (!page.items.length) break
    const items = []
    for (const it of page.items) {
      const exp = it.expect
      const parts: Record<string, Uint8Array> = {}
      const wraps: Record<string, WrapSpec[]> = {}
      for (const [name, fields] of Object.entries(exp.parts)) {
        parts[name] = utf8(JSON.stringify(Object.fromEntries(fields.map((f) => [f, it.fields[f]]))))
        wraps[name] = (exp.levels[name] ?? []).map((level) => {
          const k = s.levelKey(tenant, level)
          if (!k) throw new CryptoError(`Schlüssel fehlt (${level.split('.')[0]})`)
          return { kind: 'lk' as const, kid: k.kid, key: k.key }
        })
      }
      const env = await sealRecord({ tenant, type: exp.type, id: exp.id, version: exp.version, deleted: exp.deleted, vehicle: exp.vehicle, period: exp.period, parts, wraps, author: sub, authorSeed: seed })
      items.push({ seq: it.seq, env })
    }
    const res = await api.post<{ archived: number; unchanged: number }>(`${A(tenant)}/batch`, { items })
    archived += res.archived
    done += items.length
    onProgress({ phase: 'archive', done, total })
    if (!page.has_more) break
  }
  onProgress({ phase: 'done', done: total, total })
  return archived
}
