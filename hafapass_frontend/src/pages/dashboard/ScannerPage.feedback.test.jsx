import 'fake-indexeddb/auto'
import { openDB } from 'idb'
import { act, render as testingRender, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import * as admissionStore from '../../utils/admissionStore'
import { clearAllAdmissionData, clearEventAdmissionData, loadUsableManifest, queuedActions, saveDevice, saveVerifiedManifest, sha256Hex } from '../../utils/admissionStore'
import { signedManifest } from '../../test/manifestFixture'
import { SCANNER_SOUND_KEY } from '../../hooks/useScanSound'
import { serviceDayString } from '../../utils/reEntryRules'
import ScannerPage, { ADMITTED_OVERLAY_MS, OVERLAY_TAP_GUARD_MS, SAME_CREDENTIAL_QUIET_MS } from './ScannerPage'

const render = element => testingRender(<MemoryRouter>{element}</MemoryRouter>)
const camera = vi.hoisted(() => ({ callbacks: [] }))
vi.mock('../../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() }, getApiAuthContext: () => null, subscribeApiAuthContext: () => () => {} }))
vi.mock('@zxing/browser', () => ({ BrowserQRCodeReader: class {
  decodeFromConstraints(_constraints, _video, callback) { camera.callbacks.push(callback); return Promise.resolve({ stop: vi.fn() }) }
} }))

const eventId = 92101
const device = { id: 91, identifier: 'door-feedback', effective: true, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
const overlay = () => screen.queryByTestId('scan-result-overlay')
const dismissButton = () => screen.getByRole('button', { name: /Dismiss scan result$/ })
// A newly shown overlay ignores taps briefly; wait until it accepts them.
const armed = () => waitFor(() => expect(overlay()).toHaveAttribute('data-armed', 'true'))
const wait = ms => act(async () => { await new Promise(resolve => setTimeout(resolve, ms)) })
const cameraRead = code => act(async () => camera.callbacks.at(-1)({ getText: () => code }))

// Records every tone the scanner schedules.
function installAudio() {
  const tones = []
  const contexts = []
  const resumes = []
  class FakeAudioContext {
    constructor() { this.state = 'running'; this.currentTime = 0; this.destination = {}; contexts.push(this) }
    resume() { resumes.push(this); return Promise.resolve() }
    close() { this.state = 'closed'; return Promise.resolve() }
    createGain() { return { gain: { setValueAtTime: vi.fn(), exponentialRampToValueAtTime: vi.fn() }, connect: vi.fn() } }
    createOscillator() {
      const tone = { type: null, frequency: null }
      tones.push(tone)
      return { set type(value) { tone.type = value }, frequency: { setValueAtTime: value => { tone.frequency = value } },
        connect: vi.fn(), start: vi.fn(), stop: vi.fn() }
    }
  }
  vi.stubGlobal('AudioContext', FakeAudioContext)
  return { tones, contexts, resumes }
}

// Codes these tests use for a definite refusal: cancelled tickets on the saved
// list. A code missing from the list is held in amber instead (see below).
const REFUSED_CODES = ['unknown-qr', 'stale-tap-qr', 'not-a-ticket', 'view-manual-qr', 'unknown-tone-qr', 'prime-unknown-qr', 'silent-unknown-qr']
const refusedTickets = () => Promise.all(REFUSED_CODES.map(async (code, index) => ({
  ticket_id: 900 + index, state: 'cancelled', attendee_name: 'Cancelled guest', ticket_type: 'General', credential_hash: await sha256Hex(code),
})))

async function prepareOffline(tickets, schemaVersion = 1) {
  await saveDevice(eventId, device)
  await saveVerifiedManifest(await signedManifest(eventId, [...tickets, ...await refusedTickets()], { schema_version: schemaVersion }))
  window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
  render(<ScannerPage offlineOnly />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
}

// A connected scanner whose sync replies are held until acknowledge() is called.
async function prepareOnline(tickets, schemaVersion = 1, previewScan = null) {
  let manifest = await signedManifest(eventId, tickets, { schema_version: schemaVersion })
  apiClient.get.mockImplementation(url => {
    if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Feedback Event' }] } })
    if (url.endsWith('/manifest')) return Promise.resolve({ data: manifest })
    if (url.endsWith('/search')) return Promise.resolve({ data: tickets.map(ticket => ({ id: ticket.ticket_id, code: `HP-T${ticket.ticket_id}`,
      attendee_name: ticket.attendee_name, ticket_type: ticket.ticket_type, status: 'issued', admission_allowed: true })) })
    return Promise.resolve({ data: { counts: { admitted: 0, remaining: tickets.length, conflicts: 0, rejected: 0 }, permissions: {}, recent_actions: [] } })
  })
  const replies = []
  apiClient.post.mockImplementation((url, payload) => {
    if (url.endsWith('/scan')) {
      if (previewScan) return previewScan()
      const ticket = manifest.payload.tickets.find(entry => entry.ticket_id === payload.ticket_id)
      return Promise.resolve({ data: { status: ticket.door_check_mode === 'verify' ? 'verification_required' : 'ready', ticket } })
    }
    if (!url.endsWith('/sync')) return Promise.resolve({ data: device })
    const reply = { data: { device: { ...device, last_sequence: payload.actions.at(-1).sequence }, summary: {}, results: payload.actions.map(action => ({
      action_uuid: action.action_uuid, ticket_id: action.ticket_id, kind: action.kind, result: 'accepted', reason_code: 'admitted' })) } }
    return new Promise(resolve => { replies.push(overrides => resolve({
      data: { ...reply.data, results: reply.data.results.map(result => ({ ...result, ...overrides })) },
    })) })
  })
  render(<ScannerPage />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
  return {
    offerManifest: envelope => { manifest = envelope },
    acknowledge: async (overrides = {}) => {
      await waitFor(() => expect(replies.length).toBeGreaterThan(0))
      await act(async () => replies.shift()(overrides))
    },
  }
}

async function enterCode(user, code) {
  await user.type(screen.getByLabelText('Ticket QR code'), code)
  await user.click(screen.getByRole('button', { name: 'Check in ticket' }))
}

async function alumniTicket(mode = 'verify') {
  return {
    ticket_id: 502, state: 'valid', attendee_name: 'Maria Cruz', ticket_type_name: 'Alumni', ticket_type: 'Alumni',
    door_check_mode: mode, door_alert_label: 'FREE ALUMNI — CHECK ID', buyer_name: 'Pat Cruz',
    door_instructions: 'Confirm graduation year', door_fields: [{ label: 'Graduation Year', value: '1998' }],
    credential_hash: await sha256Hex('alumni-qr'),
  }
}

describe('door scan feedback', () => {
  let vibrate
  beforeEach(async () => {
    vi.clearAllMocks()
    camera.callbacks = []
    window.localStorage.clear()
    window.sessionStorage.clear()
    await clearAllAdmissionData()
    await clearEventAdmissionData(eventId)
    vibrate = vi.fn()
    vi.stubGlobal('navigator', new Proxy(navigator, { get: (target, name) => name === 'vibrate' ? vibrate : Reflect.get(target, name) }))
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    window.localStorage.clear()
    window.sessionStorage.clear()
  })

  it('flashes admitted full screen, then clears itself and keeps the result below the camera', async () => {
    await prepareOffline([{ ticket_id: 501, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('admit-qr') }])
    const user = userEvent.setup()
    await enterCode(user, 'admit-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'success'))
    expect(overlay()).toHaveClass('fixed', 'inset-0', 'z-[60]', 'bg-emerald-800')
    expect(overlay()).toHaveTextContent('Admitted')
    expect(overlay()).not.toHaveTextContent('Tap to continue')
    expect(overlay()).not.toHaveFocus()
    expect(vibrate).toHaveBeenCalledWith(80)
    const panel = screen.getByText('Admitted offline').closest('[role="status"]')
    expect(document.getElementById('scanner-camera').compareDocumentPosition(panel) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    await waitFor(() => expect(overlay()).not.toBeInTheDocument(), { timeout: ADMITTED_OVERLAY_MS + 1000 })
    expect(screen.getByText('Admitted offline')).toBeInTheDocument()
  })

  it.each(['online', 'offline'])('shows door details and admits an instant v2 ticket %s without a hold', async mode => {
    const tickets = [await alumniTicket('instant')]
    const online = mode === 'online' ? await prepareOnline(tickets, 2) : null
    if (!online) await prepareOffline(tickets, 2)
    const user = userEvent.setup()
    await enterCode(user, 'alumni-qr')
    if (online) await online.acknowledge()
    const green = await screen.findByTestId('scan-result-overlay')
    expect(green).toHaveAttribute('data-result', 'success')
    for (const text of ['Alumni', 'Maria Cruz', '1998', 'Bought by Pat Cruz', 'Confirm graduation year']) {
      expect(within(green).getByText(text, { exact: true })).toBeInTheDocument()
    }
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
  })

  it.each(['online', 'offline'])('holds, cancels, and explicitly confirms a v2 ticket %s', async mode => {
    const tickets = [await alumniTicket()]
    const online = mode === 'online' ? await prepareOnline(tickets, 2) : null
    if (!online) await prepareOffline(tickets, 2)
    const user = userEvent.setup()
    await enterCode(user, 'alumni-qr')
    const hold = await screen.findByRole('dialog', { name: 'FREE ALUMNI — CHECK ID' })
    expect(hold).toHaveFocus()
    expect(hold).toHaveTextContent('For: Maria Cruz')
    expect(hold).toHaveTextContent('Graduation Year: 1998')
    expect(hold).toHaveTextContent('Bought by Pat Cruz')
    expect(hold).toHaveTextContent('Confirm graduation year')
    expect(await queuedActions(eventId, device.id)).toEqual([])
    await user.tab()
    expect(within(hold).getByRole('button', { name: 'Confirm & Admit' })).toHaveFocus()
    await user.tab()
    expect(within(hold).getByRole('button', { name: 'Do Not Admit / Cancel' })).toHaveFocus()
    await user.keyboard('{Enter}')
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toEqual([])
    expect(apiClient.post.mock.calls.filter(([url]) => url.endsWith('/sync'))).toHaveLength(0)

    await enterCode(user, 'alumni-qr')
    await user.click(await screen.findByRole('button', { name: 'Confirm & Admit' }))
    if (online) {
      await online.acknowledge()
      const sent = apiClient.post.mock.calls.find(([url]) => url.endsWith('/sync'))
      expect(sent[1].actions).toEqual([expect.objectContaining({ confirmed: true, source: 'online' })])
    } else {
      await waitFor(async () => expect(await queuedActions(eventId, device.id)).toEqual([
        expect.objectContaining({ confirmed: true, source: 'offline', manifest_version: 1 }),
      ]))
    }
    expect(await screen.findByTestId('scan-result-overlay')).toHaveAttribute('data-result', 'success')
    await enterCode(user, 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByText('Already scanned on this device')).toBeInTheDocument()
    expect(within(overlay()).getByText('Maria Cruz')).toBeInTheDocument()
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent(/^Prior scan · /)
  })

  for (const mode of ['instant', 'verify']) {
    it.each([
      ['a timeout', () => Promise.reject({ code: 'ECONNABORTED' })],
      ['a network error', () => Promise.reject({ code: 'ERR_NETWORK' })],
      ['HTTP 503', () => Promise.reject({ response: { status: 503 } })],
      ['HTTP 429', () => Promise.reject({ response: { status: 429 } })],
      ['a captive portal', () => Promise.resolve({ data: '<html>Sign in to Wi-Fi</html>' })],
    ])(`uses the signed manifest for a v2 ${mode} ticket after %s`, async (_label, previewScan) => {
      const online = await prepareOnline([await alumniTicket(mode)], 2, previewScan)
      const user = userEvent.setup()
      await enterCode(user, 'alumni-qr')
      if (mode === 'verify') {
        const hold = await screen.findByRole('dialog', { name: 'FREE ALUMNI — CHECK ID' })
        expect(hold).toHaveTextContent('Graduation Year: 1998')
        expect(await queuedActions(eventId, device.id)).toEqual([])
        await user.click(within(hold).getByRole('button', { name: 'Confirm & Admit' }))
      } else {
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
      }
      expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
      expect(await screen.findByTestId('scan-result-overlay')).toHaveAttribute('data-result', 'success')
      const [action] = await queuedActions(eventId, device.id)
      expect(action).toMatchObject({ ticket_id: 502, source: 'offline' })
      expect(action.confirmed).toBe(mode === 'verify' ? true : undefined)
      await online.acknowledge()
      expect(await screen.findByText('Admission confirmed')).toBeInTheDocument()
      const calls = apiClient.post.mock.calls
      expect(calls.filter(([url]) => url.endsWith('/scan'))).toHaveLength(1)
      expect(calls.find(([url]) => url.endsWith('/sync'))[1].actions[0]).toMatchObject({ source: 'offline', action_uuid: action.action_uuid })
    })
  }

  it.each([
    ['HTTP 422', () => Promise.reject({ response: { status: 422, data: { error: 'Ticket refused' } } }), 'Ticket refused'],
    ['HTTP 403', () => Promise.reject({ response: { status: 403, data: { error: 'Scanner access refused' } } }), 'Scanner access refused'],
    ['a rejected body', () => Promise.resolve({ data: { status: 'rejected', reason_code: 'cancelled' } }), 'Cancelled ticket'],
    ['a rejection in HTTP 503', () => Promise.reject({ response: { status: 503, data: { status: 'rejected', reason_code: 'cancelled' } } }), 'Cancelled ticket'],
  ])('does not fall back to a valid signed entry after %s', async (_label, previewScan, message) => {
    await prepareOnline([await alumniTicket('instant')], 2, previewScan)
    await enterCode(userEvent.setup(), 'alumni-qr')
    expect((await screen.findAllByText(message, { exact: true })).length).toBeGreaterThanOrEqual(1)
    expect(await queuedActions(eventId, device.id)).toEqual([])
    expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/sync'))).toBe(false)
    expect(screen.queryByText('Admitted offline')).not.toBeInTheDocument()
  })

  it('still refuses a ticket that was cancelled in the signed list when the online preview fails', async () => {
    const ticket = { ...await alumniTicket(), state: 'cancelled' }
    await prepareOnline([ticket], 2, () => Promise.reject({ code: 'ERR_NETWORK' }))
    await enterCode(userEvent.setup(), 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByText('Cancelled ticket')).toBeInTheDocument()
    expect(within(overlay()).getByText('Maria Cruz')).toBeInTheDocument()
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toEqual([])
  })

  it('refreshes a stale v1 manifest after the server requires confirmation and holds the next scan', async () => {
    const ticket = await alumniTicket()
    const { door_check_mode: _mode, ...legacy } = ticket
    const online = await prepareOnline([legacy])
    const user = userEvent.setup()
    online.offerManifest(await signedManifest(eventId, [ticket], { schema_version: 2, version: 2 }))
    await enterCode(user, 'alumni-qr')
    await online.acknowledge({ result: 'rejected', reason_code: 'verification_required' })
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByText('This ticket needs door verification')).toBeInTheDocument()
    await waitFor(async () => expect((await loadUsableManifest(eventId))?.payload.schema_version).toBe(2))
    await armed()
    await user.click(dismissButton())
    await enterCode(user, 'alumni-qr')
    expect(await screen.findByRole('dialog', { name: 'FREE ALUMNI — CHECK ID' })).toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toEqual([])
    expect(apiClient.post.mock.calls.filter(([url]) => url.endsWith('/sync'))).toHaveLength(1)
  })

  it('pauses camera reads until the verification hold is canceled', async () => {
    const other = { ticket_id: 503, state: 'valid', attendee_name: 'Next guest', credential_hash: await sha256Hex('next-qr') }
    await prepareOffline([await alumniTicket(), other], 2)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(camera.callbacks).toHaveLength(1))
    await enterCode(user, 'alumni-qr')
    await screen.findByRole('dialog')
    await cameraRead('next-qr')
    expect(await queuedActions(eventId, device.id)).toEqual([])
    await user.click(screen.getByRole('button', { name: 'Do Not Admit / Cancel' }))
    await cameraRead('next-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    expect(await queuedActions(eventId, device.id)).toEqual([expect.objectContaining({ ticket_id: 503 })])
  })

  it('holds a refusal until tapped, returns focus, and lets the next scan through', async () => {
    await prepareOffline([{ ticket_id: 502, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('next-qr') }])
    const user = userEvent.setup()
    // Staff who submit with Enter get their place in the form back.
    await user.type(screen.getByLabelText('Ticket QR code'), 'unknown-qr{Enter}')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(overlay()).toHaveClass('bg-red-700')
    expect(overlay()).toHaveTextContent('Do not admit')
    expect(overlay()).toHaveTextContent('Tap to continue')
    // A modal alert dialog that names the verdict and the reason.
    const dialog = screen.getByRole('alertdialog', { name: 'Do not admit' })
    expect(dialog).toBe(overlay())
    expect(dialog).toHaveAttribute('aria-modal', 'true')
    expect(dialog).toHaveAccessibleDescription('Cancelled ticket')
    expect(screen.getByRole('button', { name: 'Do not admit. Dismiss scan result' })).toHaveFocus()
    expect(vibrate).toHaveBeenCalledWith([100, 60, 100])
    expect(within(overlay()).getByText('Cancelled ticket')).toBeInTheDocument()
    expect(within(overlay()).getByText('Cancelled guest')).toBeInTheDocument()
    // Focus stays inside the dialog while it is open.
    await user.tab()
    expect(dismissButton()).toHaveFocus()
    await user.tab({ shift: true })
    expect(dismissButton()).toHaveFocus()
    await wait(ADMITTED_OVERLAY_MS + 200)
    expect(overlay()).toBeInTheDocument()
    await user.click(dismissButton())
    expect(overlay()).not.toBeInTheDocument()
    expect(screen.getByLabelText('Ticket QR code')).toHaveFocus()
    expect(screen.getByText('Cancelled ticket')).toBeInTheDocument()
    await enterCode(user, 'next-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'success'))
    expect(screen.getByText('Admitted offline')).toBeInTheDocument()
  })

  it('shows needs-attention results in amber and dismisses them with Escape', async () => {
    await prepareOffline([{ ticket_id: 503, state: 'admitted', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('used-qr') }])
    const user = userEvent.setup()
    await enterCode(user, 'used-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveClass('bg-amber-500', 'text-neutral-950')
    expect(overlay()).toHaveTextContent('Check ticket')
    expect(within(overlay()).getByText('Already admitted')).toBeInTheDocument()
    expect(within(overlay()).getByText('Guest')).toBeInTheDocument()
    expect(screen.getByRole('alertdialog', { name: 'Check ticket' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Check ticket. Dismiss scan result' })).toHaveFocus()
    await armed()
    await user.keyboard('{Escape}')
    expect(overlay()).not.toBeInTheDocument()
  })

  it('ignores a dismiss tap or key that lands just as a refusal appears', async () => {
    await prepareOffline([])
    const user = userEvent.setup()
    await enterCode(user, 'stale-tap-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(overlay()).toHaveAttribute('data-armed', 'false')
    await user.click(dismissButton())
    await user.keyboard('{Escape}')
    expect(overlay()).toBeInTheDocument()
    await wait(OVERLAY_TAP_GUARD_MS + 50)
    expect(overlay()).toHaveAttribute('data-armed', 'true')
    await user.click(dismissButton())
    expect(overlay()).not.toBeInTheDocument()
  })

  it('pauses camera decisions while a refusal is on screen and resumes after the tap', async () => {
    await prepareOffline([{ ticket_id: 504, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('camera-qr') }])
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(camera.callbacks).toHaveLength(1))
    await cameraRead('not-a-ticket')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    // After the cool-down the next guest's code is still not decided unseen.
    await wait(1900)
    await cameraRead('camera-qr')
    await wait(50)
    expect(overlay()).toHaveAttribute('data-result', 'error')
    expect(screen.queryByText('Admitted offline')).not.toBeInTheDocument()
    await armed()
    await user.click(dismissButton())
    expect(overlay()).not.toBeInTheDocument()
    // The refused code still in view stays ignored; the next guest goes through.
    await cameraRead('not-a-ticket')
    await wait(50)
    expect(overlay()).not.toBeInTheDocument()
    await cameraRead('camera-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'success'))
    expect(screen.getByText('Admitted offline')).toBeInTheDocument()
  })

  it('ignores the same code held in front of the camera after it is admitted, but not manual entry', async () => {
    vi.useFakeTimers({ toFake: ['Date'] })
    try {
      await prepareOffline([{ ticket_id: 506, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('held-qr') }])
      const user = userEvent.setup()
      await user.click(screen.getByRole('button', { name: 'Start camera' }))
      await waitFor(() => expect(camera.callbacks).toHaveLength(1))
      await cameraRead('held-qr')
      await waitFor(() => expect(screen.getByText('Admitted offline')).toBeInTheDocument())
      await waitFor(() => expect(overlay()).not.toBeInTheDocument(), { timeout: ADMITTED_OVERLAY_MS + 1000 })
      await wait(1900)
      // Still held up after the cool-down: no "Already scanned" and no amber.
      await cameraRead('held-qr')
      await wait(50)
      expect(overlay()).not.toBeInTheDocument()
      expect(screen.queryByText('Already scanned on this device')).not.toBeInTheDocument()
      // Each repeated read keeps the window open while the code stays in view.
      vi.setSystemTime(Date.now() + SAME_CREDENTIAL_QUIET_MS - 1000)
      await cameraRead('held-qr')
      vi.setSystemTime(Date.now() + SAME_CREDENTIAL_QUIET_MS - 1000)
      await cameraRead('held-qr')
      await wait(50)
      expect(screen.queryByText('Already scanned on this device')).not.toBeInTheDocument()
      // Out of view long enough, the same code is checked again.
      vi.setSystemTime(Date.now() + SAME_CREDENTIAL_QUIET_MS + 1)
      await cameraRead('held-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
      expect(within(overlay()).getByText('Already scanned on this device')).toBeInTheDocument()
      expect(within(overlay()).getByText('Guest')).toBeInTheDocument()
      expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent(/^Prior scan · /)
      await armed()
      await user.click(dismissButton())
      expect(overlay()).not.toBeInTheDocument()
      // The camera ignores the code again, but manual entry still checks it.
      await wait(1900)
      await cameraRead('held-qr')
      await wait(50)
      expect(overlay()).not.toBeInTheDocument()
      await enterCode(user, 'held-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    } finally {
      vi.useRealTimers()
    }
  }, 15_000)

  it('brings the result panel into view after a camera scan without motion', async () => {
    // jsdom does not implement scrollIntoView.
    const scrollIntoView = vi.fn()
    Object.defineProperty(Element.prototype, 'scrollIntoView', { configurable: true, value: scrollIntoView })
    onTestFinished(() => { delete Element.prototype.scrollIntoView })
    await prepareOffline([{ ticket_id: 507, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('view-qr') }])
    const user = userEvent.setup()
    await enterCode(user, 'view-manual-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(scrollIntoView).not.toHaveBeenCalled()
    await armed()
    await user.click(dismissButton())
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(camera.callbacks).toHaveLength(1))
    await cameraRead('view-qr')
    await waitFor(() => expect(scrollIntoView).toHaveBeenCalledWith({ block: 'nearest', behavior: 'instant' }))
    expect(scrollIntoView.mock.contexts.at(-1)).toBe(screen.getByText('Admitted offline').closest('[role="status"]'))
    expect(document.querySelector('#scanner-camera .relative')).toHaveClass('max-h-[60dvh]', 'landscape:max-h-[45dvh]')
  })

  it('clears an amber "Already scanned" overlay once the server confirms that admission', async () => {
    const { acknowledge } = await prepareOnline([{ ticket_id: 601, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('confirm-qr') }])
    const user = userEvent.setup()
    await enterCode(user, 'confirm-qr')
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
    expect(overlay()).not.toBeInTheDocument()
    await enterCode(user, 'confirm-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByText('Already scanned on this device')).toBeInTheDocument()
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent(/Prior scan · /)
    expect(vibrate).toHaveBeenCalledTimes(1)
    await acknowledge()
    expect(await screen.findByText('Admission confirmed')).toBeInTheDocument()
    expect(overlay()).not.toBeInTheDocument()
    expect(screen.queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
    expect(screen.queryByText(/Prior scan/i)).not.toBeInTheDocument()
    expect(vibrate).toHaveBeenCalledTimes(1)
  })

  it('stays neutral while waiting online, flashes the verdict, and never flashes an Undo', async () => {
    const ticket = { ticket_id: 501, state: 'admitted', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('undo-qr') }
    const initial = await signedManifest(eventId, [ticket])
    const renewed = await signedManifest(eventId, [{ ...ticket, state: 'valid' }], { version: 2 })
    let manifestCalls = 0
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Feedback Event' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: ++manifestCalls === 1 ? initial : renewed })
      return Promise.resolve({ data: { counts: { admitted: 0, remaining: 1, conflicts: 0, rejected: 0 }, permissions: { can_reverse: true },
        recent_actions: [{ action_uuid: 'original-admission', ticket_id: 501, kind: 'admit', result: 'accepted', attendee: { attendee_name: 'Guest' } }] } })
    })
    let acknowledge = null
    apiClient.post.mockImplementation((url, payload) => {
      if (!url.endsWith('/sync')) return Promise.resolve({ data: device })
      const action = payload.actions[0]
      const reply = { data: { device: { ...device, last_sequence: action.sequence }, summary: {}, results: [{
        action_uuid: action.action_uuid, ticket_id: 501, kind: action.kind, result: 'accepted', reason_code: action.kind === 'reverse' ? 'reversed' : 'admitted' }] } }
      if (action.kind === 'reverse') return Promise.resolve(reply)
      return new Promise(resolve => { acknowledge = () => resolve(reply) })
    })
    render(<ScannerPage />)
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Undo admission for HP-T501' }))
    expect(await screen.findByText('Admission reversal confirmed')).toBeInTheDocument()
    expect(overlay()).not.toBeInTheDocument()
    expect(vibrate).not.toHaveBeenCalled()
    await user.click(screen.getByText('Device details', { exact: true }))
    await screen.findByText(/Saved ticket list · version 2/)
    await enterCode(user, 'undo-qr')
    await screen.findByText('Waiting for server confirmation')
    expect(overlay()).not.toBeInTheDocument()
    await waitFor(() => expect(acknowledge).not.toBeNull())
    await act(async () => acknowledge())
    expect(await screen.findByText('Admission confirmed')).toBeInTheDocument()
    expect(overlay()).toHaveAttribute('data-result', 'success')
    expect(vibrate).toHaveBeenCalledTimes(1)
  })

  it('shows reason, attendee name, and authoritative prior check-in time on the first online already_admitted flash with production response shape', async () => {
    const ticket = await alumniTicket('instant')
    await prepareOnline([ticket], 2, () => Promise.resolve({
      data: {
        status: 'rejected',
        reason_code: 'already_admitted',
        details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
        age_rule_format: 1,
        age_rule_revision: 1,
      },
    }))
    await enterCode(userEvent.setup(), 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Already admitted')
    expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent('Maria Cruz')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
  })

  it('shows authoritative prior check-in time on a freshly downloaded offline manifest duplicate', async () => {
    const admittedTicket = {
      ...(await alumniTicket('instant')),
      state: 'admitted',
      checked_in_at: '2026-12-14T08:15:00.000000Z',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
    }
    await prepareOffline([admittedTicket], 2)
    await enterCode(userEvent.setup(), 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Already admitted')
    expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent('Maria Cruz')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
  })

  it('replaces a losing offline attempt timestamp with the server authoritative prior time on already_admitted sync conflict', async () => {
    const ticket = await alumniTicket('instant')
    const { acknowledge } = await prepareOnline([ticket], 2)
    const user = userEvent.setup()
    await enterCode(user, 'alumni-qr')
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
    await acknowledge({
      result: 'conflict',
      reason_code: 'already_admitted',
      occurred_at: '2026-12-14T09:30:00.000000Z',
      details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
    })
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Already admitted on another device')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
    await armed()
    await user.click(dismissButton())

    // Subsequent local rescan uses the server's authoritative time (6:15 PM), never the losing attempt (7:30 PM).
    await enterCode(user, 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
  })

  it('prefers verified signed-manifest time over a legacy pre-upgrade already_admitted conflict in IndexedDB', async () => {
    const admittedTicket = {
      ...(await alumniTicket('instant')),
      state: 'admitted',
      checked_in_at: '2026-12-14T08:15:00.000000Z',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
    }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [admittedTicket, ...await refusedTickets()], { schema_version: 2 }))
    // Seed a legacy pre-upgrade already_admitted conflict directly (no prior_time_authoritative flag)
    // to verify read precedence even before a fresh manifest download repairs IndexedDB.
    const db = await openDB('hafapass-admissions')
    await db.put('scan_states', {
      event_id: eventId,
      ticket_id: admittedTicket.ticket_id,
      status: 'conflict',
      reason_code: 'already_admitted',
      action_uuid: 'legacy-pre-upgrade-conflict',
      occurred_at: '2026-12-14T08:45:00.000Z',
      last_entry_at: '2026-12-14T08:45:00.000Z',
    })
    db.close()

    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(userEvent.setup(), 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).not.toHaveTextContent('6:45 PM')
  })

  it('suppresses an untrusted legacy pre-upgrade already_admitted conflict time when the signed manifest has no check-in time', async () => {
    const admittedTicket = {
      ...(await alumniTicket('instant')),
      state: 'admitted',
    }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [admittedTicket, ...await refusedTickets()], { schema_version: 2 }))
    const db = await openDB('hafapass-admissions')
    await db.put('scan_states', {
      event_id: eventId,
      ticket_id: admittedTicket.ticket_id,
      status: 'conflict',
      reason_code: 'already_admitted',
      action_uuid: 'legacy-pre-upgrade-no-manifest-time',
      occurred_at: '2026-12-14T08:45:00.000Z',
      last_entry_at: '2026-12-14T08:45:00.000Z',
    })
    db.close()

    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(userEvent.setup(), 'alumni-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
    expect(overlay()).not.toHaveTextContent('6:45 PM')
  })

  it('preserves ee278297 server-confirmed details.prior_entry_at before and after saving a fresh signed manifest without a check-in time', async () => {
    const confirmedTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 701,
      state: 'admitted',
      credential_hash: await sha256Hex('ee278297-confirmed-qr'),
    }
    const untrustedTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 702,
      attendee_name: 'Jose Cruz',
      state: 'admitted',
      credential_hash: await sha256Hex('legacy-untrusted-qr'),
    }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [confirmedTicket, untrustedTicket, ...await refusedTickets()], { version: 1, schema_version: 2 }))
    const db = await openDB('hafapass-admissions')
    // ee278297-shape already_admitted record: explicit details.prior_entry_at, no prior_time_authoritative flag.
    await db.put('scan_states', {
      event_id: eventId,
      ticket_id: confirmedTicket.ticket_id,
      status: 'conflict',
      reason_code: 'already_admitted',
      action_uuid: 'ee278297-confirmed-conflict',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
      details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
    })
    // Untrusted pre-ee278297 legacy conflict: no details.prior_entry_at, no prior_time_authoritative flag.
    await db.put('scan_states', {
      event_id: eventId,
      ticket_id: untrustedTicket.ticket_id,
      status: 'conflict',
      reason_code: 'already_admitted',
      action_uuid: 'legacy-untrusted-conflict',
      occurred_at: '2026-12-14T08:45:00.000Z',
      last_entry_at: '2026-12-14T08:45:00.000Z',
    })
    db.close()

    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    const user = userEvent.setup()
    const firstRender = render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    // Before saving a fresh manifest: confirmed receipt time (6:15 PM) is shown; untrusted 6:45 PM is suppressed.
    await enterCode(user, 'ee278297-confirmed-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
    await armed()
    await user.click(dismissButton())

    await enterCode(user, 'legacy-untrusted-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
    expect(overlay()).not.toHaveTextContent('6:45 PM')
    firstRender.unmount()

    // Save a fresh signed manifest v2 still carrying no check-in times.
    await saveVerifiedManifest(await signedManifest(eventId, [confirmedTicket, untrustedTicket, ...await refusedTickets()], { version: 2, schema_version: 2 }))
    expect(await admissionStore.localScanState(eventId, confirmedTicket.ticket_id)).toMatchObject({
      last_entry_at: '2026-12-14T08:15:00.000000Z',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      prior_time_authoritative: true,
    })
    expect(await admissionStore.localScanState(eventId, untrustedTicket.ticket_id)).toMatchObject({
      last_entry_at: null,
      occurred_at: null,
      prior_time_authoritative: false,
    })

    // After saving the fresh manifest: confirmed 6:15 PM is still shown; untrusted 6:45 PM stays suppressed.
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(user, 'ee278297-confirmed-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
    await armed()
    await user.click(dismissButton())

    await enterCode(user, 'legacy-untrusted-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
    expect(overlay()).not.toHaveTextContent('6:45 PM')
  })

  it('maps terminal sync rejection reason codes to human-readable messages and deduplicates repeated directives in the overlay', async () => {
    const tickets = await Promise.all([
      ['cancelled', 'Cancelled ticket', 'sync-cancel-qr', 610],
      ['refunded', 'Refunded ticket', 'sync-refund-qr', 611],
      ['revoked', 'Revoked ticket', 'sync-revoke-qr', 612],
      ['transferred', 'Transferred ticket', 'sync-transfer-qr', 613],
      ['disputed', 'Payment disputed', 'sync-dispute-qr', 614],
      ['wrong_event', 'Wrong event ticket', 'sync-wrong-event-qr', 615],
      ['refund_pending', 'Refund pending', 'sync-refund-pending-qr', 616],
    ].map(async ([reason, expected, qr, ticket_id]) => ({
      reason, expected, qr,
      ticket: {
        ticket_id, state: 'valid', attendee_name: `Guest ${ticket_id}`, ticket_type: 'General',
        door_check_mode: 'instant', credential_hash: await sha256Hex(qr),
      },
    })))
    const { acknowledge } = await prepareOnline(tickets.map(item => item.ticket), 1)
    const user = userEvent.setup()
    for (const item of tickets) {
      await enterCode(user, item.qr)
      await screen.findByText('Waiting for server confirmation')
      await acknowledge({ result: 'rejected', reason_code: item.reason })
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
      expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent(item.expected)
      expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent(`Guest ${item.ticket.ticket_id}`)
      expect(within(overlay()).queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
      await armed()
      await user.click(dismissButton())
    }
  }, 15_000)

  it('carries the verified attendee on the changed-ID-requirement warning', async () => {
    const manifestTicket = {
      ...(await alumniTicket('verify')),
      id_check: { min_age: 21, rule_version: 1, label: '21+ CHECK ID' },
    }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [manifestTicket], {
      schema_version: 2,
      age_rule_format: 1,
      age_rule_revision: 1,
    }))
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    const user = userEvent.setup()
    await enterCode(user, 'alumni-qr')
    const dialog = await screen.findByRole('dialog')
    // A newer age-rule revision arrives in session storage while the hold card is open,
    // invalidating the offline ID rule before staff tap ID OK & Admit.
    const owner = admissionStore.currentScannerOwner()
    window.sessionStorage.setItem(`hafapass:scanner-age:v2:${encodeURIComponent(owner)}:${eventId}`, JSON.stringify({ revision: 2, skewMs: 0 }))
    await user.click(within(dialog).getByRole('button', { name: 'ID OK & Admit' }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Scan the ticket again')
    expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent('Maria Cruz')
    expect(screen.getByText('The ID requirements changed during the check.')).toBeInTheDocument()
  })

  it('drops a stale async !action duplicate lookup if the event context changes before IndexedDB resolves', async () => {
    const ticket = await alumniTicket('instant')
    let resolveLateState
    const lateLookup = new Promise(resolve => { resolveLateState = resolve })
    const secondEventId = eventId + 1
    const manifestOne = await signedManifest(eventId, [ticket], { schema_version: 1 })
    const manifestTwo = await signedManifest(secondEventId, [], { schema_version: 1, event: { id: secondEventId, title: 'Second Event', timezone: 'Pacific/Guam' } })
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') {
        return Promise.resolve({
          data: {
            events: [
              { id: eventId, status: 'published', title: 'First Event' },
              { id: secondEventId, status: 'published', title: 'Second Event' },
            ],
          },
        })
      }
      if (url.includes(`/${secondEventId}/`) && url.endsWith('/manifest')) return Promise.resolve({ data: manifestTwo })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: manifestOne })
      return Promise.resolve({ data: { counts: { admitted: 0, remaining: 1, conflicts: 0, rejected: 0 }, permissions: {}, recent_actions: [] } })
    })
    apiClient.post.mockImplementation(url => Promise.resolve({ data: url.includes(`/${secondEventId}/`) ? { ...device, id: 92 } : device }))

    const queueSpy = vi.spyOn(admissionStore, 'queueAdmission').mockResolvedValueOnce(null)
    const realLocalScanState = admissionStore.localScanState
    let stateCalls = 0
    const stateSpy = vi.spyOn(admissionStore, 'localScanState').mockImplementation((...args) => {
      stateCalls += 1
      if (stateCalls === 2) return lateLookup
      return realLocalScanState(...args)
    })
    onTestFinished(() => { queueSpy.mockRestore(); stateSpy.mockRestore() })

    render(<ScannerPage />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    const user = userEvent.setup()
    await enterCode(user, 'alumni-qr')
    await waitFor(() => expect(stateCalls).toBe(2))

    // Switch event while the !action localScanState lookup is still pending.
    await user.selectOptions(screen.getByLabelText('Event to scan'), String(secondEventId))
    await waitFor(() => expect(screen.getByLabelText('Event to scan')).toHaveValue(String(secondEventId)))

    await act(async () => {
      resolveLateState({ status: 'accepted', last_entry_at: '2026-12-14T08:15:00.000000Z' })
      await lateLookup
    })
    expect(overlay()).not.toBeInTheDocument()
    expect(screen.queryByText('Already scanned on this device')).not.toBeInTheDocument()
    expect(screen.queryByText('Maria Cruz')).not.toBeInTheDocument()
  })

  it('prefers a confirmed already_admitted receipt over an older cached manifest, then updates when a newer signed manifest arrives', async () => {
    const staleManifestTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 711,
      state: 'admitted',
      checked_in_at: '2026-12-14T08:00:00.000000Z',
      last_entry_at: '2026-12-14T08:00:00.000000Z',
      credential_hash: await sha256Hex('stale-manifest-vs-receipt-qr'),
    }
    const oldManifest = await signedManifest(eventId, [staleManifestTicket, ...await refusedTickets()], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:01:00.000000Z',
    })
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Feedback Event' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: oldManifest })
      return Promise.resolve({ data: { counts: { admitted: 1, remaining: 0, conflicts: 0, rejected: 0 }, permissions: {}, recent_actions: [] } })
    })
    const replies = []
    apiClient.post.mockImplementation((url, payload) => {
      if (url.endsWith('/scan')) {
        return Promise.resolve({ data: { status: 'ready', ticket: { ...staleManifestTicket, state: 'valid', checked_in_at: null, last_entry_at: null } } })
      }
      if (!url.endsWith('/sync')) return Promise.resolve({ data: device })
      const action = payload.actions[0]
      return new Promise(resolve => {
        replies.push(overrides => resolve({
          data: {
            device: { ...device, last_sequence: action.sequence, last_synced_at: '2026-12-14T08:21:00.000000Z' },
            server_now: '2026-12-14T08:21:00.000000Z',
            summary: {},
            results: [{ action_uuid: action.action_uuid, ticket_id: action.ticket_id, kind: action.kind, ...overrides }],
          },
        }))
      })
    })

    const firstRender = render(<ScannerPage />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    const user = userEvent.setup()

    // 1. Online scan queues after manager undo, then sync returns authoritative 6:20 PM (08:20Z) reconciled at 08:21Z.
    await enterCode(user, 'stale-manifest-vs-receipt-qr')
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
    await waitFor(() => expect(replies.length).toBeGreaterThan(0))
    await act(async () => replies.shift()({
      result: 'conflict',
      reason_code: 'already_admitted',
      occurred_at: '2026-12-14T08:20:30.000000Z',
      received_at: '2026-12-14T08:21:00.000000Z',
      details: { prior_entry_at: '2026-12-14T08:20:00.000000Z' },
    }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:20 PM')
    await armed()
    await user.click(dismissButton())

    // 2. Repeat scan while cached manifest is still v1 (generated 08:01Z with 6:00 PM) keeps the confirmed 6:20 PM receipt!
    await enterCode(user, 'stale-manifest-vs-receipt-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:20 PM')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).not.toHaveTextContent('6:00 PM')
    firstRender.unmount()

    // 3. A newer signed manifest (generated 08:25Z) carrying 6:10 PM supersedes the older 08:21Z receipt.
    const newerManifestTicket = {
      ...staleManifestTicket,
      checked_in_at: '2026-12-14T08:10:00.000000Z',
      last_entry_at: '2026-12-14T08:10:00.000000Z',
    }
    await saveVerifiedManifest(await signedManifest(eventId, [newerManifestTicket, ...await refusedTickets()], {
      version: 2,
      schema_version: 2,
      generated_at: '2026-12-14T08:25:00.000000Z',
    }))

    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    await enterCode(user, 'stale-manifest-vs-receipt-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:10 PM')
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).not.toHaveTextContent('6:20 PM')
  })

  it('shows reconciled winning entry time for winner_by_occurred_at without labeling the displaced entry as prior scan, while losing receipts keep details.prior_entry_at', async () => {
    const winningTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 721,
      attendee_name: 'Elena Taitano',
      credential_hash: await sha256Hex('winner-ack-qr'),
    }
    const losingTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 722,
      attendee_name: 'Carlos Sablan',
      credential_hash: await sha256Hex('loser-ack-qr'),
    }
    const { acknowledge } = await prepareOnline([winningTicket, losingTicket], 2)
    const user = userEvent.setup()

    // 1. Winning receipt (this device's 6:15 PM displaced Gate 1's 6:20 PM)
    await enterCode(user, 'winner-ack-qr')
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
    await acknowledge({
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      details: {
        prior_entry_at: '2026-12-14T08:20:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 0,
        remaining_minutes: 20,
        winner_by_occurred_at: true,
      },
    })
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Earlier scan recorded')
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('6:15 PM')
    expect(within(overlay()).queryByTestId('scan-result-overlay-prior-time')).not.toBeInTheDocument()
    expect(overlay()).not.toHaveTextContent('6:20 PM')
    expect(overlay()).not.toHaveTextContent(/Prior scan/i)
    await armed()
    await user.click(dismissButton())
    const winPanel = document.getElementById('scan-result-message')?.closest('[role="status"]')
    expect(winPanel).toHaveTextContent('Earlier scan recorded — 6:15 PM')
    expect(winPanel).not.toHaveTextContent('6:20 PM')
    expect(winPanel).not.toHaveTextContent(/Prior scan/i)

    // 2. Losing receipt (Gate 1's 6:15 PM beat this device's 6:20 PM) still displays details.prior_entry_at
    await enterCode(user, 'loser-ack-qr')
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
    await acknowledge({
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:20:00.000000Z',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 5,
        remaining_minutes: 10,
      },
    })
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:15 PM')
  })

  it('checks existingState.status on null queueAdmission result instead of always claiming already scanned', async () => {
    const cancelledRaceTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 731,
      attendee_name: 'Maria Cruz',
      credential_hash: await sha256Hex('null-action-rejected-qr'),
    }
    const missingStateTicket = {
      ...(await alumniTicket('instant')),
      ticket_id: 732,
      attendee_name: 'Jose Cruz',
      credential_hash: await sha256Hex('null-action-missing-qr'),
    }
    await prepareOffline([cancelledRaceTicket, missingStateTicket], 2)

    const queueSpy = vi.spyOn(admissionStore, 'queueAdmission').mockResolvedValue(null)
    const realLocalScanState = admissionStore.localScanState
    const stateSpy = vi.spyOn(admissionStore, 'localScanState')
      .mockImplementationOnce((...args) => realLocalScanState(...args))
      .mockResolvedValueOnce({ status: 'rejected', reason_code: 'cancelled' })
      .mockImplementationOnce((...args) => realLocalScanState(...args))
      .mockResolvedValueOnce(null)
    onTestFinished(() => { queueSpy.mockRestore(); stateSpy.mockRestore() })

    const user = userEvent.setup()

    // 1. Rejected existingState shows the matching red rejection with attendee name, never "Already scanned on this device".
    await enterCode(user, 'null-action-rejected-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Cancelled ticket')
    expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent('Maria Cruz')
    expect(screen.queryByText('Already scanned on this device')).not.toBeInTheDocument()
    await armed()
    await user.click(dismissButton())

    // 2. Missing existingState shows neutral retry feedback instead of "Already scanned on this device".
    await enterCode(user, 'null-action-missing-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Scan could not be saved — try again')
    expect(within(overlay()).getByTestId('scan-result-overlay-attendee')).toHaveTextContent('Jose Cruz')
    expect(screen.queryByText('Already scanned on this device')).not.toBeInTheDocument()
  })

  it('uses distinct vibration patterns for admit, verify, refuse, already_inside, and exit', async () => {
    // Pin a fixed mid-day Guam clock on a different service day than earlier server_now tests
    // so both sessionStorage isolation and the 05:00 ChST rollover boundary stay deterministic.
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-12-17T08:30:00Z'))
    try {
      const today = serviceDayString(Date.now(), { timezone: 'Pacific/Guam' })
      const verifyTicket = await alumniTicket('verify')
      const instantTicket = {
        ticket_id: 509, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
        attendee_name: 'Instant Guest', ticket_type: 'General',
        door_check_mode: 'instant', credential_hash: await sha256Hex('instant-vibe-qr'),
      }
      const insideTicket = {
        ticket_id: 510, state: 'admitted', occupancy_state: 'inside', occupancy_day: today,
        last_entry_at: new Date(Date.now() - 5 * 60_000).toISOString(), last_entry_gate: 'Gate 1', re_entry_count: 0,
        attendee_name: 'Inside Guest', ticket_type: 'General',
        door_check_mode: 'instant', credential_hash: await sha256Hex('inside-vibe-qr'),
      }
      await saveDevice(eventId, { ...device, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() })
      await saveVerifiedManifest(await signedManifest(eventId, [verifyTicket, instantTicket, insideTicket, ...await refusedTickets()], {
        schema_version: 2,
        event: { id: eventId, title: 'Vibration Event', timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan', re_entry_max_count: 2 },
      }))
      window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
      render(<ScannerPage offlineOnly />)
      await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
      const user = userEvent.setup()

      // 1. Verify hold
      await enterCode(user, 'alumni-qr')
      await screen.findByRole('dialog', { name: 'FREE ALUMNI — CHECK ID' })
      const verifyPattern = vibrate.mock.calls.at(-1)?.[0]
      expect(verifyPattern).toEqual([180])
      await user.click(screen.getByRole('button', { name: 'Do Not Admit / Cancel' }))

      // 2. Admit
      await enterCode(user, 'instant-vibe-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'success'))
      const admitPattern = vibrate.mock.calls.at(-1)?.[0]
      expect(admitPattern).toEqual(80)

      // 3. Refuse
      await enterCode(user, 'unknown-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
      const refusePattern = vibrate.mock.calls.at(-1)?.[0]
      expect(refusePattern).toEqual([100, 60, 100])
      await armed()
      await user.click(dismissButton())

      // 4. Already inside
      await enterCode(user, 'inside-vibe-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
      expect(within(overlay()).getByTestId('scan-result-overlay-reason')).toHaveTextContent(/^Scanned in at /)
      expect(within(overlay()).getByTestId('scan-result-overlay-reason')).not.toHaveTextContent(/Already inside/i)
      const alreadyInsidePattern = vibrate.mock.calls.at(-1)?.[0]
      expect(alreadyInsidePattern).toEqual([120, 50, 120, 50, 180])
      await armed()
      await user.click(dismissButton())

      // 5. Exit
      await user.click(within(screen.getByTestId('re-entry-mode-toggle')).getByRole('button', { name: 'EXIT' }))
      await user.type(screen.getByLabelText('Ticket QR code'), 'inside-vibe-qr')
      await user.click(screen.getByRole('button', { name: 'Scan exit' }))
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'exit_success'))
      const exitPattern = vibrate.mock.calls.at(-1)?.[0]
      expect(exitPattern).toEqual([50, 40, 50])

      // All 5 patterns are pairwise distinct
      const serialized = [admitPattern, verifyPattern, refusePattern, alreadyInsidePattern, exitPattern].map(p => JSON.stringify(p))
      expect(new Set(serialized).size).toBe(5)
    } finally {
      vi.useRealTimers()
    }
  })
})

describe('door scan sound', () => {
  beforeEach(async () => {
    vi.clearAllMocks()
    camera.callbacks = []
    window.localStorage.clear()
    window.sessionStorage.clear()
    await clearAllAdmissionData()
    await clearEventAdmissionData(eventId)
  })
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    window.localStorage.clear()
    window.sessionStorage.clear()
  })

  it('unlocks audio on the Start camera tap and plays the admit and refuse tones', async () => {
    const audio = installAudio()
    const audioSession = { type: 'auto' }
    vi.stubGlobal('navigator', new Proxy(navigator, { get: (target, name) => name === 'audioSession' ? audioSession : Reflect.get(target, name) }))
    await prepareOffline([{ ticket_id: 505, state: 'valid', attendee_name: 'Guest', ticket_type: 'General', credential_hash: await sha256Hex('tone-qr') }])
    expect(audio.contexts).toHaveLength(0)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    expect(audio.contexts).toHaveLength(1)
    expect(audioSession.type).toBe('playback')
    await waitFor(() => expect(camera.callbacks).toHaveLength(1))
    await act(async () => camera.callbacks[0]({ getText: () => 'tone-qr' }))
    await waitFor(() => expect(audio.tones).toEqual([{ type: 'sine', frequency: 880 }]))
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 1900)) })
    await act(async () => camera.callbacks[0]({ getText: () => 'unknown-tone-qr' }))
    await waitFor(() => expect(audio.tones.slice(1)).toEqual([{ type: 'square', frequency: 220 }, { type: 'square', frequency: 220 }]))
  })

  it('resumes audio from every door tap so sound recovers after an iOS interruption', async () => {
    const audio = installAudio()
    await prepareOffline([])
    const user = userEvent.setup()
    expect(audio.contexts).toHaveLength(0)
    // Manual check-in is a tap: it creates (or resumes) the audio context.
    await enterCode(user, 'prime-unknown-qr')
    expect(audio.contexts).toHaveLength(1)
    expect(audio.resumes).toHaveLength(1)
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    // Dismissing a refusal is a tap too.
    await armed()
    await user.click(dismissButton())
    expect(audio.resumes).toHaveLength(2)
    // Turning Sound back on resumes from that tap.
    const toggle = screen.getByRole('button', { name: 'Sound' })
    await user.click(toggle)
    expect(audio.resumes).toHaveLength(2)
    await user.click(toggle)
    expect(audio.resumes).toHaveLength(3)
    expect(audio.contexts).toHaveLength(1)
  })

  it('resumes audio from the attendee lookup Admit tap', async () => {
    const audio = installAudio()
    await prepareOnline([{ ticket_id: 602, state: 'valid', attendee_name: 'Lookup Guest', ticket_type: 'General', credential_hash: await sha256Hex('lookup-qr') }])
    const user = userEvent.setup()
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'Lookup')
    await user.click(screen.getByRole('button', { name: 'Search', exact: true }))
    const admit = await screen.findByRole('button', { name: 'Admit', exact: true })
    await waitFor(() => expect(admit).toBeEnabled())
    expect(audio.contexts).toHaveLength(0)
    await user.click(admit)
    expect(audio.contexts).toHaveLength(1)
    expect(audio.resumes).toHaveLength(1)
    expect(await screen.findByText('Waiting for server confirmation')).toBeInTheDocument()
  })

  it('remembers Sound off on this device and stays silent', async () => {
    const audio = installAudio()
    await prepareOffline([])
    const user = userEvent.setup()
    const toggle = screen.getByRole('button', { name: 'Sound' })
    expect(toggle).toHaveAttribute('aria-pressed', 'true')
    await user.click(toggle)
    expect(toggle).toHaveAttribute('aria-pressed', 'false')
    expect(window.localStorage.getItem(SCANNER_SOUND_KEY)).toBe('off')
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    await enterCode(user, 'silent-unknown-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
    expect(audio.tones).toHaveLength(0)
  })
})

