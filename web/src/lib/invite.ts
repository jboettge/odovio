// Einladungs-Token (QR-Code «Fahrzeug teilen»): nur im sessionStorage über die Anmeldung retten – nie in der URL
// (Rücksprung über den OIDC-State, Verlauf, Referrer), nie im localStorage, nie in Logs.

export const INVITE_KEY = 'fzb.invite'

/** Plausibles Token: base64url (Server: 32 Byte → 43 Zeichen); grosszügig, der Server prüft. */
export function isInviteToken(v: unknown): v is string {
  return typeof v === 'string' && /^[A-Za-z0-9_-]{16,128}$/.test(v)
}

export function saveInviteToken(token: string): boolean {
  if (!isInviteToken(token)) return false
  try {
    window.sessionStorage.setItem(INVITE_KEY, token)
    return true
  } catch {
    return false
  }
}

export function readInviteToken(): string | null {
  try {
    const v = window.sessionStorage.getItem(INVITE_KEY)
    return isInviteToken(v) ? v : null
  } catch {
    return null
  }
}

export function clearInviteToken(): void {
  try {
    window.sessionStorage.removeItem(INVITE_KEY)
    window.sessionStorage.removeItem(INVITE_SECRET_KEY)
  } catch {
    /* Speicher gesperrt */
  }
}

// Geheimnis des Schlüsselpakets (verschlüsseltes Fahrzeugbuch): steht im Fragment des Links (#k=…, erreicht den
// Server nie) und wird wie das Token nur über die Anmeldung im sessionStorage gerettet, nach dem Annehmen gelöscht.
// Es öffnet nur das Schlüsselpaket dieser einen Einladung (einmal verwendbar, befristet).
export const INVITE_SECRET_KEY = 'fzb.invite.k'

export function isInviteSecret(v: unknown): v is string {
  return typeof v === 'string' && /^[A-Za-z0-9_-]{43}$/.test(v)
}

/** Geheimnis aus dem Fragment (#k=…) lesen; ungültig → null. */
export function secretFromHash(hash: string): string | null {
  const v = new URLSearchParams(hash.replace(/^#/, '')).get('k')
  return isInviteSecret(v) ? v : null
}

export function saveInviteSecret(secret: string): void {
  if (!isInviteSecret(secret)) return
  try {
    window.sessionStorage.setItem(INVITE_SECRET_KEY, secret)
  } catch {
    /* Speicher gesperrt: Geheimnis bleibt nur im Speicher dieser Seite */
  }
}

export function readInviteSecret(): string | null {
  try {
    const v = window.sessionStorage.getItem(INVITE_SECRET_KEY)
    return isInviteSecret(v) ? v : null
  } catch {
    return null
  }
}
