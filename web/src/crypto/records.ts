/**
 * Einträge eines verschlüsselten Fahrzeugbuchs ↔ signierte Umschläge (docs/KRYPTO-FELDER.md, KRYPTO-SPEC Kap. 5).
 * Eine Stelle für alle Typen: welche Felder in welchen Teil gehören, welche Stufe einen Teil öffnet, welche
 * Metadaten (Fahrzeug, Monat, Elternverweise) der Server sieht. Reine Funktionen; die Schlüssel kommen vom Aufrufer
 * (src/crypto/session.ts). Nur dynamisch laden (zieht ./v1 nach).
 */
import { type Envelope, type WrapSpec, CryptoError, T, b64, openPart, randomBytes, seal, open, sealRecord, sha256, utf8, KEY_LEN, unb64 } from './v1'
import type { EntityName, SyncOp } from '../api/types'

/** Felder der Fahrt im Teil `detail` (TRIP_FOREIGN_MASKED + Begründungen), alle übrigen in `core`. */
export const TRIP_DETAIL = [
  'purpose',
  'customer_id',
  'customer_name',
  'start_label',
  'end_label',
  'start_place_id',
  'end_place_id',
  'note',
  'suggestion_category',
  'suggestion_purpose',
  'suggestion_customer_id',
  'suggestion_confidence',
  'suggestion_reason',
  'suggestion_source',
  'track_hash',
  'split_of',
  'storno_reason',
  'correction_reason',
] as const
const TRIP_DETAIL_SET: ReadonlySet<string> = new Set(TRIP_DETAIL)

/** Typen nur mit `core` (Stufe veh.{Fahrzeug}). */
export const CORE_ONLY: ReadonlySet<EntityName> = new Set([
  'vehicle',
  'odometer',
  'fuel',
  'maintenance',
  'maintenance_item',
  'maintenance_material',
  'attachment',
  'trip_period',
])
/** Typen nur mit `detail`. */
export const DETAIL_ONLY: ReadonlySet<EntityName> = new Set(['material_article', 'customer', 'purpose_rule', 'tax_param', 'place'])

/** Unsignierte Elternverweise der Sync-Op (`meta`), vom Server gegen das signierte Fahrzeug geprüft. */
export interface OpMeta {
  maintenance_id?: string | null
  fuel_id?: string | null
  blob_sha256?: string
  blob_size?: number
}

/** Sync-Op eines verschlüsselten Fahrzeugbuchs: `data` leer, Inhalt im Umschlag. */
export interface EnvOp extends SyncOp {
  env: Envelope
  meta?: OpMeta
}

export type Content = Record<string, unknown>

/** Monat (YYYY-MM) eines Zeitpunkts in der Zeitzone des Fahrzeugbuchs (Europe/Zurich, wie der Server). */
export function zurichMonth(iso: string): string {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return iso.slice(0, 7)
  const parts = new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Zurich', year: 'numeric', month: '2-digit' }).formatToParts(d)
  const y = parts.find((p) => p.type === 'year')?.value ?? ''
  const m = parts.find((p) => p.type === 'month')?.value ?? ''
  return `${y}-${m}`
}

export function isPrivate(entity: EntityName, c: Content): boolean {
  if (entity === 'trip') return c.category === 'private' || c.private_mode === true
  if (entity === 'place') return c.private === true
  return false
}

/** Inhalt auf die Teile verteilen (Teil-Klartext = UTF-8-JSON der Sync-Felder). */
export function splitParts(entity: EntityName, content: Content): Record<string, Content> {
  if (CORE_ONLY.has(entity)) return { core: content }
  if (DETAIL_ONLY.has(entity)) return { detail: content }
  const core: Content = {}
  const detail: Content = {}
  for (const [k, v] of Object.entries(content)) (TRIP_DETAIL_SET.has(k) ? detail : core)[k] = v
  for (const k of TRIP_DETAIL) if (!(k in detail)) detail[k] = null
  return { core, detail }
}

/** Was der Schreibende über das Fahrzeugbuch wissen muss, um Stufen zu wählen. */
export interface LevelContext {
  /** eigene sub */
  sub: string
  /** im Fahrzeug-Scope (Freigabe-Empfänger, kein Mitglied) */
  scoped: boolean
  /** hält der Schreibende diese Stufe (aktuelle Generation)? */
  holds: (level: string) => boolean
  /** ist `sub` Freigabe-Empfänger von Fahrzeug `vehicle`? (für shr-Wraps der Fahrtdetails) */
  isShareRecipient: (vehicle: string, sub: string) => boolean
}