describe('scanner screen wake lock', () => {
  const original = Object.getOwnPropertyDescriptor(navigator, 'wakeLock')
  beforeEach(async () => {
    vi.clearAllMocks()
    camera.callbacks = []
    window.localStorage.clear()
    window.sessionStorage.clear()
    await clearAllAdmissionData()
    await clearEventAdmissionData(eventId)
  })
  afterEach(() => {
    if (original) Object.defineProperty(navigator, 'wakeLock', original)
    else delete navigator.wakeLock
    vi.restoreAllMocks()
    window.localStorage.clear()
    window.sessionStorage.clear()
  })

  it('keeps the screen on only while the camera runs', async () => {
    const lock = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const request = vi.fn().mockResolvedValue(lock)
    Object.defineProperty(navigator, 'wakeLock', { configurable: true, value: { request } })
    await prepareOffline([])
    expect(request).not.toHaveBeenCalled()
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Start camera' }))
    await waitFor(() => expect(request).toHaveBeenCalledWith('screen'))
    expect(screen.queryByText(/Set Auto-Lock or Screen timeout to Never/)).not.toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Stop camera' }))
    expect(lock.release).toHaveBeenCalledTimes(1)
  })

  it('suggests a manual Auto-Lock setting when the browser cannot keep the screen on', async () => {
    delete navigator.wakeLock
    await prepareOffline([])
    expect(screen.queryByText(/Set Auto-Lock or Screen timeout to Never/)).not.toBeInTheDocument()
    await userEvent.click(screen.getByRole('button', { name: 'Start camera' }))
    expect(await screen.findByText('This browser can’t keep the screen on. Set Auto-Lock or Screen timeout to Never while scanning.')).toBeInTheDocument()
  })
})
