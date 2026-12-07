// Verschlüsselung Variante B im Web (docs/KONZEPT-E2E.md 0.8/0.9): Verwalter richtet seine Schlüssel ein
// (Notfallblatt), stellt das kleine Fahrzeugbuch «muster-ag» um, schreibt und liest verschlüsselt (mit Beleg),
// schliesst einen Monat signiert ab, archiviert den alten Verlauf; nach dem Neuladen entsperrt er mit dem Code.
// Passkey mit PRF über den virtuellen Authenticator von Chromium (CDP).
import { fileURLToPath } from 'node:url'
import type { Browser, Page } from '@playwright/test'
import { test, expect, login } from './fixtures'

const asset = (name: string) => fileURLToPath(new URL(`../../mock/assets/${name}`, import.meta.url))
const shot = (name: string) => fileURLToPath(new URL(`../../screenshots/${name}`, import.meta.url))
const PAGE = '/verwaltung/verschluesselung?buch=muster-ag'

/** Einrichten im Tresor-Dialog: Schlüssel erzeugen, Notfallblatt, zwei Gruppen bestätigen. Liefert den Code. */
async function setUpKeys(page: Page, opts: { screenshot?: boolean } = {}): Promise<string> {
  const dlg = page.getByRole('dialog', { name: 'Verschlüsselung einrichten' })
  await expect(dlg).toBeVisible()
  await dlg.getByRole('button', { name: 'Schlüssel erzeugen' }).click()
  const sheet = dlg.getByTestId('recovery-sheet')
  await expect(sheet).toBeVisible()
  const groups = await sheet.getByTestId('recovery-group').allInnerTexts()
  const clean = groups.map((g) => g.replace(/^Gruppe \d+:\s*/, '').trim())
  expect(clean).toHaveLength(11)
  for (const g of clean) expect(g).toMatch(/^[0-9A-HJKMNP-TV-Z]{5}$/)
  await expect(sheet.getByRole('img', { name: 'QR-Code des Wiederherstellungscodes' })).toBeVisible()
  if (opts.screenshot) await page.screenshot({ path: shot('verschluesselung-notfallblatt.png') })
  // ohne Bestätigung kein Weiter
  await dlg.getByRole('button', { name: 'Weiter' }).click()
  await expect(dlg.getByText('Bitte bestätige, dass du das Notfallblatt gedruckt')).toBeVisible()
  await dlg.getByTestId('recovery-kept').check()
  await dlg.getByRole('button', { name: 'Weiter' }).click()
  // Kontrolle: falsche Eingabe wird abgelehnt, richtige angenommen
  const labels = await dlg.locator('label', { hasText: /^Gruppe \d+/ }).allInnerTexts()
  const idx = labels.map((l) => Number(/Gruppe (\d+)/.exec(l)![1]) - 1)
  expect(idx).toHaveLength(2)
  await dlg.getByTestId('recovery-check-0').fill('AAAAA')
  await dlg.getByTestId('recovery-check-1').fill('AAAAA')
  await dlg.getByRole('button', { name: 'Bestätigen' }).click()
  await expect(dlg.getByText('Die Gruppen stimmen nicht')).toBeVisible()
  await dlg.getByTestId('recovery-check-0').fill(clean[idx[0]!]!.toLowerCase())
  await dlg.getByTestId('recovery-check-1').fill(clean[idx[1]!]!)
  await dlg.getByRole('button', { name: 'Bestätigen' }).click()
  await expect(page.getByRole('dialog', { name: 'Passkey einrichten' }).getByText('Schlüssel eingerichtet')).toBeVisible()
  return clean.join('-')
}

