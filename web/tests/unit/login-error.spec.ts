import { describe, expect, it } from 'vitest'
import { ErrorResponse } from 'oidc-client-ts'
import { loginErrorText } from '../../src/auth/oidc'

describe('loginErrorText', () => {
  it('zeigt Keycloak-Fehler mit Beschreibung', () => {
    const e = new ErrorResponse({ error: 'invalid_scope', error_description: 'Invalid scopes: openid profile' })
    expect(loginErrorText(e)).toBe('Keycloak meldet: invalid_scope – Invalid scopes: openid profile')
  })
  it('erklärt fehlenden State', () => {
    expect(loginErrorText(new Error('No matching state found in storage'))).toMatch(/anderen Adresse begonnen/)
  })
  it('erkennt Netzwerk-/CSP-Fehler', () => {
    expect(loginErrorText(new TypeError('Failed to fetch'))).toMatch(/nicht erreichbar/)
  })
  it('gibt andere Meldungen gekürzt weiter', () => {
    expect(loginErrorText(new Error('x'.repeat(500))).length).toBeLessThanOrEqual(300)
  })
})
