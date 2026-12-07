<script setup lang="ts">
// Einladung zu einem geteilten Fahrzeug (QR-Code/Link …/einladung/<token>). Ohne Anmeldung erreichbar: das Token
// wird sofort aus der Adresse entfernt und nur im sessionStorage über die Anmeldung gerettet (nicht im OIDC-State,
// nicht im Verlauf, kein Referrer). Vorschau → «Annehmen» → Weiterleitung auf das Fahrzeug.
// Verschlüsseltes Fahrzeugbuch: das Geheimnis aus dem Fragment (#k=…) öffnet das Schlüsselpaket der Einladung
// (Fahrzeugschlüssel); vorher richtet die eingeladene Person ihre Verschlüsselung ein bzw. entsperrt. Bis ein
// Verwalter die Schlüssel zuteilt, liest sie mit diesem Paket; der Server sieht das Geheimnis nie.
import { onMounted, ref } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import Icon from '../components/Icon.vue'
import BrandMark from '../components/BrandMark.vue'
import RoleBadge from '../components/RoleBadge.vue'
import AlertBox from '../components/AlertBox.vue'
import Loading from '../components/Loading.vue'
import { authState, login } from '../auth/oidc'
import { endpoints } from '../api/endpoints'
import { ApiError } from '../api/client'
import type { InvitePreview } from '../api/types'
import { displayName, loadMe, selectTenant } from '../store/session'
import { reloadIfCurrent } from '../store/data'
import { notify, errorText } from '../store/toasts'
import { clearInviteToken, isInviteToken, readInviteSecret, readInviteToken, saveInviteSecret, saveInviteToken, secretFromHash } from '../lib/invite'
import { applyInviteKeys, requireUnlock } from '../crypto/tresor'
import { ROLE_DESCRIPTIONS } from '../lib/roles'
import { dateTime } from '../lib/format'

const route = useRoute()
const router = useRouter()

type Phase = 'loading' | 'none' | 'login' | 'preview' | 'invalid' | 'error'
const phase = ref<Phase>('loading')
const preview = ref<InvitePreview | null>(null)
const error = ref<string | null>(null)
const busy = ref(false)
const INVALID = 'Diese Einladung ist ungültig, abgelaufen, bereits verwendet oder widerrufen. Bitte um einen neuen QR-Code.'

// Token aus der Adresse übernehmen und die Adresse sofort ohne Token ersetzen
let token: string | null = null
let malformed = false
/** Geheimnis des Schlüsselpakets (#k=…), nur im Speicher bzw. über die Anmeldung im sessionStorage */
const secret = ref<string | null>(null)
const fromUrl = route.params.token
if (typeof fromUrl === 'string' && fromUrl) {
  if (isInviteToken(fromUrl)) {
    token = fromUrl
    saveInviteToken(fromUrl)
    secret.value = secretFromHash(route.hash)
    if (secret.value) saveInviteSecret(secret.value)
  } else {
    malformed = true
    clearInviteToken()
  }
  void router.replace({ name: 'invite' })
}

async function loadPreview(t: string) {
  phase.value = 'loading'
  error.value = null
  try {
    // eigenes Signal: das Entfernen des Tokens aus der Adresse ist ein Routenwechsel (bricht Seiten-GETs ab)
    await loadMe()
    preview.value = await endpoints.invite(t, new AbortController().signal)
    phase.value = 'preview'
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) {
      clearInviteToken()
      phase.value = 'invalid'
    } else {
      error.value = errorText(e)
      phase.value = 'error'
    }
  }
}

onMounted(() => {
  token ??= readInviteToken()
  secret.value ??= readInviteSecret()
  if (malformed) phase.value = 'invalid'
  else if (!token) phase.value = 'none'
  else if (!authState.user) phase.value = 'login'
  else void loadPreview(token)
})

async function signIn() {
  busy.value = true
  try {
    // Rücksprung ohne Token; das Token liegt im sessionStorage
    await login('/einladung')
  } catch (e) {
    error.value = errorText(e)
    busy.value = false
  }
}

async function accept() {
  if (!token || !preview.value || busy.value) return
  busy.value = true
  error.value = null
  try {
    const p = preview.value
    const res = await endpoints.acceptInvite(token)
    clearInviteToken()
    const slug = typeof res.tenant === 'string' ? res.tenant : res.tenant.slug
    await loadMe(true)
    if (p.key_blob && p.id && secret.value) {
      // verschlüsselt: Verschlüsselung einrichten/entsperren, dann Schlüsselpaket öffnen (nur im Speicher)
      await requireUnlock('Das Fahrzeugbuch ist verschlüsselt. Richte deine Verschlüsselung ein bzw. entsperre sie, damit du das Fahrzeug sehen kannst.').catch(() => undefined)
      await applyInviteKeys(slug, p.id, secret.value, p.key_blob).catch(() => notify('Schlüssel der Einladung konnten nicht geöffnet werden – ein Verwalter muss sie dir zuteilen.', 'info'))
      secret.value = null
    }
    // gleiches Fahrzeugbuch schon geladen (weiteres Fahrzeug geteilt): voll neu laden
    reloadIfCurrent(slug)
    selectTenant(slug)
    notify(`${p.vehicle.name ?? 'Das Fahrzeug'} ist jetzt mit dir geteilt`)
    await router.replace(`/fahrzeuge/${encodeURIComponent(res.vehicle_id)}`)
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) {
      clearInviteToken()
      phase.value = 'invalid'
    } else if (e instanceof ApiError && e.status === 409) {
      error.value = 'Du bist bereits Mitglied dieses Fahrzeugbuchs und siehst das Fahrzeug schon.'
    } else error.value = errorText(e)
  } finally {
    busy.value = false
  }
}

