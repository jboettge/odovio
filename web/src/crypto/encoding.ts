// Kodierung odovio-v1 (docs/KRYPTO-SPEC.md, Kap. 2): base64url ohne Padding (strikt), u32, lp(x), T(a, b, …).
import { CryptoError } from './errors'

/** Bytes, die direkt an WebCrypto gehen dürfen (eigener, nicht geteilter ArrayBuffer). */
export type Bytes = Uint8Array<ArrayBuffer>

/** Eingabe für `lp`/`T`: Bytes, String (UTF-8) oder nicht-negative Ganzzahl (Dezimalstring ohne führende Nullen). */
export type TItem = Uint8Array | string | number

const enc = new TextEncoder()
const dec = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })

/** Kopie in einen eigenen ArrayBuffer (schützt vor späteren Änderungen und SharedArrayBuffer). */
export function copy(data: Uint8Array): Bytes {
  return new Uint8Array(data)
}

export function concat(...parts: readonly Uint8Array[]): Bytes {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0))
  let i = 0
  for (const p of parts) {
    out.set(p, i)
    i += p.length
  }
  return out
}

/** Vergleich ohne frühen Abbruch (für Prüfsummen und Testwerte). */
export function equalBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false
  let d = 0
  for (let i = 0; i < a.length; i++) d |= a[i]! ^ b[i]!
  return d === 0
}

export function utf8(text: string): Bytes {
  return copy(enc.encode(text))
}

/** UTF-8 streng dekodieren (ungültige Folgen → Fehler). */
export function fromUtf8(data: Uint8Array): string {
  try {
    return dec.decode(data)
  } catch {
    throw new CryptoError('Kodierung ungültig')
  }
}

// ---------- base64url ohne Padding (RFC 4648 §5) ----------
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'
const B64_IN = new Int8Array(128).fill(-1)
for (let i = 0; i < B64.length; i++) B64_IN[B64.charCodeAt(i)] = i

export function b64(data: Uint8Array): string {
  let out = ''
  let i = 0
  for (; i + 3 <= data.length; i += 3) {
    const n = (data[i]! << 16) | (data[i + 1]! << 8) | data[i + 2]!
    out += B64.charAt(n >> 18) + B64.charAt((n >> 12) & 63) + B64.charAt((n >> 6) & 63) + B64.charAt(n & 63)
  }
  if (data.length - i === 1) {
    const n = data[i]! << 16
    out += B64.charAt(n >> 18) + B64.charAt((n >> 12) & 63)
  } else if (data.length - i === 2) {
    const n = (data[i]! << 16) | (data[i + 1]! << 8)
    out += B64.charAt(n >> 18) + B64.charAt((n >> 12) & 63) + B64.charAt((n >> 6) & 63)
  }
  return out
}

/** Strikt: kein Padding, nur Alphabet-Zeichen, keine unmögliche Länge, Endbits müssen null sein (kanonisch). */
export function unb64(text: string): Bytes {
  if (typeof text !== 'string' || text.length % 4 === 1) throw new CryptoError('Kodierung ungültig')
  const out = new Uint8Array(Math.floor((text.length * 6) / 8))
  let acc = 0
  let bits = 0
  let j = 0
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i)
    const v = c < 128 ? B64_IN[c]! : -1
    if (v < 0) throw new CryptoError('Kodierung ungültig')
    acc = ((acc << 6) | v) & 0xfff
    bits += 6
    if (bits >= 8) {
      bits -= 8
      out[j++] = (acc >> bits) & 0xff
    }
  }
  // nicht-kanonische Endbits (z. B. «Zh» statt «Zg») ablehnen
  if (acc & ((1 << bits) - 1)) throw new CryptoError('Kodierung ungültig')
  return out
}

// ---------- Framing ----------
export function u32(n: number): Bytes {
  if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw new CryptoError('Länge ungültig')
  const out = new Uint8Array(4)
  new DataView(out.buffer).setUint32(0, n, false)
  return out
}

function itemBytes(x: TItem): Uint8Array {
  if (x instanceof Uint8Array) return x
  if (typeof x === 'number') {
    if (!Number.isSafeInteger(x) || x < 0) throw new CryptoError('Zahl ungültig')
    return utf8(String(x))
  }
  if (typeof x === 'string') return utf8(x)
  throw new CryptoError('Kodierung ungültig')
}

/** lp(x) = u32(len(x)) ‖ x */
export function lp(x: TItem): Bytes {
  const b = itemBytes(x)
  return concat(u32(b.length), b)
}

/** T(a, b, …) = lp(a) ‖ lp(b) ‖ … – Grundlage aller info-, aad- und Signatur-Eingaben. */
export function T(...items: readonly TItem[]): Bytes {
  return concat(...items.map(lp))
}
