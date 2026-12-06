// Bausteine odovio-v1 (docs/KRYPTO-SPEC.md, Kap. 1): AES-256-GCM, HKDF-SHA256, SHA-256, HPKE (RFC 9180, Base,
// DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM), Ed25519, Zufall.
//
// WebCrypto (`crypto.subtle`) für AES-GCM, HKDF, SHA-256 und – wenn der Browser sie korrekt kann – X25519/Ed25519.
// Ob X25519/Ed25519 nativ gehen, wird je Algorithmus einmal mit einem Known-Answer-Test (RFC 7748 / RFC 8032)
// geprüft; sonst werden die reinen JS-Implementierungen (`@noble/curves`, `@hpke/dhkem-x25519`) erst bei Bedarf
// nachgeladen (eigener Chunk). HPKE selbst: `@hpke/core` (Schlüsselplan, Kontext; AEAD/KDF über WebCrypto).
// Zufall nur über `crypto.getRandomValues`.
import { Aes256Gcm, CipherSuite, DhkemX25519HkdfSha256, HkdfSha256 } from '@hpke/core'
import { CryptoError } from './errors'
import { type Bytes, concat, copy, equalBytes, unb64 } from './encoding'

export const NONCE_LEN = 12
export const KEY_LEN = 32
export const TAG_LEN = 16
export const HPKE_ENC_LEN = 32

function subtle(): SubtleCrypto {
  const s = globalThis.crypto?.subtle
  if (!s) throw new CryptoError('WebCrypto nicht verfügbar')
  return s
}

export function randomBytes(n: number): Bytes {
  const out = new Uint8Array(n)
  // getRandomValues füllt höchstens 65536 Byte je Aufruf
  for (let i = 0; i < n; i += 65536) globalThis.crypto.getRandomValues(out.subarray(i, Math.min(n, i + 65536)))
  return out
}

export async function sha256(data: Uint8Array): Promise<Bytes> {
  return new Uint8Array(await subtle().digest('SHA-256', copy(data)))
}

/** HKDF-SHA256 (RFC 5869), 32 Byte Ausgabe. Leeres Salt = HashLen Null-Bytes (wie RFC 5869). */
export async function hkdf(ikm: Uint8Array, info: Uint8Array, salt: Uint8Array = new Uint8Array()): Promise<Bytes> {
  const s = subtle()
  const key = await s.importKey('raw', copy(ikm), 'HKDF', false, ['deriveBits'])
  const bits = await s.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: copy(salt), info: copy(info) }, key, KEY_LEN * 8)
  return new Uint8Array(bits)
}

function aesKey(key: Uint8Array, usage: 'encrypt' | 'decrypt'): Promise<CryptoKey> {
  return subtle().importKey('raw', copy(key), { name: 'AES-GCM' }, false, [usage])
}

/** AES-256-GCM → nonce ‖ ct ‖ tag. Nonce zufällig (12 Byte); explizit nur für Testvektoren. */
export async function seal(key: Uint8Array, plaintext: Uint8Array, aad: Uint8Array, nonce?: Uint8Array): Promise<Bytes> {
  if (key.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
  const n = nonce !== undefined ? copy(nonce) : randomBytes(NONCE_LEN)
  if (n.length !== NONCE_LEN) throw new CryptoError('Nonce-Länge ungültig')
  const ct = await subtle().encrypt(
    { name: 'AES-GCM', iv: n, additionalData: copy(aad), tagLength: TAG_LEN * 8 },
    await aesKey(key, 'encrypt'),
    copy(plaintext),
  )
  return concat(n, new Uint8Array(ct))
}

/** Gegenstück zu `seal`: nonce ‖ ct ‖ tag → Klartext; falscher Tag/Schlüssel/aad → CryptoError. */
export async function open(key: Uint8Array, blob: Uint8Array, aad: Uint8Array): Promise<Bytes> {
  if (key.length !== KEY_LEN || blob.length < NONCE_LEN + TAG_LEN) throw new CryptoError('Länge ungültig')
  try {
    const pt = await subtle().decrypt(
      { name: 'AES-GCM', iv: copy(blob.subarray(0, NONCE_LEN)), additionalData: copy(aad), tagLength: TAG_LEN * 8 },
      await aesKey(key, 'decrypt'),
      copy(blob.subarray(NONCE_LEN)),
    )
    return new Uint8Array(pt)
  } catch {
    throw new CryptoError('Entschlüsselung fehlgeschlagen')
  }
}

// ---------- X25519 / Ed25519: nativ oder Fallback ----------
const hex = (s: string): Bytes => {
  const out = new Uint8Array(s.length / 2)
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(2 * i, 2 * i + 2), 16)
  return out
}
// PKCS#8-Präfixe (RFC 8410) für rohe 32-Byte-Schlüssel – WebCrypto importiert private OKP-Schlüssel nicht als «raw».
const PKCS8_X25519 = hex('302e020100300506032b656e04220420')
const PKCS8_ED25519 = hex('302e020100300506032b657004220420')
// Known-Answer-Tests: RFC 7748 §6.1 (Alice) und RFC 8032 §7.1 (Test 1, leere Nachricht)
const KAT_X_SK = hex('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a')
const KAT_X_PK = hex('8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a')
const KAT_ED_SEED = hex('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')
const KAT_ED_PK = hex('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a')
const KAT_ED_SIG = hex(
  'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
)

