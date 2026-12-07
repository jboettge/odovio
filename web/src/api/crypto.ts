// Endpunkte der Verschlüsselung (/api/v2/crypto, /api/v2/e2e) – eigener Client mit eigener Warteschlange, damit
// das Anhängen von `Odovio-Keys` an Anfragen des Haupt-Clients (Server-Schlüssel holen) nicht auf freie Plätze
// derselben Warteschlange wartet. Server: server/app/e2e_api.py, e2e_migration.py, e2e_archive.py.
import { ApiClient, type ClientOptions } from './client'
import { tokenProvider } from '../auth/oidc'

export interface ServerKey {
  kid: string
  pk: string
  not_after: string
  previous: { kid: string; pk: string }
}
export interface AccountOut {
  sub: string
  x25519_pk: string
  ed25519_pk: string
  created_at: string
}
export interface UnlockOut {
  method: 'recovery' | 'passkey' | 'device'
  cred_id: string
  blob: string
  created_at: string
}
export interface GrantOut {
  id: string
  kid: string
  recipient_sub: string
  granter_sub: string
  hpke: string
  sig: string
  created_at: string
}
export interface GrantIn {
  kid: string
  recipient_sub: string
  hpke: string
  sig: string
}
export type CryptoMode = 'plain' | 'migrating' | 'encrypted'
export interface TenantStatus {
  mode: CryptoMode
  gens: Record<string, number>
}
export interface PendingGrants {
  mode: CryptoMode
  recipients: { sub: string; name: string | null; x25519_pk: string; kids: string[] }[]
  without_keys: { sub: string; name: string | null }[]
  new_levels: string[]
}

// ---------- Umstellung (app.e2e_migration) ----------
export interface MigrationStatus {
  mode: CryptoMode
  /** offene bzw. umgestellte Einträge je Typ */
  pending: Record<string, number>
  converted: Record<string, number>
}
/** Erwartete Metadaten/Stufen des Umschlags (je Eintrag im Export, Format sonst wie /changes) */
export interface MigrationExpect {
  vehicle: string | null
  period: string | null
  detail: 'read' | 'priv' | null
  shr: string | null
  veh: boolean
}

// ---------- Archiv (app.e2e_archive) ----------
export interface ArchiveStatus {
  mode: CryptoMode
  plain_head: number | null
  candidates: number
  archived: number
  pending: number
  purged: number
}
export interface ArchiveItem {
  seq: number
  entity: string
  entity_id: string
  version: number
  data: Record<string, unknown>
  fields: Record<string, string>
  expect: {
    type: string
    id: string
    version: number
    deleted: boolean
    vehicle: string | null
    period: string | null
    parts: Record<string, string[]>
    levels: Record<string, string[]>
  }
}
export interface ArchivePage {
  items: ArchiveItem[]
  cursor: number
  has_more: boolean
  plain_head: number
}

export function cryptoClient(options: ClientOptions = {}): ApiClient {
  return new ApiClient(tokenProvider, '', undefined, { maxConcurrent: 4, retries: 2, ...options })
}

/** Client ohne `Odovio-Keys` (Schlüsselverwaltung). */
export const keyApi = cryptoClient()

const C = '/api/v2/crypto'
const enc = encodeURIComponent

export const cryptoEndpoints = {
  serverKey: () => keyApi.get<ServerKey>(`${C}/server-key`),
  account: () => keyApi.get<AccountOut>(`${C}/account`),
  putAccount: (x25519_pk: string, ed25519_pk: string) => keyApi.request<AccountOut>('PUT', `${C}/account`, { body: { x25519_pk, ed25519_pk } }),
  unlocks: () => keyApi.get<UnlockOut[]>(`${C}/account/unlocks`),
  putUnlock: (method: UnlockOut['method'], cred_id: string, blob: string) =>
    keyApi.request<UnlockOut>('PUT', `${C}/account/unlocks`, { body: { method, cred_id, blob } }),
  deleteUnlock: (method: UnlockOut['method'], cred_id: string) => keyApi.delete<unknown>(`${C}/account/unlocks/${enc(method)}?cred_id=${enc(cred_id)}`),
  userKeys: (sub: string) => keyApi.get<AccountOut>(`${C}/users/${enc(sub)}/keys`),
  status: (tenant: string) => keyApi.get<TenantStatus>(`${C}/tenants/${enc(tenant)}/status`),
  grants: (tenant: string) => keyApi.get<GrantOut[]>(`${C}/tenants/${enc(tenant)}/grants`),
  postGrants: (tenant: string, grants: GrantIn[]) => keyApi.post<{ created: number; unchanged: number }>(`${C}/tenants/${enc(tenant)}/grants`, { grants }),
  pendingGrants: (tenant: string) => keyApi.get<PendingGrants>(`${C}/tenants/${enc(tenant)}/pending-grants`),
  putInviteKeyBlob: (tenant: string, vid: string, inviteId: string, key_blob: string) =>
    keyApi.request<void>('PUT', `/api/t/${enc(tenant)}/vehicles/${enc(vid)}/invites/${enc(inviteId)}/key-blob`, { body: { key_blob } }),
}
