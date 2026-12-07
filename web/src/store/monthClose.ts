// Monatsabschluss im verschlüsselten Fahrzeugbuch (docs/KONZEPT-E2E.md 0.9): der Server prüft wie im Klartext,
// liefert aber nur einen Vorschlag (`sign_required`). Hier: zuerst die Fahrten mit eingefrorenen Namen, dann den
// signierten Abschluss per Sync. Ab dann sperrt der Server den Monat über die Metadaten.
import type { CloseProposal, SyncOp } from '../api/types'
import { localIsoTs, toData, uuid } from '../lib/schema'
import { all, byId, sync } from './data'

export async function signMonthClose(tenant: string, proposal: CloseProposal): Promise<void> {
  const trips: SyncOp[] = []
  const frozen = new Set<string>()
  for (const { trip_id, ...changes } of proposal.freeze) {
    const cur = byId('trip', trip_id)
    if (!cur || cur.deleted) continue
    const op: SyncOp = { op_id: uuid(), entity: 'trip', id: cur.id, action: 'upsert', base_version: cur.version, data: { ...toData('trip', cur), ...changes }, client_ts: localIsoTs() }
    frozen.add(op.op_id)
    trips.push(op)
  }
  if (trips.length) await sync(tenant, trips, { frozen })
  const p = proposal.period
  const existing = all('trip_period').find((x) => x.vehicle_id === p.vehicle_id && x.month === p.month)
  // Inhalt = Vorschlag des Servers (Zusammenfassung); toData gilt hier nicht (trip_period hat kein Formular-Schema)
  const op: SyncOp = { op_id: uuid(), entity: 'trip_period', id: existing?.id ?? uuid(), action: 'upsert', base_version: existing?.version ?? null, data: { ...p }, client_ts: localIsoTs() }
  await sync(tenant, [op])
}
