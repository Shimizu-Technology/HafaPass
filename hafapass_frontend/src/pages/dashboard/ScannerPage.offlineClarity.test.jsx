import 'fake-indexeddb/auto'
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import * as admissionStore from '../../utils/admissionStore'
import { clearAllAdmissionData, clearEventAdmissionData, loadAuthorizedScanner, localScanState, queuedActions, saveDevice, saveVerifiedManifest, sha256Hex } from '../../utils/admissionStore'
import { signedManifest } from '../../test/manifestFixture'
import { MANIFEST_REFRESH_INTERVAL_MS, MANIFEST_REFRESH_JITTER_MS, MANIFEST_STALE_AFTER_MS } from '../../utils/manifestRefresh'
import { journalExport, parseJournal } from '../../utils/admissionJournal'
import { completeScannerBinding, withdrawScannerBinding } from '../../utils/scannerAccountBinding'
import * as reEntryRules from '../../utils/reEntryRules'
import { offlineIdScope } from '../../utils/scannerAgeRules'
import ScannerPage from './ScannerPage'

const camera = vi.hoisted(() => ({ constraints: [], deviceCalls: [], callbacks: [], failConstraints: null }))
vi.mock('../../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() }, getApiAuthContext: () => null, subscribeApiAuthContext: () => () => {} }))
vi.mock('@zxing/browser', () => ({ BrowserQRCodeReader: class {
  decodeFromConstraints(constraints, _video, callback) {
    camera.constraints.push(constraints)
    if (camera.failConstraints) return Promise.reject(camera.failConstraints)
    camera.callbacks.push(callback)
    return Promise.resolve({ stop: vi.fn() })
  }
  decodeFromVideoDevice(deviceId, _video, callback) {
    camera.deviceCalls.push(deviceId)
    camera.callbacks.push(callback)
    return Promise.resolve({ stop: vi.fn() })
  }
} }))

const eventId = 93301
const device = { id: 391, identifier: 'offline-clarity-door', effective: true, last_sequence: 0,
  authorization_expires_at: new Date(Date.now() + 3 * 3_600_000).toISOString() }
const overlay = () => screen.queryByTestId('scan-result-overlay')
const MINUTE = 60_000

const ticket = async (id, code, fields = {}) => ({
  ticket_id: id, code: `HP-T${id}`, state: 'valid', attendee_name: `Guest ${id}`, ticket_type: 'General', credential_hash: await sha256Hex(code), ...fields,
})

async function prepareOffline(tickets, options = {}) {
  await saveDevice(eventId, device)
  await saveVerifiedManifest(await signedManifest(eventId, tickets, { expires_at: new Date(Date.now() + 2 * 3_600_000).toISOString(), ...options }))
  window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
  render(<MemoryRouter><ScannerPage offlineOnly /></MemoryRouter>)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
}

async function enterCode(code) {
  const field = screen.getByLabelText('Ticket QR code')
  fireEvent.change(field, { target: { value: code } })
  fireEvent.submit(field.closest('form'))
}

async function dismiss() {
  const shown = overlay()
  if (shown?.getAttribute('role') !== 'alertdialog') return
  await waitFor(() => expect(shown).toHaveAttribute('data-armed', 'true'))
  fireEvent.click(within(shown).getByRole('button'))
}

beforeEach(async () => {
  vi.clearAllMocks()
  camera.constraints = []
  camera.deviceCalls = []
  camera.callbacks = []
  camera.failConstraints = null
  window.localStorage.clear()
  window.sessionStorage.clear()
  window.localStorage.setItem('hafapass_scanner_user_id', 'offline-clarity-staff')
  await clearAllAdmissionData()
  await clearEventAdmissionData(eventId)
})
afterEach(async () => {
  cleanup()
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  await clearAllAdmissionData()
  window.localStorage.clear()
})

describe('offline photo ID verification', () => {
  const eventMeta = { id: eventId, timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' }
  const ageOptions = { schema_version: 2, age_rule_format: 1, age_rule_revision: 3, event: eventMeta }

  it('uses the signed service day until its boundary and then derives the current day', () => {
    const dayEndsAt = '2027-04-19T19:00:00.000Z'
    const payload = { ...ageOptions, generated_at: '2027-04-19T18:59:00.000Z',
      event: { ...eventMeta, service_day: '2027-04-19', service_day_ends_at: dayEndsAt } }
    const entry = { credential_hash: 'a'.repeat(64), id_check: { min_age: 18, rule_version: 3 } }
    const fallback = vi.spyOn(reEntryRules, 'serviceDayString')
    const boundary = Date.parse(dayEndsAt)

    expect(offlineIdScope(entry, payload, boundary - 1).service_day).toBe('2027-04-19')
    expect(fallback).not.toHaveBeenCalled()
    expect(offlineIdScope(entry, payload, boundary).service_day).toBe('2027-04-20')
    expect(fallback).toHaveBeenCalledWith(boundary, payload.event)
  })

  it('keeps the denial and later admission in the exported journal without marking the denial inside', async () => {
    const entry = await ticket(501, 'synthetic-id-qr', {
      id_check: { min_age: 18, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify', stored_door_alert_label: 'Verify crew pass',
      door_check_mode: 'verify', door_alert_label: 'CHECK ID · 18+ · Verify crew pass', waiver_signed: false,
    })
    await prepareOffline([entry], ageOptions)
    expect(screen.queryByText('Age rules not loaded · check ID manually')).not.toBeInTheDocument()
    const dateFormat = vi.spyOn(Intl, 'DateTimeFormat')
    await enterCode('synthetic-id-qr')
    const first = await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })
    expect(within(first).getByText(/born on or before/)).toBeInTheDocument()
    expect(dateFormat).toHaveBeenCalledWith('en-US', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' })
    expect(within(first).getByText('Verify crew pass')).toBeInTheDocument()
    expect(within(first).getByText('Waiver missing: verify')).toBeInTheDocument()
    fireEvent.click(within(first).getByRole('button', { name: 'Deny ID' }))
    await waitFor(async () => expect(await queuedActions(eventId, device.id)).toHaveLength(1))
    const denied = await localScanState(eventId, entry.ticket_id)
    expect(denied.occupancy_state).toBeUndefined()
    expect(denied.pending_id_denial).toHaveProperty('occurred_at')
    await dismiss()

    await enterCode('synthetic-id-qr')
    const next = await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })
    expect(within(next).getByText(/previous ID denial/i)).toBeInTheDocument()
    fireEvent.click(within(next).getByRole('button', { name: 'ID OK & Admit' }))
    await waitFor(async () => expect(await queuedActions(eventId, device.id)).toHaveLength(2))
    const saved = await queuedActions(eventId, device.id)
    const journal = parseJournal(JSON.stringify(journalExport(eventId, { device_id: device.id }, saved)), eventId)
    expect(journal.actions.map(action => [action.kind, action.id_check_outcome])).toEqual([['id_denied', 'denied'], ['admit', 'ok']])
    expect(journal.actions[0].id_check).toMatchObject({
      credential_hash: entry.credential_hash, rule_version: 3, min_age: 18, service_day: reEntryRules.serviceDayString(Date.now(), eventMeta),
    })
    expect(journal.actions[0].manifest_digest).toEqual(journal.actions[1].manifest_digest)
    expect(await localScanState(eventId, entry.ticket_id)).toMatchObject({ occupancy_state: 'inside', pending_id_denial: denied.pending_id_denial })
  })

  it.each([[18, 'Re-entry · check wristband'], [21, 'Re-entry · check ID']])(
    'presents the appropriate re-entry check at age %s with an 18+ prior proof', async (minAge, label) => {
      const entry = await ticket(502, 'synthetic-re-entry-qr', {
        state: 'admitted', occupancy_state: 'outside', occupancy_day: reEntryRules.serviceDayString(Date.now(), eventMeta),
        last_entry_at: new Date(Date.now() - 30_000).toISOString(),
        id_check: { min_age: minAge, rule_version: 3, timezone: 'Pacific/Guam' },
        stored_door_check_mode: 'instant', door_check_mode: 'verify',
      })
      entry.id_check_coverage = { outcome: 'ok', credential_hash: entry.credential_hash,
        min_age: 18, rule_version: 2, service_day: entry.occupancy_day }
      await prepareOffline([entry], ageOptions)
      await enterCode('synthetic-re-entry-qr')
      expect(await screen.findByRole('dialog', { name: label })).toBeInTheDocument()
      expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    },
  )

  it('shows the offline manual check and the clock hint when a known revision is newer', async () => {
    window.sessionStorage.setItem(`hafapass:scanner-age:v2:offline-clarity-staff:${eventId}`, JSON.stringify({ revision: 4, skewMs: 6 * MINUTE }))
    await prepareOffline([], ageOptions)
    expect(screen.getByText('Age rules not loaded · check ID manually')).toBeInTheDocument()
    expect(screen.getByText(/clock differed from the server by more than 5 minutes/)).toBeInTheDocument()
  })

  it('does not use another scanner owner’s saved revision or clock for the same event', async () => {
    const previousOwner = 'offline-clarity-staff'
    window.sessionStorage.setItem(`hafapass:scanner-age:v2:${previousOwner}:${eventId}`, JSON.stringify({ revision: 6, skewMs: 7 * MINUTE }))
    await prepareOffline([], ageOptions)
    expect(screen.getByText(/clock differed from the server by more than 5 minutes/)).toBeInTheDocument()
    cleanup()
    await clearEventAdmissionData(eventId)
    completeScannerBinding('next-scanner-staff')
    const entry = await ticket(504, 'other-scanner-credential', {
      id_check: { min_age: 18, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'instant', door_check_mode: 'verify',
    })
    await prepareOffline([entry], ageOptions)
    expect(screen.queryByText('Age rules not loaded · check ID manually')).not.toBeInTheDocument()
    expect(screen.queryByText(/clock differed from the server by more than 5 minutes/)).not.toBeInTheDocument()
    await enterCode('other-scanner-credential')
    expect(await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })).toBeInTheDocument()
  })
})

