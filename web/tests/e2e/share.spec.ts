// Fahrzeug teilen (docs/FAHRZEUG-TEILEN.md): Verwalter erzeugt eine Einladung (QR-Code + Link), eine zweite Person
// nimmt sie an, sieht nur dieses Fahrzeug (fremde Fahrten maskiert), Verwalter entzieht die Freigabe.
import { test, expect, login } from './fixtures'
import type { Browser, Page } from '@playwright/test'

const TOKEN_URL = /\/einladung\/([A-Za-z0-9_-]{43})$/

/** Einladung als Verwalter (Jakob) für den Skoda erzeugen; liefert den Link. */
async function createInvite(page: Page, opts: { role?: 'Bearbeiten' | 'Lesen'; days?: string } = {}): Promise<string> {
  await login(page, 'jakob', '/uebersicht?buch=privat')
  await page.getByRole('link', { name: 'Skoda Octavia öffnen' }).click()
  await page.getByRole('button', { name: 'Teilen' }).click()
  const dlg = page.getByRole('dialog', { name: 'Skoda Octavia teilen' })
  await expect(dlg.getByText('Keine offenen Einladungen.')).toBeVisible()
  if (opts.role) await dlg.getByRole('radio', { name: new RegExp(opts.role) }).check()
  if (opts.days) await dlg.getByLabel('Gültigkeit').selectOption(opts.days)
  await dlg.getByRole('button', { name: 'Einladung erstellen' }).click()
  await expect(dlg.getByRole('img', { name: 'QR-Code der Einladung für Skoda Octavia' })).toBeVisible()
  const link = await dlg.getByLabel('Einladungslink').inputValue()
  expect(link).toMatch(TOKEN_URL)
  return link
}

/** Link in einem eigenen Browser-Kontext (andere Person) öffnen und anmelden. */
async function openAs(browser: Browser, link: string, user: string, problems: string[]): Promise<Page> {
  const ctx = await browser.newContext({ locale: 'de-CH', timezoneId: 'Europe/Zurich' })
  const page = await ctx.newPage()
  page.on('pageerror', (e) => problems.push(`pageerror: ${e.message}`))
  page.on('console', (m) => {
    if (/Content Security Policy|Refused to/i.test(m.text())) problems.push(`CSP: ${m.text()}`)
  })
  await page.goto(link)
  // Token sofort aus der Adresse entfernt, nur im sessionStorage
  await expect(page).toHaveURL(/\/einladung$/)
  const token = TOKEN_URL.exec(link)![1]!
  expect(await page.evaluate(() => window.sessionStorage.getItem('fzb.invite'))).toBe(token)
  await page.getByRole('button', { name: 'Anmelden' }).click()
  // Anmeldeseite: Token weder in der Adresse noch im OIDC-State-Rücksprung
  await expect(page).toHaveURL(/protocol\/openid-connect\/auth/)
  expect(page.url()).not.toContain(token)
  await page.locator(`button[data-user="${user}"]`).click()
  await expect(page).toHaveURL(/\/einladung$/)
  return page
}

