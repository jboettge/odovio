<script setup lang="ts">
import { computed, defineAsyncComponent, ref } from 'vue'
import { useRouter } from 'vue-router'
import PageHeader from '../../components/PageHeader.vue'
import Loading from '../../components/Loading.vue'
import EmptyState from '../../components/EmptyState.vue'
import Icon from '../../components/Icon.vue'
import ConfirmDialog from '../../components/ConfirmDialog.vue'
import { useVehicle } from '../../composables'
import { dataState, reloadIfCurrent } from '../../store/data'
import { leaveShare, role, scopeVehicles, session, tenantName } from '../../store/session'
import { notify, errorText } from '../../store/toasts'
import { isAdmin, ROLE_LABELS } from '../../lib/roles'
import { OWNERSHIP_LABELS, FUEL_TYPE_LABELS } from '../../lib/labels'

// Teilen-Dialog samt QR-Bibliothek erst beim Öffnen laden (Bundle-Budget)
const ShareDialog = defineAsyncComponent(() => import('./ShareDialog.vue'))

const router = useRouter()
const { vid, vehicle, writable, scoped, tenant } = useVehicle()

const tabs = computed(() => [
  { to: `/fahrzeuge/${vid.value}`, label: 'Übersicht' },
  { to: `/fahrzeuge/${vid.value}/fahrten`, label: 'Fahrten' },
  { to: `/fahrzeuge/${vid.value}/tanken`, label: 'Tankvorgänge' },
  { to: `/fahrzeuge/${vid.value}/wartungen`, label: 'Wartungen' },
  { to: `/fahrzeuge/${vid.value}/kilometerstaende`, label: 'Kilometerstände' },
  { to: `/fahrzeuge/${vid.value}/berichte`, label: 'Berichte' },
  // Monatsabschluss gehört dem Fahrzeugbuch: nicht im Fahrzeug-Scope
  ...(writable.value && !scoped.value ? [{ to: `/fahrzeuge/${vid.value}/monatsabschluss`, label: 'Monatsabschluss' }] : []),
])
const subtitle = computed(() => {
  const v = vehicle.value
  if (!v) return ''
  return [[v.make, v.model].filter(Boolean).join(' '), FUEL_TYPE_LABELS[v.fuel_type] ?? v.fuel_type, OWNERSHIP_LABELS[v.ownership ?? 'private']]
    .filter(Boolean)
    .join(' · ')
})
const share = computed(() => scopeVehicles.value?.find((s) => s.vehicle_id === vid.value) ?? null)

// Teilen (nur Verwalter des Fahrzeugbuchs)
const canShare = computed(() => !scoped.value && isAdmin(role.value) && !vehicle.value?.deleted)
const shareOpen = ref(false)
const shareUsed = ref(false)
function openShare() {
  shareUsed.value = true
  shareOpen.value = true
}

// eigene Freigabe aufgeben
const leave = ref({ open: false, busy: false, error: null as string | null })
async function confirmLeave() {
  leave.value.busy = true
  leave.value.error = null
  try {
    const name = vehicle.value?.name ?? 'Fahrzeug'
    const from = tenant.value
    const to = await leaveShare(from, vid.value)
    // weitere Fahrzeuge desselben Fahrzeugbuchs bleiben geteilt: Bestand ohne das aufgegebene Fahrzeug neu laden
    if (session.tenant === from) reloadIfCurrent(from)
    leave.value.open = false
    notify(`Freigabe für ${name} aufgegeben`)
    await router.replace(to)
  } catch (e) {
    leave.value.error = errorText(e)
  } finally {
    leave.value.busy = false
  }
}
</script>

<template>
  <Loading v-if="!dataState.loaded" text="Fahrzeug wird geladen …" />
  <EmptyState v-else-if="!vehicle" title="Fahrzeug nicht gefunden" icon="car">
    <RouterLink to="/uebersicht">Zur Übersicht</RouterLink>
  </EmptyState>
  <template v-else>
    <PageHeader :title="vehicle.name" :subtitle="subtitle" :eyebrow="share ? 'Geteiltes Fahrzeug' : 'Fahrzeug'">
      <template #meta>
        <div class="row mt-1">
          <span v-if="vehicle.plate" class="plate">{{ vehicle.plate }}</span>
          <span v-if="vehicle.deleted" class="badge badge-danger">storniert</span>
          <span v-if="share" class="muted small">aus dem Fahrzeugbuch {{ tenantName }} · Rolle {{ ROLE_LABELS[share.role] }}</span>
        </div>
      </template>
      <button v-if="canShare" type="button" class="btn" @click="openShare"><Icon name="share" size="sm" />Teilen</button>
      <button v-if="share" type="button" class="btn" @click="leave = { open: true, busy: false, error: null }"><Icon name="logout" size="sm" />Freigabe aufgeben</button>
    </PageHeader>
    <nav class="tabs" aria-label="Bereiche des Fahrzeugs">
      <RouterLink v-for="t in tabs" :key="t.to" :to="t.to" exact-active-class="router-link-exact-active">{{ t.label }}</RouterLink>
    </nav>
    <RouterView :key="vid" />
    <ShareDialog v-if="shareUsed" :open="shareOpen" :tenant="tenant" :vehicle="vehicle" @close="shareOpen = false" />
    <ConfirmDialog
      :open="leave.open"
      title="Freigabe aufgeben"
      confirm-label="Freigabe aufgeben"
      danger
      :busy="leave.busy"
      :error="leave.error"
      @close="leave.open = false"
      @confirm="confirmLeave"
    >
      <p>Du verlierst den Zugriff auf <strong>{{ vehicle.name }}</strong> sofort. Deine erfassten Fahrten und Einträge bleiben im Fahrzeugbuch {{ tenantName }}.</p>
      <p class="muted">Für einen neuen Zugriff braucht es eine neue Einladung.</p>
    </ConfirmDialog>
  </template>
</template>