describe('offline scan results', () => {
  it('holds an unknown code in amber with the list age, never as an invalid ticket', async () => {
    await prepareOffline([await ticket(501, 'known-qr')])
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
    await enterCode('sold-after-download-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveClass('bg-amber-500')
    expect(overlay()).toHaveTextContent('Can’t verify on this phone')
    expect(overlay()).toHaveTextContent('Don’t admit yet. Send the guest to the help table, or reconnect and scan again.')
    expect(within(overlay()).getByTestId('scanner-list-age')).toHaveTextContent('List updated just now')
    expect(screen.queryByText('Invalid ticket')).not.toBeInTheDocument()
    expect(screen.queryByText('Do not admit')).not.toBeInTheDocument()
    await dismiss()
    const panel = screen.getByText('Don’t admit yet. Send the guest to the help table, or reconnect and scan again.').closest('[role="status"]')
    expect(panel).toHaveClass('bg-amber-50')
    expect(within(panel).getByText('This ticket may be newer than this phone’s ticket list.')).toBeInTheDocument()
    expect(within(panel).getByTestId('scanner-list-age')).toHaveTextContent('List updated just now')
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it.each([
    ['cancelled', 'Cancelled ticket', 'Cancelled ticket'],
    ['refund_pending', 'Refund pending', 'Refund pending — do not admit'],
    ['transferred', 'Transferred ticket', 'Transferred ticket'],
    ['payment_blocked', 'Payment blocked', 'Payment blocked'],
  ])('keeps a %s ticket red with its reason', async (state, overlayReason, panelMessage) => {
    await prepareOffline([await ticket(502, 'refused-qr', { state })])
    await enterCode('refused-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(overlay()).toHaveClass('bg-red-700')
    expect(overlay()).toHaveTextContent('Do not admit')
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent(overlayReason)
    expect(screen.queryByText('Can’t verify on this phone')).not.toBeInTheDocument()
    await dismiss()
    expect(overlay()).not.toBeInTheDocument()
    const panel = document.getElementById('scan-result-message')?.closest('[role="status"]')
    expect(panel).not.toBeNull()
    expect(within(panel).getByText(panelMessage)).toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('refuses a replaced code in red without naming the ticket\'s current holder', async () => {
    await prepareOffline([await ticket(505, 'current-qr', { attendee_name: 'New Holder', prior_credential_hashes: [await sha256Hex('old-screenshot-qr')] })])
    await enterCode('old-screenshot-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(overlay()).toHaveClass('bg-red-700')
    expect(within(overlay()).getByText('Old ticket code')).toBeInTheDocument()
    expect(screen.getByText(/This QR code was replaced. Ask the guest to open their current ticket/)).toBeInTheDocument()
    expect(screen.queryByText(/New Holder/)).not.toBeInTheDocument()
    expect(screen.queryByText('Can’t verify on this phone')).not.toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    // The current code still admits.
    await dismiss()
    await enterCode('current-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
  })

  it('refuses the old code of a cancelled ticket with the cancellation reason', async () => {
    await prepareOffline([await ticket(506, 'cancelled-now-qr', { state: 'cancelled', prior_credential_hashes: [await sha256Hex('before-cancel-qr')] })])
    await enterCode('before-cancel-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText('Cancelled ticket')).toBeInTheDocument()
    expect(screen.getByText('This QR code is no longer valid. Ask a door manager before admitting.')).toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('keeps an already-used ticket amber with its own reason', async () => {
    await prepareOffline([await ticket(503, 'used-qr', { state: 'admitted' })])
    await enterCode('used-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Check ticket')
    expect(within(overlay()).getByText('Already admitted')).toBeInTheDocument()
  })

  it('shows the list age in the header and flags an old list', async () => {
    await prepareOffline([])
    const realNow = Date.now()
    vi.spyOn(Date, 'now').mockReturnValue(realNow + 12 * MINUTE)
    cleanup()
    render(<MemoryRouter><ScannerPage offlineOnly /></MemoryRouter>)
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated 12 min ago'))
    expect(screen.getByTestId('scanner-list-age')).toHaveAttribute('data-stale', 'true')
    expect(screen.getByTestId('scanner-list-age')).toHaveClass('text-amber-950')
    // Colour is not the only cue.
    expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated 12 min ago · Out of date')
    expect(screen.getByTestId('scanner-list-age-detail')).toHaveTextContent('Out of date — reconnect and tap Sync now')
  })

  it('keeps the verdict panel quiet as the list ages, and describes the overlay with the age', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOffline([await ticket(504, 'known-qr')])
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
    await enterCode('newer-sale-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    const age = within(overlay()).getByTestId('scanner-list-age')
    expect(within(overlay()).getByRole('button')).toHaveAttribute('aria-describedby', age.id)
    await dismiss()
    const panel = screen.getByText('This ticket may be newer than this phone’s ticket list.').closest('[aria-live="assertive"]')
    await act(async () => vi.advanceTimersByTimeAsync(5 * MINUTE))
    await waitFor(() => expect(screen.getAllByTestId('scanner-list-age')[0]).toHaveTextContent('List updated 5 min ago'))
    // The live region keeps the age from the moment of the scan.
    expect(within(panel).getByTestId('scanner-list-age')).toHaveTextContent('List updated just now')
  })
})

describe('offline attendee search', () => {
  it('finds names in the saved list, shows type and status, and admits by the scan rules', async () => {
    await prepareOffline([
      await ticket(511, 'ana-qr', { attendee_name: 'Ana Cruz', ticket_type: 'Adult Spectator' }),
      await ticket(512, 'ana-cancelled-qr', { attendee_name: 'Ana Cruz', ticket_type: 'Child', state: 'cancelled' }),
      await ticket(513, 'tasi-qr', { attendee_name: 'Tåsi Reyes', buyer_name: 'Pat Reyes' }),
    ])
    const user = userEvent.setup()
    const field = screen.getByLabelText('Attendee name or ticket number')
    expect(field).toBeEnabled()
    await user.type(field, 'ana cr')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    expect(await screen.findByText('Results from this phone’s saved ticket list.')).toBeInTheDocument()
    const rows = screen.getAllByText(/^Ana Cruz · HP-T/).map(row => row.closest('.rounded-xl'))
    expect(rows).toHaveLength(2)
    expect(within(rows[0]).getByText('Adult Spectator · Valid')).toBeInTheDocument()
    expect(within(rows[1]).getByText('Child · Cancelled')).toBeInTheDocument()
    expect(within(rows[1]).getByText('Entry unavailable — ask a door manager')).toBeInTheDocument()
    expect(within(rows[1]).getByRole('button', { name: 'Admit' })).toBeDisabled()
    expect(apiClient.get).not.toHaveBeenCalled()
    await user.click(within(rows[0]).getByRole('button', { name: 'Admit' }))
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    const [queued] = await queuedActions(eventId, device.id)
    expect(queued).toMatchObject({ ticket_id: 511, source: 'offline', client_status: 'manual_lookup' })
    // The same rules as a scan: a second Admit is a duplicate on this device.
    await dismiss()
    await user.click(within(screen.getAllByText(/^Ana Cruz · HP-T/)[0].closest('.rounded-xl')).getByRole('button', { name: 'Admit' }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByText('Already scanned on this device')).toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
  })

  it('finds a ticket number and explains an empty result', async () => {
    await prepareOffline([await ticket(521, 'number-qr', { attendee_name: 'Number Guest' })])
    const user = userEvent.setup()
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'HP-T521')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    expect(await screen.findByText('Number Guest · HP-T521')).toBeInTheDocument()
    await user.clear(screen.getByLabelText('Attendee name or ticket number'))
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'Nobody')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    expect(await screen.findByText(/No match in this phone’s saved ticket list/)).toBeInTheDocument()
    expect(screen.queryByText(/@/)).not.toBeInTheDocument()
  })
})

describe('connected scanner', () => {
  let serverManifest
  let manifestFailure
  async function prepareOnline(tickets, options = {}, serverNow) {
    serverManifest = await signedManifest(eventId, tickets, options)
    manifestFailure = null
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Clarity event' }] } })
      if (url.endsWith('/manifest')) return manifestFailure ? Promise.reject(manifestFailure) : Promise.resolve({ data: { ...serverManifest, server_now: serverNow } })
      if (url.endsWith('/search')) return Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
      return Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } })
    })
    apiClient.post.mockImplementation((url, payload) => {
      if (url.endsWith('/scanner_devices')) return Promise.resolve({ data: device })
      if (url.endsWith('/scan')) return Promise.resolve({ data: { status: 'unavailable' } })
      if (url.endsWith('/sync')) return Promise.resolve({ data: { device: { ...device, last_sequence: payload.actions.at(-1).sequence },
        results: payload.actions.map(action => ({ ...action, result: 'accepted' })), summary: {} } })
      throw new Error(`Unexpected POST ${url}`)
    })
    render(<MemoryRouter initialEntries={[`/dashboard/scanner?event=${eventId}`]}><ScannerPage /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Sync now' })).toBeEnabled())
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
  }
  const manifestCalls = () => apiClient.get.mock.calls.filter(([url]) => url.endsWith('/manifest')).length

  it('refuses in red when a just-downloaded list still lacks the code', async () => {
    await prepareOnline([])
    await enterCode('not-on-any-list')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText('Invalid ticket')).toBeInTheDocument()
  })

  it('falls back to the saved list when the search request is lost to weak signal', async () => {
    await prepareOnline([await ticket(531, 'fallback-qr', { attendee_name: 'Signal Guest' })])
    const user = userEvent.setup()
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'signal')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    expect(await screen.findByText('Signal Guest · HP-T531')).toBeInTheDocument()
    expect(screen.getByText('Results from this phone’s saved ticket list.')).toBeInTheDocument()
  })

  it('refreshes the saved list in the background so a later sale verifies offline', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOnline([await ticket(541, 'early-qr')])
    const atSetup = manifestCalls()
    // A walk-up ticket is sold after this phone downloaded its list.
    serverManifest = await signedManifest(eventId, [await ticket(541, 'early-qr'), await ticket(542, 'walk-up-qr')], { version: 2 })
    await act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_INTERVAL_MS - MANIFEST_REFRESH_JITTER_MS / 2 - 1000))
    expect(manifestCalls()).toBe(atSetup)
    await act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_JITTER_MS + 2000))
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    const details = screen.getByText('Device details', { exact: true })
    if (!details.closest('details').open) fireEvent.click(details)
    expect(await screen.findByText(/Saved ticket list · version 2 · 2 tickets/)).toBeInTheDocument()
    expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now')
    // The signal drops: the walk-up ticket now verifies from the saved list.
    fireEvent(window, new Event('offline'))
    await waitFor(() => expect(screen.getByText('Offline mode', { selector: 'p' })).toBeInTheDocument())
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    await enterCode('walk-up-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
  })

  it('does not refresh while the screen is hidden, and catches up when it is shown', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    let visibility = 'hidden'
    vi.spyOn(document, 'visibilityState', 'get').mockImplementation(() => visibility)
    await prepareOnline([])
    const atSetup = manifestCalls()
    await act(async () => vi.advanceTimersByTimeAsync(3 * MANIFEST_REFRESH_INTERVAL_MS))
    expect(manifestCalls()).toBe(atSetup)
    visibility = 'visible'
    fireEvent(document, new Event('visibilitychange'))
    await act(async () => vi.advanceTimersByTimeAsync(100))
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
  })

  it('keeps the saved list and shows its age when a background refresh fails', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOnline([])
    const atSetup = manifestCalls()
    manifestFailure = { response: { status: 503, headers: {} } }
    await act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS))
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.getByText(/Ticket list ready · 0 tickets/)).toBeInTheDocument()
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent(/List updated [45] min ago/))
  })

  const manifestRequests = () => apiClient.get.mock.calls.filter(([url]) => url.endsWith('/manifest'))
  const openDetails = () => {
    const details = screen.getByText('Device details', { exact: true })
    if (!details.closest('details').open) fireEvent.click(details)
  }
  const advanceToRefresh = () => act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS))

  it('keeps a scan correct when a background list arrives while the online check times out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    const door = await ticket(561, 'door-qr')
    await prepareOnline([door], { schema_version: 2 })
    const atSetup = manifestCalls()
    serverManifest = await signedManifest(eventId, [door, await ticket(562, 'walk-up-qr')], { schema_version: 2, version: 2 })
    let releaseList
    const listHeld = new Promise(resolve => { releaseList = resolve })
    let failScan
    const scanHeld = new Promise((_resolve, reject) => { failScan = reject })
    apiClient.get.mockImplementation(url => url.endsWith('/manifest') ? listHeld.then(() => ({ data: serverManifest }))
      : Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } }))
    const sync = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, ...rest) => url.endsWith('/scan') ? scanHeld : sync(url, ...rest))
    await advanceToRefresh()
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    await enterCode('door-qr')
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/scan'))).toBe(true))
    // The background list lands while POST /scan waits on weak signal...
    await act(async () => { releaseList(); await listHeld })
    // Give the phone real time to verify (and, before this fix, save) that list.
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 750)) })
    // ...then the scan request times out and the phone decides offline.
    await act(async () => { failScan(Object.assign(new Error('timeout of 3000ms exceeded'), { code: 'ECONNABORTED' })); await scanHeld.catch(() => {}) })
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    expect(screen.queryByText('Scanner unavailable')).not.toBeInTheDocument()
    // The admission is recorded against the list the guest was checked with.
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url, body]) => url.endsWith('/sync')
      && body.actions.some(action => action.ticket_id === 561 && action.manifest_version === 1))).toBe(true))
    // The new list is saved and shown once that guest is decided.
    openDetails()
    expect(await screen.findByText(/Saved ticket list · version 2 · 2 tickets/)).toBeInTheDocument()
  })

  it('keeps a refusal when a background list was saved after the refused request started', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOnline([await ticket(571, 'refusal-qr', { attendee_name: 'Refusal Guest' })])
    const atSetup = manifestCalls()
    serverManifest = await signedManifest(eventId, [await ticket(571, 'refusal-qr', { attendee_name: 'Refusal Guest' }), await ticket(572, 'new-qr')], { version: 2 })
    let refuseSearch
    const searchHeld = new Promise((_resolve, reject) => { refuseSearch = reject })
    const base = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, ...rest) => url.endsWith('/search') ? searchHeld : base(url, ...rest))
    // A search captures the current grant, then waits on the network.
    fireEvent.change(screen.getByLabelText('Attendee name or ticket number'), { target: { value: 'refusal' } })
    fireEvent.submit(screen.getByLabelText('Attendee name or ticket number').closest('form'))
    await waitFor(() => expect(apiClient.get.mock.calls.some(([url]) => url.endsWith('/search'))).toBe(true))
    // Meanwhile a background refresh saves a newer list under the same grant.
    await advanceToRefresh()
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    openDetails()
    expect(await screen.findByText(/Saved ticket list · version 2/)).toBeInTheDocument()
    await act(async () => {
      refuseSearch(Object.assign(new Error('Forbidden'), { response: { status: 403, data: { error: 'Scanner access was revoked' }, headers: {} } }))
      await searchHeld.catch(() => {})
    })
    expect(await screen.findByText('Scanner access was revoked')).toBeInTheDocument()
    await waitFor(async () => expect(await loadAuthorizedScanner(eventId)).toBeNull())
    expect(screen.queryByText(/Ticket list ready/)).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Sync now' })).toBeDisabled()
  })

  it('asks for background lists by digest, and an unchanged reply only renews the list age', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOnline([await ticket(581, 'same-qr')], { age_rule_format: 1, age_rule_revision: 1 })
    const atSetup = manifestCalls()
    const saved = serverManifest
    expect(manifestRequests().at(-1)[1]?.params).toBeUndefined()
    apiClient.get.mockImplementation(url => url.endsWith('/manifest')
      ? Promise.resolve({ data: { unchanged: true, digest: saved.digest, version: 1 } })
      : Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } }))
    await advanceToRefresh()
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    expect(manifestRequests().at(-1)[1].params).toEqual({ background: 1, known_digest: saved.digest, id_check_capable: true, age_rule_format: 1, age_rule_revision: 1 })
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
    openDetails()
    expect(screen.getByText(/Saved ticket list · version 1 · 1 ticket/)).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it.each([{}, { age_rule_format: 1, age_rule_revision: 1 }])('requests a full list for missing or stale age markers %o', async markers => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    window.sessionStorage.setItem(`hafapass:scanner-age:v2:offline-clarity-staff:${eventId}`, JSON.stringify({ revision: 2 }))
    await prepareOnline([], markers)
    const atSetup = manifestCalls()
    serverManifest = await signedManifest(eventId, [], { version: 2, age_rule_format: 1, age_rule_revision: 2 })
    await advanceToRefresh()
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    expect(manifestRequests().at(-1)[1].params).toEqual({ id_check_capable: true })
    openDetails()
    expect(await screen.findByText(/Saved ticket list · version 2/)).toBeInTheDocument()
  })

  it('drops the previous account’s in-memory clock and revision on the same mounted scanner', async () => {
    await prepareOnline([], { age_rule_format: 1, age_rule_revision: 6 }, new Date(Date.now() + 7 * MINUTE).toISOString())
    expect(screen.getByText(/clock differed from the server by more than 5 minutes/)).toBeInTheDocument()
    const next = await signedManifest(eventId, [], { age_rule_format: 1, age_rule_revision: 3 })
    const previousGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, ...args) => url.endsWith('/manifest') ? Promise.resolve({ data: next }) : previousGet(url, ...args))
    await act(async () => {
      withdrawScannerBinding()
      await clearAllAdmissionData()
      completeScannerBinding('another-live-staff')
    })
    const retry = await screen.findByRole('button', { name: 'Retry event search' })
    fireEvent.click(retry)
    await waitFor(() => expect(window.sessionStorage.getItem(`hafapass:scanner-age:v2:another-live-staff:${eventId}`)).toBe(JSON.stringify({ revision: 3 })))
    expect(screen.queryByText(/clock differed from the server by more than 5 minutes/)).not.toBeInTheDocument()
  })

  async function prepareOnlineDenial() {
    const entry = await ticket(601, 'synthetic-peer-denial')
    const scope = { credential_hash: entry.credential_hash, min_age: 18, rule_version: 1,
      service_day: reEntryRules.serviceDayString(Date.now(), { timezone: 'Pacific/Guam' }) }
    await prepareOnline([entry], { schema_version: 2, age_rule_format: 1, age_rule_revision: 1 })
    const normalPost = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, ...args) => url.endsWith('/scan')
      ? Promise.resolve({ data: { status: 'verification_required', verification_required: true,
        ticket: { ...entry, door_check_mode: 'verify', id_check_scope: scope, id_check_required: true } } })
      : normalPost(url, ...args))
    return entry
  }

  it.each(['accepted', 'rejected'])('shows an exact %s denial ACK written by a peer before its own sync', async verdict => {
    const entry = await prepareOnlineDenial()
    const queue = admissionStore.queueAdmission
    let denial
    vi.spyOn(admissionStore, 'queueAdmission').mockImplementation(async input => {
      denial = await queue(input)
      await admissionStore.applySyncResults(eventId, device, [{
        action_uuid: denial.action_uuid, kind: 'id_denied', result: verdict,
        ticket_id: verdict === 'accepted' ? entry.ticket_id : null,
        reason_code: verdict === 'accepted' ? 'id_denied' : 'verification_required',
      }])
      return denial
    })
    await enterCode('synthetic-peer-denial')
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })).getByRole('button', { name: 'Deny ID' }))
    expect((await screen.findAllByText(verdict === 'accepted' ? 'Denial recorded. Occupancy is unchanged.' : 'ID denial could not be recorded')).length).toBeGreaterThanOrEqual(1)
    expect(screen.queryByText('Sending the denial to the server.')).not.toBeInTheDocument()
    expect((await localScanState(eventId, entry.ticket_id)).occupancy_state).toBeUndefined()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    const owner = 'offline-clarity-staff'
    const receipt = admissionStore.localDenialReceipt
    expect(await receipt(eventId, device.id, entry.ticket_id, denial.action_uuid, owner)).toMatchObject({ result: verdict })
    expect(await receipt(eventId, device.id + 1, entry.ticket_id, denial.action_uuid, owner)).toBeNull()
    expect(await receipt(eventId, device.id, entry.ticket_id, denial.action_uuid, 'another-staff')).toBeNull()
    expect(await receipt(eventId + 1, device.id, entry.ticket_id, denial.action_uuid, owner)).toBeNull()
    expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/sync'))).toBe(false)
  })

  it('keeps the next scan visible when a peer acknowledges an earlier denial', async () => {
    const entry = await prepareOnlineDenial()
    let failSync
    const pendingSync = new Promise((_resolve, reject) => { failSync = reject })
    const normalPost = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, ...args) => url.endsWith('/sync') ? pendingSync : normalPost(url, ...args))
    await enterCode('synthetic-peer-denial')
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })).getByRole('button', { name: 'Deny ID' }))
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/sync'))).toBe(true))
    await dismiss()
    await enterCode('unknown-after-denial')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText('Invalid ticket')).toBeInTheDocument()
    const [denial] = await queuedActions(eventId, device.id)
    await act(async () => {
      await admissionStore.applySyncResults(eventId, device, [{
        action_uuid: denial.action_uuid, ticket_id: entry.ticket_id, kind: 'id_denied', result: 'accepted', reason_code: 'id_denied',
      }])
      failSync(new Error('Synthetic sync timeout'))
      await pendingSync.catch(() => {})
    })
    await waitFor(() => expect(screen.getByRole('button', { name: 'Sync now' })).toBeEnabled())
    expect(within(overlay()).getByText('Invalid ticket')).toBeInTheDocument()
    expect(screen.queryByText('Denial recorded. Occupancy is unchanged.')).not.toBeInTheDocument()
  })

  it('cancels a background poll for Sync now and aborts downloads when the page closes', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    await prepareOnline([await ticket(591, 'sync-qr')], { age_rule_format: 1, age_rule_revision: 1 })
    const atSetup = manifestCalls()
    const synced = serverManifest
    const held = []
    apiClient.get.mockImplementation((url, config) => {
      if (!url.endsWith('/manifest')) return Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } })
      if (config?.params?.background) return new Promise((_resolve, reject) => { held.push(config); config.signal.addEventListener('abort', () => reject(Object.assign(new Error('canceled'), { code: 'ERR_CANCELED' }))) })
      return Promise.resolve({ data: synced })
    })
    await advanceToRefresh()
    await waitFor(() => expect(held).toHaveLength(1))
    fireEvent.click(screen.getByRole('button', { name: 'Sync now' }))
    await waitFor(() => expect(held[0].signal.aborted).toBe(true))
    await waitFor(() => expect(manifestRequests().filter(([, config]) => !config?.params)).toHaveLength(atSetup + 1))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    // A later poll is again a single background request; closing the page cancels it.
    await advanceToRefresh()
    await waitFor(() => expect(held).toHaveLength(2))
    cleanup()
    expect(held[1].signal.aborted).toBe(true)
  })

  // Holds the save of a background list (its second signature check; the first
  // is the in-memory check before it is deferred) until the test releases it.
  function holdListSave(envelope) {
    const realVerify = crypto.subtle.verify.bind(crypto.subtle)
    let checks = 0
    let release
    const released = new Promise(resolve => { release = resolve })
    const save = { held: false, release: () => release() }
    vi.spyOn(crypto.subtle, 'verify').mockImplementation(async (algorithm, key, signature, data) => {
      if (new TextDecoder().decode(data) === envelope.digest && ++checks === 2) { save.held = true; await released }
      return realVerify(algorithm, key, signature, data)
    })
    return save
  }

  it.each([
    ['cancelled', fields => ({ ...fields, state: 'cancelled' }), 'Cancelled ticket'],
    ['given a new code', fields => ({ ...fields, credential_hash: 'f'.repeat(64) }), 'Old ticket code'],
  ])('admits a looked-up guest only as the list saved meanwhile has them (%s)', async (_change, changed, message) => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    const guest = await ticket(601, 'lookup-qr', { attendee_name: 'Lookup Guest' })
    await prepareOnline([guest], { schema_version: 2 })
    fireEvent.change(screen.getByLabelText('Attendee name or ticket number'), { target: { value: 'lookup' } })
    fireEvent.submit(screen.getByLabelText('Attendee name or ticket number').closest('form'))
    const row = (await screen.findByText('Lookup Guest · HP-T601')).closest('.rounded-xl')
    // The next background list has this ticket changed; its save is held.
    serverManifest = await signedManifest(eventId, [changed(guest)], { schema_version: 2, version: 2 })
    const save = holdListSave(serverManifest)
    await advanceToRefresh()
    await waitFor(() => expect(save.held).toBe(true))
    // Admit is tapped on the row from the old list while that save runs...
    fireEvent.click(within(row).getByRole('button', { name: 'Admit' }))
    await act(async () => vi.advanceTimersByTimeAsync(50))
    // ...and the online check gets no answer, so the phone decides from its list.
    await act(async () => { save.release() })
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText(message)).toBeInTheDocument()
    expect(screen.queryByText('Admitted offline')).not.toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('removes access when sync is refused after another tab saved a newer list under the same grant', async () => {
    const door = await ticket(611, 'sync-refusal-qr')
    await prepareOnline([door])
    let refuseSync
    const syncHeld = new Promise((_resolve, reject) => { refuseSync = reject })
    const base = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, ...rest) => url.endsWith('/sync') ? syncHeld : base(url, ...rest))
    await enterCode('sync-refusal-qr')
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/sync'))).toBe(true))
    // A second tab on this phone saves a newer list while POST /sync waits.
    await saveVerifiedManifest(await signedManifest(eventId, [door, await ticket(612, 'peer-qr')], { version: 2 }))
    await act(async () => {
      refuseSync(Object.assign(new Error('Forbidden'), { response: { status: 403, data: { error: 'Scanner access was revoked' }, headers: {} } }))
      await syncHeld.catch(() => {})
    })
    expect(await screen.findByText('Scanner access was revoked')).toBeInTheDocument()
    await waitFor(async () => expect(await loadAuthorizedScanner(eventId)).toBeNull())
    // The unsynced scan stays saved for recovery.
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
  })

  it('finishes setup that starts while a background list is being saved', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    const door = await ticket(621, 'setup-qr')
    await prepareOnline([door])
    serverManifest = await signedManifest(eventId, [door, await ticket(622, 'later-qr')], { version: 2 })
    const save = holdListSave(serverManifest)
    const registrations = () => apiClient.post.mock.calls.filter(([url]) => url.endsWith('/scanner_devices')).length
    const registered = registrations()
    let releaseRegistration
    const registrationHeld = new Promise(resolve => { releaseRegistration = resolve })
    const base = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, ...rest) => url.endsWith('/scanner_devices') ? registrationHeld.then(() => ({ data: device })) : base(url, ...rest))
    await advanceToRefresh()
    await waitFor(() => expect(save.held).toBe(true))
    // The signal blips, so setup runs again while that list is being saved.
    fireEvent(window, new Event('offline'))
    fireEvent(window, new Event('online'))
    // Before this fix, setup registered (and snapshotted the old list) here.
    await waitFor(() => expect(registrations()).toBe(registered + 1), { timeout: 1500 }).catch(() => {})
    await act(async () => { save.release() })
    await waitFor(() => expect(registrations()).toBe(registered + 1))
    await act(async () => { releaseRegistration(); await registrationHeld })
    await waitFor(() => expect(screen.getByRole('button', { name: 'Sync now' })).toBeEnabled())
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(await loadAuthorizedScanner(eventId)).not.toBeNull()
    openDetails()
    expect(await screen.findByText(/Saved ticket list · version 2/)).toBeInTheDocument()
  })

  it('refuses a replaced code in red on the first scan once a refresh finds it', async () => {
    await prepareOnline([])
    serverManifest = await signedManifest(eventId, [await ticket(631, 'reissued-qr', { prior_credential_hashes: [await sha256Hex('first-issue-qr')] })], { version: 2 })
    await enterCode('first-issue-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText('Old ticket code')).toBeInTheDocument()
    expect(screen.queryByText('Invalid ticket')).not.toBeInTheDocument()
  })

  it('never swaps the list under a held verification', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    const held = await ticket(551, 'verify-qr', { door_check_mode: 'verify', door_alert_label: 'CHECK ID' })
    await prepareOnline([held])
    const atSetup = manifestCalls()
    serverManifest = await signedManifest(eventId, [held, await ticket(552, 'later-qr')], { version: 2 })
    // Hold the background download until the guest's check is on screen.
    let release
    const pending = new Promise(resolve => { release = resolve })
    apiClient.get.mockImplementation(url => url.endsWith('/manifest') ? pending.then(() => ({ data: serverManifest }))
      : Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } }))
    await act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS))
    await waitFor(() => expect(manifestCalls()).toBe(atSetup + 1))
    await enterCode('verify-qr')
    const confirm = await screen.findByRole('button', { name: 'Confirm & Admit' })
    await act(async () => { release(); await pending })
    await act(async () => vi.advanceTimersByTimeAsync(50))
    fireEvent.click(confirm)
    await act(async () => vi.advanceTimersByTimeAsync(500))
    await waitFor(() => expect(screen.queryByText('Scan the ticket again')).not.toBeInTheDocument())
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/sync'))).toBe(true))
    const synced = apiClient.post.mock.calls.find(([url]) => url.endsWith('/sync'))[1].actions[0]
    expect(synced).toMatchObject({ ticket_id: 551, manifest_version: 1, confirmed: true })
    const details = screen.getByText('Device details', { exact: true })
    if (!details.closest('details').open) fireEvent.click(details)
    expect(await screen.findByText(/Saved ticket list · version 2/)).toBeInTheDocument()
  })
})

