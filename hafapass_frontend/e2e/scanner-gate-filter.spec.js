import crypto from 'node:crypto'
import { expect, test } from '@playwright/test'

// Per-scanner gate filter at a mobile door phone: a volunteer sets the lane
// (Athlete Check-In), a Spectator ticket is held in amber as "Wrong gate" and
// never queued, and an Athlete ticket still admits normally. See #377.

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
  const event = { id: 77, title: 'Copa gate rehearsal', status: 'published', venue_name: 'Field House',
    starts_at: new Date(Date.now() + 3600_000).toISOString(),
    ends_at: new Date(Date.now() + 10_800_000).toISOString(), timezone: 'Pacific/Guam' }
  const payload = {
    schema_version: 2, age_rule_format: 1, age_rule_revision: 1, event, version,
    generated_at: new Date().toISOString(),
    expires_at: new Date(Date.now() + 86_400_000).toISOString(),
    tickets,
  }
  const digest = hash(canonicalJson(payload))
  const signature = crypto.sign('sha256', digest, { key: privateKey, padding: crypto.constants.RSA_PKCS1_PSS_PADDING, saltLength: 32 }).toString('base64url')
  return { payload, digest, signature, algorithm: 'PS256', key_id: hash(publicDer), public_key_spki: publicDer.toString('base64') }
}

const ticket = (id, credential, attendee, type) => ({
  ticket_id: id, code: `HP-T${id}`, credential_hash: hash(credential), attendee_name: attendee, ticket_type: type, ticket_type_name: type.split(' · ')[0], ...(type.includes(' · ') ? { seat: type.split(' · ')[1] } : {}), state: 'valid',
})

async function scan(page, credential) {
  await page.getByLabel('Ticket QR code').fill(credential)
  await page.getByRole('button', { name: 'Check in ticket', exact: true }).click()
}

async function dismissIfPresent(page) {
  const overlay = page.getByTestId('scan-result-overlay')
  if (await overlay.count()) await expect(overlay).toHaveCount(0, { timeout: 5000 })
}

async function dismiss(page) {
  const overlay = page.getByTestId('scan-result-overlay')
  await expect(overlay).toHaveAttribute('data-armed', 'true')
  await overlay.getByRole('button').click()
  await expect(overlay).toHaveCount(0)
}

test('per-scanner gate filter holds wrong-lane tickets in amber at 390px without queuing', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 390, height: 844 })
  const tickets = [
    ticket(1, 'athlete-mina', 'Mina Cruz', 'Athlete Check-In'),
    ticket(2, 'spec-jose', 'Jose Reyes', 'Spectator · Row A Seat 12'),
    ticket(3, 'vip-ana', 'Ana Taitano', 'VIP'),
  ]
  const manifest = signedManifest(1, tickets)
  const device = { id: 9, identifier: 'gate-door', name: 'South door', effective: true, status: 'active',
    authorization_expires_at: new Date(Date.now() + 86_400_000).toISOString(), last_sequence: 0,
    user: { id: 7, name: 'Door Staff' } }

  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { environment: 'test', launch_capabilities: {} }))
  await page.route('**/api/v1/me', route => json(route, { id: 7, role: 'organizer' }))
  await page.route(/\/api\/v1\/organizer\/events(?:\?.*)?$/, route => json(route, { events: [{ id: 77, title: 'Copa gate rehearsal', status: 'published' }], meta: {} }))
  await page.route('**/api/v1/organizer/events/77/scanner_devices', route => json(route, device, 201))
  await page.route(/\/api\/v1\/organizer\/events\/77\/scanner_devices\/9\/manifest(?:\?.*)?$/, route => json(route, manifest))
  await page.route('**/api/v1/organizer/events/77/admissions', route => json(route, { counts: { admitted: 0, remaining: 3, conflicts: 0 }, permissions: {}, recent_actions: [] }))
  let scanRequestCount = 0
  await page.route('**/api/v1/organizer/events/77/scanner_devices/9/scan', route => {
    scanRequestCount += 1
    const athlete = tickets.find(t => t.code === 'HP-T1')
    return json(route, { status: 'ready', ticket: { ...athlete, door_check_mode: 'instant' } })
  })
  await page.route('**/api/v1/organizer/events/77/scanner_devices/9/sync', route => {
    const { actions } = route.request().postDataJSON()
    return json(route, {
      device: { ...device, last_sequence: actions.at(-1).sequence },
      results: actions.map(action => ({ ...action, result: 'accepted' })),
      summary: { admitted: actions.length },
    })
  })

  await page.goto('/dashboard/scanner?event=77')
  await expect(page.getByTestId('scanner-gate-filter')).toBeVisible()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('All lanes')

  // Open the picker and choose the Athlete Check-In lane only.
  await page.getByTestId('scanner-gate-filter-change').click()
  await expect(page.getByTestId('scanner-gate-filter-picker')).toBeVisible()
  const pickerBox = await page.getByTestId('scanner-gate-filter-picker').boundingBox()
  expect(pickerBox).not.toBeNull()
  const saveButton = page.getByTestId('scanner-gate-filter-save')
  const saveBox = await saveButton.boundingBox()
  expect(saveBox).not.toBeNull()
  expect(saveBox.height).toBeGreaterThanOrEqual(44)
  await page.getByTestId('scanner-gate-filter-option-Athlete Check-In').check()
  await saveButton.click()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('Athlete Check-In')
  await expect(page.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'true')
  await page.screenshot({ path: testInfo.outputPath('gate-filter-active-390.png') })

  // A spectator ticket at this phone: held in amber, never queued, no server /scan.
  await scan(page, 'spec-jose')
  const overlay = page.getByTestId('scan-result-overlay')
  await expect(overlay).toHaveAttribute('data-result', 'warning')
  await expect(page.getByRole('alertdialog', { name: 'Wrong gate' })).toBeVisible()
  await expect(overlay).toContainText('Ticket type: Spectator')
  await expect(overlay).toContainText('This phone admits Athlete Check-In')
  await expect(page.getByTestId('scanner-pending-count')).toHaveText('0')
  expect(scanRequestCount).toBe(0)
  await page.screenshot({ path: testInfo.outputPath('gate-filter-wrong-gate-390.png') })
  await dismiss(page)

  // The matching lane admits normally and reaches the server exactly once.
  await scan(page, 'athlete-mina')
  await expect.poll(() => scanRequestCount).toBe(1)
  await expect(page.getByTestId('scan-result-overlay')).toHaveAttribute('data-result', 'success')
  await dismissIfPresent(page)

  // No horizontal overflow at 390px.
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0)

  // The filter survives a reload.
  await page.reload()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('Athlete Check-In')
  await expect(page.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'true')

  // Clearing takes an inline two-step confirmation with 44px targets.
  await page.getByTestId('scanner-gate-filter-change').click()
  await page.getByTestId('scanner-gate-filter-clear').click()
  const confirmClear = page.getByTestId('scanner-gate-filter-clear-confirm')
  const keep = page.getByTestId('scanner-gate-filter-clear-keep')
  expect((await confirmClear.boundingBox()).height).toBeGreaterThanOrEqual(44)
  expect((await keep.boundingBox()).height).toBeGreaterThanOrEqual(44)
  await keep.click()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('Athlete Check-In')
  await page.getByTestId('scanner-gate-filter-clear').click()
  await confirmClear.click()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('All lanes')
  await page.reload()
  await expect(page.getByTestId('scanner-gate-filter-label')).toHaveText('All lanes')
})
