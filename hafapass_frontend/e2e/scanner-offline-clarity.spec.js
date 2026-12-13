import crypto from 'node:crypto'
import { expect, test } from '@playwright/test'

// Door phones on congested signal: a list refreshed in the background, a ticket
// sold after the last download held in amber (not refused), a cancelled ticket
// still refused in red (so are old screenshots of replaced codes), and attendee
// search from the saved list while offline.

function json(route, body, status = 200) {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) })
}

function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`
  if (value !== null && typeof value === 'object') {
    return `{${Object.keys(value).sort().map(key => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(',')}}`
  }
  return JSON.stringify(value)
}

const hash = value => crypto.createHash('sha256').update(value).digest('hex')
const { privateKey, publicKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 })
const publicDer = publicKey.export({ type: 'spki', format: 'der' })

function signedManifest(version, tickets) {
  const event = { id: 42, title: 'Copa rehearsal', status: 'published', venue_name: 'Field House', starts_at: new Date(Date.now() + 3600_000).toISOString(), ends_at: new Date(Date.now() + 10_800_000).toISOString(), timezone: 'Pacific/Guam' }
  const payload = {
    schema_version: 2,
    age_rule_format: 1,
    age_rule_revision: 1,
    event,
    version,
    generated_at: new Date().toISOString(),
    expires_at: new Date(Date.now() + 86_400_000).toISOString(),
    tickets,
  }
  const digest = hash(canonicalJson(payload))
  const signature = crypto.sign('sha256', digest, { key: privateKey, padding: crypto.constants.RSA_PKCS1_PSS_PADDING, saltLength: 32 }).toString('base64url')
  return { payload, digest, signature, algorithm: 'PS256', key_id: hash(publicDer), public_key_spki: publicDer.toString('base64') }
}

const ticket = (id, credential, attendee, type, state = 'valid', replaced = []) => ({
  ticket_id: id, code: `HP-T${id}`, credential_hash: hash(credential), attendee_name: attendee, ticket_type: type, state,
  ...(replaced.length ? { prior_credential_hashes: replaced.map(hash) } : {}),
})

async function scan(page, credential) {
  await page.getByLabel('Ticket QR code').fill(credential)
  await page.getByRole('button', { name: 'Check in ticket', exact: true }).click()
}

async function dismiss(page) {
  const overlay = page.getByTestId('scan-result-overlay')
  await expect(overlay).toHaveAttribute('data-armed', 'true')
  await overlay.getByRole('button').click()
  await expect(overlay).toHaveCount(0)
}

async function expectManifest(page, text) {
  const summary = page.getByText('Device details', { exact: true })
  if (await summary.locator('..').getAttribute('open') === null) await summary.click()
  await expect(page.getByText(text)).toBeVisible()
}

test('door phone refreshes in the background and tells unknown from refused while offline', async ({ page, context }, testInfo) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await page.clock.install()
  const early = [
    ticket(1, 'mina-secret', 'Mina Cruz', 'Adult Spectator', 'valid', ['mina-old-screenshot']),
    ticket(2, 'rosa-secret', 'Rosa Taitano', 'Child', 'cancelled', ['rosa-before-cancel']),
    ticket(3, 'jose-secret', 'Jose Cruz', 'Adult Spectator'),
  ]
  let manifest = signedManifest(1, early)
  let manifestRequests = 0
  const backgroundQueries = []
  const device = { id: 8, identifier: 'clarity-door', name: 'North door', effective: true, status: 'active', authorization_expires_at: new Date(Date.now() + 86_400_000).toISOString(), last_sequence: 0, user: { id: 7, name: 'Door Staff' } }

  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { environment: 'test', launch_capabilities: {} }))
  await page.route('**/api/v1/me', route => json(route, { id: 7, role: 'organizer' }))
  await page.route(/\/api\/v1\/organizer\/events(?:\?.*)?$/, route => json(route, { events: [{ id: 42, title: 'Copa rehearsal', status: 'published' }], meta: {} }))
  await page.route('**/api/v1/organizer/events/42/scanner_devices', route => json(route, device, 201))
  await page.route(/\/api\/v1\/organizer\/events\/42\/scanner_devices\/8\/manifest(?:\?.*)?$/, route => {
    manifestRequests += 1
    const query = new URL(route.request().url()).searchParams
    if (query.get('background')) backgroundQueries.push(Object.fromEntries(query))
    return json(route, manifest)
  })
  await page.route('**/api/v1/organizer/events/42/admissions', route => json(route, { counts: { admitted: 0, remaining: 3, conflicts: 0 }, permissions: {}, recent_actions: [] }))

  await page.goto('/dashboard/scanner?event=42')
  await expectManifest(page, 'Saved ticket list · version 1 · 3 tickets')
  await expect(page.getByTestId('scanner-list-age')).toHaveText('List updated just now')
  const afterSetup = manifestRequests

  // A walk-up ticket is sold at the box office after this phone downloaded its list.
  const firstDigest = manifest.digest
  manifest = signedManifest(2, [...early, ticket(4, 'walkup-secret', 'Ana Reyes', 'Adult Spectator')])
  await page.clock.fastForward('05:00')
  await expect.poll(() => manifestRequests).toBe(afterSetup + 1)
  // Background polls name the list the phone holds, so the server can answer cheaply.
  expect(backgroundQueries).toEqual([{
    background: '1', known_digest: firstDigest, id_check_capable: 'true', age_rule_format: '1', age_rule_revision: '1',
  }])
  await expectManifest(page, 'Saved ticket list · version 2 · 4 tickets')

  // The signal drops at the door.
  await context.setOffline(true)
  await expect(page.getByText('Offline mode', { exact: true })).toBeVisible()
  await page.clock.fastForward('03:00')

  // The refreshed walk-up ticket verifies from the saved list.
  await scan(page, 'walkup-secret')
  await expect(page.getByText('Admitted offline')).toBeVisible()

  // A ticket sold after the refresh is held in amber with the list's age.
  await scan(page, 'sold-after-refresh-secret')
  const overlay = page.getByTestId('scan-result-overlay')
  await expect(overlay).toHaveAttribute('data-result', 'warning')
  await expect(page.getByRole('alertdialog', { name: 'Can’t verify on this phone' })).toBeVisible()
  await expect(overlay).toContainText('Don’t admit yet. Send the guest to the help table, or reconnect and scan again.')
  await expect(overlay.getByTestId('scanner-list-age')).toHaveText('List updated 3 min ago')
  await expect(page.getByText('Invalid ticket')).toHaveCount(0)
  await page.screenshot({ path: testInfo.outputPath('amber-cant-verify-390.png') })
  await dismiss(page)

  // A cancelled ticket is still refused in red with its reason.
  await scan(page, 'rosa-secret')
  await expect(overlay).toHaveAttribute('data-result', 'error')
  await expect(page.getByRole('alertdialog', { name: 'Do not admit' })).toBeVisible()
  await expect(overlay.getByTestId('scan-result-overlay-reason')).toHaveText('Cancelled ticket')
  await expect(overlay.getByTestId('scan-result-overlay-attendee')).toHaveText('Rosa Taitano')
  await page.screenshot({ path: testInfo.outputPath('red-cancelled-390.png') })
  await dismiss(page)
  await expect(page.getByText('Cancelled ticket', { exact: true })).toBeVisible()

  // Old screenshots of replaced codes are refused in red too, never held as unknown.
  await scan(page, 'rosa-before-cancel')
  await expect(overlay).toHaveAttribute('data-result', 'error')
  await expect(overlay.getByTestId('scan-result-overlay-reason')).toHaveText('Cancelled ticket')
  await expect(overlay.getByTestId('scan-result-overlay-attendee')).toHaveText('Rosa Taitano')
  await dismiss(page)
  await expect(page.getByText('Cancelled ticket', { exact: true })).toBeVisible()
  await scan(page, 'mina-old-screenshot')
  await expect(overlay).toHaveAttribute('data-result', 'error')
  await expect(page.getByRole('alertdialog', { name: 'Do not admit' })).toBeVisible()
  await expect(overlay.getByTestId('scan-result-overlay-reason')).toHaveText('Old ticket code')
  await expect(overlay).not.toContainText('Mina Cruz')
  await page.screenshot({ path: testInfo.outputPath('red-old-code-390.png') })
  await dismiss(page)
  await expect(page.getByText('Old ticket code', { exact: true })).toBeVisible()

  // Attendee search uses the saved list offline; Admit follows the scan rules.
  await page.getByLabel('Attendee name or ticket number').fill('cruz')
  await page.getByRole('button', { name: 'Search', exact: true }).click()
  await expect(page.getByText('Results from this phone’s saved ticket list.')).toBeVisible()
  const jose = page.locator('#attendee-lookup .rounded-xl').filter({ hasText: 'Jose Cruz · HP-T3' })
  await expect(jose).toContainText('Adult Spectator · Valid')
  await page.getByLabel('Attendee name or ticket number').fill('rosa')
  await page.getByRole('button', { name: 'Search', exact: true }).click()
  const rosa = page.locator('#attendee-lookup .rounded-xl').filter({ hasText: 'Rosa Taitano · HP-T2' })
  await expect(rosa).toContainText('Child · Cancelled')
  await expect(rosa.getByRole('button', { name: 'Admit' })).toBeDisabled()
  await page.getByLabel('Attendee name or ticket number').fill('jose')
  await page.getByRole('button', { name: 'Search', exact: true }).click()
  await page.locator('#attendee-lookup').scrollIntoViewIfNeeded()
  await page.screenshot({ path: testInfo.outputPath('offline-search-390.png') })
  await jose.getByRole('button', { name: 'Admit' }).click()
  await expect(page.getByText('Admitted offline')).toBeVisible()
  await expect(page.getByTestId('scanner-pending-count')).toHaveText('2')
  await expect(page.getByTestId('scan-result-overlay')).toHaveCount(0)
  await expect(page.getByTestId('scanner-list-age').first()).toHaveText('List updated 3 min ago')
  await page.evaluate(() => window.scrollTo(0, 0))
  await page.screenshot({ path: testInfo.outputPath('header-list-age-390.png') })
})
