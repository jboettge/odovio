<script setup lang="ts">
// Verwaltung › Verschlüsselung: Fahrzeugbuch verschlüsseln (Umstellung), Schlüssel zuteilen, alten Verlauf
// verschlüsselt archivieren. Die Arbeit macht src/crypto/migrate.ts (dynamisch) in diesem Tab; Fortschritt nur hier.
import { computed, ref, watch } from 'vue'
import PageHeader from '../components/PageHeader.vue'
import AlertBox from '../components/AlertBox.vue'
import ConfirmDialog from '../components/ConfirmDialog.vue'
import Icon from '../components/Icon.vue'
import Loading from '../components/Loading.vue'
import { ApiError } from '../api/client'
import { cryptoEndpoints, type ArchiveStatus, type MigrationStatus, type PendingGrants } from '../api/crypto'
import { engine, requireUnlock, tenantStatus, tresor } from '../crypto/tresor'
import type { Progress } from '../crypto/migrate'
import { load as loadData } from '../store/data'
import { session, tenantName } from '../store/session'
import { errorText, notify } from '../store/toasts'
import { num } from '../lib/format'

const migrateModule = () => import('../crypto/migrate')

const loading = ref(false)
const error = ref<string | null>(null)
const migration = ref<MigrationStatus | null>(null)
const pending = ref<PendingGrants | null>(null)
const archive = ref<ArchiveStatus | null>(null)
const busy = ref<null | 'migrate' | 'abort' | 'grant' | 'archive'>(null)
const progress = ref<Progress | null>(null)
const result = ref<string | null>(null)
const confirmStart = ref(false)
const confirmArchive = ref(false)
let ctrl: AbortController | null = null

const tenant = computed(() => session.tenant ?? '')
const mode = computed(() => migration.value?.mode ?? tresor.modes[tenant.value]?.mode ?? 'plain')
const sum = (o: Record<string, number> | undefined) => Object.values(o ?? {}).reduce((a, b) => a + b, 0)
const pendingCount = computed(() => sum(migration.value?.pending))
const convertedCount = computed(() => sum(migration.value?.converted))
const MODE_LABEL = { plain: 'Nicht verschlüsselt', migrating: 'Umstellung läuft', encrypted: 'Verschlüsselt' } as const
const PHASE_LABEL: Record<Progress['phase'], string> = {
  start: 'Umstellung wird gestartet …',
  grants: 'Schlüssel werden zugeteilt …',
  convert: 'Einträge werden verschlüsselt …',
  files: 'Belegdateien werden verschlüsselt …',
  finish: 'Umstellung wird abgeschlossen …',
  archive: 'Verlauf wird archiviert …',
  done: 'Fertig',
}

async function refresh() {
  const t = tenant.value
  if (!t) return
  loading.value = true
  error.value = null
  try {
    const m = await migrateModule()
    await tenantStatus(t, true)
    migration.value = await m.migrationStatus(t)
    pending.value = migration.value.mode === 'encrypted' ? await cryptoEndpoints.pendingGrants(t) : null
    archive.value = migration.value.mode === 'encrypted' ? await m.archiveStatus(t).catch(() => null) : null
  } catch (e) {
    error.value = errorText(e)
  } finally {
    loading.value = false
  }
}
watch(tenant, () => {
  migration.value = null
  result.value = null
  void refresh()
}, { immediate: true })

const pct = computed(() => (progress.value && progress.value.total ? Math.round((progress.value.done / progress.value.total) * 100) : 0))

async function unlocked(reason: string): Promise<boolean> {
  try {
    await requireUnlock(reason)
    return true
  } catch {
    return false
  }
}

async function runMigration() {
  confirmStart.value = false
  if (!(await unlocked('Zum Verschlüsseln brauchst du deine Schlüssel.'))) return
  busy.value = 'migrate'
  error.value = null
  result.value = null
  ctrl = new AbortController()
  try {
    const m = await migrateModule()
    const r = await m.migrate(tenant.value, (p) => (progress.value = p), ctrl.signal)
    await tenantStatus(tenant.value, true)
    const parts = [`${num(r.converted)} Einträge verschlüsselt.`]
    if (r.granted.length) parts.push(`Schlüssel zugeteilt an ${r.granted.join(', ')}.`)
    if (r.waiting.length) parts.push(`Noch nicht eingerichtet: ${r.waiting.join(', ')} – sie erhalten die Schlüssel, sobald sie ihre Verschlüsselung eingerichtet haben und du das Fahrzeugbuch öffnest.`)
    result.value = parts.join(' ')
    notify('Fahrzeugbuch ist jetzt verschlüsselt.', 'ok')
    await loadData(tenant.value, { force: true }).catch(() => undefined)
  } catch (e) {
    if (e instanceof DOMException && e.name === 'AbortError') notify('Umstellung angehalten – du kannst sie später fortsetzen.', 'info')
    else error.value = migrationError(e)
  } finally {
    busy.value = null
    progress.value = null
    ctrl = null
    await refresh()
  }
}

