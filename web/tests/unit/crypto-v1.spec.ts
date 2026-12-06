// @vitest-environment node
// odovio-v1 gegen die Testvektoren (docs/crypto/vectors-v1.json) und Negativfälle – wie server/tests/test_crypto_v1.py,
// dazu Zufalls-Rundläufe. Alles zweimal: mit WebCrypto-X25519/Ed25519 und mit dem JS-Fallback (WebCrypto-Kurven
// simuliert nicht verfügbar). Node-Umgebung statt jsdom: WebCrypto und Uint8Array aus demselben Realm.
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'
import V from '../../../docs/crypto/vectors-v1.json'
import type { Envelope } from '../../src/crypto/v1'

type C = typeof import('../../src/crypto/v1')

const X = (h: string): Uint8Array<ArrayBuffer> => Uint8Array.from(h.match(/../g) ?? [], (b) => parseInt(b, 16))
const hex = (b: Uint8Array): string => Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('')
const env = (e: unknown): Envelope => structuredClone(e) as Envelope
const td = new TextDecoder()

/** WebCrypto ohne X25519/Ed25519 (ältere Browser): Import dieser Schlüssel schlägt fehl. */
function hideNativeCurves(): void {
  const subtle = globalThis.crypto.subtle
  const orig = subtle.importKey.bind(subtle) as (...a: unknown[]) => Promise<CryptoKey>
  vi.spyOn(subtle, 'importKey').mockImplementation(((...args: unknown[]) => {
    const alg = args[2]
    const name = typeof alg === 'string' ? alg : (alg as { name?: string }).name
    if (name === 'X25519' || name === 'Ed25519') {
      return Promise.reject(new DOMException('nicht unterstützt', 'NotSupportedError'))
    }
    return orig(...args)
  }) as typeof subtle.importKey)
}

/** Erwartet einen CryptoError mit fester, kurzer Meldung (keine Schlüssel/Klartexte). */
async function rejects(c: C, p: Promise<unknown> | (() => unknown)): Promise<string> {
  try {
    await (typeof p === 'function' ? p() : p)
  } catch (e) {
    expect(e).toBeInstanceOf(c.CryptoError)
    const msg = (e as Error).message
    expect(msg).toMatch(/^[A-Za-zÄÖÜäöüß -]{4,40}$/)
    return msg
  }
  throw new Error('kein Fehler')
}

const modes = [
  { mode: 'WebCrypto', hide: false, expected: 'webcrypto' },
  { mode: 'JS-Fallback', hide: true, expected: 'js' },
] as const

