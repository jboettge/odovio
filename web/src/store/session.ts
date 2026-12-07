// Angemeldeter Benutzer (/api/me) und gewähltes Fahrzeugbuch. Ein Fahrzeugbuch ist entweder eine Mitgliedschaft
// (voller Zugriff je Rolle) oder – ohne Mitgliedschaft – der Fahrzeug-Scope geteilter Fahrzeuge (nur diese Fahrzeuge,
// Rolle je Freigabe, keine Mandantenbereiche; docs/FAHRZEUG-TEILEN.md).
import { computed, reactive } from 'vue'
import { endpoints } from '../api/endpoints'
import type { Me, Role, SharedVehicle, TenantInfo } from '../api/types'
import { isRole } from '../lib/roles'
import { userMessage } from '../lib/security'

const TENANT_KEY = 'fzb.tenant'

function readPref(): string | null {
  try {
    return window.sessionStorage.getItem(TENANT_KEY)
  } catch {
    return null
  }
}

function writePref(slug: string | null): void {
  try {
    if (slug) {
      window.sessionStorage.setItem(TENANT_KEY, slug)
    } else {
      window.sessionStorage.removeItem(TENANT_KEY)
    }
  } catch {
    /* Speicher gesperrt: ohne Vorauswahl weiter */
  }
}

export const session = reactive({
  me: null as Me | null,
  tenant: null as string | null,
  loading: false,
  error: null as string | null,
})

export const tenants = computed<TenantInfo[]>(() =>
  (session.me?.tenants ?? []).filter((t) => isRole(t.role)),
)

export const currentTenant = computed<TenantInfo | null>(() => tenants.value.find((t) => t.slug === session.tenant) ?? null)

/** Geteilte Fahrzeuge fremder Fahrzeugbücher (wo ich Mitglied bin, gilt die Mitgliedschaft). */
export const sharedVehicles = computed<SharedVehicle[]>(() =>
  (session.me?.shared_vehicles ?? [])
    .filter((s) => (s.role === 'write' || s.role === 'read') && !tenants.value.some((t) => t.slug === s.tenant))
    // verschlüsseltes Fahrzeugbuch: Name nur mit Schlüssel lesbar (der Server kennt ihn nicht)
    .map((s) => (s.vehicle_name ? s : { ...s, vehicle_name: 'Geteiltes Fahrzeug' })),
)

/** Fahrzeug-Scope: geteilte Fahrzeuge des gewählten Fahrzeugbuchs (null = Mitgliedschaft oder keine Wahl). */
export const scopeVehicles = computed<SharedVehicle[] | null>(() => {
  if (currentTenant.value || !session.tenant) return null
  const list = sharedVehicles.value.filter((s) => s.tenant === session.tenant)
  return list.length ? list : null
})
export const scoped = computed(() => scopeVehicles.value !== null)

/** Anzeigename des gewählten Fahrzeugbuchs (statt Kürzel/Slug). */
export const tenantName = computed(() => currentTenant.value?.name || scopeVehicles.value?.[0]?.tenant_name || session.tenant || '')
/** Rolle im Fahrzeugbuch; im Fahrzeug-Scope die höchste Freigabe-Rolle (je Fahrzeug: vehicleRole). */
export const role = computed<Role | null>(() => currentTenant.value?.role ?? (scopeVehicles.value?.some((s) => s.role === 'write') ? 'write' : scopeVehicles.value ? 'read' : null))

/** Rolle für ein Fahrzeug: Mitgliedsrolle bzw. Rolle der Freigabe dieses Fahrzeugs. */
export function vehicleRole(vid: string): Role | null {
  const scope = scopeVehicles.value
  return scope ? (scope.find((s) => s.vehicle_id === vid)?.role ?? null) : role.value
}

/** Wählbare Fahrzeugbücher: Mitgliedschaften und Fahrzeugbücher mit geteilten Fahrzeugen. */
const choices = () => [...new Set([...tenants.value.map((t) => t.slug), ...sharedVehicles.value.map((s) => s.tenant)])]

export const displayName = computed(() => session.me?.display_name || session.me?.name || 'Unbekannt')

let pending: Promise<Me> | null = null

export async function loadMe(force = false): Promise<Me> {
  if (session.me && !force) return session.me
  pending ??= (async () => {
    session.loading = true
    session.error = null
    try {
      // eigenes Signal: /api/me gehört nicht zur aktuellen Seite und wird beim Routenwechsel nicht abgebrochen
      const me = await endpoints.me(new AbortController().signal)
      session.me = me
      pickDefaultTenant()
      return me
    } catch (e) {
      session.error = userMessage(e)
      throw e
    } finally {
      session.loading = false
      pending = null
    }
  })()
  return pending
}

/** Vorauswahl: gespeichertes Fahrzeugbuch, sonst das einzige. */
export function pickDefaultTenant(): void {
  const list = choices()
  if (session.tenant && list.includes(session.tenant)) return
  const pref = readPref()
  if (pref && list.includes(pref)) session.tenant = pref
  else if (list.length === 1) session.tenant = list[0]!
  else session.tenant = null
}

export function selectTenant(slug: string | null): boolean {
  if (slug !== null && !choices().includes(slug)) return false
  session.tenant = slug
  writePref(slug)
  return true
}

/**
 * Eigene Freigabe aufgeben bzw. nach Entzug/Annahme: Konto neu laden. Liefert das Ziel (nächstes geteiltes Fahrzeug
 * desselben Fahrzeugbuchs, sonst Start).
 */
export async function leaveShare(tenant: string, vid: string): Promise<string> {
  await endpoints.leaveShare(tenant, vid)
  await loadMe(true)
  // loadMe wählt neu, falls das Fahrzeugbuch nicht mehr wählbar ist (einziges übriges oder keines)
  const next = session.tenant === tenant ? scopeVehicles.value?.[0] : null
  if (next) return `/fahrzeuge/${next.vehicle_id}`
  return session.tenant ? '/uebersicht' : '/'
}
