<script setup lang="ts">
// «Fahrzeug teilen» (nur Verwalter): Einladung mit Rolle und Gültigkeit erzeugen → QR-Code + Link; offene Einladungen
// widerrufen, aktive Freigaben entziehen (docs/FAHRZEUG-TEILEN.md). Wird samt QR-Bibliothek lazy geladen.
import { computed, ref, watch } from 'vue'
import Modal from '../../components/Modal.vue'
import Field from '../../components/Field.vue'
import Icon from '../../components/Icon.vue'
import Loading from '../../components/Loading.vue'
import AlertBox from '../../components/AlertBox.vue'
import RoleBadge from '../../components/RoleBadge.vue'
import ConfirmDialog from '../../components/ConfirmDialog.vue'
import QrCode from '../../components/QrCode.vue'
import { endpoints } from '../../api/endpoints'
import { cryptoEndpoints } from '../../api/crypto'
import { engine, ensureTenantKeys, isEncrypted } from '../../crypto/tresor'
import type { Invite, InviteCreated, ShareRole, Vehicle, VehicleShare } from '../../api/types'
import { notify, errorText } from '../../store/toasts'
import { UserError } from '../../lib/security'
import { ROLE_LABELS } from '../../lib/roles'
import { date, dateTime } from '../../lib/format'

const props = defineProps<{ open: boolean; tenant: string; vehicle: Vehicle }>()
const emit = defineEmits<{ close: [] }>()

type ShareRoleOption = { value: ShareRole; label: string; hint: string }
const ROLES: ShareRoleOption[] = [
  { value: 'write', label: ROLE_LABELS.write, hint: 'eigene Fahrten, Tanken, Wartungen und Kilometerstände erfassen' },
  { value: 'read', label: ROLE_LABELS.read, hint: 'nur ansehen' },
]
const DAYS = [1, 2, 3, 4, 5, 6, 7]

const role = ref<ShareRole>('write')
const days = ref(7)
const creating = ref(false)
const createError = ref<string | null>(null)
/** zuletzt erzeugte Einladung (Token nur hier im Speicher, beim Schliessen verworfen) */
const created = ref<InviteCreated | null>(null)
const linkInput = ref<HTMLInputElement | null>(null)

const invites = ref<Invite[]>([])
const shares = ref<VehicleShare[]>([])
const listLoading = ref(false)
const listError = ref<string | null>(null)

async function loadLists() {
  listLoading.value = true
  listError.value = null
  try {
    const [i, s] = await Promise.all([endpoints.invites(props.tenant, props.vehicle.id), endpoints.shares(props.tenant, props.vehicle.id)])
    invites.value = i
    shares.value = s
  } catch (e) {
    listError.value = errorText(e)
  } finally {
    listLoading.value = false
  }
}

watch(
  () => props.open,
  (o) => {
    if (o) {
      created.value = null
      createError.value = null
      void loadLists()
    } else created.value = null
  },
  { immediate: true },
)

async function create() {
  if (creating.value) return
  creating.value = true
  createError.value = null
  try {
    const encrypted = isEncrypted(props.tenant)
    if (encrypted) await ensureTenantKeys(props.tenant, 'Für die Einladung braucht es den Schlüssel des Fahrzeugs.')
    const inv = await endpoints.createInvite(props.tenant, props.vehicle.id, role.value, days.value)
    if (encrypted) {
      // Schlüsselpaket (Fahrzeugschlüssel) mit Geheimnis im Link-Fragment: der Server sieht das Geheimnis nie
      const sealed = await (await engine()).sealInvite(props.tenant, props.vehicle.id, inv.id)
      if (!sealed) throw new UserError('Den Schlüssel dieses Fahrzeugs hast du nicht – ein anderer Verwalter muss einladen.')
      await cryptoEndpoints.putInviteKeyBlob(props.tenant, props.vehicle.id, inv.id, sealed.blob)
      inv.url = `${inv.url.split('#')[0]}#k=${sealed.secret}`
    }
    created.value = inv
    notify('Einladung erstellt')
    void loadLists()
  } catch (e) {
    createError.value = errorText(e)
  } finally {
    creating.value = false
  }
}

async function copy() {
  const url = created.value?.url
  if (!url) return
  try {
    await navigator.clipboard.writeText(url)
    notify('Link kopiert')
  } catch {
    linkInput.value?.select()
    notify('Kopieren nicht möglich – der Link ist markiert, bitte manuell kopieren.', 'info')
  }
}

// Widerrufen / Entziehen mit Bestätigung
const confirm = ref<{ kind: 'invite' | 'share'; id: string; text: string } | null>(null)
const confirmBusy = ref(false)
const confirmError = ref<string | null>(null)
const confirmTitle = computed(() => (confirm.value?.kind === 'share' ? 'Freigabe entziehen' : 'Einladung widerrufen'))
function ask(kind: 'invite' | 'share', id: string, text: string) {
  confirm.value = { kind, id, text }
  confirmError.value = null
}
async function doConfirm() {
  const c = confirm.value
  if (!c) return
  confirmBusy.value = true
  confirmError.value = null
  try {
    if (c.kind === 'share') await endpoints.revokeShare(props.tenant, props.vehicle.id, c.id)
    else await endpoints.revokeInvite(props.tenant, props.vehicle.id, c.id)
    if (c.kind === 'invite' && created.value?.id === c.id) created.value = null
    notify(c.kind === 'share' ? 'Freigabe entzogen' : 'Einladung widerrufen')
    confirm.value = null
    await loadLists()
  } catch (e) {
    confirmError.value = errorText(e)
  } finally {
    confirmBusy.value = false
  }
}
const inviteText = (i: Invite) => `Einladung «${ROLE_LABELS[i.role]}», gültig bis ${dateTime(i.expires_at)}`
const shareName = (s: VehicleShare) => s.user_name || 'Unbekannt'
</script>