describe('camera fallback', () => {
  const barcodeDetector = window.BarcodeDetector
  beforeEach(() => { delete window.BarcodeDetector })
  afterEach(() => { if (barcodeDetector) window.BarcodeDetector = barcodeDetector })

  it('asks the QR reader for the rear camera', async () => {
    await prepareOffline([])
    fireEvent.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(camera.constraints).toEqual([{ video: { facingMode: { ideal: 'environment' } } }]))
    expect(camera.deviceCalls).toEqual([])
    expect(await screen.findByRole('button', { name: 'Stop camera' })).toBeInTheDocument()
  })

  it('falls back to any camera when the rear-camera request fails', async () => {
    camera.failConstraints = Object.assign(new Error('No rear camera'), { name: 'OverconstrainedError' })
    await prepareOffline([])
    fireEvent.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(camera.deviceCalls).toEqual([undefined]))
    expect(await screen.findByRole('button', { name: 'Stop camera' })).toBeInTheDocument()
  })

  it('reports a denied camera without trying another device', async () => {
    camera.failConstraints = Object.assign(new Error('Denied'), { name: 'NotAllowedError' })
    await prepareOffline([])
    fireEvent.click(screen.getByRole('button', { name: 'Start camera' }))
    expect(await screen.findByText(/Camera permission was denied/)).toBeInTheDocument()
    expect(camera.deviceCalls).toEqual([])
  })
})
