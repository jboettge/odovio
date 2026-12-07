/**
 * Tresor (Schlüssel-Sitzung) des Tabs – schwerer Teil, nur dynamisch geladen (src/crypto/tresor.ts):
 * Kontoschlüssel (AKB) und Stufenschlüssel liegen NUR in diesem Modul im Speicher, nie in Storage, Logs oder
 * Fehlermeldungen. `wipe()` überschreibt sie (Abmelden, Inaktivität, Sperren).
 *
 * Abläufe (docs/KRYPTO-SPEC.md Kap. 3–6):
 * - Einrichten: Kontoschlüssel + Wiederherstellungscode erzeugen → (nach Bestätigung des Notfallblatts) öffentliche
 *   Schlüssel und Entsperr-Blob «recovery» hochladen.
 * - Entsperren: Wiederherstellungscode oder Passkey (PRF) → Entsperr-Blob öffnen → AKB; öffentliche Schlüssel des
 *   Servers müssen dazu passen.
 * - Fahrzeugbuch öffnen: Zuteilungen holen, Signatur mit dem Schlüssel des Zuteilenden prüfen, mit x25519 öffnen.
 * - `Odovio-Keys`: Schlüssel des Fahrzeugbuchs für den Server einpacken (exp = jetzt + 240 s, ~3 min wiederverwendet).
 */
import {
  AccountKeys,
  CryptoError,
  PRF_SALT,
  b64,
  grantOpen,
  grantSeal,
  grantSigInput,
  inviteOpen,
  inviteSeal,
  randomBytes,
  recoveryDecode,
  recoveryEncode,
  requestKeysSeal,
  sign,
  unb64,
  unwrapAccount,
  verify,
  wrapAccount,
  equalBytes,
  KEY_LEN,
} from './v1'
import { cryptoEndpoints as ce, type AccountOut, type GrantIn, type TenantStatus } from '../api/crypto'
import { ApiError } from '../api/client'

interface TenantKeys {
  status: TenantStatus
  /** kid → LK (zugeteilt und geprüft) */
  keys: Map<string, Uint8Array>
  /** kid → LK aus einem Einladungs-Schlüsselpaket (noch nicht zugeteilt; nur lokal lesen) */
  provisional: Map<string, Uint8Array>
  header: { value: string; until: number } | null
  /** Zuteilungen geladen (false: nur Einladungs-Schlüssel bekannt) */
  loaded: boolean
}

interface Ring {
  sub: string
  account: AccountKeys
  x25519Pk: Uint8Array
  ed25519Pk: Uint8Array
  tenants: Map<string, TenantKeys>
}

let ring: Ring | null = null
const peerKeys = new Map<string, Promise<AccountOut>>()

export function unlocked(): boolean {
  return ring !== null
}

/** Alle Schlüssel aus dem Speicher entfernen (überschreiben). */
export function wipe(): void {
  if (ring) {
    ring.account.x25519Sk.fill(0)
    ring.account.ed25519Seed.fill(0)
    for (const t of ring.tenants.values()) {
      for (const k of t.keys.values()) k.fill(0)
      for (const k of t.provisional.values()) k.fill(0)
    }
  }
  ring = null
  peerKeys.clear()
  serverKey = null
}

function need(): Ring {
  if (!ring) throw new CryptoError('Tresor gesperrt')
  return ring
}

// ---------- Konto ----------
/** Kontoschlüssel auf dem Server? (null = nein) */
export async function account(): Promise<AccountOut | null> {
  try {
    return await ce.account()
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) return null
    throw e
  }
}

/** Vorbereitete Einrichtung: noch nichts hochgeladen, bis `commitSetup` (nach bestätigtem Notfallblatt). */
export interface PendingSetup {
  code: string
  groups: string[]
  commit: () => Promise<void>
  discard: () => void
}

export async function prepareSetup(sub: string): Promise<PendingSetup> {
  const keys = AccountKeys.generate()
  const rk = randomBytes(KEY_LEN)
  const code = await recoveryEncode(rk)
  const blob = await wrapAccount(keys.bundle, rk, 'recovery', sub)
  rk.fill(0)
  let done = false
  return {
    code,
    groups: code.split('-'),
    async commit() {
      if (done) return
      const [x, ed] = await Promise.all([keys.x25519Pk(), keys.ed25519Pk()])
      await ce.putAccount(b64(x), b64(ed))
      await ce.putUnlock('recovery', '', b64(blob))
      done = true
      wipe()
      ring = { sub, account: keys, x25519Pk: x, ed25519Pk: ed, tenants: new Map() }
    },
    discard() {
      if (!done) {
        keys.x25519Sk.fill(0)
        keys.ed25519Seed.fill(0)
      }
    },
  }
}

