// Krypto-Suite odovio-v1 nur bei Bedarf laden: eigener Chunk (App-Code) plus `vendor-crypto` (@hpke/core), der
// JS-Fallback für X25519/Ed25519 (`vendor-crypto-js`) nur, wenn WebCrypto die Kurven nicht kann. Der Startpfad
// wächst dadurch nicht (Budget in package.json, `npm run size`). Typen dürfen statisch importiert werden.
export type CryptoV1 = typeof import('./v1')

let mod: Promise<CryptoV1> | undefined

export function loadCryptoV1(): Promise<CryptoV1> {
  mod ??= import('./v1').catch((e: unknown) => {
    // Ladefehler (Netz, neues Release): beim nächsten Aufruf erneut versuchen
    mod = undefined
    throw e
  })
  return mod
}
