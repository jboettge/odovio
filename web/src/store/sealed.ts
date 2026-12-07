// Schreiben im verschlüsselten Fahrzeugbuch: Ops → signierte Umschläge (eine Stelle für alle Schreibwege,
// src/crypto/engine.encryptOps), senden; Versionskonflikt (anderes Gerät war schneller) → neu laden, neu signieren,
// einmal wiederholen. Nur dynamisch aus ./data geladen.
import { endpoints } from '../api/endpoints'
import type { SyncOp, SyncResponse } from '../api/types'
import { engine, ensureTenantKeys, tenantStatus, tresor } from '../crypto/tresor'
import { byId, load } from './data'
import { role, scoped } from './session'
import { receiptFile, storeCipher } from './uploads'
import { UserError } from '../lib/security'

const VERSION_CONFLICT = 'Versionskonflikt'

async function sealOps(tenant: string, ops: SyncOp[], frozen?: ReadonlySet<string>): Promise<SyncOp[]> {
  await ensureTenantKeys(tenant, 'Zum Speichern braucht es die Schlüssel des Fahrzeugbuchs.')
  if (tresor.waiting[tenant]) throw new UserError('Noch keine Schlüssel – das Fahrzeugbuch wartet auf Freigabe durch einen Verwalter.')
  const e = await engine()
  const gens = tresor.modes[tenant]?.gens ?? {}
  const res = await e.encryptOps(tenant, ops, {
    current: (entity, id) => byId(entity, id) as unknown as Record<string, unknown> | undefined,
    parentVehicle: (entity, id) => byId(entity, id)?.vehicle_id ?? null,
    isShareRecipient: (vehicle, sub) => `shr.${vehicle}.${sub}` in gens,
    scoped: scoped.value,
    admin: role.value === 'admin',
    userName: tresor.name,
    frozen,
    file: receiptFile,
    storeCipher,
  })
  if (res.newVehicleLevels.length) {
    // neues Fahrzeug: Schlüssel den anderen Mitgliedern zuteilen (im Hintergrund, Hinweis sichtbar)
    void tenantStatus(tenant, true)
      .then(() => e.grantPending(tenant))
      .then((r) => {
        if (r.granted.length) tresor.notice = `Schlüssel für das neue Fahrzeug an ${r.granted.map((g) => g.name).join(', ')} zugeteilt.`
      })
      .catch(() => undefined)
  }
  return res.ops
}

export async function syncSealed(tenant: string, ops: SyncOp[], frozen?: ReadonlySet<string>): Promise<SyncResponse> {
  let res = await endpoints.sync(tenant, await sealOps(tenant, ops, frozen))
  const conflicted = (r: SyncResponse['results'][number]) => r.status === 'rejected' && Boolean(r.error?.startsWith(VERSION_CONFLICT))
  if (res.results.some(conflicted)) {
    // signierte Versionen kann der Server nicht umnummerieren: neu laden, neu signieren, einmal wiederholen
    await load(tenant, { force: true }).catch(() => undefined)
    const again = new Set(res.results.filter(conflicted).map((r) => r.op_id))
    const retry = await endpoints.sync(tenant, await sealOps(tenant, ops.filter((o) => again.has(o.op_id)), frozen))
    const by = new Map(retry.results.map((r) => [r.op_id, r]))
    res = { ...retry, results: res.results.map((r) => by.get(r.op_id) ?? r) }
  }
  return res
}