function migrationError(e: unknown): string {
  if (e instanceof ApiError && e.status === 409) {
    const d = e.detailObject
    if (d && typeof d.message === 'string') return `${d.message}. Bitte erneut versuchen – die Umstellung setzt dort fort, wo sie stand.`
  }
  return `${errorText(e)} Die Umstellung kann fortgesetzt werden.`
}

function pause() {
  ctrl?.abort()
}

async function abort() {
  busy.value = 'abort'
  error.value = null
  try {
    await (await migrateModule()).abortMigration(tenant.value)
    await tenantStatus(tenant.value, true)
    notify('Umstellung abgebrochen – das Fahrzeugbuch ist wieder unverschlüsselt.', 'info')
  } catch (e) {
    error.value = errorText(e)
  } finally {
    busy.value = null
    await refresh()
  }
}

async function grantNow() {
  if (!(await unlocked('Zum Zuteilen brauchst du deine Schlüssel.'))) return
  busy.value = 'grant'
  error.value = null
  try {
    const e = await engine()
    await e.loadTenant(tenant.value, await tenantStatus(tenant.value, true))
    const r = await e.grantPending(tenant.value)
    notify(r.granted.length ? `Schlüssel zugeteilt an ${r.granted.map((g) => g.name).join(', ')}.` : 'Keine offenen Zuteilungen.', 'ok')
  } catch (e) {
    error.value = errorText(e)
  } finally {
    busy.value = null
    await refresh()
  }
}

async function runArchive() {
  confirmArchive.value = false
  if (!(await unlocked('Zum Archivieren brauchst du deine Schlüssel.'))) return
  busy.value = 'archive'
  error.value = null
  result.value = null
  ctrl = new AbortController()
  try {
    const n = await (await migrateModule()).archive(tenant.value, (p) => (progress.value = p), ctrl.signal)
    result.value = `${num(n)} Revisionen verschlüsselt archiviert.`
    notify('Alter Verlauf ist verschlüsselt archiviert.', 'ok')
  } catch (e) {
    if (e instanceof DOMException && e.name === 'AbortError') notify('Archivierung angehalten – du kannst sie später fortsetzen.', 'info')
    else error.value = `${errorText(e)} Die Archivierung kann fortgesetzt werden.`
  } finally {
    busy.value = null
    progress.value = null
    ctrl = null
    await refresh()
  }
}

const recipients = computed(() => pending.value?.recipients.filter((r) => r.kids.length) ?? [])
</script>

