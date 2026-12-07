/**
 * Tresor: Zustand der Schlüssel-Sitzung dieses Tabs (statisch, klein). Die Schlüssel selbst und alle Krypto-Logik
 * liegen im dynamisch geladenen ./engine (./session) – nur im Speicher, nie in Storage/Logs/Analyse. Abmelden und
 * Abmeldung nach Inaktivität rufen `lockTresor()` (Schlüssel werden überschrieben).
 *
 * Hier außerdem: Modus je Fahrzeugbuch (/status), Entsperr-Dialog auf Anforderung (`requireUnlock`) und die Haken
 * des API-Clients (`Odovio-Keys` anhängen; 428 → entsperren und einmal wiederholen; 400 Header ungültig → neu).
 */
import { reactive } from 'vue'
import { ApiError } from '../api/client'
import { cryptoEndpoints, type TenantStatus } from '../api/crypto'

export type Engine = typeof import('./engine')
let enginePromise: Promise<Engine> | undefined

/** Krypto-Teil nachladen (eigener Chunk; Startpfad bleibt klein). */
export function engine(): Promise<Engine> {
  enginePromise ??= import('./engine').catch((e: unknown) => {
    enginePromise = undefined
    throw e
  })
  return enginePromise
}

export type TresorState = 'unknown' | 'none' | 'locked' | 'unlocked'

export const tresor = reactive({
  /** none = noch keine Kontoschlüssel; locked = vorhanden, nicht entsperrt */
  state: 'unknown' as TresorState,
  sub: null as string | null,
  name: '' as string,
  /** offener Dialog */
  dialog: null as null | 'unlock' | 'setup',
  /** Anlass (Text im Dialog) */
  reason: '',
  /** Stand je Fahrzeugbuch (Modus, Generationen) */
  modes: {} as Record<string, TenantStatus>,
  /** Fahrzeugbuch verschlüsselt, aber (noch) keine zugeteilten Schlüssel: wartet auf Freigabe durch Verwalter */
  waiting: {} as Record<string, boolean>,
  /** sichtbarer Hinweis (z. B. automatisch zugeteilte Schlüssel) */
  notice: null as string | null,
})

export class TresorLocked extends Error {
  constructor() {
    super('Tresor gesperrt – Fahrzeugbuch ist verschlüsselt, bitte entsperren')
    this.name = 'TresorLocked'
  }
}

/** Angemeldete Person setzen (nach /api/me); anderer Benutzer → Tresor leeren. */
export function setIdentity(sub: string | null, name = ''): void {
  if (tresor.sub !== sub) void lockTresor('unknown')
  tresor.sub = sub
  tresor.name = name
}

/** Gibt es Kontoschlüssel? (setzt state none/locked, wenn nicht entsperrt) */
export async function refreshAccount(): Promise<TresorState> {
  if (tresor.state === 'unlocked') return 'unlocked'
  const e = await engine()
  tresor.state = (await e.account()) ? 'locked' : 'none'
  return tresor.state
}

let waiters: { resolve: () => void; reject: (e: unknown) => void }[] = []
const unlockHooks: (() => void)[] = []

/** Rückruf nach jedem Entsperren (z. B. Datenbestand neu laden). */
export function onUnlocked(fn: () => void): void {
  unlockHooks.push(fn)
}

/** Entsperrten Tresor sicherstellen: Dialog öffnen (Einrichten, falls noch keine Kontoschlüssel) und warten. */
export async function requireUnlock(reason = 'Dieses Fahrzeugbuch ist verschlüsselt.'): Promise<void> {
  if (tresor.state === 'unlocked') return
  if (tresor.state === 'unknown') await refreshAccount()
  return new Promise<void>((resolve, reject) => {
    waiters.push({ resolve, reject })
    tresor.reason = reason
    tresor.dialog = tresor.state === 'none' ? 'setup' : 'unlock'
  })
}

/** Vom Dialog nach erfolgreichem Entsperren/Einrichten. */
export function unlockedNow(): void {
  tresor.state = 'unlocked'
  tresor.dialog = null
  const w = waiters
  waiters = []
  for (const x of w) x.resolve()
  for (const fn of unlockHooks) fn()
}

/** Dialog abgebrochen. */
export function cancelUnlock(): void {
  tresor.dialog = null
  const w = waiters
  waiters = []
  for (const x of w) x.reject(new TresorLocked())
}

/** Schlüssel aus dem Speicher entfernen (Abmelden, Inaktivität, «Sperren»). */
export async function lockTresor(next: TresorState = 'locked'): Promise<void> {
  if (enginePromise) (await enginePromise.catch(() => null))?.wipe()
  tresor.state = tresor.state === 'none' ? 'none' : next
  tresor.waiting = {}
  tresor.notice = null
  autoGranted.clear()
  if (tresor.dialog) cancelUnlock()
}

// ---------- Verwalter: ausstehende Zuteilungen automatisch ----------
const autoGranted = new Set<string>()

const names = (xs: string[]) => (xs.length > 3 ? `${xs.slice(0, 3).join(', ')} und ${xs.length - 3} weitere` : xs.join(', '))

/**
 * Verwalter nach dem Entsperren (einmal je Fahrzeugbuch): Schlüssel an Mitglieder und Freigabe-Empfänger zuteilen,
 * die sie noch nicht haben (neue Mitglieder, angenommene Einladungen). Sichtbarer Hinweis, nie stillschweigend.
 */