/** Stufen je Teil (KRYPTO-FELDER Kap. 3); `vehicle` = signiertes Fahrzeug des Umschlags. */
export function levelsFor(entity: EntityName, content: Content, vehicle: string | null, ctx: LevelContext): Record<string, string[]> {
  if (CORE_ONLY.has(entity)) {
    if (!vehicle) throw new CryptoError('Fahrzeug fehlt')
    return { core: [`veh.${vehicle}`] }
  }
  if (entity === 'trip') {
    if (!vehicle) throw new CryptoError('Fahrzeug fehlt')
    const driver = typeof content.driver_sub === 'string' ? content.driver_sub : null
    const detail: string[] = []
    const shr = driver ? `shr.${vehicle}.${driver}` : null
    if (ctx.scoped) {
      // Freigabe-Empfänger: Details nur mit der eigenen shr-Stufe (read/priv hält er nicht)
      detail.push(`shr.${vehicle}.${ctx.sub}`)
    } else {
      detail.push(isPrivate(entity, content) ? 'priv' : 'read')
      if (shr && ctx.isShareRecipient(vehicle, driver!) && ctx.holds(shr)) detail.push(shr)
    }
    return { core: [`veh.${vehicle}`], detail }
  }
  if (entity === 'place') return { detail: [isPrivate(entity, content) ? 'priv' : 'read'] }
  if (entity === 'material_article') return { detail: vehicle ? ['read', `veh.${vehicle}`] : ['read'] }
  return { detail: ['read'] }
}

/** Fahrzeug des Umschlags (signiert) bzw. null für Stammdaten ohne Fahrzeugbezug. */
export function envVehicle(entity: EntityName, id: string, content: Content, parentVehicle: (entity: 'maintenance' | 'fuel', id: string) => string | null): string | null {
  if (entity === 'vehicle') return id
  if (entity === 'maintenance_item' || entity === 'maintenance_material') {
    const mid = content.maintenance_id
    return typeof mid === 'string' ? parentVehicle('maintenance', mid) : null
  }
  if (entity === 'attachment') {
    if (typeof content.vehicle_id === 'string') return content.vehicle_id
    if (typeof content.fuel_id === 'string') return parentVehicle('fuel', content.fuel_id)
    if (typeof content.maintenance_id === 'string') return parentVehicle('maintenance', content.maintenance_id)
    return null
  }
  if (entity === 'customer' || entity === 'purpose_rule' || entity === 'tax_param' || entity === 'place') return null
  const v = content.vehicle_id
  return typeof v === 'string' && v ? v : null
}

/** Monat des Umschlags: Fahrt → Monat des Beginns (Europe/Zurich, sonst bisheriger); Abschluss → sein Monat. */
export function envPeriod(entity: EntityName, content: Content, previous: string | null): string | null {
  if (entity === 'trip') return typeof content.start_at === 'string' ? zurichMonth(content.start_at) : previous
  if (entity === 'trip_period') return typeof content.month === 'string' ? content.month : null
  return null
}

/** Elternverweise für `meta` der Op. */
export function opMeta(entity: EntityName, content: Content): OpMeta | undefined {
  if (entity === 'maintenance_item' || entity === 'maintenance_material') return { maintenance_id: (content.maintenance_id as string) ?? null }
  if (entity === 'attachment') {
    const m: OpMeta = {}
    if (content.fuel_id) m.fuel_id = content.fuel_id as string
    if (content.maintenance_id) m.maintenance_id = content.maintenance_id as string
    return m
  }
  return undefined
}

export interface SealInput {
  tenant: string
  entity: EntityName
  id: string
  version: number
  deleted: boolean
  content: Content
  vehicle: string | null
  period: string | null
  /** Stufe → {kid, LK} der aktuellen Generation; fehlt sie → Fehler */
  levelKey: (level: string) => { kid: string; key: Uint8Array } | null
  levels: Record<string, string[]>
  author: string
  authorSeed: Uint8Array
}

/** Inhalt verschlüsseln und signieren. */
export async function sealContent(i: SealInput): Promise<Envelope> {
  const split = splitParts(i.entity, i.content)
  const parts: Record<string, Uint8Array> = {}
  const wraps: Record<string, WrapSpec[]> = {}
  for (const [name, c] of Object.entries(split)) {
    parts[name] = utf8(JSON.stringify(c))
    wraps[name] = (i.levels[name] ?? []).map((level) => {
      const k = i.levelKey(level)
      if (!k) throw new MissingKey(level)
      return { kind: 'lk' as const, kid: k.kid, key: k.key }
    })
  }
  return sealRecord({
    tenant: i.tenant,
    type: i.entity,
    id: i.id,
    version: i.version,
    deleted: i.deleted,
    vehicle: i.vehicle,
    period: i.period,
    parts,
    wraps,
    author: i.author,
    authorSeed: i.authorSeed,
  })
}

