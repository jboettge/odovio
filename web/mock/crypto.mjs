// Mock der Verschlüsselung Variante B (server/app/e2e_api.py, e2e_sync.py, e2e_migration.py, e2e_archive.py) für
// Entwicklung und E2E-Tests des Web-Clients. Krypto = dieselbe Suite wie der Client (src/crypto/v1.ts, per
// Typ-Stripping von Node geladen) – der Mock prüft also gegen die echte Implementierung, nicht gegen sich selbst.
//
// Bewusste Vereinfachungen gegenüber dem Server (nur Mock):
// - Umschlag-Prüfung: Aufbau, Mandant, Typ, id, Version, deleted, Autor, Signatur, Teile je Typ, Wraps nur aktuelle
//   Generation und vom Autor gehalten, core nur veh.{vehicle}. Keine vollständige Stufenpolitik (vault_check).
// - Auswertungen (Statistik, Prüfung, Abschluss, Berichte, Verlauf) öffnen die Umschläge wie der Server mit den
//   Schlüsseln aus `Odovio-Keys` (nur für die Anfrage); ohne Header → 428.
// - Archiv: Signatur/Zuordnung/Stufen werden geprüft, der Inhalt nicht gegen den gehashten Text der Revision.
// - Fahrer einer verschlüsselten Fahrt (Fahrzeug-Scope «nur eigene») merkt sich der Mock intern (owner_sub).
import { register } from 'node:module'
import { createHash, randomUUID } from 'node:crypto'
import { ENTITY_KEYS, USERS } from './data.mjs'

const hook = `export async function resolve(s, c, next) {
  if (/^\\.\\.?\\//.test(s) && !/\\.[cm]?[jt]s$/.test(s) && c.parentURL?.endsWith('.ts')) return next(s + '.ts', c)
  return next(s, c)
}`
register(`data:text/javascript,${encodeURIComponent(hook)}`, import.meta.url)
const v1 = await import(new URL('../src/crypto/v1.ts', import.meta.url).href)

// ---------- Zustand (über alle Mandanten) ----------
export const accounts = new Map() // sub -> {sub, x25519_pk, ed25519_pk, created_at}
export const unlocks = new Map() // sub -> Map(`${method} ${cred_id}` -> {method, cred_id, blob, created_at})
const SERVER = { kid: 'mock-srv-1', sk: v1.randomBytes(32), pk: null }
SERVER.pk = await v1.x25519PublicKey(SERVER.sk)

export function resetCrypto() {
  accounts.clear()
  unlocks.clear()
}

const now = () => new Date().toISOString()
const userBySub = (sub) => Object.values(USERS).find((u) => u.sub === sub) ?? null
const activeShares = (t) => t.shares.filter((x) => !x.revoked_at)
const shareOf = (t, vid, sub) => activeShares(t).find((x) => x.vehicle_id === vid && x.user_sub === sub)

/** Krypto-Zustand eines Mandanten. */
export function cs(t) {
  t.crypto ??= { mode: 'plain', gens: {}, grants: [], plainHead: null, archived: new Map(), cache: new Map() }
  return t.crypto
}
export const mode = (t) => cs(t).mode

const parseKid = (t, kid) => {
  const parts = String(kid).split('/')
  if (parts.length !== 3 || parts[0] !== t.slug || !/^[1-9]\d*$/.test(parts[2])) return null
  return { level: parts[1], gen: Number(parts[2]) }
}
const heldKids = (t, sub) => new Set(cs(t).grants.filter((g) => g.recipient_sub === sub && !g.revoked_at).map((g) => g.kid))
const roleOf = (t, sub) => userBySub(sub)?.tenants[t.slug] ?? null

function entitled(t, level, sub) {
  const role = roleOf(t, sub)
  if (level === 'read') return Boolean(role)
  if (level === 'priv') return role === 'admin' || role === 'write'
  const veh = /^veh\.(.+)$/.exec(level)
  if (veh) return Boolean(role) || Boolean(shareOf(t, veh[1], sub))
  const shr = /^shr\.([^.]+)\.(.+)$/.exec(level)
  if (shr) return (shr[2] === sub && Boolean(shareOf(t, shr[1], sub))) || role === 'admin' || role === 'write'
  return false
}

// ---------- Odovio-Keys ----------
/** Header → Map kid → LK (nur für diese Anfrage) bzw. null (fehlt) / 'invalid'. */
export async function requestKeys(req, t, user) {
  const h = req.headers['odovio-keys']
  if (!h) return null
  try {
    return await v1.requestKeysOpen(String(h), new Map([[SERVER.kid, SERVER.sk]]), t.slug, user.sub, Math.floor(Date.now() / 1000))
  } catch {
    return 'invalid'
  }
}
export const KEYS_MISSING = 'Schlüssel fehlen – bitte in der App/im Web entsperren'
export const KEYS_INVALID = 'Schlüssel-Header ungültig oder abgelaufen'

// ---------- Umschläge öffnen (Auswertungen) ----------
const TRIP_DETAIL = ['purpose', 'customer_id', 'customer_name', 'start_label', 'end_label', 'start_place_id', 'end_place_id', 'note', 'suggestion_category',
  'suggestion_purpose', 'suggestion_customer_id', 'suggestion_confidence', 'suggestion_reason', 'suggestion_source', 'track_hash', 'split_of', 'storno_reason', 'correction_reason']
