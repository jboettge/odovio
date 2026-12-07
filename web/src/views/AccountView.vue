<script setup lang="ts">
import { onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import PageHeader from '../components/PageHeader.vue'
import RoleBadge from '../components/RoleBadge.vue'
import Icon from '../components/Icon.vue'
import ConfirmDialog from '../components/ConfirmDialog.vue'
import AlertBox from '../components/AlertBox.vue'
import { logout } from '../auth/oidc'
import { displayName, leaveShare, selectTenant, session, sharedVehicles, tenants } from '../store/session'
import { notify, errorText } from '../store/toasts'
import { reloadIfCurrent } from '../store/data'
import type { SharedVehicle } from '../api/types'
import { ROLE_DESCRIPTIONS } from '../lib/roles'
import { GLOSSARY } from '../lib/labels'
import { engine, lockTresor, refreshAccount, requireUnlock, tresor } from '../crypto/tresor'

const router = useRouter()
function use(slug: string) {
  if (selectTenant(slug)) void router.push('/uebersicht')
}
function open(s: SharedVehicle) {
  if (selectTenant(s.tenant)) void router.push(`/fahrzeuge/${encodeURIComponent(s.vehicle_id)}`)
}

// eigene Freigabe aufgeben (mit Bestätigung)
const leaving = ref<SharedVehicle | null>(null)
const leaveBusy = ref(false)
const leaveError = ref<string | null>(null)
async function confirmLeave() {
  const s = leaving.value
  if (!s) return
  leaveBusy.value = true
  leaveError.value = null
  try {
    await leaveShare(s.tenant, s.vehicle_id)
    if (session.tenant === s.tenant) reloadIfCurrent(s.tenant)
    notify(`Freigabe für ${s.vehicle_name} aufgegeben`)
    leaving.value = null
  } catch (e) {
    leaveError.value = errorText(e)
  } finally {
    leaveBusy.value = false
  }
}

// Verschlüsselung (Tresor): Schlüssel nur im Speicher dieses Tabs
const passkeyOk = ref(false)
const tresorBusy = ref(false)
const tresorError = ref<string | null>(null)
onMounted(async () => {
  await refreshAccount().catch(() => undefined)
  passkeyOk.value = (await engine().catch(() => null))?.passkeySupported() ?? false
})
function openTresor() {
  tresorError.value = null
  requireUnlock(tresor.state === 'none' ? 'Richte deine Verschlüsselung ein, damit du verschlüsselte Fahrzeugbücher nutzen kannst.' : 'Entsperre deinen Tresor.').catch(() => undefined)
}
async function lockNow() {
  await lockTresor('locked')
  notify('Tresor gesperrt – Schlüssel aus dem Speicher entfernt.', 'info')
}
async function addPasskey() {
  tresorBusy.value = true
  tresorError.value = null
  try {
    await (await engine()).addPasskey(tresor.name)
    notify('Passkey eingerichtet.')
  } catch (e) {
    tresorError.value = errorText(e)
  } finally {
    tresorBusy.value = false
  }
}
</script>

<template>
  <PageHeader title="Konto" :subtitle="`Angemeldet als ${displayName}`">
    <button type="button" class="btn btn-primary" @click="logout()"><Icon name="logout" size="sm" />Abmelden</button>
  </PageHeader>
  <div class="grid grid-2">
    <section class="card" aria-labelledby="acc-books">
      <h2 id="acc-books" class="section-title">Fahrzeugbücher und Rollen</h2>
      <div class="table-wrap">
        <table class="table">
          <thead><tr><th scope="col">Fahrzeugbuch</th><th scope="col">Rolle</th><th scope="col"><span class="sr-only">Aktion</span></th></tr></thead>
          <tbody>
            <tr v-if="!tenants.length"><td colspan="3" class="muted">Keine Mitgliedschaft</td></tr>
            <tr v-for="t in tenants" :key="t.slug">
              <td><strong>{{ t.name || t.slug }}</strong><span class="cell-sub">{{ ROLE_DESCRIPTIONS[t.role] }}</span></td>
              <td><RoleBadge :role="t.role" /></td>
              <td class="actions">
                <span v-if="t.slug === session.tenant" class="badge badge-ok">aktiv</span>
                <button v-else type="button" class="btn btn-sm" @click="use(t.slug)">Verwenden</button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <template v-if="sharedVehicles.length">
        <h2 id="acc-shared" class="section-title mt-3">Mit mir geteilte Fahrzeuge</h2>
        <div class="table-wrap">
          <table class="table" aria-labelledby="acc-shared">
            <thead><tr><th scope="col">Fahrzeug</th><th scope="col">Rolle</th><th scope="col"><span class="sr-only">Aktionen</span></th></tr></thead>
            <tbody>
              <tr v-for="s in sharedVehicles" :key="`${s.tenant}:${s.vehicle_id}`">
                <td><strong>{{ s.vehicle_name }}</strong><span class="cell-sub">Fahrzeugbuch {{ s.tenant_name || s.tenant }}</span></td>
                <td><RoleBadge :role="s.role" /></td>
                <td class="actions">
                  <button type="button" class="btn btn-sm" :aria-label="`${s.vehicle_name} öffnen`" @click="open(s)">Öffnen</button>
                  <button type="button" class="btn btn-sm" :aria-label="`Freigabe für ${s.vehicle_name} aufgeben`" @click="leaving = s; leaveError = null">Freigabe aufgeben</button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </template>
      <h2 class="section-title mt-3">Angaben</h2>
      <dl class="dl">
        <dt>Name</dt><dd>{{ displayName }}</dd>
        <dt>Benutzer-ID</dt><dd class="mono">{{ session.me?.sub }}</dd>
      </dl>
      <p class="muted small mt-2">Beim Abmelden wird auch die Keycloak-Sitzung beendet. Anmeldedaten liegen nur in dieser Browser-Sitzung (sessionStorage).</p>
    </section>
    <section class="card" aria-labelledby="acc-tresor">
      <h2 id="acc-tresor" class="section-title">Verschlüsselung</h2>
      <dl class="dl">
        <dt>Tresor</dt>
        <dd data-testid="tresor-state">
          <template v-if="tresor.state === 'unlocked'"><span class="badge badge-ok"><Icon name="lock" size="sm" />Entsperrt</span> nur in diesem Tab</template>
          <template v-else-if="tresor.state === 'none'">Noch nicht eingerichtet</template>
          <template v-else-if="tresor.state === 'locked'">Gesperrt</template>
          <template v-else>–</template>
        </dd>
      </dl>
      <p class="muted small">Für verschlüsselte Fahrzeugbücher. Deine Schlüssel liegen nur im Speicher dieses Tabs und werden beim Abmelden gelöscht. Entsperren kannst du mit Passkey oder dem Wiederherstellungscode vom Notfallblatt.</p>
      <AlertBox v-if="tresorError" kind="danger" live>{{ tresorError }}</AlertBox>
      <div class="row">
        <button v-if="tresor.state === 'none'" type="button" class="btn btn-primary" @click="openTresor">Verschlüsselung einrichten</button>
        <button v-else-if="tresor.state !== 'unlocked'" type="button" class="btn btn-primary" @click="openTresor"><Icon name="lock" size="sm" />Entsperren</button>
        <template v-else>
          <button v-if="passkeyOk" type="button" class="btn" :disabled="tresorBusy" @click="addPasskey">Passkey hinzufügen</button>
          <button type="button" class="btn" @click="lockNow">Sperren</button>
        </template>
      </div>
      <p class="muted small mt-2">Weitere Geräte koppeln (ohne Code) folgt später – bis dahin entsperrst du ein neues Gerät mit dem Wiederherstellungscode.</p>
    </section>
    <section class="card" aria-labelledby="acc-glossary">
      <h2 id="acc-glossary" class="section-title">Begriffe</h2>
      <dl class="stack">
        <div v-for="g in GLOSSARY" :key="g.term">
          <dt><strong>{{ g.term }}</strong></dt>
          <dd class="muted small">{{ g.text }}</dd>
        </div>
      </dl>
    </section>
  </div>
  <ConfirmDialog
    :open="Boolean(leaving)"
    title="Freigabe aufgeben"
    confirm-label="Freigabe aufgeben"
    danger
    :busy="leaveBusy"
    :error="leaveError"
    @close="leaving = null"
    @confirm="confirmLeave"
  >
    <p>Du verlierst den Zugriff auf <strong>{{ leaving?.vehicle_name }}</strong> sofort. Deine erfassten Einträge bleiben im Fahrzeugbuch.</p>
  </ConfirmDialog>
</template>
