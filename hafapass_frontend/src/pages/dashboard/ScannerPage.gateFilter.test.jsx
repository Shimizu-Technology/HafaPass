import 'fake-indexeddb/auto'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import {
  clearAllAdmissionData,
  clearEventAdmissionData,
  queuedActions,
  saveDevice,
  saveVerifiedManifest,
  sha256Hex,
} from '../../utils/admissionStore'
import { signedManifest } from '../../test/manifestFixture'
import {
  GATE_FILTER_STORAGE_PREFIX,
  loadGateFilter,
  saveGateFilter,
} from '../../utils/scannerGateFilter'
import { serviceDayString } from '../../utils/reEntryRules'
import ScannerPage from './ScannerPage'

vi.mock('../../api/client', () => ({
  default: { get: vi.fn(), post: vi.fn() },
  getApiAuthContext: () => null,
  subscribeApiAuthContext: () => () => {},
}))
vi.mock('@zxing/browser', () => ({ BrowserQRCodeReader: class {
  decodeFromConstraints() { return Promise.resolve({ stop: vi.fn() }) }
  decodeFromVideoDevice() { return Promise.resolve({ stop: vi.fn() }) }
} }))

const OWNER = 'gate-filter-staff'
const EVENT_ID = 50001
const OTHER_EVENT_ID = 50002
const device = {
  id: 707,
  identifier: 'gate-filter-door',
  effective: true,
  last_sequence: 0,
  authorization_expires_at: new Date(Date.now() + 3 * 3_600_000).toISOString(),
  owner_user_id: OWNER,
}

async function makeTicket(id, code, fields = {}) {
  return {
    ticket_id: id,
    code: `HP-T${id}`,
    state: 'valid',
    attendee_name: `Guest ${id}`,
    ticket_type: 'General',
    credential_hash: await sha256Hex(code),
    ...fields,
  }
}

async function prepareOffline(tickets, { eventId = EVENT_ID, options = {} } = {}) {
  await saveDevice(eventId, device)
  await saveVerifiedManifest(await signedManifest(eventId, tickets, {
    expires_at: new Date(Date.now() + 2 * 3_600_000).toISOString(),
    ...options,
  }))
  window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
  render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={eventId} /></MemoryRouter>)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
}

async function enterCode(code) {
  const field = screen.getByLabelText('Ticket QR code')
  fireEvent.change(field, { target: { value: code } })
  fireEvent.submit(field.closest('form'))
}

const overlay = () => screen.queryByTestId('scan-result-overlay')

async function dismissOverlay() {
  const shown = overlay()
  if (!shown || shown.getAttribute('role') !== 'alertdialog') return
  await waitFor(() => expect(shown).toHaveAttribute('data-armed', 'true'))
  fireEvent.click(within(shown).getByRole('button'))
}

async function openPicker(user) {
  const button = screen.getByTestId('scanner-gate-filter-change')
  await user.click(button)
  await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-picker')).toBeInTheDocument())
}

beforeEach(async () => {
  vi.clearAllMocks()
  window.localStorage.clear()
  window.sessionStorage.clear()
  window.localStorage.setItem('hafapass_scanner_user_id', OWNER)
  await clearAllAdmissionData()
  await clearEventAdmissionData(EVENT_ID)
  await clearEventAdmissionData(OTHER_EVENT_ID)
})
afterEach(async () => {
  cleanup()
  vi.useRealTimers()
  vi.restoreAllMocks()
  await clearAllAdmissionData()
  window.localStorage.clear()
  window.sessionStorage.clear()
})