<template>
  <PageHeader title="Verschlüsselung" :subtitle="`Ende-zu-Ende-Verschlüsselung für «${tenantName}»`" eyebrow="Verwaltung" />

  <AlertBox v-if="error" kind="danger" live>{{ error }}</AlertBox>
  <AlertBox v-if="result" kind="ok" live data-testid="encryption-result">{{ result }}</AlertBox>
  <Loading v-if="loading && !migration" />

  <template v-if="migration">
    <section class="card" aria-labelledby="enc-state">
      <h2 id="enc-state" class="section-title">Stand</h2>
      <dl class="dl">
        <dt>Fahrzeugbuch</dt>
        <dd><span :class="['badge', mode === 'encrypted' ? 'badge-ok' : mode === 'migrating' ? 'badge-warn' : 'badge-outline']" data-testid="encryption-mode"><Icon v-if="mode === 'encrypted'" name="lock" size="sm" />{{ MODE_LABEL[mode] }}</span></dd>
        <dt>Dein Tresor</dt>
        <dd>
          <template v-if="tresor.state === 'unlocked'">Entsperrt (nur in diesem Tab)</template>
          <template v-else-if="tresor.state === 'none'">Noch nicht eingerichtet</template>
          <template v-else>Gesperrt</template>
        </dd>
      </dl>
    </section>

    <!-- Umstellung -->
    <section v-if="mode !== 'encrypted'" class="card" aria-labelledby="enc-migrate">
      <h2 id="enc-migrate" class="section-title">Fahrzeugbuch verschlüsseln</h2>
      <p>Danach sieht der Server nur noch Chiffrat. Mitglieder lesen und schreiben mit ihren eigenen Schlüsseln; wer noch keine Verschlüsselung eingerichtet hat, erhält die Schlüssel, sobald sie oder er das nachholt.</p>
      <ul class="muted small">
        <li>Während der Umstellung ist das Fahrzeugbuch schreibgeschützt. Lass diesen Tab offen.</li>
        <li>Bricht die Umstellung ab (Netz, Tab geschlossen), setzt du sie hier fort.</li>
        <li>Abbrechen geht nur, solange noch nichts umgestellt ist.</li>
        <li>Der bisherige Verlauf bleibt vorerst unverschlüsselt im Journal – den archivierst du danach separat.</li>
      </ul>
      <p v-if="mode === 'migrating'" class="small">Umgestellt: {{ num(convertedCount) }} · offen: {{ num(pendingCount) }}</p>
      <p v-else class="small">Einträge: {{ num(pendingCount) }}</p>

      <div v-if="busy === 'migrate' && progress" class="stack" aria-live="polite">
        <progress class="progress" :value="progress.done" :max="progress.total || 1" aria-label="Fortschritt der Umstellung" />
        <p class="small" data-testid="encryption-progress">{{ PHASE_LABEL[progress.phase] }} {{ num(progress.done) }} / {{ num(progress.total) }} ({{ pct }} %)</p>
      </div>

      <div class="row">
        <button v-if="busy === 'migrate'" type="button" class="btn" @click="pause">Anhalten</button>
        <template v-else>
          <button type="button" class="btn btn-primary" :disabled="busy !== null" data-testid="encryption-start" @click="mode === 'migrating' ? runMigration() : (confirmStart = true)">
            <Icon name="lock" size="sm" />{{ mode === 'migrating' ? 'Umstellung fortsetzen' : 'Verschlüsselung starten' }}
          </button>
          <button v-if="mode === 'migrating' && convertedCount === 0" type="button" class="btn" :disabled="busy !== null" @click="abort">Umstellung abbrechen</button>
        </template>
      </div>
    </section>

    <!-- Zuteilungen -->
    <section v-if="mode === 'encrypted' && pending" class="card" aria-labelledby="enc-grants">
      <h2 id="enc-grants" class="section-title">Schlüssel der Mitglieder</h2>
      <p v-if="!recipients.length && !pending.without_keys.length" class="muted">Alle Mitglieder und Freigabe-Empfänger haben ihre Schlüssel.</p>
      <template v-if="recipients.length">
        <p>Warten auf Schlüssel: {{ recipients.map((r) => r.name || r.sub).join(', ') }}</p>
        <div class="row">
          <button type="button" class="btn btn-primary" :disabled="busy !== null" @click="grantNow">Jetzt zuteilen</button>
        </div>
      </template>
      <template v-if="pending.without_keys.length">
        <p class="small">Noch nicht eingerichtet (erhalten die Schlüssel automatisch, wenn du das Fahrzeugbuch danach öffnest):</p>
        <ul class="small" data-testid="encryption-without-keys">
          <li v-for="p in pending.without_keys" :key="p.sub">{{ p.name || p.sub }}</li>
        </ul>
      </template>
    </section>

    <!-- Archiv -->
    <section v-if="mode === 'encrypted' && archive && archive.plain_head !== null" class="card" aria-labelledby="enc-archive">
      <h2 id="enc-archive" class="section-title">Alten Verlauf verschlüsselt archivieren</h2>
      <p>Die Revisionen aus der Zeit vor der Verschlüsselung liegen noch im Klartext im Journal. Hier verschlüsselst du sie mit den Schlüsseln des Fahrzeugbuchs; der Server prüft jede Revision exakt gegen das Original.</p>
      <p class="small">Revisionen: {{ num(archive.candidates) }} · archiviert: {{ num(archive.archived) }} · offen: {{ num(archive.pending) }}<template v-if="archive.purged"> · bereinigt: {{ num(archive.purged) }}</template></p>

      <div v-if="busy === 'archive' && progress" class="stack" aria-live="polite">
        <progress class="progress" :value="progress.done" :max="progress.total || 1" aria-label="Fortschritt der Archivierung" />
        <p class="small" data-testid="archive-progress">{{ PHASE_LABEL[progress.phase] }} {{ num(progress.done) }} / {{ num(progress.total) }} ({{ pct }} %)</p>
      </div>

      <div class="row">
        <button v-if="busy === 'archive'" type="button" class="btn" @click="pause">Anhalten</button>
        <button v-else-if="archive.pending > 0" type="button" class="btn btn-primary" :disabled="busy !== null" data-testid="archive-start" @click="confirmArchive = true">Verlauf archivieren</button>
      </div>
      <AlertBox v-if="archive.pending === 0 && archive.archived > 0" kind="info" title="Klartext bereinigen" data-testid="archive-done">
        <p>Alle Revisionen sind verschlüsselt archiviert. Der Klartext im Journal bleibt, bis der Betrieb ihn mit deiner Freigabe bereinigt (separater Schritt, siehe Betriebsanleitung «Archiv bereinigen», docs/BETRIEB-ARCHIV.md).</p>
      </AlertBox>
    </section>
  </template>

  <ConfirmDialog :open="confirmStart" title="Fahrzeugbuch verschlüsseln?" confirm-label="Verschlüsselung starten" @close="confirmStart = false" @confirm="runMigration">
    <p>Das Fahrzeugbuch «{{ tenantName }}» wird verschlüsselt. Während der Umstellung kann niemand speichern. Ist ein Eintrag umgestellt, gibt es keinen Weg zurück zum Klartext.</p>
  </ConfirmDialog>
  <ConfirmDialog :open="confirmArchive" title="Verlauf archivieren?" confirm-label="Archivieren" @close="confirmArchive = false" @confirm="runArchive">
    <p>Alle Klartext-Revisionen werden verschlüsselt archiviert. Das kann bei grossen Fahrzeugbüchern einige Minuten dauern; lass diesen Tab offen.</p>
  </ConfirmDialog>
</template>