test('Verschlüsselung: einrichten, umstellen, verschlüsselt schreiben/lesen, Abschluss, Archiv, mit Code entsperren', async ({ page, problems: _p }) => {
  test.setTimeout(120_000)
  const logs: string[] = []
  page.on('console', (m) => logs.push(m.text()))
  await login(page, 'jakob', PAGE)
  await expect(page.getByRole('heading', { name: 'Verschlüsselung', level: 1 })).toBeVisible()
  await expect(page.getByTestId('encryption-mode')).toHaveText('Nicht verschlüsselt')

  // Umstellung starten → Tresor einrichten → Umstellung läuft durch
  await page.getByTestId('encryption-start').click()
  await page.getByRole('dialog', { name: 'Fahrzeugbuch verschlüsseln?' }).getByRole('button', { name: 'Verschlüsselung starten' }).click()
  const code = await setUpKeys(page, { screenshot: true })
  await page.getByRole('dialog', { name: 'Passkey einrichten' }).getByRole('button', { name: 'Später' }).click()
  await expect(page.getByTestId('encryption-result')).toContainText('Einträge verschlüsselt', { timeout: 30_000 })
  await expect(page.getByTestId('encryption-mode')).toHaveText('Verschlüsselt')
  // Mitglieder ohne Kontoschlüssel: «noch nicht eingerichtet»
  await expect(page.getByTestId('encryption-without-keys')).toContainText('Lea Fischer')
  await expect(page.getByTestId('archive-start')).toBeVisible()
  await page.screenshot({ path: shot('verschluesselung-verwaltung.png') })

  // alten Verlauf verschlüsselt archivieren
  await page.getByTestId('archive-start').click()
  await page.getByRole('dialog', { name: 'Verlauf archivieren?' }).getByRole('button', { name: 'Archivieren' }).click()
  await expect(page.getByTestId('archive-done')).toBeVisible({ timeout: 30_000 })
  await expect(page.getByTestId('archive-done')).toContainText('BETRIEB-ARCHIV')

  // verschlüsselt schreiben (mit Beleg) und lesen – in der App navigieren (Neuladen löscht die Schlüssel)
  await page.getByRole('navigation', { name: 'Hauptnavigation' }).getByRole('link', { name: 'Übersicht' }).click()
  await page.getByRole('link', { name: 'VW Caddy öffnen' }).click()
  await page.getByRole('link', { name: 'Tankvorgänge', exact: true }).click()
  await page.getByRole('button', { name: 'Tankvorgang erfassen' }).click()
  const dlg = page.getByRole('dialog', { name: 'Tankvorgang erfassen' })
  await dlg.getByLabel('Liter').fill('41.5')
  await dlg.getByLabel('Betrag (CHF)').fill('83.20')
  await dlg.getByLabel('Tankstelle').fill('Tresor-Tankstelle')
  await dlg.getByLabel('Foto oder PDF hinzufügen').setInputFiles(asset('receipt.jpg'))
  await dlg.getByRole('button', { name: 'Speichern' }).click()
  await expect(dlg).toBeHidden()
  const row = page.locator('tbody tr', { hasText: 'Tresor-Tankstelle' })
  await expect(row).toBeVisible()
  await row.getByRole('button', { name: /1 Beleg vom .* anzeigen/ }).click()
  const prev = page.getByRole('dialog', { name: /Belege vom/ })
  await expect(prev.locator('img')).toBeVisible({ timeout: 15_000 })
  await page.keyboard.press('Escape')

  // Monatsabschluss: Vorschlag des Servers signieren
  await page.getByRole('link', { name: 'Monatsabschluss' }).click()
  const sel = page.locator('#mc-month')
  await sel.selectOption({ index: 2 })
  const close = page.getByRole('button', { name: 'Monat abschliessen …' })
  await expect(close).toBeEnabled({ timeout: 15_000 })
  await close.click()
  const cd = page.getByRole('dialog')
  const force = cd.getByRole('checkbox', { name: /Trotzdem abschliessen/ })
  if (await force.count()) {
    await force.check()
    await cd.getByLabel(/Begründung/).fill('Test: Abschluss im verschlüsselten Fahrzeugbuch')
  }
  await cd.getByRole('button', { name: 'Verbindlich abschliessen' }).click()
  await expect(page.getByRole('status').filter({ hasText: 'abgeschlossen' })).toBeVisible({ timeout: 15_000 })
  await expect(page.locator('.badge', { hasText: 'abgeschlossen' }).first()).toBeVisible()

  // Neu laden: Schlüssel sind weg (nur im Speicher) → mit dem Wiederherstellungscode entsperren
  await page.reload()
  const unlock = page.getByRole('dialog', { name: 'Tresor entsperren' })
  await expect(unlock).toBeVisible()
  await unlock.getByTestId('recovery-input').fill('falsch')
  await unlock.getByRole('button', { name: 'Entsperren' }).click()
  await expect(unlock.getByText('Code falsch')).toBeVisible()
  await page.screenshot({ path: shot('verschluesselung-entsperren.png') })
  await unlock.getByTestId('recovery-input').fill(code.toLowerCase().replace(/-/g, ' '))
  await unlock.getByRole('button', { name: 'Entsperren' }).click()
  await expect(unlock).toBeHidden()
  await page.getByRole('link', { name: 'Tankvorgänge', exact: true }).click()
  await expect(page.locator('tbody tr', { hasText: 'Tresor-Tankstelle' })).toBeVisible()

  // Keine Schlüssel, Codes oder Klartext-Belege in der Konsole
  const leaked = logs.filter((l) => l.includes(code) || /Odovio-Keys|x25519|akb/i.test(l))
  expect(leaked).toEqual([])
})