const today = () => serviceDayString(Date.now(), { timezone: 'Pacific/Guam' })
const reEntryEvent = { id: EVENT_ID, timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' }
const ageOptions = { schema_version: 2, age_rule_format: 1, age_rule_revision: 3, event: reEntryEvent }

async function chooseLane(user, ...lanes) {
  await openPicker(user)
  for (const lane of lanes) await user.click(screen.getByTestId(`scanner-gate-filter-option-${lane}`))
  await user.click(screen.getByTestId('scanner-gate-filter-save'))
  await waitFor(() => expect(screen.queryByTestId('scanner-gate-filter-picker')).not.toBeInTheDocument())
}

describe('gate filter – offline', () => {
  const athlete = () => makeTicket(901, 'athlete-qr', { ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In', attendee_name: 'Mina Cruz' })
  const spectator = () => makeTicket(902, 'spectator-qr', { ticket_type: 'Spectator · Row A Seat 12', ticket_type_name: 'Spectator', seat: 'Row A Seat 12', attendee_name: 'Jose Reyes' })
  const vip = () => makeTicket(903, 'vip-qr', { ticket_type: 'VIP', ticket_type_name: 'VIP', attendee_name: 'Ana Taitano' })

  it('hides the filter until a signed ticket list with lanes is ready', async () => {
    await prepareOffline([])
    expect(screen.queryByTestId('scanner-gate-filter')).not.toBeInTheDocument()
  })

  it('offers the lanes on the manifest and renders the card above the camera', async () => {
    await prepareOffline([await athlete(), await spectator(), await vip()])
    const user = userEvent.setup()
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes')
    expect(screen.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'false')
    const card = screen.getByTestId('scanner-gate-filter')
    const camera = document.getElementById('scanner-camera')
    expect(card.compareDocumentPosition(camera) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    await openPicker(user)
    const labels = within(screen.getByTestId('scanner-gate-filter-picker')).getAllByRole('checkbox').map(input => input.parentElement.textContent.trim())
    expect(labels).toEqual(['Athlete Check-In', 'Spectator', 'VIP'])
  })

  it('holds a wrong-lane ticket without admitting or queuing, naming its type and the active filter', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await chooseLane(user, 'Athlete Check-In')
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')
    expect(screen.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'true')

    await enterCode('spectator-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveClass('bg-amber-500')
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(overlay()).toHaveTextContent('Ticket type: Spectator. This phone admits Athlete Check-In.')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('keeps type names containing a middle dot as separate lanes', async () => {
    const adult = await makeTicket(911, 'adult-qr', { ticket_type: 'Athlete', ticket_type_name: 'Athlete' })
    const youth = await makeTicket(912, 'youth-qr', { ticket_type: 'Athlete · Youth', ticket_type_name: 'Athlete · Youth' })
    await prepareOffline([adult, youth])
    const user = userEvent.setup()
    await chooseLane(user, 'Athlete')
    await enterCode('youth-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Ticket type: Athlete · Youth. This phone admits Athlete.')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    await dismissOverlay()
    await enterCode('adult-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
  })

  it('admits an in-filter ticket normally and queues the admission', async () => {
    await prepareOffline([await athlete(), await spectator()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('athlete-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    const queued = await queuedActions(EVENT_ID, device.id)
    expect(queued).toHaveLength(1)
    expect(queued[0]).toMatchObject({ ticket_id: 901, kind: 'admit' })
  })

  it('persists per event and never leaks to a different event', async () => {
    await prepareOffline([await athlete(), await spectator()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await waitFor(() => expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['Athlete Check-In'] }))
    expect(loadGateFilter(OWNER, OTHER_EVENT_ID)).toBeNull()

    cleanup()
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In'))
    cleanup()
    await saveDevice(OTHER_EVENT_ID, { ...device, identifier: 'other-door' })
    await saveVerifiedManifest(await signedManifest(OTHER_EVENT_ID, [await makeTicket(930, 'other-qr', { ticket_type: 'Spectator', ticket_type_name: 'Spectator' })], {
      expires_at: new Date(Date.now() + 2 * 3_600_000).toISOString(),
    }))
    window.localStorage.setItem('hafapass_scanner_event_id', String(OTHER_EVENT_ID))
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={OTHER_EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes')
  })

  it('clears an active filter only after an inline two-step confirmation', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await chooseLane(user, 'Athlete Check-In')
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-clear'))
    expect(screen.getByTestId('scanner-gate-filter-clear-confirm')).toHaveTextContent('Confirm: admit all lanes')
    expect(screen.getByTestId('scanner-gate-filter-clear-confirm').className).toContain('min-h-11')
    expect(screen.getByTestId('scanner-gate-filter-clear-keep').className).toContain('min-h-11')
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    await user.click(screen.getByTestId('scanner-gate-filter-clear-keep'))
    expect(screen.queryByTestId('scanner-gate-filter-clear-confirm')).not.toBeInTheDocument()
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    await user.click(screen.getByTestId('scanner-gate-filter-clear'))
    await user.click(screen.getByTestId('scanner-gate-filter-clear-confirm'))
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes'))
    expect(confirmSpy).not.toHaveBeenCalled()
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
    await enterCode('spectator-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
  })

  it('shows a saved lane that is no longer on the list so it can be unchecked', async () => {
    await prepareOffline([await athlete(), await spectator()])
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['Retired Lane', 'Athlete Check-In'] })
    cleanup()
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Retired Lane, Athlete Check-In'))
    const user = userEvent.setup()
    await openPicker(user)
    const stale = screen.getByTestId('scanner-gate-filter-option-Retired Lane')
    expect(stale).toBeChecked()
    expect(stale.closest('label')).toHaveTextContent('(not in current list)')
    await user.click(stale)
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent(/^Athlete Check-In$/))
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['Athlete Check-In'] })
  })

  it('refuses a wrong-lane Admit chosen from attendee search without queuing anything', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await chooseLane(user, 'Athlete Check-In')
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'jose')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    const row = (await screen.findByText(/Jose Reyes · HP-T902/)).closest('.rounded-xl')
    await user.click(within(row).getByRole('button', { name: 'Admit' }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('treats every night of a multi-night pass as one lane', async () => {
    const nights = [1101, 1102, 1103].map(id => makeTicket(id, `pass-n${id}-qr`, { ticket_type: '3-Day Pass', ticket_type_name: '3-Day Pass', attendee_name: 'Pass Guest' }))
    const spec = await makeTicket(1200, 'solo-spec-qr', { ticket_type: 'Spectator', ticket_type_name: 'Spectator', attendee_name: 'Solo Guest' })
    await prepareOffline([...(await Promise.all(nights)), spec])
    const user = userEvent.setup()
    await openPicker(user)
    const labels = within(screen.getByTestId('scanner-gate-filter-picker')).getAllByRole('checkbox').map(input => input.parentElement.textContent.trim())
    expect(labels).toEqual(['3-Day Pass', 'Spectator'])
    await user.click(screen.getByTestId('scanner-gate-filter-option-3-Day Pass'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))

    await enterCode('pass-n1102-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    await waitFor(() => expect(overlay()).toHaveAttribute('data-armed', 'true'))
    fireEvent.click(overlay())
    await waitFor(() => expect(overlay()).toBeNull())
    await enterCode('solo-spec-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    const queued = await queuedActions(EVENT_ID, device.id)
    expect(queued).toHaveLength(1)
    expect(queued[0]).toMatchObject({ ticket_id: 1102, kind: 'admit' })
  })

  it('says the filter is session-only when the browser cannot persist it', async () => {
    const realSet = Storage.prototype.setItem
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function setItem(key, value) {
      if (String(key).startsWith(GATE_FILTER_STORAGE_PREFIX) && this === window.localStorage) throw new Error('denied')
      return realSet.call(this, key, value)
    })
    await prepareOffline([await athlete(), await spectator()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    expect(await screen.findByTestId('scanner-gate-filter-persist')).toHaveTextContent('saved the gate filter for this tab only')
    await enterCode('spectator-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('says the filter will reset when no store accepts it', async () => {
    const realSet = Storage.prototype.setItem
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function setItem(key, value) {
      if (String(key).startsWith(GATE_FILTER_STORAGE_PREFIX)) throw new Error('denied')
      return realSet.call(this, key, value)
    })
    await prepareOffline([await athlete(), await spectator()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    expect(await screen.findByTestId('scanner-gate-filter-persist')).toHaveTextContent('will reset on reload')
    await enterCode('spectator-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('does not crash when reading or writing the saved filter throws', async () => {
    const realGet = Storage.prototype.getItem
    const realSet = Storage.prototype.setItem
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function getItem(key) {
      if (String(key).startsWith(GATE_FILTER_STORAGE_PREFIX)) throw new Error('denied')
      return realGet.call(this, key)
    })
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function setItem(key, value) {
      if (String(key).startsWith(GATE_FILTER_STORAGE_PREFIX)) throw new Error('denied')
      return realSet.call(this, key, value)
    })
    await prepareOffline([await athlete(), await spectator()])
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes')
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')
    expect(screen.getByTestId('scanner-gate-filter-persist')).toHaveTextContent('will reset on reload')
  })

  it('still runs the age/ID check for an in-filter ticket and admits after ID OK', async () => {
    const entry = await makeTicket(1301, 'verify-qr', {
      ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In',
      id_check: { min_age: 18, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify', door_check_mode: 'verify',
    })
    await prepareOffline([entry], { options: ageOptions })
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('verify-qr')
    const dialog = await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })
    fireEvent.click(within(dialog).getByRole('button', { name: 'ID OK & Admit' }))
    await waitFor(async () => expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(1))
    expect((await queuedActions(EVENT_ID, device.id))[0]).toMatchObject({ ticket_id: 1301, kind: 'admit', source: 'offline' })
  })

  it('still queues an ID denial for an in-filter ticket', async () => {
    const entry = await makeTicket(1305, 'deny-qr', {
      ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In',
      id_check: { min_age: 18, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify', door_check_mode: 'verify',
    })
    await prepareOffline([entry], { options: ageOptions })
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('deny-qr')
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })).getByRole('button', { name: 'Deny ID' }))
    await waitFor(async () => expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(1))
    expect((await queuedActions(EVENT_ID, device.id))[0]).toMatchObject({ ticket_id: 1305, kind: 'id_denied' })
  })

  it('does not open the ID check for a wrong-lane ticket', async () => {
    const entry = await makeTicket(1302, 'verify-wrong-qr', {
      ticket_type: 'Spectator', ticket_type_name: 'Spectator',
      id_check: { min_age: 21, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify', door_check_mode: 'verify',
    })
    await prepareOffline([entry, await athlete()], { options: ageOptions })
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('verify-wrong-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(screen.queryByRole('dialog', { name: /CHECK ID/ })).not.toBeInTheDocument()
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('still holds an in-filter ticket with a missing waiver for door verification', async () => {
    const entry = await makeTicket(1310, 'waiver-qr', { ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In', waiver_signed: false })
    await prepareOffline([entry])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('waiver-qr')
    const dialog = await screen.findByRole('dialog')
    expect(dialog).toHaveTextContent('Waiver missing: verify')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm & Admit' }))
    await waitFor(async () => expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(1))
  })

  it.each(['cancelled', 'transferred', 'payment_blocked', 'refund_pending', 'invalid', 'inventory_retained'])(
    'keeps the red refusal for a %s ticket outside the filter instead of Wrong gate', async state => {
      const bad = await makeTicket(1320, 'bad-qr', { ticket_type: 'Spectator', ticket_type_name: 'Spectator', state })
      await prepareOffline([bad, await athlete()])
      await chooseLane(userEvent.setup(), 'Athlete Check-In')
      await enterCode('bad-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'error'))
      expect(overlay()).toHaveClass('bg-red-700')
      expect(overlay()).not.toHaveTextContent('Wrong gate')
      expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    })

  describe('with re-entry exit scans', () => {
    const inside = () => makeTicket(1401, 'inside-qr', {
      ticket_type: 'Spectator', ticket_type_name: 'Spectator', state: 'admitted', occupancy_state: 'inside', occupancy_day: today(),
      last_entry_at: new Date(Date.now() - 5 * 60_000).toISOString(), last_entry_gate: 'Gate 1', re_entry_count: 0,
    })

    it('never blocks an exit scan with the entry gate filter', async () => {
      await prepareOffline([await inside(), await athlete()], { options: { event: reEntryEvent } })
      const user = userEvent.setup()
      await chooseLane(user, 'Athlete Check-In')
      await user.click(within(screen.getByTestId('re-entry-mode-toggle')).getByRole('button', { name: 'EXIT' }))
      await enterCode('inside-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'exit_success'))
      expect(screen.queryByText('Wrong gate')).not.toBeInTheDocument()
      expect(await queuedActions(EVENT_ID, device.id)).toMatchObject([{ ticket_id: 1401, kind: 'exit' }])
    })

    it('keeps the filter card above the camera in exit mode', async () => {
      await prepareOffline([await inside(), await athlete()], { options: { event: reEntryEvent } })
      const card = screen.getByTestId('scanner-gate-filter')
      const camera = document.getElementById('scanner-camera')
      expect(card.compareDocumentPosition(camera) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    })

    it('still re-enters an in-filter ticket and holds a wrong-lane re-entry', async () => {
      const outsideAthlete = await makeTicket(1410, 're-athlete-qr', {
        ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In', state: 'admitted', occupancy_state: 'outside', occupancy_day: today(),
        last_entry_at: new Date(Date.now() - 30 * 60_000).toISOString(), last_exit_at: new Date(Date.now() - 20 * 60_000).toISOString(), re_entry_count: 0,
      })
      const outsideSpectator = await makeTicket(1411, 're-spec-qr', {
        ticket_type: 'Spectator', ticket_type_name: 'Spectator', state: 'admitted', occupancy_state: 'outside', occupancy_day: today(),
        last_entry_at: new Date(Date.now() - 30 * 60_000).toISOString(), last_exit_at: new Date(Date.now() - 20 * 60_000).toISOString(), re_entry_count: 0,
      })
      await prepareOffline([outsideAthlete, outsideSpectator], { options: { event: reEntryEvent } })
      await chooseLane(userEvent.setup(), 'Athlete Check-In')
      await enterCode('re-spec-qr')
      await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
      expect(overlay()).toHaveTextContent('Wrong gate')
      expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
      await dismissOverlay()
      await enterCode('re-athlete-qr')
      expect(await screen.findByText('Re-entered offline')).toBeInTheDocument()
      expect(await queuedActions(EVENT_ID, device.id)).toMatchObject([{ ticket_id: 1410, kind: 'admit' }])
    })
  })
})

describe('gate filter – online', () => {
  const posts = suffix => apiClient.post.mock.calls.filter(([url]) => url.endsWith(suffix))
  let serverManifest
  let searchRows

  async function prepareOnline(tickets, options = { schema_version: 2 }) {
    serverManifest = await signedManifest(EVENT_ID, tickets, options)
    searchRows = null
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: EVENT_ID, status: 'published', title: 'Gate-filtered event' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: serverManifest })
      if (url.endsWith('/search')) return searchRows ? Promise.resolve({ data: searchRows }) : Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
      return Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } })
    })
    apiClient.post.mockImplementation((url, payload) => {
      if (url.endsWith('/scanner_devices')) return Promise.resolve({ data: device })
      if (url.endsWith('/scan')) return Promise.resolve({ data: { status: 'ready', ticket: { ...serverManifest.payload.tickets.find(entry => entry.ticket_id === payload.ticket_id), door_check_mode: 'instant' } } })
      if (url.endsWith('/sync')) return Promise.resolve({ data: { device: { ...device, last_sequence: payload.actions.at(-1).sequence },
        results: payload.actions.map(action => ({ ...action, result: 'accepted' })), summary: {} } })
      throw new Error(`Unexpected POST ${url}`)
    })
    render(<MemoryRouter initialEntries={[`/dashboard/scanner?event=${EVENT_ID}`]}><ScannerPage /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Sync now' })).toBeEnabled())
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
  }

  const online1 = () => makeTicket(1001, 'online-athlete-qr', { ticket_type: 'Athlete Check-In', ticket_type_name: 'Athlete Check-In', attendee_name: 'Mina Cruz' })
  const online2 = () => makeTicket(1002, 'online-vip-qr', { ticket_type: 'VIP', ticket_type_name: 'VIP', attendee_name: 'Ana Taitano' })

  it('refuses a wrong-lane scan without a preview POST or queued admission, and still previews the right lane', async () => {
    await prepareOnline([await online1(), await online2()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    await enterCode('online-vip-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Ticket type: VIP. This phone admits Athlete Check-In.')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    expect(posts('/scan')).toHaveLength(0)
    expect(posts('/sync')).toHaveLength(0)

    await dismissOverlay()
    await enterCode('online-athlete-qr')
    await waitFor(() => expect(posts('/scan')).toHaveLength(1))
    await waitFor(() => expect(posts('/sync')).toHaveLength(1))
  })

  it('refuses a wrong-lane Admit from online attendee search without any admission call', async () => {
    await prepareOnline([await online1(), await online2()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    searchRows = [{ id: 1002, code: 'HP-T1002', attendee_name: 'Ana Taitano', ticket_type: 'VIP', status: 'issued', admission_allowed: true }]
    const user = userEvent.setup()
    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'ana')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    const row = (await screen.findByText(/Ana Taitano · HP-T1002/)).closest('.rounded-xl')
    await user.click(within(row).getByRole('button', { name: 'Admit' }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(posts('/scan')).toHaveLength(0)
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('re-checks the gate on the server ticket when a cached hold has cleared', async () => {
    const held = await makeTicket(1003, 'held-vip-qr', { ticket_type: 'VIP', ticket_type_name: 'VIP', state: 'refund_pending', attendee_name: 'Ana Taitano' })
    await prepareOnline([await online1(), held])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    // The server no longer holds this ticket, though the saved list still does.
    const base = apiClient.post.getMockImplementation()
    apiClient.post.mockImplementation((url, payload) => url.endsWith('/scan')
      ? Promise.resolve({ data: { status: 'ready', ticket: { ...held, state: 'valid', door_check_mode: 'instant' } } })
      : base(url, payload))
    await enterCode('held-vip-qr')
    await waitFor(() => expect(posts('/scan')).toHaveLength(1))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(overlay()).toHaveTextContent('Ticket type: VIP. This phone admits Athlete Check-In.')
    expect(screen.queryByRole('dialog', { name: /CHECK/ })).not.toBeInTheDocument()
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    expect(posts('/sync')).toHaveLength(0)
  })

  it('refuses a wrong-lane ticket that only appears after the ticket list refreshes mid-scan', async () => {
    await prepareOnline([await online1()])
    await chooseLane(userEvent.setup(), 'Athlete Check-In')
    serverManifest = await signedManifest(EVENT_ID, [await online1(), await online2()], { schema_version: 2, version: 2 })
    await enterCode('online-vip-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(posts('/scan')).toHaveLength(0)
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })
})
