<script setup lang="ts">
// Hinweise zur Verschlüsselung über dem Seiteninhalt (nur verschlüsselte bzw. umgestellte Fahrzeugbücher; lazy).
import { computed, ref } from 'vue'
import AlertBox from './AlertBox.vue'
import { ensureTenantKeys, tresor } from '../crypto/tresor'
import { session } from '../store/session'
import { dataState, load, reset } from '../store/data'

const t = computed(() => session.tenant)
const mode = computed(() => (t.value ? tresor.modes[t.value]?.mode : undefined))
const waiting = computed(() => Boolean(t.value && mode.value === 'encrypted' && tresor.state === 'unlocked' && tresor.waiting[t.value]))
const checking = ref(false)

/** wartet auf Freigabe: Zuteilungen erneut abrufen, bei neuen Schlüsseln neu laden */
async function recheckKeys() {
  const tenant = t.value
  if (!tenant) return
  checking.value = true
  try {
    if (await ensureTenantKeys(tenant).catch(() => false)) {
      if (!tresor.waiting[tenant] || !dataState.loaded) {
        reset(tenant)
        await load(tenant).catch(() => undefined)
      }
    }
  } finally {
    checking.value = false
  }
}
</script>

<template>
  <AlertBox v-if="waiting" kind="warn" title="Wartet auf Freigabe durch Verwalter" live class="mt-0" data-testid="tresor-waiting">
    <p>Deine Schlüssel sind eingerichtet. Sobald ein Verwalter das Fahrzeugbuch öffnet, teilt seine App dir die Schlüssel automatisch zu.</p>
    <button type="button" class="btn btn-sm" :disabled="checking" @click="recheckKeys">Erneut prüfen</button>
  </AlertBox>
  <AlertBox v-if="mode === 'migrating'" kind="warn" title="Verschlüsselung läuft" class="mt-0" data-testid="tresor-migrating">
    <p>Das Fahrzeugbuch wird gerade verschlüsselt. Bis die Umstellung abgeschlossen ist, kann niemand speichern.</p>
  </AlertBox>
  <AlertBox v-if="tresor.notice" kind="info" live class="mt-0" data-testid="tresor-notice">
    <p>{{ tresor.notice }}</p>
    <button type="button" class="btn btn-sm" @click="tresor.notice = null">Ausblenden</button>
  </AlertBox>
</template>