/** Schlüssel einer Stufe fehlt (nicht zugeteilt): Meldung ohne Schlüsselinhalt. */
export class MissingKey extends CryptoError {
  constructor(readonly level: string) {
    super(`Schlüssel fehlt (${level.split('.')[0]}) – ein Verwalter muss ihn zuteilen`)
  }
}

/** Zeile aus /changes (verschlüsselt): Metadaten + Umschlag. */
export interface EnvRow {
  id: string
  version: number
  deleted: boolean
  env: Envelope
  created_by?: string | null
  updated_by?: string | null
  vehicle_id?: string | null
  period?: string | null
  month?: string | null
  maintenance_id?: string | null
  fuel_id?: string | null
  blob_sha256?: string | null
  blob_size?: number | null
}

export function isEnvRow(x: unknown): x is EnvRow {
  return typeof x === 'object' && x !== null && 'env' in x && typeof (x as { env: unknown }).env === 'object'
}

/** Ergebnis des Öffnens: Datensatz (fehlende Teile → Felder null) und welche Teile fehlten. */
export interface Opened {
  record: Record<string, unknown>
  missing: string[]
  /** Fahrtmonat aus dem Umschlag (bleibt bei Änderungen gleich) */
  period: string | null
}

/** Umschlag einer Zeile öffnen (ohne Signaturprüfung, wie im Konzept: der Server hat beim Speichern geprüft). */
export async function openRow(entity: EntityName, row: EnvRow, levelKeys: ReadonlyMap<string, Uint8Array>): Promise<Opened> {
  const env = row.env
  const content: Content = {}
  const missing: string[] = []
  for (const name of Object.keys(env.parts ?? {}).sort()) {
    try {
      const pt = await openPart(env, name, { levelKeys })
      const parsed: unknown = JSON.parse(new TextDecoder().decode(pt))
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) Object.assign(content, parsed)
    } catch {
      missing.push(name)
    }
  }
  if (entity === 'trip' && missing.includes('detail')) for (const k of TRIP_DETAIL) content[k] = null
  if (entity === 'place' && missing.includes('detail')) Object.assign(content, { name: 'Privater Ort', kind: 'other', lat: null, lon: null, private: true, radius_m: 150 })
  const record: Record<string, unknown> = {
    ...content,
    id: row.id,
    version: row.version,
    deleted: row.deleted,
    created_by: row.created_by ?? null,
    updated_by: row.updated_by ?? null,
  }
  // Metadaten gelten aus Zeile/Umschlag (KRYPTO-FELDER Kap. 6)
  if (row.vehicle_id !== undefined) record.vehicle_id = row.vehicle_id
  if (entity === 'vehicle') record.id = row.id
  if (row.maintenance_id !== undefined && row.maintenance_id !== null) record.maintenance_id = row.maintenance_id
  if (row.fuel_id !== undefined && row.fuel_id !== null) record.fuel_id = row.fuel_id
  if (entity === 'trip_period' && row.month) record.month = row.month
  if (entity === 'attachment') {
    record.blob_sha256 = row.blob_sha256 ?? null
    record.blob_size = row.blob_size ?? null
  }
  return { record, missing, period: entity === 'trip' ? (row.period ?? env.period ?? null) : null }
}

// ---------- Belegdateien (KRYPTO-FELDER Kap. 4) ----------
const hex = (b: Uint8Array): string => [...b].map((x) => x.toString(16).padStart(2, '0')).join('')

export interface CipherFile {
  fileKey: string
  cipher: Uint8Array<ArrayBuffer>
  blobSha256: string
  blobSize: number
}

/** Datei verschlüsseln: AEAD(file_key, n, datei, T("odovio-v1 blob", tenant, attachment_id)), abgelegt als n ‖ ct ‖ tag. */
export async function encryptFile(tenant: string, attachmentId: string, data: Uint8Array): Promise<CipherFile> {
  const key = randomBytes(KEY_LEN)
  const cipher = await seal(key, data, T('odovio-v1 blob', tenant, attachmentId))
  return { fileKey: b64(key), cipher, blobSha256: hex(await sha256(cipher)), blobSize: cipher.length }
}

export async function decryptFile(tenant: string, attachmentId: string, fileKey: string, cipher: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  return open(unb64(fileKey), cipher, T('odovio-v1 blob', tenant, attachmentId))
}
