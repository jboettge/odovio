<script setup lang="ts">
// Tresor einrichten (Kontoschlüssel + Notfallblatt + optional Passkey) bzw. entsperren (Passkey oder
// Wiederherstellungscode). Geöffnet über requireUnlock() (src/crypto/tresor.ts). Schlüssel und Code liegen nur im
// Speicher dieses Tabs; das Notfallblatt wird gedruckt, nie gespeichert oder hochgeladen.
import { computed, ref, shallowRef, watch } from 'vue'
import Modal from './Modal.vue'
import AlertBox from './AlertBox.vue'
import Field from './Field.vue'
import QrCode from './QrCode.vue'
import { cancelUnlock, engine, tresor, unlockedNow } from '../crypto/tresor'
import type { PendingSetup } from '../crypto/session'
import { errorText } from '../store/toasts'
import { UserError } from '../lib/security'
import { date } from '../lib/format'

type Step = 'intro' | 'sheet' | 'confirm' | 'passkey' | 'unlock'
const step = ref<Step>('unlock')
const busy = ref(false)
const error = ref<string | null>(null)
const setup = shallowRef<PendingSetup | null>(null)
const committed = ref(false)
const kept = ref(false)
const checks = ref<[number, number]>([0, 1])
const answers = ref(['', ''])
const code = ref('')
const hasPasskey = ref(false)
const passkeyOk = ref(false)
const today = date(new Date().toISOString().slice(0, 10))

const title = computed(() => (tresor.dialog === 'setup' ? (step.value === 'passkey' ? 'Passkey einrichten' : 'Verschlüsselung einrichten') : 'Tresor entsperren'))

watch(
  () => tresor.dialog,
  async (d) => {
    error.value = null
    busy.value = false
    code.value = ''
    answers.value = ['', '']
    kept.value = false
    committed.value = false
    setup.value?.discard()
    setup.value = null
    if (!d) return
    step.value = d === 'setup' ? 'intro' : 'unlock'
    const e = await engine()
    passkeyOk.value = e.passkeySupported()
    if (d === 'unlock') hasPasskey.value = passkeyOk.value && (await e.passkeyUnlocks().catch(() => [])).length > 0
  },
  { immediate: true },
)

async function run(fn: () => Promise<void>) {
  busy.value = true
  error.value = null
  try {
    await fn()
  } catch (e) {
    error.value = errorText(e)
  } finally {
    busy.value = false
  }
}

function pickChecks(n: number): [number, number] {
  const a = Math.floor(Math.random() * n)
  let b = Math.floor(Math.random() * (n - 1))
  if (b >= a) b++
  return a < b ? [a, b] : [b, a]
}

const generate = () =>
  run(async () => {
    const e = await engine()
    setup.value = await e.prepareSetup(tresor.sub ?? '')
    checks.value = pickChecks(setup.value.groups.length)
    step.value = 'sheet'
  })

function printSheet() {
  window.print()
}

function toConfirm() {
  if (!kept.value) {
    error.value = 'Bitte bestätige, dass du das Notfallblatt gedruckt oder sicher aufbewahrt hast.'
    return
  }
  error.value = null
  step.value = 'confirm'
}

/** tolerant wie der Code selbst: Gross/klein, I/L → 1, O → 0, Leerraum ignoriert */
const norm = (s: string) => s.replace(/\s|-/g, '').toUpperCase().replace(/[IL]/g, '1').replace(/O/g, '0')

const confirm = () =>
  run(async () => {
    const s = setup.value
    if (!s) return
    const ok = checks.value.every((g, i) => norm(answers.value[i] ?? '') === norm(s.groups[g] ?? ''))
    if (!ok) throw new UserError('Die Gruppen stimmen nicht – bitte prüfe dein Notfallblatt.')
    await s.commit()
    committed.value = true
    step.value = 'passkey'
  })

const addPasskey = () =>
  run(async () => {
    await (await engine()).addPasskey(tresor.name)
    finish()
  })

function finish() {
  setup.value = null
  unlockedNow()
}

const unlockCode = () =>
  run(async () => {
    await (await engine()).unlockWithRecovery(tresor.sub ?? '', code.value)
    code.value = ''
    unlockedNow()
  })

const unlockPasskey = () =>
  run(async () => {
    await (await engine()).unlockWithPasskey(tresor.sub ?? '')
    unlockedNow()
  })

function close() {
  // Einrichtung abgeschlossen (Schlüssel hinterlegt): Passkey ist optional, Tresor ist entsperrt
  if (committed.value) return finish()
  cancelUnlock()
}
</script>