async function publicFromJwk(key: CryptoKey): Promise<Bytes> {
  const jwk = await subtle().exportKey('jwk', key)
  if (typeof jwk.x !== 'string') throw new CryptoError('Schlüssel ungültig')
  return unb64(jwk.x)
}

const native = {
  async x25519Public(sk: Uint8Array): Promise<Bytes> {
    const key = await subtle().importKey('pkcs8', concat(PKCS8_X25519, sk), { name: 'X25519' }, true, ['deriveBits'])
    return publicFromJwk(key)
  },
  edPrivate(seed: Uint8Array, extractable = false): Promise<CryptoKey> {
    return subtle().importKey('pkcs8', concat(PKCS8_ED25519, seed), { name: 'Ed25519' }, extractable, ['sign'])
  },
  async ed25519Public(seed: Uint8Array): Promise<Bytes> {
    return publicFromJwk(await native.edPrivate(seed, true))
  },
  async sign(seed: Uint8Array, msg: Uint8Array): Promise<Bytes> {
    return new Uint8Array(await subtle().sign({ name: 'Ed25519' }, await native.edPrivate(seed), copy(msg)))
  },
  async verify(pk: Uint8Array, msg: Uint8Array, sig: Uint8Array): Promise<boolean> {
    const key = await subtle().importKey('raw', copy(pk), { name: 'Ed25519' }, false, ['verify'])
    return subtle().verify({ name: 'Ed25519' }, key, copy(sig), copy(msg))
  },
}

/** Einmal je Sitzung: geht der Algorithmus nativ und liefert er das erwartete Ergebnis? */
function probe(test: () => Promise<boolean>): () => Promise<boolean> {
  let p: Promise<boolean> | undefined
  return () => (p ??= test().catch(() => false))
}
const nativeX25519 = probe(async () => equalBytes(await native.x25519Public(KAT_X_SK), KAT_X_PK))
const nativeEd25519 = probe(
  async () =>
    equalBytes(await native.ed25519Public(KAT_ED_SEED), KAT_ED_PK) &&
    equalBytes(await native.sign(KAT_ED_SEED, new Uint8Array()), KAT_ED_SIG) &&
    (await native.verify(KAT_ED_PK, new Uint8Array(), KAT_ED_SIG)),
)

/** Lädt den Fallback einmal (eigener Chunk); bei Ladefehler beim nächsten Aufruf erneut versuchen. */
function lazy<M>(load: () => Promise<M>): () => Promise<M> {
  let p: Promise<M> | undefined
  return () =>
    (p ??= load().catch((e: unknown) => {
      p = undefined
      throw e
    }))
}
const noble = lazy(() => import('@noble/curves/ed25519.js'))
const hpkeX25519Js = lazy(() => import('@hpke/dhkem-x25519'))

