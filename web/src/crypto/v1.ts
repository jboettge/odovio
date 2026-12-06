/**
 * Krypto-Suite odovio-v1 für das Web-Frontend (docs/KRYPTO-SPEC.md). Gleiche API und gleiches Verhalten wie die
 * Referenz `server/app/crypto_v1.py`; jede Implementierung muss alle Testvektoren (docs/crypto/vectors-v1.json)
 * bestehen. Reine Funktionen ohne Zustand und ohne I/O; Zufall nur über `crypto.getRandomValues`, Nonce/Schlüssel
 * lassen sich für Testvektoren explizit übergeben. Fehler → `CryptoError` (ohne Schlüssel- oder Klartext-Inhalte).
 *
 * Nicht statisch importieren: über `loadCryptoV1()` (./index.ts) nachladen, damit der Startpfad nicht wächst.
 */
import { CryptoError } from './errors'
import { type Bytes, type TItem, T, b64, concat, copy, equalBytes, fromUtf8, lp, unb64, utf8 } from './encoding'
import {
  KEY_LEN,
  NONCE_LEN,
  ed25519PublicKey,
  hkdf,
  hpkeOpen,
  hpkeSeal,
  open,
  randomBytes,
  seal,
  sha256,
  sign,
  verify,
  x25519PublicKey,
} from './primitives'

export { CryptoError } from './errors'
export { type Bytes, type TItem, T, b64, concat, equalBytes, lp, u32, unb64, utf8 } from './encoding'
export {
  HPKE_ENC_LEN,
  KEY_LEN,
  NONCE_LEN,
  TAG_LEN,
  curveBackend,
  ed25519PublicKey,
  hkdf,
  hpkeOpen,
  hpkeSeal,
  open,
  randomBytes,
  seal,
  sha256,
  sign,
  verify,
  x25519PublicKey,
} from './primitives'

/** Liste von (kid, Schlüssel) in übergebener Reihenfolge (KEYS in Kap. 4.2/6). */
export type KeyPairs = readonly (readonly [kid: string, key: Uint8Array])[]

// ---------- Konto (Kap. 3) ----------
/** AKB (Account Key Bundle, 64 Byte) = x25519_sk (32) ‖ ed25519_seed (32). */
export class AccountKeys {
  readonly x25519Sk: Bytes
  readonly ed25519Seed: Bytes

  constructor(x25519Sk: Uint8Array, ed25519Seed: Uint8Array) {
    if (x25519Sk.length !== KEY_LEN || ed25519Seed.length !== KEY_LEN) throw new CryptoError('Kontoschlüssel ungültig')
    this.x25519Sk = copy(x25519Sk)
    this.ed25519Seed = copy(ed25519Seed)
  }

  static generate(): AccountKeys {
    return new AccountKeys(randomBytes(KEY_LEN), randomBytes(KEY_LEN))
  }

  static fromBundle(akb: Uint8Array): AccountKeys {
    if (akb.length !== 64) throw new CryptoError('Kontoschlüssel ungültig')
    return new AccountKeys(akb.subarray(0, 32), akb.subarray(32))
  }

  get bundle(): Bytes {
    return concat(this.x25519Sk, this.ed25519Seed)
  }

  x25519Pk(): Promise<Bytes> {
    return x25519PublicKey(this.x25519Sk)
  }

  ed25519Pk(): Promise<Bytes> {
    return ed25519PublicKey(this.ed25519Seed)
  }
}

// ---------- Wiederherstellungscode (Kap. 3.2) ----------
export const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'
const CROCKFORD_IN: ReadonlyMap<string, number> = new Map([
  ...[...CROCKFORD].map((c, i) => [c, i] as const),
  ['I', 1],
  ['L', 1],
  ['O', 0],
])