describe.each(modes)('odovio-v1 ($mode)', ({ hide, expected }) => {
  let c: C

  beforeAll(async () => {
    vi.resetModules()
    if (hide) hideNativeCurves()
    c = await import('../../src/crypto/v1')
    // Erkennung wird je Modulinstanz einmal gemacht und gemerkt
    expect(await c.curveBackend()).toEqual({ x25519: expected, ed25519: expected })
  })
  beforeEach(() => {
    if (hide) hideNativeCurves()
  })

  it('Framing und base64url', async () => {
    const t0 = V.T[0]!
    expect(hex(c.T(...(t0.items ?? [])))).toBe(t0.hex)
    const t1 = V.T[1]!
    expect(hex(c.T(...(t1.items_hex ?? []).map(X)))).toBe(t1.hex)
    for (const v of V.b64.valid) {
      expect(c.b64(X(v.hex))).toBe(v.b64)
      expect(hex(c.unb64(v.b64))).toBe(v.hex)
    }
    for (const bad of V.b64.invalid) await rejects(c, () => c.unb64(bad))
    await rejects(c, () => c.unb64(42 as unknown as string))
    await rejects(c, () => c.T(-1))
    await rejects(c, () => c.T(1.5))
  })

  it('Bausteine: HKDF, AES-GCM, Kontoschlüssel, Ed25519', async () => {
    const k = V.hkdf[0]!
    expect(k.salt).toBe('')
    expect(hex(await c.hkdf(X(k.ikm), X(k.info)))).toBe(k.okm)
    for (const a of V.aead) {
      const blob = await c.seal(X(a.key), X(a.pt), X(a.aad), X(a.nonce))
      expect(hex(blob)).toBe(a.blob)
      expect(hex(await c.open(X(a.key), blob, X(a.aad)))).toBe(a.pt)
      const bad = blob.slice()
      bad[bad.length - 1]! ^= 1
      expect(await rejects(c, c.open(X(a.key), bad, X(a.aad)))).toBe('Entschlüsselung fehlgeschlagen')
      await rejects(c, c.open(X(a.key), blob, X(a.aad + '00')))
      await rejects(c, c.open(X(a.key), blob.subarray(0, 27), X(a.aad)))
    }
    await rejects(c, c.seal(new Uint8Array(16), new Uint8Array(), new Uint8Array()))
    await rejects(c, c.seal(new Uint8Array(32), new Uint8Array(), new Uint8Array(), new Uint8Array(8)))

    const acct = V.account
    const ak = c.AccountKeys.fromBundle(X(acct.akb))
    expect(hex(ak.x25519Sk)).toBe(acct.x25519_sk)
    expect(hex(ak.ed25519Seed)).toBe(acct.ed25519_seed)
    expect(hex(await ak.x25519Pk())).toBe(acct.x25519_pk)
    expect(hex(await ak.ed25519Pk())).toBe(acct.ed25519_pk)
    expect(hex(await c.sign(ak.ed25519Seed, X(acct.msg)))).toBe(acct.sig)
    await c.verify(await ak.ed25519Pk(), X(acct.msg), X(acct.sig))
    expect(await rejects(c, c.verify(await ak.ed25519Pk(), X(acct.msg + '21'), X(acct.sig)))).toBe('Signatur ungültig')
    await rejects(c, c.verify(await ak.ed25519Pk(), X(acct.msg), X(acct.sig).subarray(0, 63)))
    await rejects(c, c.verify(new Uint8Array(31), X(acct.msg), X(acct.sig)))
    await rejects(c, () => c.AccountKeys.fromBundle(new Uint8Array(63)))
  })

  it('Wiederherstellungscode und Entsperren', async () => {
    const r = V.recovery
    expect(await c.recoveryEncode(X(r.rk))).toBe(r.code)
    for (const s of r.decode_ok) expect(hex(await c.recoveryDecode(s))).toBe(r.rk)
    for (const s of r.decode_fail) expect(await rejects(c, c.recoveryDecode(s))).toBe('Code falsch')
    for (const u of V.unlock) {
      const args = [X(u.secret), u.method, u.sub, u.cred_id] as const
      expect(hex(await c.unlockKey(X(u.secret), u.method, u.sub))).toBe(u.uwk)
      expect(hex(await c.wrapAccount(X(u.akb), ...args, X(u.nonce)))).toBe(u.blob)
      expect(hex(await c.unwrapAccount(X(u.blob), ...args))).toBe(u.akb)
      // anderes Konto, andere Methode, andere Credential-ID
      await rejects(c, c.unwrapAccount(X(u.blob), X(u.secret), u.method, u.sub + 'x', u.cred_id))
      await rejects(c, c.unwrapAccount(X(u.blob), X(u.secret), u.method, u.sub, u.cred_id + 'x'))
      await rejects(c, c.unwrapAccount(X(u.blob), X(u.secret), u.method === 'device' ? 'passkey' : 'device', u.sub, u.cred_id))
    }
    expect(hex(c.PRF_SALT)).toBe(V.prf_salt)
    expect(hex(await c.sha256(new TextEncoder().encode('odovio-v1 prf salt')))).toBe(V.prf_salt)
  })

  it('Zuteilung (Grant) und Einladung', async () => {
    const g = V.grant
    const lk = await c.grantOpen(X(g.recipient_x25519_sk), g.tenant, g.kid, g.recipient_sub, X(g.hpke))
    expect(hex(lk)).toBe(g.lk)
    await rejects(c, c.grantOpen(X(g.recipient_x25519_sk), g.tenant, g.kid + 'x', g.recipient_sub, X(g.hpke)))
    await rejects(c, c.grantOpen(X(g.recipient_x25519_sk), g.tenant, g.kid, g.granter_sub, X(g.hpke)))
    await rejects(c, c.grantOpen(X(g.recipient_x25519_sk), g.tenant, g.kid, g.recipient_sub, X(g.hpke).subarray(0, 47)))
    const si = c.grantSigInput(g.tenant, g.kid, g.recipient_sub, X(g.recipient_x25519_pk), g.granter_sub, X(g.hpke))
    expect(hex(si)).toBe(g.sig_input)
    await c.verify(X(g.granter_ed25519_pk), si, X(g.sig))
    await rejects(c, c.verify(X(g.granter_ed25519_pk), si.subarray(1), X(g.sig)))

    const i = V.invite
    const pairs = i.keys.map((k) => [k.kid, X(k.lk)] as const)
    expect(hex(await c.inviteSeal(X(i.secret), i.tenant, i.invite_id, pairs, X(i.nonce)))).toBe(i.blob)
    const opened = await c.inviteOpen(c.unb64(i.secret_b64), i.tenant, i.invite_id, X(i.blob))
    expect(opened.map(([k, v]) => [k, hex(v)])).toEqual(i.keys.map((k) => [k.kid, k.lk]))
    await rejects(c, c.inviteOpen(X(i.secret), i.tenant, 'inv-0002', X(i.blob)))
  })

  it('Einträge: Signatur, Teile öffnen, Negativfälle, deterministischer Nachbau', async () => {
    const r = V.record
    const e = env(r.envelope)
    const pk = X(r.author_ed25519_pk)
    expect(hex(c.recSigInput(e))).toBe(r.sig_input)
    await c.verifyRecord(e, pk)
    const lks = new Map(Object.entries(r.level_keys).map(([k, v]) => [k, X(v)]))
    expect(td.decode(await c.openPart(e, 'core', { levelKeys: lks }))).toBe(r.expect.core)
    expect(td.decode(await c.openPart(e, 'detail', { levelKeys: lks }))).toBe(r.expect.detail)
    const account = { sub: r.account_sub, x25519Sk: X(r.account_x25519_sk) }
    expect(td.decode(await c.openPart(e, 'detail', { account }))).toBe(r.expect.detail)
    // Freigabe-Empfänger ohne Stufe read: core nur mit veh-Schlüssel
    expect(await rejects(c, c.openPart(e, 'core', { account }))).toBe('Kein passender Schlüssel')
    await rejects(c, c.verifyRecord(env(r.fail_signature), pk))
    await rejects(c, c.openPart(env(r.fail_open_core), 'core', { levelKeys: lks }))
    // weitere Negativfälle
    expect(await rejects(c, c.openPart(e, 'gibtsnicht', { levelKeys: lks }))).toBe('Teil fehlt')
    await rejects(c, c.openPart(e, 'toString', { levelKeys: lks }))
    await rejects(c, c.openPart(e, 'core', { account: { ...account, sub: r.account_sub + 'x' } }))
    await rejects(c, c.verifyRecord({ ...e, version: 4 }, pk))
    await rejects(c, c.verifyRecord({ ...e, deleted: true }, pk))
    await rejects(c, c.verifyRecord({ ...e, v: 2 } as unknown as Envelope, pk))
    await rejects(c, c.verifyRecord({ ...e, version: -1 }, pk))
    await rejects(c, c.verifyRecord(e, X(V.grant.granter_ed25519_pk)))
    const wrongDek = env(r.envelope)
    wrongDek.parts.core!.ct = wrongDek.parts.detail!.ct
    await rejects(c, c.verifyRecord(wrongDek, pk))

    // Deterministisch nachbauen (ohne HPKE-Wrap): gleiche Chiffrate
    const kidVeh = [...lks.keys()].find((k) => k.includes('/veh.'))!
    const coreWrap = e.parts.core!.wraps[0] as { n: string }
    const again = await c.sealRecord({
      tenant: e.tenant,
      type: 'trip',
      id: e.id,
      version: 3,
      deleted: false,
      vehicle: e.vehicle,
      period: '2026-12',
      parts: { core: new TextEncoder().encode(r.expect.core) },
      wraps: { core: [{ kind: 'lk', kid: kidVeh, key: lks.get(kidVeh)! }] },
      author: e.author,
      authorSeed: new Uint8Array(32),
      deks: { core: X(r.deks.core) },
      nonces: { core: c.unb64(e.parts.core!.n), [`core:${kidVeh}`]: c.unb64(coreWrap.n) },
    })
    expect(again.parts.core).toEqual(e.parts.core)
  })

  it('Schlüssel an den Server (Odovio-Keys)', async () => {
    const q = V.request_keys
    const keys = new Map([[q.srv_kid, X(q.server_sk)]])
    const got = await c.requestKeysOpen(q.header, keys, q.tenant, q.sub, q.now)
    expect([...got].map(([k, v]) => [k, hex(v)])).toEqual(q.keys.map((k) => [k.kid, k.lk]))
    for (const now of q.fail_now) {
      expect(await rejects(c, c.requestKeysOpen(q.header, keys, q.tenant, q.sub, now))).toBe('Ablauf ungültig')
    }
    await rejects(c, c.requestKeysOpen(q.header, keys, q.tenant, q.fail_sub, q.now))
    const blob = q.header.split('.').slice(1).join('.')
    expect(await rejects(c, c.requestKeysOpen(`srv-unbekannt.${blob}`, keys, q.tenant, q.sub, q.now))).toBe(
      'Serverschlüssel unbekannt',
    )
    await rejects(c, c.requestKeysOpen(blob, keys, q.tenant, q.sub, q.now))
    await rejects(c, c.requestKeysOpen(q.header, keys, q.tenant + 'x', q.sub, q.now))
    await rejects(c, c.requestKeysOpen(`${q.header}=`, keys, q.tenant, q.sub, q.now))
  })

  it('Rundlauf: Konto, Code, Zuteilung, Einladung (zufällig)', async () => {
    const a = c.AccountKeys.generate()
    expect(c.AccountKeys.fromBundle(a.bundle).bundle).toEqual(a.bundle)
    const rk = c.randomBytes(32)
    expect(await c.recoveryDecode(await c.recoveryEncode(rk))).toEqual(rk)
    for (const [method, secret, credId] of [
      ['recovery', rk, ''],
      ['passkey', c.randomBytes(32), c.b64(c.randomBytes(16))],
      ['device', c.randomBytes(32), 'pair-7'],
    ] as const) {
      const blob = await c.wrapAccount(a.bundle, secret, method, 's-1', credId)
      expect(blob.length).toBe(12 + 64 + 16)
      expect(c.AccountKeys.fromBundle(await c.unwrapAccount(blob, secret, method, 's-1', credId)).bundle).toEqual(a.bundle)
      await rejects(c, c.unwrapAccount(blob, c.randomBytes(32), method, 's-1', credId))
    }
    // zwei Wraps desselben Inhalts unterscheiden sich (zufällige Nonce)
    expect(await c.wrapAccount(a.bundle, rk, 'recovery', 's')).not.toEqual(await c.wrapAccount(a.bundle, rk, 'recovery', 's'))
    for (let n = 0; n < 20; n++) {
      const k = c.randomBytes(32)
      const code = await c.recoveryEncode(k)
      const groups = code.split('-')
      expect(groups).toHaveLength(11)
      for (const g of groups) expect(g).toMatch(/^[0-9A-HJKMNP-TV-Z]{5}$/)
      expect(await c.recoveryDecode(code.toLowerCase().replace(/-/g, ' '))).toEqual(k)
    }

    // Zuteilung: Verwalter signiert, Empfänger öffnet
    const recipient = c.AccountKeys.generate()
    const granter = c.AccountKeys.generate()
    const lk = c.randomBytes(32)
    const keyId = c.kid('t-1', 'read', 2)
    expect(keyId).toBe('t-1/read/2')
    await rejects(c, () => c.kid('t-1', 'read', 0))
    const hpke = await c.grantSeal(await recipient.x25519Pk(), 't-1', keyId, 'r-sub', lk)
    expect(hpke.length).toBe(32 + 32 + 16)
    const sig = await c.sign(
      granter.ed25519Seed,
      c.grantSigInput('t-1', keyId, 'r-sub', await recipient.x25519Pk(), 'g-sub', hpke),
    )
    await c.verify(await granter.ed25519Pk(), c.grantSigInput('t-1', keyId, 'r-sub', await recipient.x25519Pk(), 'g-sub', hpke), sig)
    expect(await c.grantOpen(recipient.x25519Sk, 't-1', keyId, 'r-sub', hpke)).toEqual(lk)
    await rejects(c, c.grantOpen(granter.x25519Sk, 't-1', keyId, 'r-sub', hpke))

    // Einladung
    const is = c.randomBytes(32)
    const pairs = [[keyId, lk], ['t-1/veh.v1/1', c.randomBytes(32)]] as const
    const inv = await c.inviteSeal(is, 't-1', 'inv-9', pairs)
    expect(await c.inviteOpen(is, 't-1', 'inv-9', inv)).toEqual(pairs.map(([k, v]) => [k, v]))
    await rejects(c, c.inviteOpen(is, 't-2', 'inv-9', inv))
    await rejects(c, () => c.keysEncode([['x', new Uint8Array(31)]]))
    const encoded = c.keysEncode(pairs)
    expect(c.keysDecode(encoded.subarray(0, 50))).toEqual([[keyId, lk]])
    await rejects(c, () => c.keysDecode(encoded.subarray(0, 49)))
    await rejects(c, () => c.keysDecode(encoded.subarray(0, 52)))
    await rejects(c, () => c.keysDecode(c.T('kid', new Uint8Array(31))))
  })

  it('Rundlauf: Eintrag mit Stufenschlüssel und Konto-Wrap (zufällig)', async () => {
    const author = c.AccountKeys.generate()
    const reader = c.AccountKeys.generate()
    const lkVeh = c.randomBytes(32)
    const lkRead = c.randomBytes(32)
    const kVeh = 't-1/veh.v-1/1'
    const kRead = 't-1/read/1'
    const core = '{"km_start":1,"km_end":12}'
    const detail = '{"purpose":"Kunde Bern","category":"business"}'
    const e = await c.sealRecord({
      tenant: 't-1',
      type: 'trip',
      id: 'rec-1',
      version: 0,
      deleted: false,
      vehicle: 'v-1',
      period: null,
      parts: { detail: new TextEncoder().encode(detail), core: new TextEncoder().encode(core) },
      wraps: {
        core: [{ kind: 'lk', kid: kVeh, key: lkVeh }],
        detail: [
          { kind: 'lk', kid: kRead, key: lkRead },
          { kind: 'acct', sub: 'a-sub', publicKey: await author.x25519Pk() },
        ],
      },
      author: 'a-sub',
      authorSeed: author.ed25519Seed,
    })
    expect(e.v).toBe(1)
    expect(Object.keys(e.parts)).toEqual(['detail', 'core'])
    // Umschlag übersteht JSON (API)
    const wire = JSON.parse(JSON.stringify(e)) as Envelope
    await c.verifyRecord(wire, await author.ed25519Pk())
    await rejects(c, c.verifyRecord(wire, await reader.ed25519Pk()))
    const levelKeys = new Map([
      [kVeh, lkVeh],
      [kRead, lkRead],
    ])
    expect(td.decode(await c.openPart(wire, 'core', { levelKeys }))).toBe(core)
    expect(td.decode(await c.openPart(wire, 'detail', { levelKeys }))).toBe(detail)
    expect(td.decode(await c.openPart(wire, 'detail', { account: { sub: 'a-sub', x25519Sk: author.x25519Sk } }))).toBe(detail)
    await rejects(c, c.openPart(wire, 'detail', { account: { sub: 'a-sub', x25519Sk: reader.x25519Sk } }))
    await rejects(c, c.openPart(wire, 'core', { levelKeys: new Map([[kRead, lkRead]]) }))
    await rejects(c, c.openPart(wire, 'core', { levelKeys: new Map([[kVeh, lkRead]]) }))
    // wraps sind nicht signiert: vertauschter Wrap → Signatur gültig, Entschlüsseln scheitert
    const swapped = structuredClone(wire)
    swapped.parts.core!.wraps = [{ ...(swapped.parts.detail!.wraps[0] as object), kid: kVeh } as never]
    await c.verifyRecord(swapped, await author.ed25519Pk())
    await rejects(c, c.openPart(swapped, 'core', { levelKeys }))
    // Metadaten sind signiert
    await rejects(c, c.verifyRecord({ ...wire, period: '2026-12' }, await author.ed25519Pk()))
    await rejects(c, c.verifyRecord({ ...wire, vehicle: null }, await author.ed25519Pk()))
    await rejects(c, c.verifyRecord({ ...wire, author: 'x', tenant: 't-2' }, await author.ed25519Pk()))
  })

  it('Rundlauf: Odovio-Keys mit dem Serverschlüssel der Vektoren', async () => {
    const q = V.request_keys
    const now = 1_800_000_000
    const pairs = [[`${q.tenant}/read/1`, c.randomBytes(32)], [`${q.tenant}/priv/3`, c.randomBytes(32)]] as const
    const header = await c.requestKeysSeal(X(q.server_pk), q.srv_kid, q.tenant, q.sub, now + 300, pairs)
    expect(header.startsWith(`${q.srv_kid}.`)).toBe(true)
    expect(header).toMatch(/^[A-Za-z0-9-]+\.[A-Za-z0-9_-]+$/)
    const keys = new Map([[q.srv_kid, X(q.server_sk)]])
    for (const t of [now, now + 300]) {
      expect([...(await c.requestKeysOpen(header, keys, q.tenant, q.sub, t))]).toEqual(pairs.map(([k, v]) => [k, v]))
    }
    await rejects(c, c.requestKeysOpen(header, keys, q.tenant, q.sub, now - 1))
    await rejects(c, c.requestKeysOpen(header, keys, q.tenant, q.sub, now + 301))
    await rejects(c, c.requestKeysOpen(header, keys, q.tenant, q.fail_sub, now))
    await rejects(c, c.requestKeysOpen(header, new Map([[q.srv_kid, X(V.grant.recipient_x25519_sk)]]), q.tenant, q.sub, now))
    // leere Schlüsselliste ist erlaubt
    const empty = await c.requestKeysSeal(X(q.server_pk), q.srv_kid, q.tenant, q.sub, now, [])
    expect((await c.requestKeysOpen(empty, keys, q.tenant, q.sub, now)).size).toBe(0)
  })
})

describe('Lazy-Loading', () => {
  it('lädt das Modul einmal und liefert dieselbe Instanz', async () => {
    const { loadCryptoV1 } = await import('../../src/crypto')
    const [a, b] = await Promise.all([loadCryptoV1(), loadCryptoV1()])
    expect(a).toBe(b)
    expect(typeof a.sealRecord).toBe('function')
  })
})