const TRIP_DETAIL_SET = new Set(TRIP_DETAIL)
const CORE_ONLY = new Set(['vehicle', 'odometer', 'fuel', 'maintenance', 'maintenance_item', 'maintenance_material', 'attachment', 'trip_period'])
const DETAIL_ONLY = new Set(['material_article', 'customer', 'purpose_rule', 'tax_param', 'place'])
const partNames = (entity) => (entity === 'trip' ? ['core', 'detail'] : CORE_ONLY.has(entity) ? ['core'] : ['detail'])
const META = {
  vehicle: [], odometer: ['vehicle_id'], fuel: ['vehicle_id'], maintenance: ['vehicle_id'], maintenance_item: ['maintenance_id'], maintenance_material: ['maintenance_id'],
  material_article: ['vehicle_id'], attachment: ['vehicle_id', 'fuel_id', 'maintenance_id', 'blob_sha256', 'blob_size'], customer: [], place: [], trip: ['vehicle_id', 'period'],
  purpose_rule: [], tax_param: [], trip_period: ['vehicle_id', 'month'],
}

async function openEnv(t, env, keys) {
  const key = `${env.type}:${env.id}:${env.version}:${env.sig}`
  const c = cs(t).cache
  const hit = c.get(key) ?? {}
  const content = {}
  const missing = []
  for (const name of Object.keys(env.parts ?? {})) {
    if (!(name in hit)) {
      try {
        hit[name] = JSON.parse(new TextDecoder().decode(await v1.openPart(env, name, { levelKeys: keys })))
      } catch {
        missing.push(name)
        continue
      }
    }
    Object.assign(content, hit[name])
  }
  c.set(key, hit)
  return { content, missing }
}

/** Datensatz (Klartext oder Umschlag) mit den Schlüsseln der Anfrage → Klartext-Sicht wie vor der Verschlüsselung. */
export async function openRow(t, entity, row, keys) {
  if (!row?.env) return row
  const { content, missing } = await openEnv(t, row.env, keys)
  if (entity === 'trip' && missing.includes('detail')) for (const k of TRIP_DETAIL) content[k] = null
  if (entity === 'place' && missing.includes('detail')) Object.assign(content, { name: 'Privater Ort', kind: 'other', lat: null, lon: null, private: true })
  const out = { ...content, id: row.id, version: row.version, deleted: row.deleted, created_by: row.created_by, updated_by: row.updated_by, created_at: row.created_at, updated_at: row.updated_at, last_seq: row.last_seq }
  for (const m of META[entity]) if (row[m] !== undefined && row[m] !== null) out[m] = row[m]
  if (entity === 'trip_period') out.month = row.month
  return out
}

/** Sicht des Mandanten mit geöffneten Umschlägen (nur lesen!). */
export async function plainView(t, keys) {
  const opened = {}
  for (const [entity, map] of Object.entries(t.rows)) {
    const m = new Map()
    for (const [id, row] of map) m.set(id, await openRow(t, entity, row, keys))
    opened[entity] = m
  }
  const view = Object.create(t)
  view.get = (entity, id) => opened[entity].get(id)
  view.list = (entity) => [...opened[entity].values()]
  view.record = () => {
    throw new Error('plainView ist nur lesend')
  }
  return view
}

/** Ausgabe in /changes: Metadaten + Umschlag. */
export function envOut(entity, row) {
  const out = { id: row.id, version: row.version, deleted: row.deleted, env: row.env, created_by: row.created_by, updated_by: row.updated_by }
  for (const m of META[entity]) out[m] = row[m] ?? null
  return out
}

// ---------- Speichern (Hash-Kette wie Tenant.record, Version explizit) ----------
function putEnv(t, entity, fields, action, actor, version, actorSub) {
  const map = t.rows[entity]
  const prev = map.get(fields.id)
  const at = now()
  const row = {
    ...fields,
    version,
    deleted: fields.deleted ?? false,
    created_by: prev?.created_by ?? actor,
    updated_by: actor,
    created_at: prev?.created_at ?? at,
    updated_at: at,
  }
  t.seq++
  row.last_seq = t.seq
  map.set(fields.id, row)
  t.log.push([t.seq, entity, fields.id])
  // Mock: Umschlag samt wraps in der Revision (Server: wraps getrennt in revision_wraps)
  const data = { env: row.env, vehicle_id: row.vehicle_id ?? null }
  const body = JSON.stringify({ seq: t.seq, entity, id: fields.id, version, action, data })
  t.head = createHash('sha256').update(t.head + body).digest('hex')
  t.revisions.push({ seq: t.seq, entity, entity_id: fields.id, version, action, data, actor_name: actor, actor_sub: actorSub, recorded_at: at, client_ts: at, conflict: false, hash: t.head })
  if (t.seq % 25 === 0) t.anchor()
  return row
}

// ---------- Prüfung eines Umschlags ----------
class EnvError extends Error {}