/** RK (32 Byte) → 55 Zeichen Crockford-Base32 von RK ‖ SHA256(RK)[0:2], in Gruppen zu 5 mit «-». */
export async function recoveryEncode(rk: Uint8Array): Promise<string> {
  if (rk.length !== 32) throw new CryptoError('Code ungültig')
  const data = concat(rk, (await sha256(rk)).subarray(0, 2))
  const chars: string[] = []
  let acc = 0
  let bits = 0
  for (const byte of data) {
    acc = ((acc << 8) | byte) & 0xfff
    bits += 8
    while (bits >= 5) {
      bits -= 5
      chars.push(CROCKFORD.charAt((acc >> bits) & 31))
    }
  }
  // 272 Bit → 275 Bit (55 × 5): letzte Gruppe mit Null-Bits aufgefüllt
  if (bits > 0) chars.push(CROCKFORD.charAt((acc << (5 - bits)) & 31))
  const groups: string[] = []
  for (let i = 0; i < chars.length; i += 5) groups.push(chars.slice(i, i + 5).join(''))
  return groups.join('-')
}

/** Eingabe tolerant (Gross/klein, I/L → 1, O → 0, «-» und Leerraum ignoriert); Prüfsumme falsch → «Code falsch». */
export async function recoveryDecode(text: string): Promise<Bytes> {
  const s = String(text).replace(/[\s-]/g, '').toUpperCase()
  if (s.length !== 55) throw new CryptoError('Code falsch')
  const data = new Uint8Array(34)
  let acc = 0
  let bits = 0
  let j = 0
  for (const c of s) {
    const v = CROCKFORD_IN.get(c)
    if (v === undefined) throw new CryptoError('Code falsch')
    acc = ((acc << 5) | v) & 0xfff
    bits += 5
    if (bits >= 8) {
      bits -= 8
      data[j++] = (acc >> bits) & 0xff
    }
  }
  // 3 Füll-Bits müssen null sein
  if (j !== 34 || acc & ((1 << bits) - 1)) throw new CryptoError('Code falsch')
  const rk = data.slice(0, 32)
  if (!equalBytes((await sha256(rk)).subarray(0, 2), data.subarray(32))) throw new CryptoError('Code falsch')
  return rk
}

// ---------- Entsperren (Kap. 3.3) ----------
/** Unlock-Methoden laut Kap. 3.3 (`recovery`, `passkey`, `device`). */
export type UnlockMethod = 'recovery' | 'passkey' | 'device'

export function unlockKey(secret: Uint8Array, method: UnlockMethod | string, sub: string): Promise<Bytes> {
  return hkdf(secret, T('odovio-v1 unlock', method, sub))
}

export async function wrapAccount(
  akb: Uint8Array,
  secret: Uint8Array,
  method: UnlockMethod | string,
  sub: string,
  credId = '',
  nonce?: Uint8Array,
): Promise<Bytes> {
  return seal(await unlockKey(secret, method, sub), akb, T('odovio-v1 akb', sub, method, credId), nonce)
}

export async function unwrapAccount(
  blob: Uint8Array,
  secret: Uint8Array,
  method: UnlockMethod | string,
  sub: string,
  credId = '',
): Promise<Bytes> {
  const akb = await open(await unlockKey(secret, method, sub), blob, T('odovio-v1 akb', sub, method, credId))
  if (akb.length !== 64) throw new CryptoError('Kontoschlüssel ungültig')
  return akb
}

/** PRF-Salt für Passkeys: `eval.first = SHA256("odovio-v1 prf salt")` (Test prüft den Wert). */
export const PRF_SALT: Bytes = unb64('MzLKf59xMlRyoLg3UHCBE8rSWIfAwp_3x5tKabLh1V0')

// ---------- Stufenschlüssel (Kap. 4) ----------
export function kid(tenant: string, level: string, gen: number): string {
  if (!Number.isSafeInteger(gen) || gen < 1) throw new CryptoError('Generation ungültig')
  return `${tenant}/${level}/${gen}`
}