async function adopt(sub: string, akb: Uint8Array): Promise<void> {
  const keys = AccountKeys.fromBundle(akb)
  akb.fill(0)
  const [server, x, ed] = await Promise.all([ce.account(), keys.x25519Pk(), keys.ed25519Pk()])
  // der Server darf keine fremden Schlüssel unterschieben: öffentliche Schlüssel müssen zum AKB passen
  if (!equalBytes(unb64(server.x25519_pk), x) || !equalBytes(unb64(server.ed25519_pk), ed)) {
    throw new CryptoError('Kontoschlüssel passen nicht zum Server')
  }
  wipe()
  ring = { sub, account: keys, x25519Pk: x, ed25519Pk: ed, tenants: new Map() }
}

export async function unlockWithRecovery(sub: string, code: string): Promise<void> {
  const rk = await recoveryDecode(code)
  const blob = (await ce.unlocks()).find((u) => u.method === 'recovery')
  if (!blob) throw new CryptoError('Kein Wiederherstellungscode hinterlegt')
  let akb: Uint8Array
  try {
    akb = await unwrapAccount(unb64(blob.blob), rk, 'recovery', sub)
  } catch {
    throw new CryptoError('Code falsch')
  } finally {
    rk.fill(0)
  }
  await adopt(sub, akb)
}

// ---------- Passkey (WebAuthn PRF) ----------
type PrfResults = { enabled?: boolean; results?: { first?: ArrayBuffer | ArrayBufferView } }

function prfOf(cred: PublicKeyCredential): Uint8Array | null {
  const ext = cred.getClientExtensionResults() as { prf?: PrfResults }
  const first = ext.prf?.results?.first
  if (!first) return null
  return first instanceof ArrayBuffer ? new Uint8Array(first) : new Uint8Array(first.buffer, first.byteOffset, first.byteLength)
}

export function passkeySupported(): boolean {
  return typeof window !== 'undefined' && typeof window.PublicKeyCredential === 'function' && Boolean(navigator.credentials)
}

/** Neuen Passkey mit PRF anlegen und als Entsperrweg hinterlegen. Ohne PRF-Unterstützung → CryptoError. */
export async function addPasskey(userName: string): Promise<void> {
  const r = need()
  if (!passkeySupported()) throw new CryptoError('Dieser Browser kann keine Passkeys')
  const userId = randomBytes(16)
  const created = (await navigator.credentials.create({
    publicKey: {
      rp: { id: location.hostname, name: 'odovio' },
      user: { id: userId, name: userName || r.sub, displayName: userName || r.sub },
      challenge: randomBytes(32),
      pubKeyCredParams: [
        { type: 'public-key', alg: -7 },
        { type: 'public-key', alg: -8 },
        { type: 'public-key', alg: -257 },
      ],
      authenticatorSelection: { residentKey: 'preferred', userVerification: 'required' },
      timeout: 120_000,
      extensions: { prf: { eval: { first: PRF_SALT } } } as AuthenticationExtensionsClientInputs,
    },
  })) as PublicKeyCredential | null
  if (!created) throw new CryptoError('Passkey nicht angelegt')
  const ext = created.getClientExtensionResults() as { prf?: PrfResults }
  if (ext.prf?.enabled === false) throw new CryptoError('Dieser Passkey unterstützt kein PRF – bitte einen anderen verwenden')
  const credId = b64(new Uint8Array(created.rawId))
  // manche Authenticatoren liefern das PRF-Ergebnis erst bei get()
  let secret = prfOf(created)
  if (!secret) secret = await passkeySecret([credId]).then((x) => x?.secret ?? null)
  if (!secret) throw new CryptoError('Dieser Passkey unterstützt kein PRF – bitte einen anderen verwenden')
  const blob = await wrapAccount(r.account.bundle, secret, 'passkey', r.sub, credId)
  secret.fill(0)
  await ce.putUnlock('passkey', credId, b64(blob))
}

async function passkeySecret(credIds: string[]): Promise<{ credId: string; secret: Uint8Array } | null> {
  const got = (await navigator.credentials.get({
    publicKey: {
      challenge: randomBytes(32),
      rpId: location.hostname,
      allowCredentials: credIds.map((id) => ({ type: 'public-key' as const, id: unb64(id) })),
      userVerification: 'required',
      timeout: 120_000,
      extensions: { prf: { eval: { first: PRF_SALT } } } as AuthenticationExtensionsClientInputs,
    },
  })) as PublicKeyCredential | null
  if (!got) return null
  const secret = prfOf(got)
  return secret ? { credId: b64(new Uint8Array(got.rawId)), secret } : null
}

export async function passkeyUnlocks(): Promise<string[]> {
  return (await ce.unlocks()).filter((u) => u.method === 'passkey').map((u) => u.cred_id)
}