test('Verwalter teilt, zweite Person nimmt an, sieht nur das Fahrzeug, Verwalter entzieht', async ({ page, browser, context, problems }) => {
  test.setTimeout(60_000)
  await context.grantPermissions(['clipboard-read', 'clipboard-write'])
  const link = await createInvite(page, { days: '3' })
  const dlg = page.getByRole('dialog', { name: 'Skoda Octavia teilen' })
  await expect(dlg.getByText(/Gültig bis \d{2}\.\d{2}\.\d{4}/)).toBeVisible()
  await dlg.getByRole('button', { name: 'Link kopieren' }).click()
  await expect(page.getByText('Link kopiert')).toBeVisible()
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(link)
  await expect(dlg.getByRole('button', { name: /^Einladung «Bearbeiten», gültig bis .* widerrufen$/ })).toHaveCount(1)
  await expect(dlg.getByText('Mia Brunner')).toBeVisible() // bestehende Freigabe (Demo)
  await dlg.locator('.dialog-foot').getByRole('button', { name: 'Schliessen' }).click()

  // Nora (kein Fahrzeugbuch) nimmt an
  const nora = await openAs(browser, link, 'neu', problems)
  await expect(nora.getByRole('heading', { level: 1, name: 'Einladung' })).toBeVisible()
  await expect(nora.getByText('Skoda Octavia', { exact: true })).toBeVisible()
  await expect(nora.getByText('Familie Muster')).toBeVisible()
  await expect(nora.locator('.invite-facts .badge')).toHaveText('Bearbeiten')
  await nora.getByRole('button', { name: 'Annehmen', exact: true }).click()
  await expect(nora).toHaveURL(/\/fahrzeuge\/[^/]+$/)
  await expect(nora.getByRole('heading', { level: 1, name: 'Skoda Octavia' })).toBeVisible()
  await expect(nora.getByText('Geteiltes Fahrzeug', { exact: true })).toBeVisible()
  expect(await nora.evaluate(() => window.sessionStorage.getItem('fzb.invite'))).toBeNull()
  await expect(nora.locator('.topbar')).toContainText('Geteilt: Skoda Octavia (Familie Muster)')

  // nur Fahrzeugseiten: keine Mandantenbereiche, kein Monatsabschluss, kein Teilen
  const nav = nora.getByRole('navigation', { name: 'Hauptnavigation' })
  for (const name of ['Aktivität', 'Integrität', 'Stammdaten', 'Mitglieder', 'Toyota Corolla']) await expect(nav.getByRole('link', { name })).toHaveCount(0)
  await expect(nav.getByRole('link', { name: 'Skoda Octavia' })).toBeVisible()
  await expect(nora.getByRole('navigation', { name: 'Bereiche des Fahrzeugs' }).getByRole('link', { name: 'Monatsabschluss' })).toHaveCount(0)
  await expect(nora.getByRole('button', { name: 'Teilen' })).toHaveCount(0)

  // fremde Fahrten: «Fahrt von …», ohne Ziel/Zweck, nicht stornierbar
  await nora.getByRole('link', { name: 'Fahrten', exact: true }).click()
  await expect(nora.locator('tbody tr').first()).toContainText('Fahrt von Jakob Muster')
  const body = nora.locator('tbody')
  for (const text of ['Büro b-re.ch', 'Wohnort', 'Luzern', 'Meier AG', 'Kundentermin', 'Ort unbekannt']) await expect(body).not.toContainText(text)
  await expect(nora.getByRole('button', { name: /stornieren/ })).toHaveCount(0)
  // Verlauf einer fremden Fahrt: ebenfalls maskiert
  await nora.locator('tbody tr').first().getByRole('button', { name: /Verlauf/ }).click()
  const hist = nora.getByRole('dialog', { name: 'Verlauf der Fahrt' })
  await expect(hist.locator('.timeline, .empty, p').first()).toBeVisible()
  await expect(hist).not.toContainText('Büro b-re.ch')
  await nora.keyboard.press('Escape')

  // Mandantenbereiche direkt aufgerufen → kein Zugriff
  await nora.goto('/aktivitaet')
  await expect(nora.getByRole('heading', { level: 1, name: 'Kein Zugriff' })).toBeVisible()
  await expect(nora.getByText('Mit einem geteilten Fahrzeug sind nur dessen Seiten zugänglich')).toBeVisible()

  // Einladung ist verbraucht
  await page.getByRole('button', { name: 'Teilen' }).click()
  await expect(dlg.getByText('Keine offenen Einladungen.')).toBeVisible()
  // Verwalter entzieht die Freigabe (mit Bestätigung)
  await dlg.getByRole('button', { name: 'Freigabe für Nora Neu entziehen' }).click()
  const confirm = page.getByRole('dialog', { name: 'Freigabe entziehen' })
  await expect(confirm).toContainText('Nora Neu (Bearbeiten)')
  await confirm.getByRole('button', { name: 'Entziehen' }).click()
  await expect(page.getByText('Freigabe entzogen')).toBeVisible()
  await expect(dlg.getByText('Nora Neu')).toHaveCount(0)
  await expect(dlg.getByText('Mia Brunner')).toBeVisible()

  // Entzug wirkt sofort
  await nora.goto('/uebersicht')
  await expect(nora.getByText('Kein Fahrzeugbuch zugewiesen')).toBeVisible()
  // Link nochmals: einmalig
  await nora.goto(link)
  await expect(nora.getByText('Einladung nicht gültig', { exact: true })).toBeVisible()
  await nora.context().close()
})