/** KEYS(kid₁, LK₁, …) = lp(kid) ‖ lp(LK) je Schlüssel, Reihenfolge wie übergeben. */
export function keysEncode(pairs: KeyPairs): Bytes {
  const parts: Uint8Array[] = []
  for (const [k, v] of pairs) {
    if (v.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
    parts.push(lp(k), lp(v))
  }
  return concat(...parts)
}

export function keysDecode(data: Uint8Array): [string, Bytes][] {
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength)
  const items: [string, Bytes][] = []
  let i = 0
  while (i < data.length) {
    const parts: Bytes[] = []
    for (let f = 0; f < 2; f++) {
      if (i + 4 > data.length) throw new CryptoError('Länge ungültig')
      const n = view.getUint32(i, false)
      i += 4
      if (i + n > data.length) throw new CryptoError('Länge ungültig')
      parts.push(data.slice(i, i + n))
      i += n
    }
    const [name, key] = parts as [Bytes, Bytes]
    if (key.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
    items.push([fromUtf8(name), key])
  }
  return items
}

export function grantSeal(
  recipientX25519Pk: Uint8Array,
  tenant: string,
  keyId: string,
  recipientSub: string,
  lk: Uint8Array,
): Promise<Bytes> {
  return hpkeSeal(recipientX25519Pk, T('odovio-v1 grant', tenant, keyId, recipientSub), lk)
}

export async function grantOpen(
  recipientX25519Sk: Uint8Array,
  tenant: string,
  keyId: string,
  recipientSub: string,
  blob: Uint8Array,
): Promise<Bytes> {
  const lk = await hpkeOpen(recipientX25519Sk, T('odovio-v1 grant', tenant, keyId, recipientSub), blob)
  if (lk.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
  return lk
}

export function grantSigInput(
  tenant: string,
  keyId: string,
  recipientSub: string,
  recipientX25519Pk: Uint8Array,
  granterSub: string,
  hpkeBlob: Uint8Array,
): Bytes {
  return T('odovio-v1 grant-sig', tenant, keyId, recipientSub, recipientX25519Pk, granterSub, hpkeBlob)
}

function inviteKey(secret: Uint8Array, tenant: string, inviteId: string): Promise<Bytes> {
  return hkdf(secret, T('odovio-v1 invite', tenant, inviteId))
}

export async function inviteSeal(
  secret: Uint8Array,
  tenant: string,
  inviteId: string,
  pairs: KeyPairs,
  nonce?: Uint8Array,
): Promise<Bytes> {
  const ik = await inviteKey(secret, tenant, inviteId)
  return seal(ik, keysEncode(pairs), T('odovio-v1 invite', tenant, inviteId), nonce)
}

export async function inviteOpen(
  secret: Uint8Array,
  tenant: string,
  inviteId: string,
  blob: Uint8Array,
): Promise<[string, Bytes][]> {
  const ik = await inviteKey(secret, tenant, inviteId)
  return keysDecode(await open(ik, blob, T('odovio-v1 invite', tenant, inviteId)))
}

// ---------- Einträge (Kap. 5) ----------
export interface LevelWrap {
  kid: string
  n: string
  ct: string
}
export interface AccountWrap {
  kid: string
  hpke: string
}
export interface EnvelopePart {
  n: string
  ct: string
  wraps: (LevelWrap | AccountWrap)[]
}
/** Umschlag eines Eintrags (je Version), wie er über die API läuft. */
export interface Envelope {
  v: 1
  tenant: string
  type: string
  id: string
  version: number
  deleted: boolean
  vehicle: string | null
  period: string | null
  parts: Record<string, EnvelopePart>
  author: string
  sig: string
}

/** Wrap-Vorgabe für `sealRecord`: Stufenschlüssel (kid → LK) oder Konto (HPKE an x25519_pk des Autors). */
export type WrapSpec =
  | { kind: 'lk'; kid: string; key: Uint8Array }
  | { kind: 'acct'; sub: string; publicKey: Uint8Array }

export function recAad(tenant: string, type: string, id: string, version: number, part: string): Bytes {
  return T('odovio-v1 rec', tenant, type, id, version, part)
}

export function dekAad(tenant: string, type: string, id: string, version: number, part: string, keyId: string): Bytes {
  return T('odovio-v1 dek', tenant, type, id, version, part, keyId)
}

export function dekAcctInfo(tenant: string, type: string, id: string, version: number, part: string, sub: string): Bytes {
  return T('odovio-v1 dek-acct', tenant, type, id, version, part, sub)
}

const isObj = (x: unknown): x is Record<string, unknown> => typeof x === 'object' && x !== null && !Array.isArray(x)
const own = (o: Record<string, unknown>, k: string): unknown => (Object.hasOwn(o, k) ? o[k] : undefined)

function str(x: unknown): string {
  if (typeof x !== 'string') throw new CryptoError('Umschlag ungültig')
  return x
}

function optStr(x: unknown): string {
  // wie die Referenz: null/fehlend/leer → ""
  if (x === null || x === undefined) return ''
  return str(x)
}

/** Teilenamen in Code-Point-Reihenfolge (= Python `sorted`, = UTF-8-Bytereihenfolge). */
function sortedNames(parts: Record<string, unknown>): string[] {
  const cmp = (a: string, b: string): number => {
    const x = utf8(a)
    const y = utf8(b)
    for (let i = 0; i < Math.min(x.length, y.length); i++) if (x[i] !== y[i]) return x[i]! - y[i]!
    return x.length - y.length
  }
  return Object.keys(parts).sort(cmp)
}

/** Grundprüfung wie die Referenz (`_check_env`): v = 1, parts ist ein Objekt, version ganzzahlig ≥ 0. */
function checkEnv(env: unknown): asserts env is Record<string, unknown> & { parts: Record<string, unknown> } {
  if (!isObj(env) || own(env, 'v') !== 1 || !isObj(own(env, 'parts'))) throw new CryptoError('Umschlag ungültig')
  const v = own(env, 'version')
  if (typeof v !== 'number' || !Number.isSafeInteger(v) || v < 0) throw new CryptoError('Umschlag ungültig')
  // strenger als die Referenz (Python-Wahrheitswert): nur echte Booleans
  if (typeof own(env, 'deleted') !== 'boolean') throw new CryptoError('Umschlag ungültig')
}

/** Signatur-Eingabe: T("odovio-v1 rec-sig", tenant, type, id, version, deleted, vehicle, period, je Teil: name, n, ct). */
export function recSigInput(env: Envelope): Bytes {
  const e: unknown = env
  if (!isObj(e) || !isObj(own(e, 'parts'))) throw new CryptoError('Umschlag ungültig')
  const version = own(e, 'version')
  if (typeof version !== 'number') throw new CryptoError('Umschlag ungültig')
  const parts = own(e, 'parts') as Record<string, unknown>
  const items: TItem[] = [
    'odovio-v1 rec-sig',
    str(own(e, 'tenant')),
    str(own(e, 'type')),
    str(own(e, 'id')),
    version,
    own(e, 'deleted') === true ? '1' : '0',
    optStr(own(e, 'vehicle')),
    optStr(own(e, 'period')),
  ]
  for (const name of sortedNames(parts)) {
    const p = own(parts, name)
    if (!isObj(p)) throw new CryptoError('Umschlag ungültig')
    items.push(name, unb64(str(own(p, 'n'))), unb64(str(own(p, 'ct'))))
  }
  return T(...items)
}

export interface SealRecordInput {
  tenant: string
  type: string
  id: string
  version: number
  deleted: boolean
  vehicle: string | null
  period: string | null
  /** Name → Klartext (UTF-8-JSON des Teils). */
  parts: Record<string, Uint8Array>
  /** Name → Wraps des Datenschlüssels. */
  wraps: Record<string, readonly WrapSpec[]>
  author: string
  authorSeed: Uint8Array
  /** nur Testvektoren: feste Datenschlüssel je Teil */
  deks?: Record<string, Uint8Array>
  /** nur Testvektoren: feste Nonces je Teil (`name`) bzw. Wrap (`name:kid`) */
  nonces?: Record<string, Uint8Array>
}

export async function sealRecord(input: SealRecordInput): Promise<Envelope> {
  const { tenant, type, id, version } = input
  if (!Number.isSafeInteger(version) || version < 0) throw new CryptoError('Umschlag ungültig')
  const fixed = (m: Record<string, Uint8Array> | undefined, k: string): Uint8Array | undefined =>
    m && Object.hasOwn(m, k) ? m[k] : undefined
  const env: Envelope = {
    v: 1,
    tenant,
    type,
    id,
    version,
    deleted: input.deleted,
    vehicle: input.vehicle,
    period: input.period,
    parts: {},
    author: input.author,
    sig: '',
  }
  for (const [name, pt] of Object.entries(input.parts)) {
    const dek = fixed(input.deks, name) ?? randomBytes(KEY_LEN)
    const blob = await seal(dek, pt, recAad(tenant, type, id, version, name), fixed(input.nonces, name))
    const wraps: (LevelWrap | AccountWrap)[] = []
    for (const w of Object.hasOwn(input.wraps, name) ? (input.wraps[name] ?? []) : []) {
      if (w.kind === 'lk') {
        const wn = fixed(input.nonces, `${name}:${w.kid}`)
        const wb = await seal(w.key, dek, dekAad(tenant, type, id, version, name, w.kid), wn)
        wraps.push({ kid: w.kid, n: b64(wb.subarray(0, NONCE_LEN)), ct: b64(wb.subarray(NONCE_LEN)) })
      } else if (w.kind === 'acct') {
        const info = dekAcctInfo(tenant, type, id, version, name, w.sub)
        wraps.push({ kid: `acct:${w.sub}`, hpke: b64(await hpkeSeal(w.publicKey, info, dek)) })
      } else {
        throw new CryptoError('Wrap-Art unbekannt')
      }
    }
    env.parts[name] = { n: b64(blob.subarray(0, NONCE_LEN)), ct: b64(blob.subarray(NONCE_LEN)), wraps }
  }
  env.sig = b64(await sign(input.authorSeed, recSigInput(env)))
  return env
}

/** Signatur des Umschlags prüfen (vor `openPart`); ungültig → CryptoError. */
export async function verifyRecord(env: Envelope, authorEd25519Pk: Uint8Array): Promise<void> {
  checkEnv(env)
  await verify(authorEd25519Pk, recSigInput(env), unb64(str(own(env, 'sig'))))
}

export interface OpenPartKeys {
  /** kid → LK (Stufenschlüssel) */
  levelKeys?: ReadonlyMap<string, Uint8Array>
  /** eigenes Konto (Wrap `acct:{sub}`) */
  account?: { sub: string; x25519Sk: Uint8Array }
}

/**
 * Teil entschlüsseln mit einem passenden Stufenschlüssel oder dem Kontoschlüssel. Der erste passende Wrap zählt
 * (schlägt er fehl, ist das ein Fehler – wie die Referenz). Die Signatur prüft der Aufrufer vorher (`verifyRecord`).
 */
export async function openPart(env: Envelope, name: string, keys: OpenPartKeys = {}): Promise<Bytes> {
  checkEnv(env)
  const p = own(env.parts, name)
  if (p === undefined) throw new CryptoError('Teil fehlt')
  if (!isObj(p)) throw new CryptoError('Umschlag ungültig')
  const tenant = str(own(env, 'tenant'))
  const type = str(own(env, 'type'))
  const id = str(own(env, 'id'))
  const version = own(env, 'version') as number
  const { levelKeys, account } = keys
  const wraps = own(p, 'wraps') ?? []
  if (!Array.isArray(wraps)) throw new CryptoError('Umschlag ungültig')
  let dek: Bytes | undefined
  for (const w of wraps as unknown[]) {
    if (!isObj(w)) throw new CryptoError('Umschlag ungültig')
    const k = own(w, 'kid') ?? ''
    if (typeof k !== 'string') throw new CryptoError('Umschlag ungültig')
    const lk = levelKeys?.get(k)
    if (lk && Object.hasOwn(w, 'ct')) {
      const blob = concat(unb64(str(own(w, 'n'))), unb64(str(own(w, 'ct'))))
      dek = await open(lk, blob, dekAad(tenant, type, id, version, name, k))
      break
    }
    if (account && k === `acct:${account.sub}` && Object.hasOwn(w, 'hpke')) {
      const info = dekAcctInfo(tenant, type, id, version, name, account.sub)
      dek = await hpkeOpen(account.x25519Sk, info, unb64(str(own(w, 'hpke'))))
      break
    }
  }
  if (dek === undefined || dek.length !== KEY_LEN) throw new CryptoError('Kein passender Schlüssel')
  const blob = concat(unb64(str(own(p, 'n'))), unb64(str(own(p, 'ct'))))
  return open(dek, blob, recAad(tenant, type, id, version, name))
}

// ---------- Schlüssel an den Server (Kap. 6) ----------
export const MAX_REQUEST_KEY_TTL = 300

export function requestKeysInfo(tenant: string, sub: string, srvKid: string): Bytes {
  return T('odovio-v1 request-keys', tenant, sub, srvKid)
}

/** Header `Odovio-Keys: {srv_kid}.{b64(hpke)}` mit pt = lp(exp) ‖ KEYS(…); exp in Unix-Sekunden (≤ jetzt + 300). */
export async function requestKeysSeal(
  serverPk: Uint8Array,
  srvKid: string,
  tenant: string,
  sub: string,
  exp: number,
  pairs: KeyPairs,
): Promise<string> {
  const pt = concat(lp(exp), keysEncode(pairs))
  return `${srvKid}.${b64(await hpkeSeal(serverPk, requestKeysInfo(tenant, sub, srvKid), pt))}`
}

/** Header → kid → LK. serverKeys: srv_kid → X25519-Privatschlüssel (aktuell + vorheriger). now in Unix-Sekunden. */
export async function requestKeysOpen(
  header: string,
  serverKeys: ReadonlyMap<string, Uint8Array>,
  tenant: string,
  sub: string,
  now: number,
): Promise<Map<string, Bytes>> {
  const dot = typeof header === 'string' ? header.indexOf('.') : -1
  const srvKid = dot < 0 ? '' : header.slice(0, dot)
  const sk = dot < 0 ? undefined : serverKeys.get(srvKid)
  if (sk === undefined) throw new CryptoError('Serverschlüssel unbekannt')
  const pt = await hpkeOpen(sk, requestKeysInfo(tenant, sub, srvKid), unb64(header.slice(dot + 1)))
  if (pt.length < 4) throw new CryptoError('Länge ungültig')
  const n = new DataView(pt.buffer, pt.byteOffset, pt.byteLength).getUint32(0, false)
  const expBytes = pt.subarray(4, 4 + n)
  if (expBytes.length !== n || n === 0 || !expBytes.every((b) => b >= 0x30 && b <= 0x39)) {
    throw new CryptoError('Ablauf ungültig')
  }
  // führende Nullen werden wie in der Referenz toleriert; sehr grosse Werte scheitern an der Obergrenze
  const exp = Number(fromUtf8(expBytes))
  if (exp < now || exp > now + MAX_REQUEST_KEY_TTL) throw new CryptoError('Ablauf ungültig')
  return new Map(keysDecode(pt.subarray(4 + n)))
}