async function validateEnv(t, user, entity, env, { scope } = {}) {
  const fail = (m) => {
    throw new EnvError(m)
  }
  if (!env || typeof env !== 'object') fail('Umschlag fehlt')
  if (env.v !== 1) fail('Umschlag: Version der Suite ungültig')
  if (env.tenant !== t.slug) fail('Umschlag: falscher Mandant')
  if (env.type !== entity) fail('Umschlag: Typ passt nicht zur Op')
  if (env.author !== user.sub) fail('Umschlag: Autor ist nicht der Aufrufer')
  if (typeof env.deleted !== 'boolean' || !Number.isInteger(env.version)) fail('Umschlag: Felder ungültig')
  const names = Object.keys(env.parts ?? {}).sort()
  if (names.join(',') !== partNames(entity).join(',')) fail('Umschlag: Teile ungültig')
  const vehicleRequired = CORE_ONLY.has(entity) || entity === 'trip'
  if (vehicleRequired && !env.vehicle) fail('Umschlag: vehicle fehlt')
  if (entity === 'vehicle' && env.vehicle !== env.id) fail('Umschlag: vehicle muss der eigenen id entsprechen')
  if ((entity === 'trip' || entity === 'trip_period') && !/^\d{4}-\d{2}$/.test(env.period ?? '')) fail('Umschlag: period fehlt')
  if (scope && !scope.has(env.vehicle)) fail('Fahrzeug nicht freigegeben')
  const st = cs(t)
  const held = heldKids(t, user.sub)
  for (const name of names) {
    const wraps = env.parts[name].wraps ?? []
    if (!wraps.length) fail(`${name}: keine Wraps`)
    for (const w of wraps) {
      const k = parseKid(t, w.kid)
      if (!k) fail(`${name}: kid ungültig`)
      if (st.gens[k.level] !== k.gen) fail(`${name}: Schlüssel ${k.level} nicht in der aktuellen Generation`)
      if (!held.has(w.kid)) fail(`${name}: Schlüssel ${k.level} dem Autor nicht zugeteilt`)
      if (name === 'core' && k.level !== `veh.${env.vehicle}`) fail('core: nur der Fahrzeugschlüssel erlaubt')
    }
  }
  const acct = accounts.get(user.sub)
  if (!acct) fail('Autor hat keine Kontoschlüssel')
  try {
    await v1.verifyRecord(env, v1.unb64(acct.ed25519_pk))
  } catch {
    fail('Signatur ungültig')
  }
}

const closedMonth = (t, vid, month) =>
  Boolean(vid && month) && t.list('trip_period').some((p) => p.vehicle_id === vid && p.month === month && !p.deleted && (p.env || p.status === 'closed'))
const currentMonth = () => zurichMonth(new Date().toISOString())

/** Sync-Op eines verschlüsselten Fahrzeugbuchs (e2e_sync._apply, vereinfacht). */
export async function applyEnvOp(t, user, op, acc) {
  const base = { op_id: op.op_id, entity: op.entity, id: op.id }
  const reject = (error) => ({ ...base, status: 'rejected', error })
  if (!op.env) return reject('Fahrzeugbuch ist verschlüsselt: Einträge nur als signierter Umschlag (env) senden – Klartext (data) wird nicht angenommen')
  if (op.data && Object.keys(op.data).length) return reject('Verschlüsselt: data muss leer sein')
  const dup = t.revisions.find((r) => r.op_id === op.op_id)
  if (dup) return { ...base, status: 'duplicate', version: t.get(op.entity, op.id)?.version }
  const env = op.env
  try {
    await validateEnv(t, user, op.entity, env, { scope: acc.scope })
  } catch (e) {
    if (e instanceof EnvError) return reject(e.message)
    throw e
  }
  const deleting = op.action === 'delete'
  if (env.id !== op.id) return reject('Umschlag: id passt nicht zur Op')
  if (env.deleted !== deleting) return reject('Umschlag: deleted passt nicht zur Aktion')
  const obj = t.get(op.entity, op.id)
  if (obj && !obj.env) return reject('Eintrag liegt noch im Klartext vor (Umstellung unvollständig)')
  if (!obj && deleting) return reject('Objekt nicht gefunden')
  if (acc.scope) {
    if (acc.scope.get(env.vehicle) !== 'write') return reject('Nur Lesezugriff auf dieses Fahrzeug')
    if (op.entity === 'trip' && obj && obj.owner_sub !== user.sub) return reject('Fremde Fahrt: nur lesen')
  }
  const current = obj?.version ?? 0
  if (obj?.deleted && deleting) return { ...base, status: 'noop', version: current }
  if (env.version !== current + 1) return reject(`Versionskonflikt: Umschlag mit Version ${env.version}, erwartet ${current + 1} – neu laden und neu signieren`)
  const conflict = obj && op.base_version !== null && op.base_version !== current
  const reason = (op.reason ?? '').trim()
  if (op.entity === 'trip') {
    const old = obj && closedMonth(t, obj.vehicle_id, obj.period)
    if (old && !deleting) return reject('Monat abgeschlossen')
    if ((old || closedMonth(t, env.vehicle, env.period)) && reason.length < 10) return reject('Monat abgeschlossen: Korrektur/Storno nur mit Begründung (reason, mind. 10 Zeichen; die Begründung gehört zusätzlich verschlüsselt in den Eintrag)')
  }
  if (op.entity === 'trip_period') {
    if (deleting) return reject('Monatsabschluss kann nicht storniert werden')
    if (!obj) {
      if (env.period >= currentMonth()) return reject('Nur abgelaufene Monate können abgeschlossen werden')
      if (closedMonth(t, env.vehicle, env.period)) return reject('Monat bereits abgeschlossen')
    } else if (obj.vehicle_id !== env.vehicle || obj.month !== env.period) return reject('Monatsabschluss: Fahrzeug und Monat unveränderlich')
  }
  const meta = op.meta ?? {}
  const fields = { id: op.id, env, deleted: deleting, owner_sub: obj?.owner_sub ?? user.sub }
  if (META[op.entity].includes('vehicle_id')) fields.vehicle_id = env.vehicle
  if (op.entity === 'trip') fields.period = env.period
  if (op.entity === 'trip_period') fields.month = env.period
  if (op.entity === 'maintenance_item' || op.entity === 'maintenance_material') fields.maintenance_id = meta.maintenance_id ?? obj?.maintenance_id ?? null
  if (op.entity === 'attachment') {
    Object.assign(fields, { fuel_id: meta.fuel_id ?? obj?.fuel_id ?? null, maintenance_id: meta.maintenance_id ?? obj?.maintenance_id ?? null, blob_sha256: meta.blob_sha256 ?? obj?.blob_sha256 ?? null, blob_size: meta.blob_size ?? obj?.blob_size ?? null })
  }
  putEnv(t, op.entity, fields, obj ? (deleting ? 'delete' : 'update') : 'create', user.name, env.version, user.sub)
  Object.assign(t.revisions.at(-1), { op_id: op.op_id, conflict: Boolean(conflict) })
  if (op.entity === 'trip_period') t.anchor()
  return { ...base, status: conflict ? 'conflict' : 'applied', version: env.version }
}