/** Bereits Mitglied: direkt zum Fahrzeug im eigenen Fahrzeugbuch */
async function openVehicle() {
  const p = preview.value
  if (!p) return
  clearInviteToken()
  selectTenant(p.tenant.slug)
  await router.replace(`/fahrzeuge/${encodeURIComponent(p.vehicle.id)}`)
}

function decline() {
  clearInviteToken()
  void router.replace('/')
}
</script>

<template>
  <main id="main" class="start" tabindex="-1">
    <div class="card start-card">
      <div class="start-logo"><BrandMark :size="56" label="odovio" /></div>
      <h1>Einladung</h1>

      <Loading v-if="phase === 'loading'" text="Einladung wird geprüft …" />

      <AlertBox v-else-if="phase === 'none'" kind="warn" title="Keine Einladung gefunden" class="mt-2">
        <p>Öffne den Link bzw. scanne den QR-Code erneut.</p>
      </AlertBox>

      <template v-else-if="phase === 'login'">
        <p class="mt-2">Du wurdest eingeladen, ein Fahrzeug mitzubenutzen. Melde dich an, um die Einladung anzusehen und anzunehmen.</p>
        <AlertBox v-if="authState.error" kind="danger" title="Anmeldung nicht möglich" live><p>{{ authState.error }}</p></AlertBox>
        <AlertBox v-else-if="error" kind="danger" live><p>{{ error }}</p></AlertBox>
        <button type="button" class="btn btn-primary btn-lg mt-2" :disabled="busy || Boolean(authState.error)" @click="signIn">
          {{ busy ? 'Weiterleitung …' : 'Anmelden' }}
        </button>
      </template>

      <AlertBox v-else-if="phase === 'invalid'" kind="warn" title="Einladung nicht gültig" class="mt-2" live>
        <p>{{ INVALID }}</p>
      </AlertBox>

      <AlertBox v-else-if="phase === 'error'" kind="danger" title="Einladung konnte nicht geladen werden" class="mt-2" live>
        <p>{{ error }}</p>
        <button v-if="token" type="button" class="btn btn-sm" @click="loadPreview(token)"><Icon name="refresh" size="sm" />Erneut versuchen</button>
      </AlertBox>

      <template v-else-if="phase === 'preview' && preview">
        <p class="mt-2">Du wurdest eingeladen, ein Fahrzeug mitzubenutzen.</p>
        <dl class="dl invite-facts mt-2">
          <dt>Fahrzeug</dt>
          <dd><strong>{{ preview.vehicle.name ?? 'Verschlüsseltes Fahrzeug' }}</strong> <span v-if="preview.vehicle.plate" class="plate">{{ preview.vehicle.plate }}</span></dd>
          <dt>Fahrzeugbuch</dt>
          <dd>{{ preview.tenant.name || preview.tenant.slug }}</dd>
          <dt>Rolle</dt>
          <dd><RoleBadge :role="preview.role" /> <span class="muted small">{{ preview.role === 'write' ? 'eigene Fahrten, Tanken, Wartungen und Kilometerstände erfassen' : ROLE_DESCRIPTIONS.read }}</span></dd>
          <dt>Gültig bis</dt>
          <dd>{{ dateTime(preview.expires_at) }}</dd>
        </dl>
        <p class="muted small mt-2">Du siehst nur dieses Fahrzeug. Von Fahrten anderer Personen siehst du Fahrer, Zeit und Kilometer, deine eigenen Fahrten vollständig.</p>
        <p class="small">Angemeldet als <strong>{{ displayName }}</strong>.</p>
        <AlertBox v-if="preview.key_blob && !secret" kind="warn" title="Schlüssel fehlt im Link" class="mt-2">
          <p>Das Fahrzeugbuch ist verschlüsselt, aber der Link enthält keinen Schlüssel (Teil nach «#»). Öffne den vollständigen Link oder scanne den QR-Code. Nimmst du trotzdem an, wartest du, bis ein Verwalter dir die Schlüssel zuteilt.</p>
        </AlertBox>
        <p v-else-if="preview.key_blob" class="muted small">Das Fahrzeugbuch ist verschlüsselt. Beim Annehmen richtest du deine Verschlüsselung ein (oder entsperrst sie).</p>

        <template v-if="preview.already === 'member'">
          <AlertBox kind="info" title="Bereits Mitglied" class="mt-2">
            <p>Du bist bereits Mitglied des Fahrzeugbuchs {{ preview.tenant.name || preview.tenant.slug }} und siehst das Fahrzeug schon.</p>
          </AlertBox>
          <div class="row mt-2">
            <button type="button" class="btn btn-primary" @click="openVehicle">Zum Fahrzeug<Icon name="chevronRight" size="sm" /></button>
          </div>
        </template>
        <template v-else>
          <AlertBox v-if="preview.already === 'shared'" kind="info" class="mt-2">
            <p>Das Fahrzeug ist bereits mit dir geteilt – «Annehmen» übernimmt die Rolle dieser Einladung.</p>
          </AlertBox>
          <AlertBox v-if="error" kind="danger" live class="mt-2"><p>{{ error }}</p></AlertBox>
          <div class="row mt-2">
            <button type="button" class="btn btn-primary" :disabled="busy" @click="accept"><Icon name="check" size="sm" />{{ busy ? 'Bitte warten …' : 'Annehmen' }}</button>
            <button type="button" class="btn" :disabled="busy" @click="decline">Nicht annehmen</button>
          </div>
        </template>
      </template>

      <p v-if="phase !== 'preview' && phase !== 'loading'" class="mt-2"><RouterLink to="/">Zur Startseite</RouterLink></p>
    </div>
  </main>
</template>
