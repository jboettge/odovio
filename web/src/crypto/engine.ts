/**
 * Verschlüsseltes Fahrzeugbuch im Datenbestand (dynamischer Chunk, über src/crypto/tresor.ts geladen):
 * /changes-Seiten entschlüsseln, Sync-Ops in signierte Umschläge verwandeln (eine Stelle für alle Schreibwege),
 * Belegdateien ver- und entschlüsseln. Schlüssel: ./session.
 */
import * as s from './session'
import { CryptoError } from './v1'
import {
  type Content,
  type EnvOp,
  type OpMeta,
  MissingKey,
  decryptFile,
  encryptFile,
  envPeriod,
  envVehicle,
  isEnvRow,
  levelsFor,
  openRow,
  opMeta,
  sealContent,
} from './records'
import { CHANGE_KEYS, type Changes, type EntityName, type SyncOp } from '../api/types'

export * from './session'
export { MissingKey } from './records'

const ENTITIES = Object.keys(CHANGE_KEYS) as EntityName[]
const PARALLEL = 64

/** Seite aus /changes entschlüsseln (in einer Kopie). Einträge ganz ohne lesbaren Teil fallen weg (`hidden`). */
export async function decryptChanges(tenant: string, ch: Changes): Promise<{ changes: Changes; hidden: number }> {
  const keys = s.levelKeys(tenant)
  const out = { ...ch } as unknown as Record<string, unknown[]>
  let hidden = 0
  for (const entity of ENTITIES) {
    const key = CHANGE_KEYS[entity]
    const list = (ch[key] ?? []) as unknown[]
    if (!list.length || !list.some(isEnvRow)) continue
    const rows: unknown[] = new Array(list.length)
    for (let i = 0; i < list.length; i += PARALLEL) {
      await Promise.all(
        list.slice(i, i + PARALLEL).map(async (row, j) => {
          if (!isEnvRow(row)) {
            rows[i + j] = row
            return
          }
          const opened = await openRow(entity, row, keys)
          if (opened.missing.length >= Object.keys(row.env.parts ?? {}).length) {
            hidden++
            return
          }
          rows[i + j] = opened.record
        }),
      )
    }
    out[key] = rows.filter((r) => r !== undefined)
  }
  return { changes: out as unknown as Changes, hidden }
}

/** Was encryptOps über den aktuellen Datenbestand wissen muss. */
export interface WriteContext {
  current: (entity: EntityName, id: string) => Record<string, unknown> | undefined
  /** Fahrzeug eines Tankvorgangs/einer Wartung */
  parentVehicle: (entity: 'maintenance' | 'fuel', id: string) => string | null
  isShareRecipient: (vehicle: string, sub: string) => boolean
  scoped: boolean
  admin: boolean
  /** Anzeigename der angemeldeten Person (Fahrer neuer Fahrten) */
  userName: string
  /** Ops des Monatsabschlusses: eingefrorene Namen übernehmen */
  frozen?: ReadonlySet<string>
  /** Klartext-Datei eines neuen Belegs (aus dem Upload) */
  file: (attachmentId: string) => Promise<Uint8Array | null>
  /** Chiffrat für den späteren Upload ablegen */
  storeCipher: (attachmentId: string, cipher: Uint8Array<ArrayBuffer>) => void
}

const RECORD_META = new Set(['id', 'version', 'deleted', 'created_by', 'updated_by', 'created_at', 'updated_at', 'last_seq', 'blob_sha256', 'blob_size'])

function contentOf(rec: Record<string, unknown>): Content {
  const c: Content = {}
  for (const [k, v] of Object.entries(rec)) if (!RECORD_META.has(k)) c[k] = v
  return c
}

/** Fahrzeuge, deren Stufe der Verwalter beim Anlegen neu erzeugt hat (danach anderen zuteilen). */
export interface EncryptResult {
  ops: EnvOp[]
  newVehicleLevels: string[]
}