<template>
  <Modal :open="tresor.dialog !== null" :title="title" wide @close="close">
    <AlertBox v-if="error" kind="danger" live>{{ error }}</AlertBox>

    <!-- Einrichten: Einführung -->
    <div v-if="step === 'intro'" class="stack">
      <p>{{ tresor.reason }}</p>
      <p>Dein Fahrzeugbuch wird auf deinen Geräten ver- und entschlüsselt. Der Server sieht nur Chiffrat. Dafür bekommst du einen persönlichen Schlüssel.</p>
      <p>Du erhältst einen <strong>Wiederherstellungscode</strong> als Notfallblatt. Ohne Code und ohne Passkey kann niemand deine Daten wiederherstellen – auch wir nicht.</p>
      <div class="row">
        <button type="button" class="btn btn-primary" :disabled="busy" @click="generate">Schlüssel erzeugen</button>
        <button type="button" class="btn" @click="close">Später</button>
      </div>
    </div>

    <!-- Einrichten: Notfallblatt -->
    <div v-else-if="step === 'sheet' && setup" class="stack">
      <section class="recovery-sheet" aria-labelledby="sheet-title" data-testid="recovery-sheet">
        <h3 id="sheet-title">odovio – Notfallblatt</h3>
        <p class="small">Wiederherstellungscode für {{ tresor.name || tresor.sub }} · erstellt am {{ today }}</p>
        <ol class="recovery-code" aria-label="Wiederherstellungscode in Gruppen">
          <li v-for="(g, i) in setup.groups" :key="i" class="mono" data-testid="recovery-group"><span class="sr-only">Gruppe {{ i + 1 }}: </span>{{ g }}</li>
        </ol>
        <QrCode :text="setup.code" label="QR-Code des Wiederherstellungscodes" />
        <p class="small">Damit entsperrst du deine Fahrzeugbücher auf einem neuen Gerät oder wenn du keinen Passkey hast. Bewahre das Blatt sicher auf, z. B. bei wichtigen Dokumenten. Wer Code und Anmeldung hat, kann deine Daten lesen.</p>
      </section>
      <div class="row no-print">
        <button type="button" class="btn" @click="printSheet">Notfallblatt drucken</button>
      </div>
      <label class="check no-print"><input v-model="kept" type="checkbox" data-testid="recovery-kept" />Ich habe das Notfallblatt gedruckt oder sicher aufbewahrt.</label>
      <div class="row no-print">
        <button type="button" class="btn btn-primary" @click="toConfirm">Weiter</button>
        <button type="button" class="btn" @click="close">Abbrechen</button>
      </div>
    </div>

    <!-- Einrichten: Kontrolle -->
    <form v-else-if="step === 'confirm' && setup" class="stack" @submit.prevent="confirm">
      <p>Zur Kontrolle: Gib zwei Gruppen von deinem Notfallblatt ein.</p>
      <div class="grid grid-2">
        <Field v-for="(g, i) in checks" :key="g" v-slot="f" :label="`Gruppe ${g + 1}`" required>
          <input :id="f.id" v-model="answers[i]" class="input mono" autocomplete="off" spellcheck="false" autocapitalize="characters" maxlength="7" :data-testid="`recovery-check-${i}`" />
        </Field>
      </div>
      <div class="row">
        <button type="submit" class="btn btn-primary" :disabled="busy">Bestätigen</button>
        <button type="button" class="btn" @click="step = 'sheet'">Zurück</button>
      </div>
    </form>

    <!-- Einrichten: Passkey anbieten -->
    <div v-else-if="step === 'passkey'" class="stack">
      <AlertBox kind="ok" live>Schlüssel eingerichtet. Dein Tresor ist entsperrt.</AlertBox>
      <template v-if="passkeyOk">
        <p>Mit einem Passkey (Fingerabdruck, Gesichtserkennung oder Sicherheitsschlüssel) entsperrst du künftig ohne Code.</p>
        <div class="row">
          <button type="button" class="btn btn-primary" :disabled="busy" @click="addPasskey">Passkey einrichten</button>
          <button type="button" class="btn" @click="finish">Später</button>
        </div>
      </template>
      <template v-else>
        <p class="muted">Dieser Browser kann keine Passkeys. Du entsperrst mit dem Wiederherstellungscode.</p>
        <div class="row"><button type="button" class="btn btn-primary" @click="finish">Fertig</button></div>
      </template>
    </div>

    <!-- Entsperren -->
    <div v-else-if="step === 'unlock'" class="stack">
      <p>{{ tresor.reason }}</p>
      <div v-if="hasPasskey" class="row">
        <button type="button" class="btn btn-primary" :disabled="busy" @click="unlockPasskey">Mit Passkey entsperren</button>
      </div>
      <form class="stack" @submit.prevent="unlockCode">
        <Field v-slot="f" :label="hasPasskey ? 'Oder mit dem Wiederherstellungscode' : 'Wiederherstellungscode'" hint="Vom Notfallblatt, 11 Gruppen zu 5 Zeichen">
          <input :id="f.id" v-model="code" class="input mono" autocomplete="off" spellcheck="false" autocapitalize="characters" data-testid="recovery-input" />
        </Field>
        <div class="row">
          <button type="submit" :class="['btn', hasPasskey ? '' : 'btn-primary']" :disabled="busy || !code.trim()">Entsperren</button>
          <button type="button" class="btn" @click="close">Abbrechen</button>
        </div>
      </form>
      <p class="muted small">Die Schlüssel bleiben nur in diesem Tab und werden beim Abmelden gelöscht.</p>
    </div>
  </Modal>
</template>