export async function unlockWithPasskey(sub: string): Promise<void> {
  if (!passkeySupported()) throw new CryptoError('Dieser Browser kann keine Passkeys')
  const unlocks = (await ce.unlocks()).filter((u) => u.method === 'passkey')
  if (!unlocks.length) throw new CryptoError('Kein Passkey hinterlegt')
  const got = await passkeySecret(unlocks.map((u) => u.cred_id))
  if (!got) throw new CryptoError('Passkey liefert kein PRF-Geheimnis')
  const u = unlocks.find((x) => x.cred_id === got.credId)
  if (!u) throw new CryptoError('Passkey nicht hinterlegt')
  let akb: Uint8Array
  try {
    akb = await unwrapAccount(unb64(u.blob), got.secret, 'passkey', sub, u.cred_id)
  } catch {
    throw new CryptoError('Passkey passt nicht')
  } finally {
    got.secret.fill(0)
  }
  await adopt(sub, akb)
}

// ---------- Fahrzeugbücher ----------
function peer(sub: string): Promise<AccountOut> {
  let p = peerKeys.get(sub)
  if (!p) {
    p = ce.userKeys(sub)
    peerKeys.set(sub, p)
    p.catch(() => peerKeys.delete(sub))
  }
  return p
}

/** Stand und zugeteilte Schlüssel eines Fahrzeugbuchs laden (Signaturen geprüft). */
export async function loadTenant(tenant: string, status?: TenantStatus): Promise<TenantKeys> {
  const r = need()
  const st = status ?? (await ce.status(tenant))
  const prev = r.tenants.get(tenant)
  const keys = new Map<string, Uint8Array>()
  if (st.mode !== 'plain') {
    for (const g of await ce.grants(tenant)) {
      if (g.recipient_sub !== r.sub) continue
      try {
        const granterPk = g.granter_sub === r.sub ? r.ed25519Pk : unb64((await peer(g.granter_sub)).ed25519_pk)
        const hpke = unb64(g.hpke)
        await verify(granterPk, grantSigInput(tenant, g.kid, r.sub, r.x25519Pk, g.granter_sub, hpke), unb64(g.sig))
        keys.set(g.kid, await grantOpen(r.account.x25519Sk, tenant, g.kid, r.sub, hpke))
      } catch {
        // ungültige Zuteilung: ignorieren (nicht verwenden), ohne Inhalt zu melden
      }
    }
  }
  const provisional = prev?.provisional ?? new Map<string, Uint8Array>()
  for (const kid of keys.keys()) provisional.delete(kid)
  const t: TenantKeys = { status: st, keys, provisional, header: null, loaded: true }
  r.tenants.set(tenant, t)
  return t
}

function tk(tenant: string): TenantKeys | undefined {
  return ring?.tenants.get(tenant)
}

/** Alle lesbaren Schlüssel (zugeteilt + aus Einladung). */
export function levelKeys(tenant: string): Map<string, Uint8Array> {
  const t = tk(tenant)
  return new Map([...(t?.provisional ?? []), ...(t?.keys ?? [])])
}

/** Schlüssel der aktuellen Generation einer Stufe (nur zugeteilte – der Server nimmt nur solche an). */
export function levelKey(tenant: string, level: string): { kid: string; key: Uint8Array } | null {
  const t = tk(tenant)
  const gen = t?.status.gens[level]
  if (!t || !gen) return null
  const kid = `${tenant}/${level}/${gen}`
  const key = t.keys.get(kid)
  return key ? { kid, key } : null
}

export function holds(tenant: string, level: string): boolean {
  return levelKey(tenant, level) !== null
}

export function tenantInfo(tenant: string): { status: TenantStatus; granted: number; provisional: number; loaded: boolean } | null {
  const t = tk(tenant)
  return t ? { status: t.status, granted: t.keys.size, provisional: t.provisional.size, loaded: t.loaded } : null
}

export function identity(): { sub: string; seed: Uint8Array } {
  const r = need()
  return { sub: r.sub, seed: r.account.ed25519Seed }
}

// ---------- Odovio-Keys ----------
let serverKey: { kid: string; pk: Uint8Array; until: number } | null = null
const HEADER_TTL_S = 240
const HEADER_REUSE_MS = 180_000

async function currentServerKey(): Promise<{ kid: string; pk: Uint8Array }> {
  if (!serverKey || serverKey.until < Date.now()) {
    const k = await ce.serverKey()
    const notAfter = Date.parse(k.not_after)
    serverKey = { kid: k.kid, pk: unb64(k.pk), until: Math.min(Number.isNaN(notAfter) ? Infinity : notAfter - 60_000, Date.now() + 3_600_000) }
  }
  return serverKey
}