<template>
  <Modal :open="open" :title="`${vehicle.name} teilen`" wide @close="emit('close')">
    <div class="stack">
      <p class="muted small">
        Eine Einladung gibt Zugriff auf genau dieses Fahrzeug – auch Personen ausserhalb des Fahrzeugbuchs. Von Fahrten
        anderer sehen sie nur Fahrer, Zeit und Kilometer; Orte, Kunden und Stammdaten bleiben verborgen.
      </p>

      <form v-if="!created" class="stack" @submit.prevent="create">
        <fieldset class="fieldset">
          <legend>Rolle</legend>
          <div class="stack share-roles">
            <label v-for="r in ROLES" :key="r.value" class="check">
              <input v-model="role" type="radio" name="share-role" :value="r.value" />
              <span><strong>{{ r.label }}</strong> <span class="muted small">– {{ r.hint }}</span></span>
            </label>
          </div>
        </fieldset>
        <Field v-slot="f" label="Gültigkeit" hint="Der Code ist einmal verwendbar und lässt sich jederzeit widerrufen.">
          <select :id="f.id" v-model.number="days" class="select">
            <option v-for="d in DAYS" :key="d" :value="d">{{ d === 1 ? '1 Tag' : `${d} Tage` }}</option>
          </select>
        </Field>
        <AlertBox v-if="createError" kind="danger" live>{{ createError }}</AlertBox>
        <div class="row">
          <button type="submit" class="btn btn-primary" :disabled="creating"><Icon name="share" size="sm" />{{ creating ? 'Wird erstellt …' : 'Einladung erstellen' }}</button>
        </div>
      </form>

      <section v-else class="share-result" aria-labelledby="share-new-h">
        <h3 id="share-new-h" class="section-title">Einladung «{{ ROLE_LABELS[created.role] }}»</h3>
        <QrCode :text="created.url" :label="`QR-Code der Einladung für ${vehicle.name}`" />
        <p class="small" role="status">Mit der Kamera scannen oder den Link senden. Gültig bis <strong>{{ dateTime(created.expires_at) }}</strong>, einmal verwendbar.</p>
        <Field v-slot="f" label="Einladungslink">
          <input :id="f.id" ref="linkInput" class="input mono" type="text" readonly :value="created.url" @focus="($event.target as HTMLInputElement).select()" />
        </Field>
        <div class="row">
          <button type="button" class="btn btn-primary" @click="copy"><Icon name="copy" size="sm" />Link kopieren</button>
          <button type="button" class="btn" @click="created = null"><Icon name="plus" size="sm" />Weitere Einladung</button>
        </div>
      </section>

      <Loading v-if="listLoading && !invites.length && !shares.length" text="Einladungen werden geladen …" />
      <AlertBox v-else-if="listError" kind="danger" live>
        <p>{{ listError }}</p>
        <button type="button" class="btn btn-sm" @click="loadLists"><Icon name="refresh" size="sm" />Erneut versuchen</button>
      </AlertBox>
      <template v-else>
        <section aria-labelledby="share-open-h">
          <h3 id="share-open-h" class="section-title">Offene Einladungen</h3>
          <p v-if="!invites.length" class="muted small">Keine offenen Einladungen.</p>
          <ul v-else class="share-list">
            <li v-for="i in invites" :key="i.id">
              <RoleBadge :role="i.role" />
              <span class="grow small">gültig bis {{ dateTime(i.expires_at) }}</span>
              <button type="button" class="btn btn-sm" :aria-label="`${inviteText(i)} widerrufen`" @click="ask('invite', i.id, inviteText(i))"><Icon name="ban" size="sm" />Widerrufen</button>
            </li>
          </ul>
        </section>
        <section aria-labelledby="share-active-h">
          <h3 id="share-active-h" class="section-title">Freigaben</h3>
          <p v-if="!shares.length" class="muted small">Das Fahrzeug ist mit niemandem geteilt.</p>
          <ul v-else class="share-list">
            <li v-for="s in shares" :key="s.id">
              <RoleBadge :role="s.role" />
              <span class="grow"><strong>{{ shareName(s) }}</strong><span class="cell-sub">seit {{ date(s.created_at) }}</span></span>
              <button type="button" class="btn btn-sm" :aria-label="`Freigabe für ${shareName(s)} entziehen`" @click="ask('share', s.id, `${shareName(s)} (${ROLE_LABELS[s.role]})`)"><Icon name="ban" size="sm" />Entziehen</button>
            </li>
          </ul>
        </section>
      </template>
    </div>
    <template #footer>
      <button type="button" class="btn" @click="emit('close')">Schliessen</button>
    </template>
  </Modal>
  <ConfirmDialog
    :open="Boolean(confirm)"
    :title="confirmTitle"
    :confirm-label="confirm?.kind === 'share' ? 'Entziehen' : 'Widerrufen'"
    danger
    :busy="confirmBusy"
    :error="confirmError"
    @close="confirm = null"
    @confirm="doConfirm"
  >
    <p><strong>{{ confirm?.text }}</strong></p>
    <p v-if="confirm?.kind === 'share'" class="muted">Der Zugriff auf {{ vehicle.name }} endet sofort. Bereits erfasste Fahrten und Einträge bleiben im Fahrzeugbuch.</p>
    <p v-else class="muted">Der QR-Code bzw. Link kann danach nicht mehr angenommen werden.</p>
  </ConfirmDialog>
</template>