test('Passkey mit PRF: einrichten und damit entsperren (virtueller Authenticator)', async ({ page, problems: _p }) => {
  test.setTimeout(90_000)
  const cdp = await page.context().newCDPSession(page)
  await cdp.send('WebAuthn.enable')
  await cdp.send('WebAuthn.addVirtualAuthenticator', {
    options: { protocol: 'ctap2', transport: 'internal', hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true },
  })
  await login(page, 'jakob', '/konto')
  await page.getByRole('button', { name: 'Verschlüsselung einrichten' }).click()
  await setUpKeys(page)
  await page.getByRole('dialog', { name: 'Passkey einrichten' }).getByRole('button', { name: 'Passkey einrichten' }).click()
  await expect(page.getByRole('dialog')).toBeHidden({ timeout: 15_000 })
  await expect(page.getByTestId('tresor-state')).toContainText('Entsperrt')

  // sperren und mit Passkey wieder entsperren
  await page.getByRole('button', { name: 'Sperren' }).click()
  await expect(page.getByTestId('tresor-state')).toHaveText('Gesperrt')
  await page.getByRole('button', { name: 'Entsperren' }).click()
  const unlock = page.getByRole('dialog', { name: 'Tresor entsperren' })
  await unlock.getByRole('button', { name: 'Mit Passkey entsperren' }).click()
  await expect(unlock).toBeHidden({ timeout: 15_000 })
  await expect(page.getByTestId('tresor-state')).toContainText('Entsperrt')
})

/** Neue Person in eigenem Browser-Kontext (Fehler/CSP-Verstösse in problems). */
async function personPage(browser: Browser, problems: string[]): Promise<Page> {
  const ctx = await browser.newContext({ locale: 'de-CH', timezoneId: 'Europe/Zurich' })
  const p = await ctx.newPage()
  p.on('pageerror', (e) => problems.push(`pageerror: ${e.message}`))
  p.on('console', (m) => {
    if (/Content Security Policy|Refused to/i.test(m.text())) problems.push(`CSP: ${m.text()}`)
  })
  return p
}

test('Einladung in ein verschlüsseltes Fahrzeugbuch: Schlüssel im Fragment #k=, Eingeladene sieht das Fahrzeug', async ({ page, browser, problems }) => {
  test.setTimeout(120_000)
  await login(page, 'jakob', PAGE)
  await page.getByTestId('encryption-start').click()
  await page.getByRole('dialog', { name: 'Fahrzeugbuch verschlüsseln?' }).getByRole('button', { name: 'Verschlüsselung starten' }).click()
  await setUpKeys(page)
  await page.getByRole('dialog', { name: 'Passkey einrichten' }).getByRole('button', { name: 'Später' }).click()
  await expect(page.getByTestId('encryption-mode')).toHaveText('Verschlüsselt', { timeout: 30_000 })

  await page.getByRole('navigation', { name: 'Hauptnavigation' }).getByRole('link', { name: 'Übersicht' }).click()
  await page.getByRole('link', { name: 'VW Caddy öffnen' }).click()
  await page.getByRole('button', { name: 'Teilen' }).click()
  const dlg = page.getByRole('dialog', { name: 'VW Caddy teilen' })
  await dlg.getByRole('button', { name: 'Einladung erstellen' }).click()
  const link = await dlg.getByLabel('Einladungslink').inputValue()
  expect(link).toMatch(/\/einladung\/[A-Za-z0-9_-]{43}#k=[A-Za-z0-9_-]{43}$/)
  const secret = link.split('#k=')[1]!

  // Nora: Link öffnen → Fragment sofort aus der Adresse, nur im sessionStorage; Anmeldung ohne Geheimnis
  const nora = await personPage(browser, problems)
  const noraLogs: string[] = []
  nora.on('console', (m) => noraLogs.push(m.text()))
  await nora.goto(link)
  await expect(nora).toHaveURL(/\/einladung$/)
  expect(await nora.evaluate(() => window.sessionStorage.getItem('fzb.invite.k'))).toBe(secret)
  await nora.getByRole('button', { name: 'Anmelden' }).click()
  await expect(nora).toHaveURL(/protocol\/openid-connect\/auth/)
  expect(nora.url()).not.toContain(secret)
  await nora.locator('button[data-user="neu"]').click()
  await expect(nora).toHaveURL(/\/einladung$/)
  await expect(nora.getByText('Verschlüsseltes Fahrzeug')).toBeVisible()
  await nora.getByRole('button', { name: 'Annehmen', exact: true }).click()
  // eigene Verschlüsselung einrichten, dann öffnet die App das Schlüsselpaket der Einladung
  await setUpKeys(nora)
  await nora.getByRole('dialog', { name: 'Passkey einrichten' }).getByRole('button', { name: 'Später' }).click()
  await expect(nora).toHaveURL(/\/fahrzeuge\/[^/]+$/, { timeout: 15_000 })
  await expect(nora.getByRole('heading', { level: 1, name: 'VW Caddy' })).toBeVisible({ timeout: 15_000 })
  expect(await nora.evaluate(() => window.sessionStorage.getItem('fzb.invite.k'))).toBeNull()
  await expect(nora.getByTestId('tresor-waiting')).toHaveCount(0)
  expect(noraLogs.filter((l) => l.includes(secret))).toEqual([])
  await nora.context().close()
})
