import 'fake-indexeddb/auto'
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import { clearAllAdmissionData, clearEventAdmissionData, queuedActions, saveDevice, saveVerifiedManifest, sha256Hex } from '../../utils/admissionStore'
import { signedManifest } from '../../test/manifestFixture'
import { MANIFEST_REFRESH_INTERVAL_MS, MANIFEST_REFRESH_JITTER_MS } from '../../utils/manifestRefresh'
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

async function prepareOffline(tickets) {
  await saveDevice(eventId, device)
  await saveVerifiedManifest(await signedManifest(eventId, tickets, { expires_at: new Date(Date.now() + 2 * 3_600_000).toISOString() }))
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
    ['cancelled', 'Cancelled ticket'],
    ['refund_pending', 'Refund pending — do not admit'],
    ['transferred', 'Transferred ticket'],
    ['payment_blocked', 'Payment blocked'],
  ])('keeps a %s ticket red with its reason', async (state, message) => {
    await prepareOffline([await ticket(502, 'refused-qr', { state })])
    await enterCode('refused-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(overlay()).toHaveClass('bg-red-700')
    expect(overlay()).toHaveTextContent('Do not admit')
    expect(screen.getByText(message)).toBeInTheDocument()
    expect(screen.queryByText('Can’t verify on this phone')).not.toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('keeps an already-used ticket amber with its own reason', async () => {
    await prepareOffline([await ticket(503, 'used-qr', { state: 'admitted' })])
    await enterCode('used-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Check ticket')
    expect(screen.getByText('Already admitted')).toBeInTheDocument()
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
    expect(await screen.findByText('Already scanned on this device')).toBeInTheDocument()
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
  async function prepareOnline(tickets) {
    serverManifest = await signedManifest(eventId, tickets)
    manifestFailure = null
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Clarity event' }] } })
      if (url.endsWith('/manifest')) return manifestFailure ? Promise.reject(manifestFailure) : Promise.resolve({ data: serverManifest })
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
    expect(screen.getByText('Invalid ticket')).toBeInTheDocument()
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

  it('never swaps the list under a held verification', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], shouldAdvanceTime: true })
    const held = await ticket(551, 'verify-qr', { door_check_mode: 'verify', door_alert_label: 'CHECK ID' })
    await prepareOnline([held])
    serverManifest = await signedManifest(eventId, [held, await ticket(552, 'later-qr')], { version: 2 })
    // Hold the background download until the guest's check is on screen.
    let release
    const pending = new Promise(resolve => { release = resolve })
    apiClient.get.mockImplementation(url => url.endsWith('/manifest') ? pending.then(() => ({ data: serverManifest }))
      : Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } }))
    await act(async () => vi.advanceTimersByTimeAsync(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS))
    await waitFor(() => expect(manifestCalls()).toBeGreaterThan(0))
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
