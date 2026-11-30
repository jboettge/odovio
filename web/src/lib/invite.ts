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
  } catch {
    /* Speicher gesperrt */
  }
}
