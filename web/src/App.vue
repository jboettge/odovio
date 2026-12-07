<script setup lang="ts">
import { computed, defineAsyncComponent, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import SourceLink from './components/SourceLink.vue'
import { useRoute, useRouter } from 'vue-router'
import Icon from './components/Icon.vue'
import BrandMark from './components/BrandMark.vue'
import RoleBadge from './components/RoleBadge.vue'
import Toasts from './components/Toasts.vue'
import AlertBox from './components/AlertBox.vue'
import { isEncrypted, lockTresor, requireUnlock, setIdentity, tresor } from './crypto/tresor'
import { authState, logout } from './auth/oidc'
import { watchIdle, type IdleWatch } from './auth/idle'
import { currentTenant, displayName, role, scoped, scopeVehicles, selectTenant, session, sharedVehicles, tenants } from './store/session'
import { dataState, load, refreshIfStale, reset, vehiclesByName } from './store/data'
import { visibleNav, type NavItem } from './lib/roles'
import { ROLE_LABELS } from './lib/roles'

const route = useRoute()
const router = useRouter()

const bare = computed(() => route.name === 'start' || route.name === 'callback' || route.name === 'invite' || !authState.user || !session.me)

const mainNav: NavItem[] = [
  { to: '/uebersicht', label: 'Übersicht', icon: 'grid', minRole: 'read' },
  { to: '/aktivitaet', label: 'Aktivität', icon: 'activity', minRole: 'read' },
  { to: '/integritaet', label: 'Integrität', icon: 'shield', minRole: 'read' },
  { to: '/stammdaten', label: 'Stammdaten', icon: 'database', minRole: 'read' },
]
const adminNav: NavItem[] = [
  { to: '/verwaltung/mitglieder', label: 'Mitglieder', icon: 'users', minRole: 'admin' },
  { to: '/verwaltung/verschluesselung', label: 'Verschlüsselung', icon: 'lock', minRole: 'admin' },
]

// Fahrzeug-Scope (nur geteilte Fahrzeuge): Mandantenbereiche ausgeblendet
const nav = computed(() => visibleNav(scoped.value ? mainNav.slice(0, 1) : mainNav, role.value))
const admin = computed(() => (scoped.value ? [] : visibleNav(adminNav, role.value)))
const vehicles = computed(() => vehiclesByName())

watch(
  () => session.tenant,
  (t) => {
    if (t) load(t).catch(() => undefined)
    else reset(null)
  },
  { immediate: true },
)

/** Abmelden: laufende Ladevorgänge abbrechen, Fachdaten und Schlüssel aus dem Speicher entfernen, dann Logout. */
function signOut(reason?: 'idle') {
  reset(null)
  void lockTresor('unknown')
  void logout(reason)
}

// Tresor gehört zur angemeldeten Person (anderer Benutzer → Schlüssel löschen)
watch(
  () => session.me?.sub ?? null,
  (sub) => setIdentity(sub, session.me?.display_name || session.me?.name || ''),
  { immediate: true },
)
// Dialog (samt QR-Bibliothek) erst laden, wenn er das erste Mal gebraucht wird – Startpfad bleibt klein
const TresorDialog = defineAsyncComponent(() => import('./components/TresorDialog.vue'))
const TresorBanners = defineAsyncComponent(() => import('./components/TresorBanners.vue'))
const tresorUsed = ref(false)
watch(() => tresor.dialog, (d) => (tresorUsed.value ||= d !== null))
const encrypted = computed(() => isEncrypted(session.tenant))
function unlockNow() {
  requireUnlock().catch(() => undefined)
}

// Abmeldung nach Inaktivität
let idle: IdleWatch | null = null
watch(
  () => authState.user !== null,
  (loggedIn) => {
    idle?.stop()
    idle = loggedIn ? watchIdle(() => signOut('idle')) : null
    if (!loggedIn) {
      reset(null)
      void lockTresor('unknown')
    }
  },
  { immediate: true },
)
onBeforeUnmount(() => idle?.stop())

/*
 * Fahrzeugbuch-Wechsler: Auswahl mit Maus/Touch (oder im aufgeklappten Menü mit Enter) wechselt direkt.
 * Pfeiltasten im zugeklappten Select (Chromium/Firefox unter Windows/Linux lösen dabei «change» aus) wählen nur vor;
 * gewechselt wird erst mit Enter oder «Wechseln», Escape verwirft die Vorauswahl.
 */
/** geteiltes Fahrzeug im Scope: das angezeigte, sonst das erste */
const scopeShare = computed(() => {
  const s = scopeVehicles.value
  return s ? (s.find((x) => x.vehicle_id === route.params.vid) ?? s[0]!) : null
})
/** Wert im Wechsler: Mitgliedschaft = Slug, geteiltes Fahrzeug = «geteilt:<Slug>:<Fahrzeug-ID>» */
const shareKey = (s: { tenant: string; vehicle_id: string }) => `geteilt:${s.tenant}:${s.vehicle_id}`
const currentKey = computed(() => (scopeShare.value ? shareKey(scopeShare.value) : (session.tenant ?? '')))
const tenantDraft = ref(currentKey.value)
watch(currentKey, (k) => (tenantDraft.value = k))
const tenantPending = computed(() => tenantDraft.value !== '' && tenantDraft.value !== currentKey.value)
let keyChange = false
const STEP_KEYS = new Set(['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End', 'PageUp', 'PageDown'])

function switchTenant() {
  const key = tenantDraft.value
  if (!key || key === currentKey.value) return
  const shared = sharedVehicles.value.find((s) => shareKey(s) === key)
  if (shared) {
    if (selectTenant(shared.tenant)) void router.push(`/fahrzeuge/${shared.vehicle_id}`)
  } else if (selectTenant(key)) void router.push('/uebersicht')
}
function onTenantKeydown(e: KeyboardEvent) {
  if (e.key === 'Enter') {
    e.preventDefault()
    switchTenant()
  } else if (e.key === 'Escape' && tenantPending.value) {
    e.preventDefault()
    tenantDraft.value = session.tenant ?? ''
  } else {
    // Buchstaben springen ebenfalls zu Einträgen; Alt+Pfeil öffnet nur das Menü
    keyChange = !e.altKey && !e.metaKey && (STEP_KEYS.has(e.key) || (e.key.length === 1 && e.key !== ' '))
  }
}
function onTenantChange(e: Event) {
  tenantDraft.value = (e.target as HTMLSelectElement).value
  const fromKeys = keyChange
  keyChange = false
  if (!fromKeys) switchTenant()
}

function retry() {
  if (session.tenant) load(session.tenant, { force: true }).catch(() => undefined)
}

// Zurück im Tab/Fenster: Änderungen (z. B. aus der App) nachladen – gedrosselt, siehe refreshIfStale
function onReturn() {
  if (document.visibilityState === 'visible' && authState.user) refreshIfStale()?.catch(() => undefined)
}
onMounted(() => {
  document.addEventListener('visibilitychange', onReturn)
  window.addEventListener('focus', onReturn)
})
onBeforeUnmount(() => {
  document.removeEventListener('visibilitychange', onReturn)
  window.removeEventListener('focus', onReturn)
})

/*
 * Schmale Bildschirme: Navigation als Ausklappmenü («Menü»), damit der Inhalt sofort sichtbar ist. Nach der Wahl
 * eines Eintrags (Routenwechsel) und mit Escape klappt es wieder zu; Escape gibt den Fokus an den Menü-Knopf zurück.
 */
const navOpen = ref(false)
const navToggle = ref<HTMLButtonElement | null>(null)
watch(
  () => route.fullPath,
  () => (navOpen.value = false),
)
function onNavKeydown(e: KeyboardEvent) {
  if (e.key !== 'Escape' || !navOpen.value) return
  navOpen.value = false
  void nextTick(() => navToggle.value?.focus())
}
</script>

<template>
  <a class="skip-link" href="#main">Zum Inhalt springen</a>
  <div v-if="bare" class="shell--bare">
    <RouterView />
  </div>
  <div v-else class="shell">
    <RouterLink to="/uebersicht" class="brand" aria-label="odovio – Übersicht">
      <BrandMark :size="30" />odovio
    </RouterLink>
    <header class="topbar">
      <button
        ref="navToggle"
        type="button"
        class="btn btn-sm nav-toggle"
        :aria-expanded="navOpen ? 'true' : 'false'"
        aria-controls="sidenav"
        @click="navOpen = !navOpen"
      >
        <Icon :name="navOpen ? 'x' : 'menu'" size="sm" />Menü
      </button>
      <div v-if="tenants.length + sharedVehicles.length > 1" class="row tenant-switch">
        <label for="tenant-select" class="muted small">Fahrzeugbuch</label>
        <select id="tenant-select" class="select" :value="tenantDraft" aria-describedby="tenant-hint" @change="onTenantChange" @keydown="onTenantKeydown" @pointerdown="keyChange = false">
          <option v-if="!session.tenant" value="" disabled>Bitte wählen</option>
          <option v-for="t in tenants" :key="t.slug" :value="t.slug">{{ t.name || t.slug }} ({{ ROLE_LABELS[t.role] }})</option>
          <option v-for="s in sharedVehicles" :key="shareKey(s)" :value="shareKey(s)">Geteilt: {{ s.vehicle_name }} ({{ s.tenant_name || s.tenant }})</option>
        </select>
        <span id="tenant-hint" class="sr-only">Mit Enter wechseln</span>
        <button v-if="tenantPending" type="button" class="btn btn-primary btn-sm" @click="switchTenant">Wechseln</button>
      </div>
      <div v-else-if="currentTenant" class="row tenant-switch">
        <span class="muted small">Fahrzeugbuch</span><strong>{{ currentTenant.name || currentTenant.slug }}</strong>
      </div>
      <div v-else-if="scopeShare" class="row tenant-switch">
        <span class="muted small">Fahrzeugbuch</span><strong>Geteilt: {{ scopeShare.vehicle_name }} ({{ scopeShare.tenant_name || scopeShare.tenant }})</strong>
      </div>
      <RoleBadge v-if="role" :role="role" />
      <button v-if="encrypted && tresor.state !== 'unlocked'" type="button" class="btn btn-sm" @click="unlockNow"><Icon name="lock" size="sm" />Entsperren</button>
      <span v-else-if="encrypted" class="badge badge-ok" title="Verschlüsseltes Fahrzeugbuch, Tresor entsperrt"><Icon name="shield" size="sm" />Verschlüsselt</span>
      <span class="topbar-spacer"></span>
      <RouterLink to="/konto" class="topbar-user"><Icon name="user" /><span class="topbar-user-name">{{ displayName }}</span></RouterLink>
      <button type="button" class="btn btn-sm" @click="signOut()"><Icon name="logout" size="sm" />Abmelden</button>
    </header>
    <nav id="sidenav" :class="['sidenav', { 'is-open': navOpen }]" aria-label="Hauptnavigation" @keydown="onNavKeydown">
      <ul>
        <li v-for="n in nav.slice(0, 1)" :key="n.to">
          <RouterLink :to="n.to"><Icon :name="n.icon" />{{ n.label }}</RouterLink>
        </li>
      </ul>
      <template v-if="vehicles.length && session.tenant">
        <div class="sidenav-section" id="nav-vehicles">{{ scoped ? 'Geteilte Fahrzeuge' : 'Fahrzeuge' }}</div>
        <ul aria-labelledby="nav-vehicles">
          <li v-for="v in vehicles" :key="v.id">
            <RouterLink :to="`/fahrzeuge/${v.id}`" class="vehicle-link"><Icon name="car" />{{ v.name }}</RouterLink>
          </li>
        </ul>
      </template>
      <template v-if="nav.length > 1">
        <div class="sidenav-section" id="nav-book">Fahrzeugbuch</div>
        <ul aria-labelledby="nav-book">
          <li v-for="n in nav.slice(1)" :key="n.to">
            <RouterLink :to="n.to"><Icon :name="n.icon" />{{ n.label }}</RouterLink>
          </li>
        </ul>
      </template>
      <template v-if="admin.length">
        <div class="sidenav-section" id="nav-admin">Verwaltung</div>
        <ul aria-labelledby="nav-admin">
          <li v-for="n in admin" :key="n.to">
            <RouterLink :to="n.to"><Icon :name="n.icon" />{{ n.label }}</RouterLink>
          </li>
        </ul>
      </template>
      <div class="sidenav-section" id="nav-account">Konto</div>
      <ul aria-labelledby="nav-account">
        <li><RouterLink to="/konto"><Icon name="user" />Konto</RouterLink></li>
      </ul>
      <SourceLink />
    </nav>
    <main id="main" class="main" tabindex="-1">
      <div class="container">
        <AlertBox v-if="dataState.error && session.tenant" kind="danger" title="Daten konnten nicht geladen werden" live class="mt-0">
          <p>{{ dataState.error }}</p>
          <button type="button" class="btn btn-sm" @click="retry">Erneut versuchen</button>
        </AlertBox>
        <TresorBanners v-if="tresor.notice || (session.tenant && tresor.modes[session.tenant] && tresor.modes[session.tenant]!.mode !== 'plain')" />
        <RouterView />
      </div>
    </main>
  </div>
  <TresorDialog v-if="tresorUsed" />
  <Toasts />
</template>