/** Header für Anfragen an dieses Fahrzeugbuch (null = keine zugeteilten Schlüssel / gesperrt). */
export async function requestHeader(tenant: string): Promise<string | null> {
  const t = tk(tenant)
  if (!ring || !t || !t.keys.size) return null
  const now = Date.now()
  if (t.header && t.header.until > now) return t.header.value
  const k = await currentServerKey()
  const exp = Math.floor(now / 1000) + HEADER_TTL_S
  const value = await requestKeysSeal(k.pk, k.kid, tenant, ring.sub, exp, [...t.keys.entries()])
  t.header = { value, until: now + HEADER_REUSE_MS }
  return value
}

/** Header verwerfen (400 vom Server: abgelaufen oder Server-Schlüssel gewechselt). */
export function dropHeader(tenant: string): void {
  const t = tk(tenant)
  if (t) t.header = null
  serverKey = null
}

// ---------- Zuteilen (Verwalter) ----------
async function grantItem(tenant: string, kid: string, recipient: string, recipientPk: Uint8Array, lk: Uint8Array): Promise<GrantIn> {
  const r = need()
  const hpke = await grantSeal(recipientPk, tenant, kid, recipient, lk)
  const sig = await sign(r.account.ed25519Seed, grantSigInput(tenant, kid, recipient, recipientPk, r.sub, hpke))
  return { kid, recipient_sub: recipient, hpke: b64(hpke), sig: b64(sig) }
}

/** Neue Stufen (Generation 1) erzeugen und sich selbst zuteilen (Bootstrap). */
export async function bootstrapLevels(tenant: string, levels: string[]): Promise<number> {
  const r = need()
  const items: GrantIn[] = []
  for (const level of levels) {
    const kid = `${tenant}/${level}/1`
    items.push(await grantItem(tenant, kid, r.sub, r.x25519Pk, randomBytes(KEY_LEN)))
  }
  for (let i = 0; i < items.length; i += 100) await ce.postGrants(tenant, items.slice(i, i + 100))
  await loadTenant(tenant)
  return items.length
}

export interface GrantReport {
  granted: { name: string; count: number }[]
  waiting: string[]
  created: number
}

/** Offene Zuteilungen erledigen: neue shr-Stufen anlegen, dann allen Berechtigten mit Kontoschlüsseln zuteilen. */
export async function grantPending(tenant: string): Promise<GrantReport> {
  const r = need()
  let pending = await ce.pendingGrants(tenant)
  let created = 0
  if (pending.new_levels.length) {
    created = await bootstrapLevels(tenant, pending.new_levels)
    pending = await ce.pendingGrants(tenant)
  }
  const t = tk(tenant) ?? (await loadTenant(tenant))
  const items: GrantIn[] = []
  const granted: GrantReport['granted'] = []
  for (const p of pending.recipients) {
    let count = 0
    for (const kid of p.kids) {
      const lk = t.keys.get(kid)
      if (!lk || p.sub === r.sub) continue
      items.push(await grantItem(tenant, kid, p.sub, unb64(p.x25519_pk), lk))
      count++
    }
    if (count) granted.push({ name: p.name || p.sub, count })
  }
  for (let i = 0; i < items.length; i += 100) await ce.postGrants(tenant, items.slice(i, i + 100))
  return { granted, waiting: pending.without_keys.map((p) => p.name || p.sub), created }
}

// ---------- Einladungen (Kap. 4.2) ----------
/** Schlüsselpaket einer Fahrzeug-Einladung (veh.{v} aktuelle Generation); Geheimnis nur für den Link (#k=). */
export async function sealInvite(tenant: string, vehicleId: string, inviteId: string): Promise<{ secret: string; blob: string } | null> {
  const k = levelKey(tenant, `veh.${vehicleId}`)
  if (!k) return null
  const secret = randomBytes(KEY_LEN)
  const blob = await inviteSeal(secret, tenant, inviteId, [[k.kid, k.key]])
  const out = { secret: b64(secret), blob: b64(blob) }
  secret.fill(0)
  return out
}

/** Schlüsselpaket mit dem Geheimnis aus dem Link öffnen; Schlüssel nur lokal zum Lesen, bis ein Verwalter zuteilt. */
export async function openInvite(tenant: string, inviteId: string, secret: string, blob: string): Promise<number> {
  const pairs = await inviteOpen(unb64(secret), tenant, inviteId, unb64(blob))
  const r = need()
  let t = r.tenants.get(tenant)
  if (!t) {
    t = { status: { mode: 'encrypted', gens: {} }, keys: new Map(), provisional: new Map(), header: null, loaded: false }
    r.tenants.set(tenant, t)
  }
  for (const [kid, key] of pairs) if (kid.startsWith(`${tenant}/`)) t.provisional.set(kid, key)
  return pairs.length
}