/** Sync-Ops → Ops mit signiertem Umschlag (Version = aktuelle + 1, KRYPTO-FELDER). */
export async function encryptOps(tenant: string, ops: SyncOp[], ctx: WriteContext): Promise<EncryptResult> {
  const { sub, seed } = s.identity()
  const out: EnvOp[] = []
  const newVehicleLevels: string[] = []
  const pending = new Map<string, Record<string, unknown>>() // im selben Stapel angelegt (Eltern für Kinder)
  for (const op of ops) {
    const entity = op.entity
    const cur = ctx.current(entity, op.id)
    const deleted = op.action === 'delete'
    if (deleted && !cur) throw new CryptoError('Eintrag nicht gefunden')
    if (entity === 'trip_period' && deleted) throw new CryptoError('Monatsabschluss kann nicht storniert werden')
    // Änderung: bisherigen Inhalt übernehmen (Felder ausserhalb des Formulars, z. B. Fahrer, file_key, Spur), dann überschreiben
    const content: Content = deleted ? contentOf(cur!) : { ...(cur ? contentOf(cur) : {}), ...op.data }
    const reason = op.reason?.trim()
    if (reason) content[deleted ? 'storno_reason' : 'correction_reason'] = reason
    // Fahrer und eingefrorener Kundenname stehen im Umschlag – der Server kann sie nicht mehr setzen (wie sync._trip_rules:
    // Fahrer beim Anlegen aus der Anmeldung, danach unverändert; Kundenname nur über den Monatsabschluss)
    if (entity === 'trip' && !deleted) {
      content.driver_sub = cur ? (cur.driver_sub ?? null) : sub
      content.driver_name = cur ? (cur.driver_name ?? null) : ctx.userName || null
      if (!ctx.frozen?.has(op.op_id)) content.customer_name = cur ? (cur.customer_name ?? null) : null
    }
    let meta: OpMeta | undefined = opMeta(entity, content)
    if (entity === 'attachment') {
      meta = { ...meta }
      if (cur) {
        if (typeof cur.file_key === 'string') content.file_key = cur.file_key
        if (typeof cur.blob_sha256 === 'string' && typeof cur.blob_size === 'number') Object.assign(meta, { blob_sha256: cur.blob_sha256, blob_size: cur.blob_size })
      } else {
        const file = await ctx.file(op.id)
        if (file) {
          const enc = await encryptFile(tenant, op.id, file)
          content.file_key = enc.fileKey
          Object.assign(meta, { blob_sha256: enc.blobSha256, blob_size: enc.blobSize })
          ctx.storeCipher(op.id, enc.cipher)
        }
      }
    }
    const parentVehicle = (e: 'maintenance' | 'fuel', id: string): string | null => {
      const p = pending.get(`${e}:${id}`)
      return p && typeof p.vehicle_id === 'string' ? p.vehicle_id : ctx.parentVehicle(e, id)
    }
    const vehicle = envVehicle(entity, op.id, content, parentVehicle)
    if (entity === 'vehicle' && !cur && !s.holds(tenant, `veh.${op.id}`)) {
      if (!ctx.admin) throw new CryptoError('Neue Fahrzeuge legt im verschlüsselten Fahrzeugbuch ein Verwalter an')
      await s.bootstrapLevels(tenant, [`veh.${op.id}`])
      newVehicleLevels.push(`veh.${op.id}`)
    }
    const period = envPeriod(entity, content, null)
    const levels = levelsFor(entity, content, vehicle, {
      sub,
      scoped: ctx.scoped,
      holds: (level) => s.holds(tenant, level),
      isShareRecipient: ctx.isShareRecipient,
    })
    const env = await sealContent({
      tenant,
      entity,
      id: op.id,
      version: (typeof cur?.version === 'number' ? cur.version : 0) + 1,
      deleted,
      content,
      vehicle,
      period,
      levels,
      levelKey: (level) => s.levelKey(tenant, level),
      author: sub,
      authorSeed: seed,
    })
    const next: EnvOp = { ...op, data: {}, env }
    if (meta && Object.keys(meta).length) next.meta = meta
    out.push(next)
    pending.set(`${entity}:${op.id}`, content)
  }
  return { ops: out, newVehicleLevels }
}

/** Belegdatei (Chiffrat vom Server) mit dem file_key aus dem Eintrag entschlüsseln. */
export async function decryptAttachment(tenant: string, attachmentId: string, fileKey: string, cipher: Blob, mime: string): Promise<Blob> {
  const plain = await decryptFile(tenant, attachmentId, fileKey, new Uint8Array(await cipher.arrayBuffer()))
  return new Blob([plain], { type: mime })
}

export function isMissingKey(e: unknown): e is MissingKey {
  return e instanceof MissingKey
}