export async function autoGrant(tenant: string): Promise<void> {
  if (autoGranted.has(tenant) || tresor.state !== 'unlocked' || !isEncrypted(tenant)) return
  autoGranted.add(tenant)
  try {
    const r = await (await engine()).grantPending(tenant)
    if (r.granted.length) tresor.notice = `Schlüssel zugeteilt an ${names(r.granted.map((g) => g.name))}.`
  } catch {
    autoGranted.delete(tenant)
  }
}

// ---------- Modus je Fahrzeugbuch ----------
const statusLoads = new Map<string, Promise<TenantStatus>>()

/** Modus/Generationen (zwischengespeichert; force = neu laden). Fehler → als Klartext behandeln? Nein: werfen. */
export function tenantStatus(tenant: string, force = false): Promise<TenantStatus> {
  let p = force ? undefined : statusLoads.get(tenant)
  if (!p) {
    p = cryptoEndpoints.status(tenant).then(
      (st) => {
        tresor.modes[tenant] = st
        return st
      },
      (e: unknown) => {
        statusLoads.delete(tenant)
        // ältere Server ohne /status: Klartext
        if (e instanceof ApiError && e.status === 404) {
          const st: TenantStatus = { mode: 'plain', gens: {} }
          tresor.modes[tenant] = st
          return st
        }
        throw e
      },
    )
    statusLoads.set(tenant, p)
  }
  return p
}

export function isEncrypted(tenant: string | null | undefined): boolean {
  return Boolean(tenant) && tresor.modes[tenant!]?.mode === 'encrypted'
}

/**
 * Schlüssel des Fahrzeugbuchs bereitstellen (entsperrt + Zuteilungen geladen). Rückgabe false = keine zugeteilten
 * Schlüssel (wartet auf Freigabe durch Verwalter).
 */
export async function ensureTenantKeys(tenant: string, reason?: string): Promise<boolean> {
  await requireUnlock(reason)
  const e = await engine()
  let info = e.tenantInfo(tenant)
  if (!info || !info.loaded || info.status.mode !== tresor.modes[tenant]?.mode) {
    await e.loadTenant(tenant, await tenantStatus(tenant))
    info = e.tenantInfo(tenant)
  }
  const ok = Boolean(info && (info.granted > 0 || info.provisional > 0))
  // Schlüssel aus der Einladung (vorläufig, nur im Speicher) genügen bis zur Zuteilung durch einen Verwalter
  tresor.waiting[tenant] = !ok
  return ok
}

// ---------- Haken des API-Clients ----------
const TENANT_PATH = /^\/api\/(?:t|v2\/e2e\/tenants)\/([^/?]+)\/([^?]*)/

function tenantOf(url: string): { tenant: string; rest: string } | null {
  const path = url.startsWith('http') ? new URL(url).pathname : url
  const m = TENANT_PATH.exec(path)
  return m ? { tenant: decodeURIComponent(m[1]!), rest: m[2]! } : null
}

/** `Odovio-Keys` an Anfragen eines verschlüsselten Fahrzeugbuchs (ausser /changes und /sync, die keine brauchen). */
export async function decorate(url: string): Promise<Record<string, string> | null> {
  const t = tenantOf(url)
  if (!t || tresor.state !== 'unlocked' || !isEncrypted(t.tenant)) return null
  if (t.rest === 'changes' || t.rest === 'sync' || t.rest.startsWith('migration')) return null
  const header = await (await engine()).requestHeader(t.tenant)
  return header ? { 'Odovio-Keys': header } : null
}

const KEYS_INVALID = 'Schlüssel-Header ungültig'

/** 428 → entsperren und einmal wiederholen; 400 (Header abgelaufen/Server-Schlüssel gewechselt) → neu einpacken. */
export async function recover(err: ApiError, url: string): Promise<boolean> {
  const t = tenantOf(url)
  if (!t) return false
  if (err.status === 428) {
    try {
      if (!tresor.modes[t.tenant]) await tenantStatus(t.tenant)
      if (tresor.state !== 'unlocked') {
        await ensureTenantKeys(t.tenant, 'Für diese Auswertung braucht der Server die Schlüssel des Fahrzeugbuchs.')
        return true
      }
      // entsperrt, aber Schlüssel fehlen: Zuteilungen neu laden (vielleicht inzwischen zugeteilt)
      const e = await engine()
      const before = e.tenantInfo(t.tenant)?.granted ?? 0
      await e.loadTenant(t.tenant, await tenantStatus(t.tenant, true))
      return (e.tenantInfo(t.tenant)?.granted ?? 0) > before
    } catch {
      return false
    }
  }
  if (err.status === 400 && typeof err.message === 'string' && err.message.includes(KEYS_INVALID)) {
    if (tresor.state === 'unlocked') (await engine()).dropHeader(t.tenant)
    return true
  }
  return false
}

// ---------- Einladung (Geheimnis aus dem Link, nur im Speicher) ----------
let pendingInvite: { tenant: string; inviteId: string; secret: string; blob: string } | null = null

/** Schlüsselpaket einer angenommenen Einladung merken und öffnen, sobald der Tresor entsperrt ist. */
export async function applyInviteKeys(tenant: string, inviteId: string, secret: string, blob: string): Promise<number> {
  pendingInvite = { tenant, inviteId, secret, blob }
  if (tresor.state !== 'unlocked') return 0
  return flushInvite()
}

async function flushInvite(): Promise<number> {
  const inv = pendingInvite
  if (!inv || tresor.state !== 'unlocked') return 0
  pendingInvite = null
  return (await engine()).openInvite(inv.tenant, inv.inviteId, inv.secret, inv.blob)
}
onUnlocked(() => void flushInvite().catch(() => undefined))