/** Welche Implementierung X25519/Ed25519 ausführt (Diagnose, Tests). */
export async function curveBackend(): Promise<{ x25519: 'webcrypto' | 'js'; ed25519: 'webcrypto' | 'js' }> {
  return {
    x25519: (await nativeX25519()) ? 'webcrypto' : 'js',
    ed25519: (await nativeEd25519()) ? 'webcrypto' : 'js',
  }
}

function checkLen(key: Uint8Array): void {
  if (key.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
}

export async function x25519PublicKey(sk: Uint8Array): Promise<Bytes> {
  checkLen(sk)
  try {
    if (await nativeX25519()) return await native.x25519Public(sk)
    return copy((await noble()).x25519.getPublicKey(sk))
  } catch {
    throw new CryptoError('Schlüssel ungültig')
  }
}

export async function ed25519PublicKey(seed: Uint8Array): Promise<Bytes> {
  checkLen(seed)
  try {
    if (await nativeEd25519()) return await native.ed25519Public(seed)
    return copy((await noble()).ed25519.getPublicKey(seed))
  } catch {
    throw new CryptoError('Schlüssel ungültig')
  }
}

/** Ed25519 (RFC 8032, rein, ohne Kontext) mit dem 32-Byte-Seed. */
export async function sign(seed: Uint8Array, message: Uint8Array): Promise<Bytes> {
  checkLen(seed)
  try {
    if (await nativeEd25519()) return await native.sign(seed, message)
    return copy((await noble()).ed25519.sign(message, seed))
  } catch {
    throw new CryptoError('Signieren fehlgeschlagen')
  }
}

/** Prüft eine Ed25519-Signatur; ungültig → CryptoError («Signatur ungültig»). */
export async function verify(publicKey: Uint8Array, message: Uint8Array, signature: Uint8Array): Promise<void> {
  let ok = false
  try {
    if (publicKey.length === KEY_LEN && signature.length === 64) {
      ok = (await nativeEd25519())
        ? await native.verify(publicKey, message, signature)
        : // zip215: false → strikte RFC-8032-Prüfung wie OpenSSL (Server); noble ist sonst nachsichtiger
          (await noble()).ed25519.verify(signature, message, publicKey, { zip215: false })
    }
  } catch {
    ok = false
  }
  if (!ok) throw new CryptoError('Signatur ungültig')
}

// ---------- HPKE (RFC 9180) ----------
const hpkeSuite = lazy(async () => {
  const kem = (await nativeX25519()) ? new DhkemX25519HkdfSha256() : new (await hpkeX25519Js()).DhkemX25519HkdfSha256()
  return new CipherSuite({ kem, kdf: new HkdfSha256(), aead: new Aes256Gcm() })
})

/** HPKE Base, Single-Shot, aad leer → enc (32 Byte) ‖ ct. */
export async function hpkeSeal(publicKey: Uint8Array, info: Uint8Array, plaintext: Uint8Array): Promise<Bytes> {
  checkLen(publicKey)
  try {
    const suite = await hpkeSuite()
    const recipientPublicKey = await suite.kem.deserializePublicKey(copy(publicKey))
    const { enc, ct } = await suite.seal({ recipientPublicKey, info: copy(info) }, copy(plaintext))
    return concat(new Uint8Array(enc), new Uint8Array(ct))
  } catch {
    throw new CryptoError('Verschlüsselung fehlgeschlagen')
  }
}

export async function hpkeOpen(privateKey: Uint8Array, info: Uint8Array, blob: Uint8Array): Promise<Bytes> {
  if (blob.length < HPKE_ENC_LEN + TAG_LEN) throw new CryptoError('Länge ungültig')
  try {
    if (privateKey.length !== KEY_LEN) throw new CryptoError('Schlüssellänge ungültig')
    const suite = await hpkeSuite()
    const recipientKey = await suite.kem.deserializePrivateKey(copy(privateKey))
    const pt = await suite.open(
      { recipientKey, enc: copy(blob.subarray(0, HPKE_ENC_LEN)), info: copy(info) },
      copy(blob.subarray(HPKE_ENC_LEN)),
    )
    return new Uint8Array(pt)
  } catch {
    // bewusst ohne Details (wie die Referenz)
    throw new CryptoError('Entschlüsselung fehlgeschlagen')
  }
}