// ---------- Hilfen für Erwartungen ----------
export function zurichMonth(iso) {
  const d = new Date(iso)
  const p = new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Zurich', year: 'numeric', month: '2-digit' }).formatToParts(d)
  return `${p.find((x) => x.type === 'year').value}-${p.find((x) => x.type === 'month').value}`
}
const isPrivate = (entity, d) => (entity === 'trip' ? d.category === 'private' || Boolean(d.private_mode) : entity === 'place' ? Boolean(d.private) : false)

function vehicleOfPlain(t, entity, row) {
  if (entity === 'vehicle') return row.id
  if (entity === 'maintenance_item' || entity === 'maintenance_material') return t.get('maintenance', row.maintenance_id)?.vehicle_id ?? null
  if (entity === 'attachment') {
    const ids = new Set([row.vehicle_id, row.fuel_id ? t.get('fuel', row.fuel_id)?.vehicle_id : null, row.maintenance_id ? t.get('maintenance', row.maintenance_id)?.vehicle_id : null].filter(Boolean))
    return ids.size === 1 ? [...ids][0] : null
  }
  if (DETAIL_ONLY.has(entity) && entity !== 'material_article') return null
  return row.vehicle_id ?? null
}

function expectOf(t, entity, row) {
  const vehicle = vehicleOfPlain(t, entity, row)
  const period = entity === 'trip' ? zurichMonth(row.start_at) : entity === 'trip_period' ? row.month : null
  const detail = partNames(entity).includes('detail') ? (isPrivate(entity, row) ? 'priv' : 'read') : null
  const shr = entity === 'trip' && row.driver_sub && shareOf(t, row.vehicle_id, row.driver_sub) ? `shr.${row.vehicle_id}.${row.driver_sub}` : null
  return { vehicle, period, detail, shr, veh: entity === 'material_article' && vehicle !== null }
}

const counts = (t, converted) => {
  const out = {}
  for (const [entity, map] of Object.entries(t.rows)) {
    const n = [...map.values()].filter((r) => Boolean(r.env) === converted).length
    if (n) out[entity] = n
  }
  return out
}

function requiredLevels(t) {
  const levels = ['read', 'priv', ...t.list('vehicle').map((v) => `veh.${v.id}`), ...activeShares(t).map((s) => `shr.${s.vehicle_id}.${s.user_sub}`)]
  return [...new Set(levels)]
}

// ---------- HTTP ----------
/**
 * /api/v2/crypto/… und /api/v2/e2e/tenants/{t}/… . `ctx` = {req, res, user, parts, q, json, fail, send, readBody, readRaw,
 * access(slug) → {t, role, acc} | Antwort gesendet (null)}.
 */