test('Demo «mia»: eigene Fahrt vollständig, fremde maskiert, Freigabe aufgeben', async ({ page, problems: _p }) => {
  await login(page, 'mia')
  await expect(page.getByRole('heading', { level: 1, name: 'Übersicht' })).toBeVisible()
  await expect(page.getByText('Geteilte Fahrzeuge aus dem Fahrzeugbuch Familie Muster')).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Letzte Aktivität' })).toHaveCount(0)
  await expect(page.getByRole('link', { name: 'Fahrzeug erfassen' })).toHaveCount(0)
  await page.getByRole('link', { name: 'Skoda Octavia öffnen' }).click()
  await expect(page.getByText('aus dem Fahrzeugbuch Familie Muster · Rolle Bearbeiten')).toBeVisible()
  // Jahresbericht (Steuer) nicht im Fahrzeug-Scope
  await page.getByRole('link', { name: 'Berichte', exact: true }).click()
  await expect(page.getByRole('heading', { name: 'Fahrtenbuch (PDF)' })).toBeVisible()
  await expect(page.getByRole('heading', { name: /^Jahresbericht/ })).toHaveCount(0)

  await page.getByRole('link', { name: 'Fahrten', exact: true }).click()
  await expect(page.locator('tbody tr').first()).toContainText('Fahrt von Jakob Muster')
  await page.getByLabel('Suche').fill('Winterthur')
  const own = page.locator('tbody tr').first()
  await expect(own).toContainText('Zürich Altstetten → Winterthur')
  await expect(own).toContainText('Kundenbesuch Winterthur')
  await expect(own).toContainText('Mia Brunner')
  await expect(own.getByRole('button', { name: /stornieren/ })).toHaveCount(1)

  await page.getByRole('button', { name: 'Freigabe aufgeben' }).click()
  const dlg = page.getByRole('dialog', { name: 'Freigabe aufgeben' })
  await expect(dlg).toContainText('Skoda Octavia')
  await dlg.getByRole('button', { name: 'Freigabe aufgeben' }).click()
  await expect(page.getByText('Kein Fahrzeugbuch zugewiesen')).toBeVisible()
})

test('Fehlerfälle: bereits Mitglied, abgelaufen, ungültig', async ({ page, browser, request, problems }) => {
  test.setTimeout(60_000)
  const link = await createInvite(page, { role: 'Lesen', days: '1' })
  // Anna ist Mitglied von «privat»: kein Annehmen, direkt zum Fahrzeug
  const anna = await openAs(browser, link, 'anna', problems)
  await expect(anna.getByText('Bereits Mitglied', { exact: true })).toBeVisible()
  await expect(anna.getByRole('button', { name: 'Annehmen', exact: true })).toHaveCount(0)
  await anna.getByRole('button', { name: 'Zum Fahrzeug' }).click()
  await expect(anna.getByRole('heading', { level: 1, name: 'Skoda Octavia' })).toBeVisible()
  await expect(anna.getByText('Geteiltes Fahrzeug', { exact: true })).toHaveCount(0)
  await anna.context().close()

  // abgelaufen
  await request.post('/__mock/expire-invites')
  const nora = await openAs(browser, link, 'neu', problems)
  await expect(nora.getByText('Einladung nicht gültig', { exact: true })).toBeVisible()
  expect(await nora.evaluate(() => window.sessionStorage.getItem('fzb.invite'))).toBeNull()
  // ungültiges Format
  await nora.goto('/einladung/<kaputt>')
  await expect(nora).toHaveURL(/\/einladung$/)
  await expect(nora.getByText('Einladung nicht gültig', { exact: true })).toBeVisible()
  await nora.context().close()
})

test('Leserolle im Fahrzeug-Scope: kein Erfassen', async ({ page, browser, problems }) => {
  const link = await createInvite(page, { role: 'Lesen' })
  const nora = await openAs(browser, link, 'neu', problems)
  await expect(nora.locator('.invite-facts .badge')).toHaveText('Lesen')
  await nora.getByRole('button', { name: 'Annehmen', exact: true }).click()
  await expect(nora.getByRole('heading', { level: 1, name: 'Skoda Octavia' })).toBeVisible()
  await expect(nora.getByRole('link', { name: 'Tanken erfassen' })).toHaveCount(0)
  await nora.getByRole('link', { name: 'Tankvorgänge', exact: true }).click()
  await expect(nora.getByRole('button', { name: 'Tankvorgang erfassen' })).toHaveCount(0)
  await nora.context().close()
})