export async function cryptoApi(ctx) {
  const { req, res, user, parts, q, json, fail, send, readBody, readRaw } = ctx
  const m = req.method
  // parts: api, v2, crypto|e2e, …
  if (parts[2] === 'crypto') {
    const p = parts.slice(3)
    if (p[0] === 'server-key' && m === 'GET') {
      const pk = v1.b64(SERVER.pk)
      return json(res, 200, { kid: SERVER.kid, pk, not_after: new Date(Date.now() + 30 * 86_400_000).toISOString(), previous: { kid: SERVER.kid, pk } })
    }
    if (p[0] === 'account' && p.length === 1) {
      if (m === 'GET') {
        const a = accounts.get(user.sub)
        return a ? json(res, 200, a) : fail(res, 404, 'Keine Kontoschlüssel hinterlegt')
      }
      if (m === 'PUT') {
        const b = await readBody(req)
        if (!/^[A-Za-z0-9_-]{43}$/.test(b.x25519_pk ?? '') || !/^[A-Za-z0-9_-]{43}$/.test(b.ed25519_pk ?? '')) return fail(res, 400, 'Schlüssel ungültig')
        const a = accounts.get(user.sub)
        if (a) return a.x25519_pk === b.x25519_pk && a.ed25519_pk === b.ed25519_pk ? json(res, 200, a) : fail(res, 409, 'Andere Kontoschlüssel bereits hinterlegt')
        const n = { sub: user.sub, x25519_pk: b.x25519_pk, ed25519_pk: b.ed25519_pk, created_at: now() }
        accounts.set(user.sub, n)
        return json(res, 200, n)
      }
    }
    if (p[0] === 'account' && p[1] === 'unlocks') {
      const mine = unlocks.get(user.sub) ?? new Map()
      unlocks.set(user.sub, mine)
      if (m === 'GET' && p.length === 2) return json(res, 200, [...mine.values()])
      if (m === 'PUT' && p.length === 2) {
        if (!accounts.has(user.sub)) return fail(res, 409, 'Zuerst die Kontoschlüssel hinterlegen')
        const b = await readBody(req)
        if (!['recovery', 'passkey', 'device'].includes(b.method)) return fail(res, 422, 'method ungültig')
        const u = { method: b.method, cred_id: b.cred_id ?? '', blob: b.blob, created_at: now() }
        mine.set(`${u.method} ${u.cred_id}`, u)
        return json(res, 200, u)
      }
      if (m === 'DELETE' && p[2]) {
        const k = `${p[2]} ${q.get('cred_id') ?? ''}`
        if (!mine.has(k)) return fail(res, 404, 'Entsperrweg nicht gefunden')
        if (mine.size <= 1) return fail(res, 409, 'Der letzte Entsperrweg kann nicht entfernt werden')
        mine.delete(k)
        return send(res, 204, '')
      }
    }
    if (p[0] === 'users' && p[1] && p[2] === 'keys' && m === 'GET') {
      const a = accounts.get(p[1])
      return a ? json(res, 200, a) : fail(res, 404, 'Keine Kontoschlüssel hinterlegt')
    }
    if (p[0] === 'tenants' && p[1]) {
      const a = ctx.access(p[1])
      if (!a) return
      const { t, role, acc } = a
      const admin = role === 'admin' && !acc.scope
      const st = cs(t)
      if (p[2] === 'status' && m === 'GET') {
        let gens = st.gens
        if (acc.scope) {
          const own = new Set([...acc.scope.keys()].flatMap((v) => [`veh.${v}`, `shr.${v}.${user.sub}`]))
          gens = Object.fromEntries(Object.entries(gens).filter(([lv]) => own.has(lv)))
        }
        return json(res, 200, { mode: st.mode, gens })
      }
      if (p[2] === 'grants' && p.length === 3 && m === 'GET') {
        const all = q.get('all') === '1' || q.get('all') === 'true'
        if (all && !admin) return fail(res, 403, 'Nur für Verwalter dieses Mandanten')
        return json(res, 200, st.grants.filter((g) => !g.revoked_at && (all || g.recipient_sub === user.sub)))
      }
      if (p[2] === 'grants' && p.length === 3 && m === 'POST') {
        if (!admin) return fail(res, 403, 'Nur für Verwalter dieses Mandanten')
        const me = accounts.get(user.sub)
        if (!me) return fail(res, 409, 'Zuerst die Kontoschlüssel hinterlegen')
        const b = await readBody(req)
        const levels = { ...st.gens }
        const held = heldKids(t, user.sub)
        const add = []
        let unchanged = 0
        for (const [i, g] of (b.grants ?? []).entries()) {
          const f = (code, msg) => fail(res, code, `Zuteilung ${i + 1}: ${msg}`)
          const k = parseKid(t, g.kid)
          if (!k) return f(400, 'kid ungültig')
          const rcpt = accounts.get(g.recipient_sub)
          if (!rcpt) return f(409, 'Empfänger hat keine Kontoschlüssel')
          try {
            await v1.verify(v1.unb64(me.ed25519_pk), v1.grantSigInput(t.slug, g.kid, g.recipient_sub, v1.unb64(rcpt.x25519_pk), user.sub, v1.unb64(g.hpke)), v1.unb64(g.sig))
          } catch {
            return f(400, 'Signatur ungültig')
          }
          const existing = st.grants.find((x) => !x.revoked_at && x.kid === g.kid && x.recipient_sub === g.recipient_sub)
          if (existing) {
            if (existing.hpke !== g.hpke || existing.sig !== g.sig) return f(409, 'Zuteilung besteht bereits')
            unchanged++
            continue
          }
          const cur = levels[k.level]
          if (cur === undefined || k.gen > cur) {
            if (g.recipient_sub !== user.sub || (cur !== undefined && !held.has(`${t.slug}/${k.level}/${cur}`))) return f(403, 'Schlüssel dieser Stufe zuerst sich selbst zuteilen')
            levels[k.level] = k.gen
          } else if (!held.has(g.kid)) return f(403, 'Schlüssel nicht im eigenen Besitz')
          if (!entitled(t, k.level, g.recipient_sub)) return f(403, 'Empfänger für diese Stufe nicht berechtigt')
          add.push({ id: randomUUID(), kid: g.kid, recipient_sub: g.recipient_sub, granter_sub: user.sub, hpke: g.hpke, sig: g.sig, created_at: now(), revoked_at: null })
          if (g.recipient_sub === user.sub) held.add(g.kid)
        }
        st.grants.push(...add)
        st.gens = levels
        return json(res, 201, { created: add.length, unchanged })
      }
      if (p[2] === 'pending-grants' && m === 'GET') {
        if (!admin) return fail(res, 403, 'Nur für Verwalter dieses Mandanten')
        const out = { mode: st.mode, recipients: [], without_keys: [], new_levels: [] }
        if (st.mode === 'plain' || !Object.keys(st.gens).length) return json(res, 200, out)
        const held = heldKids(t, user.sub)
        const granted = new Set(st.grants.filter((g) => !g.revoked_at).map((g) => `${g.kid} ${g.recipient_sub}`))
        const cand = new Map()
        const names = new Map()
        for (const u of Object.values(USERS)) if (u.tenants[t.slug]) {
          cand.set(u.sub, new Set(Object.keys(st.gens)))
          names.set(u.sub, u.name)
        }
        const newLevels = new Set()
        for (const s of activeShares(t)) {
          if (!t.get('vehicle', s.vehicle_id) || t.get('vehicle', s.vehicle_id).deleted) continue
          names.set(s.user_sub, names.get(s.user_sub) ?? s.user_name)
          const set = cand.get(s.user_sub) ?? new Set()
          for (const lv of [`veh.${s.vehicle_id}`, `shr.${s.vehicle_id}.${s.user_sub}`]) if (lv in st.gens) set.add(lv)
          cand.set(s.user_sub, set)
          if (`veh.${s.vehicle_id}` in st.gens && !(`shr.${s.vehicle_id}.${s.user_sub}` in st.gens)) newLevels.add(`shr.${s.vehicle_id}.${s.user_sub}`)
        }
        for (const sub of [...cand.keys()].sort()) {
          if (sub === user.sub) continue
          const kids = [...cand.get(sub)].sort().map((lv) => `${t.slug}/${lv}/${st.gens[lv]}`).filter((kid) => held.has(kid) && !granted.has(`${kid} ${sub}`) && entitled(t, parseKid(t, kid).level, sub))
          if (!kids.length && ![...newLevels].some((lv) => lv.endsWith(`.${sub}`))) continue
          const acct = accounts.get(sub)
          if (!acct) out.without_keys.push({ sub, name: names.get(sub) ?? null })
          else if (kids.length) out.recipients.push({ sub, name: names.get(sub) ?? null, x25519_pk: acct.x25519_pk, kids })
        }
        out.new_levels = [...newLevels].sort()
        return json(res, 200, out)
      }
    }
    return fail(res, 404, 'Nicht gefunden')
  }

  // ---------- /api/v2/e2e/tenants/{t}/migration|archive ----------
  if (parts[2] === 'e2e' && parts[3] === 'tenants' && parts[4]) {
    const a = ctx.access(parts[4])
    if (!a) return
    const { t, role, acc } = a
    const st = cs(t)
    const p = parts.slice(5)
    const admin = role === 'admin' && !acc.scope
    if (p[0] === 'migration') {
      if (acc.scope) return fail(res, 403, 'Im geteilten Fahrzeug nicht verfügbar')
      if (p.length === 1 && m === 'GET') return json(res, 200, { mode: st.mode, pending: counts(t, false), converted: counts(t, true) })
      if (!admin) return fail(res, 403, 'Nur für Verwalter dieses Mandanten')
      const need = (expected) => {
        if (st.mode === expected) return true
        fail(res, 409, { plain: 'Fahrzeugbuch ist nicht in Umstellung', migrating: 'Umstellung läuft bereits', encrypted: 'Fahrzeugbuch ist bereits verschlüsselt' }[st.mode])
        return false
      }
      if (p[1] === 'start' && m === 'POST') {
        if (!accounts.has(user.sub)) return fail(res, 409, 'Zuerst die Kontoschlüssel hinterlegen')
        if (!need('plain')) return
        const held = heldKids(t, user.sub)
        const missing = requiredLevels(t).filter((lv) => !(lv in st.gens) || !held.has(`${t.slug}/${lv}/${st.gens[lv]}`))
        if (missing.length) return fail(res, 409, { message: 'Zuerst die Schlüssel dieser Stufen erzeugen und sich selbst zuteilen', missing })
        t.anchor()
        st.plainHead = t.seq
        st.mode = 'migrating'
        return json(res, 200, { mode: st.mode, plain_head: { seq: t.seq, hash: t.head }, pending: counts(t, false) })
      }
      if (p[1] === 'export' && m === 'GET') {
        if (st.mode !== 'migrating') return fail(res, 409, 'Fahrzeugbuch ist nicht in Umstellung')
        const cursor = Number(q.get('cursor') ?? 0)
        const limit = Math.min(Number(q.get('limit') ?? 2000), 5000)
        const rows = []
        for (const [entity, map] of Object.entries(t.rows)) for (const row of map.values()) if (!row.env && row.last_seq > cursor) rows.push([row.last_seq, entity, row])
        rows.sort((x, y) => x[0] - y[0])
        const page = rows.slice(0, limit)
        const body = { cursor: page.at(-1)?.[0] ?? cursor, has_more: rows.length > limit, ...Object.fromEntries(Object.values(ENTITY_KEYS).map((k) => [k, []])) }
        for (const [, entity, row] of page) {
          const { last_seq: _l, owner_sub: _o, ...plain } = row
          const item = { ...plain, expect: expectOf(t, entity, row) }
          if (entity === 'attachment') item.blob_present = t.blobs.has(row.id)
          body[ENTITY_KEYS[entity]].push(item)
        }
        return json(res, 200, body)
      }
      if (p[1] === 'batch' && m === 'POST') {
        if (!need('migrating')) return
        const b = await readBody(req)
        const items = b.items ?? []
        if (!items.length || items.length > 200) return fail(res, 422, 'items: 1 bis 200')
        const result = { converted: 0, unchanged: 0 }
        const todo = []
        for (const [i, it] of items.entries()) {
          const f = (code, msg) => fail(res, code, `Eintrag ${i + 1}: ${msg}`)
          const row = t.get(it.entity, it.id)
          if (!row) return f(422, 'Eintrag nicht gefunden')
          if (row.env) {
            if (JSON.stringify(row.env) === JSON.stringify(it.env)) {
              result.unchanged++
              continue
            }
            return f(409, 'bereits mit anderem Umschlag umgestellt')
          }
          try {
            await validateEnv(t, user, it.entity, it.env)
          } catch (e) {
            if (e instanceof EnvError) return f(422, e.message)
            throw e
          }
          const env = it.env
          if (env.id !== row.id || env.version !== row.version || env.deleted !== Boolean(row.deleted)) return f(422, 'id/version/deleted müssen dem aktuellen Stand entsprechen')
          const exp = expectOf(t, it.entity, row)
          if ((env.vehicle ?? null) !== exp.vehicle) return f(422, 'vehicle passt nicht zum Klartext-Eintrag')
          if ((env.period ?? null) !== exp.period) return f(422, 'period passt nicht zum Klartext-Eintrag')
          if (exp.detail) {
            const levels = new Set(env.parts.detail.wraps.map((w) => w.kid.split('/')[1]))
            if (!levels.has(exp.detail)) return f(422, `detail: Stufe ${exp.detail} erwartet (Privatsphäre des Eintrags)`)
            if (exp.shr && !levels.has(exp.shr)) return f(422, 'detail: Wrap für den Fahrer mit Fahrzeugfreigabe (shr) fehlt')
          }
          if (it.entity === 'attachment' && t.blobs.has(row.id) && !it.blob) return f(422, 'blob (SHA-256/Grösse der verschlüsselten Datei) fehlt – Datei ist gespeichert')
          todo.push({ it, row, exp })
        }
        for (const { it, row, exp } of todo) {
          const fields = { id: row.id, env: it.env, deleted: Boolean(row.deleted), owner_sub: row.driver_sub ?? null }
          if (META[it.entity].includes('vehicle_id')) fields.vehicle_id = exp.vehicle
          if (it.entity === 'trip') fields.period = exp.period
          if (it.entity === 'trip_period') fields.month = row.month
          if (it.entity === 'maintenance_item' || it.entity === 'maintenance_material') fields.maintenance_id = row.maintenance_id
          if (it.entity === 'attachment') Object.assign(fields, { fuel_id: row.fuel_id ?? null, maintenance_id: row.maintenance_id ?? null, blob_sha256: it.blob?.sha256 ?? null, blob_size: it.blob?.size ?? null, cipher_stored: false })
          putEnv(t, it.entity, fields, 'encrypt', user.name, row.version, user.sub)
          result.converted++
        }
        return json(res, 200, result)
      }
      if (p[1] === 'attachments' && p[2] && p[3] === 'blob' && m === 'POST') {
        if (!need('migrating')) return
        const att = t.get('attachment', p[2])
        if (!att) return fail(res, 404, 'Beleg nicht gefunden')
        if (!att.env || !att.blob_sha256) return fail(res, 409, 'Beleg zuerst per Batch umstellen (mit blob)')
        const body = await readRaw(req)
        if (!body || body.length !== att.blob_size || createHash('sha256').update(body).digest('hex') !== att.blob_sha256) return fail(res, 422, 'Grösse/Prüfsumme stimmt nicht mit blob überein')
        const existing = att.cipher_stored
        t.blobs.set(att.id, body)
        att.cipher_stored = true
        return json(res, 200, { stored: true, existing: Boolean(existing) })
      }
      if (p[1] === 'finish' && m === 'POST') {
        if (!need('migrating')) return
        const pending = counts(t, false)
        const blobs = t.list('attachment').filter((x) => t.blobs.has(x.id) && !x.cipher_stored).length
        if (Object.keys(pending).length || blobs) return fail(res, 409, { message: 'Umstellung unvollständig', pending, blobs_pending: blobs })
        t.anchor()
        st.mode = 'encrypted'
        return json(res, 200, { mode: st.mode, converted: counts(t, true), seq: t.seq })
      }
      if (p[1] === 'abort' && m === 'POST') {
        if (!need('migrating')) return
        const converted = counts(t, true)
        if (Object.keys(converted).length) return fail(res, 409, { message: 'Abbruch nicht möglich: bereits umgestellte Einträge – Umstellung abschliessen', converted })
        st.mode = 'plain'
        st.plainHead = null
        return json(res, 200, { mode: 'plain' })
      }
      return fail(res, 404, 'Nicht gefunden')
    }
    if (p[0] === 'archive') {
      if (!admin) return fail(res, 403, 'Nur für Verwalter dieses Mandanten')
      const candidates = () => t.revisions.filter((r) => st.plainHead !== null && r.seq <= st.plainHead && r.entity in ENTITY_KEYS && !r.data?.env)
      if (p[1] === 'status' && m === 'GET') {
        const c = candidates()
        const archived = c.filter((r) => st.archived.has(r.seq)).length
        return json(res, 200, { mode: st.mode, plain_head: st.plainHead, candidates: c.length, archived, pending: c.length - archived, purged: 0 })
      }
      if (st.mode !== 'encrypted') return fail(res, 409, 'Fahrzeugbuch ist nicht verschlüsselt')
      if (st.plainHead === null) return fail(res, 409, 'Kein Klartext-Zeitraum (Umstellung ohne Journal)')
      const expectRev = (r) => {
        const data = { ...r.data, deleted: r.action === 'delete' }
        const cur = t.get(r.entity, r.entity_id)
        const vehicle = cur?.env?.vehicle ?? null
        const period = r.entity === 'trip' ? (typeof data.start_at === 'string' ? zurichMonth(data.start_at) : (cur?.env?.period ?? null)) : r.entity === 'trip_period' ? (data.month ?? cur?.env?.period ?? null) : null
        const keys = Object.keys(data).sort()
        const names = partNames(r.entity)
        const split = names.length === 2 ? { core: keys.filter((k) => !TRIP_DETAIL_SET.has(k)), detail: keys.filter((k) => TRIP_DETAIL_SET.has(k)) } : { [names[0]]: keys }
        const levels = {}
        if (names.includes('core')) levels.core = [`veh.${vehicle}`]
        if (names.includes('detail')) {
          const nowPrivate = (cur?.env?.parts?.detail?.wraps ?? []).some((w) => w.kid.split('/')[1] === 'priv')
          const d = [nowPrivate || isPrivate(r.entity, data) ? 'priv' : 'read']
          const driver = r.entity === 'trip' ? (data.driver_sub ?? null) : null
          if (driver && vehicle && shareOf(t, vehicle, driver)) d.push(`shr.${vehicle}.${driver}`)
          if (r.entity === 'material_article' && vehicle) d.push(`veh.${vehicle}`)
          levels.detail = d
        }
        return { data, exp: { type: `rev:${r.entity}`, id: `${r.entity_id}@${r.seq}`, version: r.version, deleted: data.deleted, vehicle, period, parts: split, levels } }
      }
      if (p[1] === 'export' && m === 'GET') {
        const cursor = Number(q.get('cursor') ?? 0)
        const limit = Math.min(Number(q.get('limit') ?? 100), 5000)
        const revs = candidates().filter((r) => r.seq > cursor && !st.archived.has(r.seq))
        const items = revs.slice(0, limit).map((r) => {
          const { data, exp } = expectRev(r)
          return { seq: r.seq, entity: r.entity, entity_id: r.entity_id, version: r.version, action: r.action, actor_name: r.actor_name, recorded_at: r.recorded_at, data, fields: Object.fromEntries(Object.entries(data).map(([k, v]) => [k, JSON.stringify(v)])), expect: exp }
        })
        return json(res, 200, { items, cursor: items.at(-1)?.seq ?? cursor, has_more: revs.length > limit, plain_head: st.plainHead })
      }
      if (p[1] === 'batch' && m === 'POST') {
        const keys = await requestKeys(req, t, user)
        if (!keys || keys === 'invalid') return fail(res, keys ? 400 : 428, keys ? KEYS_INVALID : `${KEYS_MISSING} (Odovio-Keys)`)
        const b = await readBody(req)
        const result = { archived: 0, unchanged: 0 }
        const todo = []
        for (const [i, it] of (b.items ?? []).entries()) {
          const f = (code, msg) => fail(res, code, `Eintrag ${i + 1}: ${msg}`)
          const r = t.revisions.find((x) => x.seq === it.seq)
          if (!r || !candidates().includes(r)) return f(422, 'keine archivierbare Klartext-Revision')
          if (st.archived.has(r.seq)) {
            if (JSON.stringify(st.archived.get(r.seq)) === JSON.stringify(it.env)) {
              result.unchanged++
              continue
            }
            return f(409, 'bereits mit anderem Umschlag archiviert')
          }
          const { exp } = expectRev(r)
          const env = it.env
          if (env?.type !== exp.type || env.id !== exp.id || env.version !== exp.version || env.deleted !== exp.deleted) return f(422, 'Umschlag: Zuordnung passt nicht zur Revision')
          if ((env.vehicle ?? null) !== exp.vehicle || (env.period ?? null) !== exp.period) return f(422, 'Umschlag: Metadaten passen nicht')
          for (const [name, want] of Object.entries(exp.levels)) {
            const got = (env.parts?.[name]?.wraps ?? []).map((w) => w.kid.split('/')[1]).sort()
            if (got.join(',') !== [...want].sort().join(',')) return f(422, `${name}: Stufen ${want.join(', ')} erwartet (Privatsphäre/Freigabe)`)
          }
          try {
            await v1.verifyRecord(env, v1.unb64(accounts.get(user.sub).ed25519_pk))
            for (const name of Object.keys(env.parts)) await v1.openPart(env, name, { levelKeys: keys })
          } catch {
            return f(422, 'Signatur oder Inhalt ungültig')
          }
          todo.push([r.seq, env])
        }
        for (const [seq, env] of todo) {
          st.archived.set(seq, env)
          result.archived++
        }
        return json(res, 200, result)
      }
      return fail(res, 404, 'Nicht gefunden')
    }
  }
  return fail(res, 404, 'Nicht gefunden')
}

/** Revision (Umschlag) für den Verlauf öffnen; ohne passenden Schlüssel → null. */
export async function openRevision(t, entity, data, keys) {
  if (!data?.env) return data
  if (!keys || keys === 'invalid') return null
  const { content, missing } = await openEnv(t, data.env, keys)
  if (missing.length === Object.keys(data.env.parts).length) return null
  if (entity === 'trip' && missing.includes('detail')) for (const k of TRIP_DETAIL) content[k] = null
  return { ...content, vehicle_id: data.vehicle_id ?? content.vehicle_id ?? null }
}
