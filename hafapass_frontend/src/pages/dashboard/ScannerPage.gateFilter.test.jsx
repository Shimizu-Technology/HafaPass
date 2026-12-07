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
  window.confirm = vi.fn(() => true)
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

describe('gate filter – offline', () => {
  const athlete = async () => makeTicket(901, 'athlete-qr', { ticket_type: 'Athlete Check-In', attendee_name: 'Mina Cruz' })
  const spectator = async () => makeTicket(902, 'spectator-qr', { ticket_type: 'Spectator · Row A Seat 12', attendee_name: 'Jose Reyes' })
  const vip = async () => makeTicket(903, 'vip-qr', { ticket_type: 'VIP', attendee_name: 'Ana Taitano' })

  it('shows no filter badge until the ticket list is ready', async () => {
    await prepareOffline([])
    // The card still renders even with an empty manifest only because there are
    // lanes to show; an empty manifest hides it until a signed list arrives.
    expect(screen.queryByTestId('scanner-gate-filter')).not.toBeInTheDocument()
  })

  it('offers the lanes present on the manifest, grouped by type name', async () => {
    await prepareOffline([await athlete(), await spectator(), await vip()])
    const user = userEvent.setup()
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes')
    expect(screen.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'false')
    await openPicker(user)
    const picker = screen.getByTestId('scanner-gate-filter-picker')
    const labels = within(picker).getAllByRole('checkbox').map(input => input.parentElement.textContent.trim())
    expect(labels).toEqual(['Athlete Check-In', 'Spectator', 'VIP'])
  })

  it('refuses a wrong-lane ticket without admitting or queuing anything, and names the ticket type and active filter', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    await waitFor(() => expect(screen.queryByTestId('scanner-gate-filter-picker')).not.toBeInTheDocument())
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')
    expect(screen.getByTestId('scanner-gate-filter')).toHaveAttribute('data-active', 'true')

    await enterCode('spectator-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveClass('bg-amber-500')
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(overlay()).toHaveTextContent(/This ticket is a Spectator/)
    expect(overlay()).toHaveTextContent(/This phone admits Athlete Check-In/)
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('still admits an in-filter ticket normally and queues the admission', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))

    await enterCode('athlete-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    const queued = await queuedActions(EVENT_ID, device.id)
    expect(queued).toHaveLength(1)
    expect(queued[0]).toMatchObject({ ticket_id: 901, kind: 'admit' })
  })

  it('persists the filter per event and never leaks to a different event', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    await waitFor(() => expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['Athlete Check-In'] }))
    expect(loadGateFilter(OWNER, OTHER_EVENT_ID)).toBeNull()

    // Re-mount: the saved filter re-hydrates for the same event but stays empty for a different event.
    cleanup()
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In'))
    cleanup()
    await saveDevice(OTHER_EVENT_ID, { ...device, identifier: 'other-door' })
    await saveVerifiedManifest(await signedManifest(OTHER_EVENT_ID, [await makeTicket(930, 'other-qr', { ticket_type: 'Spectator' })], {
      expires_at: new Date(Date.now() + 2 * 3_600_000).toISOString(),
    }))
    window.localStorage.setItem('hafapass_scanner_event_id', String(OTHER_EVENT_ID))
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={OTHER_EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes')
  })

  it('requires a confirmation before clearing an active filter and admits every lane afterwards', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    // No confirm from the volunteer: the filter stays active.
    window.confirm.mockReturnValueOnce(false)
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-clear'))
    expect(window.confirm).toHaveBeenCalled()
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    // A confirmed clear restores every lane.
    window.confirm.mockReturnValueOnce(true)
    await user.click(screen.getByTestId('scanner-gate-filter-clear'))
    await waitFor(() => expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('All lanes'))
    await enterCode('spectator-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
  })

  it('refuses a wrong-lane admit chosen from attendee search without queuing anything', async () => {
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))

    await user.type(screen.getByLabelText('Attendee name or ticket number'), 'jose')
    await user.click(screen.getByRole('button', { name: 'Search' }))
    const row = (await screen.findByText(/Jose Reyes · HP-T902/)).closest('.rounded-xl')
    await user.click(within(row).getByRole('button', { name: 'Admit' }))
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('groups every night of a multi-night pass under one lane and admits the whole pass with its filter row', async () => {
    const night1 = await makeTicket(1101, 'pass-n1-qr', { ticket_type: '3-Day Pass', attendee_name: 'Pass Guest' })
    const night2 = await makeTicket(1102, 'pass-n2-qr', { ticket_type: '3-Day Pass', attendee_name: 'Pass Guest' })
    const night3 = await makeTicket(1103, 'pass-n3-qr', { ticket_type: '3-Day Pass', attendee_name: 'Pass Guest' })
    const spec = await makeTicket(1200, 'solo-spec-qr', { ticket_type: 'Spectator · Row A Seat 1', attendee_name: 'Solo Guest' })
    await prepareOffline([night1, night2, night3, spec])
    const user = userEvent.setup()
    await openPicker(user)
    const picker = screen.getByTestId('scanner-gate-filter-picker')
    const labels = within(picker).getAllByRole('checkbox').map(input => input.parentElement.textContent.trim())
    expect(labels).toEqual(['3-Day Pass', 'Spectator'])
    await user.click(screen.getByTestId('scanner-gate-filter-option-3-Day Pass'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('3-Day Pass')

    await enterCode('pass-n2-qr')
    expect(await screen.findByText('Admitted offline')).toBeInTheDocument()
    // Dismiss the success overlay by tapping it once it has armed.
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

  it('shows a session-only hint when the browser cannot persist the filter', async () => {
    const localSet = Storage.prototype.setItem
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function setItem(key, value) {
      if (String(key).startsWith(GATE_FILTER_STORAGE_PREFIX)) throw new Error('denied')
      return localSet.call(this, key, value)
    })
    await prepareOffline([await athlete(), await spectator()])
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    expect(await screen.findByText('This browser could not save the gate filter. The filter is active for this session only.')).toBeInTheDocument()
    // The in-memory filter still blocks the wrong lane.
    await enterCode('spectator-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
  })

  it('still verifies an in-filter ID-check ticket and queues the denial through the normal flow', async () => {
    const entry = await makeTicket(1301, 'verify-qr', {
      ticket_type: 'Athlete Check-In',
      id_check: { min_age: 18, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify',
      door_check_mode: 'verify',
    })
    await prepareOffline([entry], { options: {
      schema_version: 2,
      age_rule_format: 1,
      age_rule_revision: 3,
      event: { id: EVENT_ID, timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' },
    } })
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))

    await enterCode('verify-qr')
    const dialog = await screen.findByRole('dialog', { name: 'CHECK ID · 18+' })
    expect(dialog).toBeInTheDocument()
    fireEvent.click(within(dialog).getByRole('button', { name: 'ID OK & Admit' }))
    await waitFor(async () => expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(1))
    const [action] = await queuedActions(EVENT_ID, device.id)
    expect(action).toMatchObject({ ticket_id: entry.ticket_id, kind: 'admit', source: 'offline' })
  })

  it('refuses a wrong-lane ticket without opening its ID-check dialog', async () => {
    const entry = await makeTicket(1302, 'verify-wrong-qr', {
      ticket_type: 'Spectator',
      id_check: { min_age: 21, rule_version: 3, timezone: 'Pacific/Guam' },
      stored_door_check_mode: 'verify',
      door_check_mode: 'verify',
    })
    await prepareOffline([entry], { options: {
      schema_version: 2,
      age_rule_format: 1,
      age_rule_revision: 3,
      event: { id: EVENT_ID, timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' },
    } })
    const user = userEvent.setup()
    // Pre-seed the filter so the picker UI isn't needed.
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['Athlete Check-In'] })
    cleanup()
    render(<MemoryRouter><ScannerPage offlineOnly offlineEventId={EVENT_ID} /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    await enterCode('verify-wrong-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(screen.queryByRole('dialog', { name: /CHECK ID/ })).not.toBeInTheDocument()
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    // Satisfy the "user" import by referencing it.
    expect(user).toBeDefined()
  })
})

describe('gate filter – online', () => {
  async function prepareOnline(tickets, options = {}) {
    const serverManifest = await signedManifest(EVENT_ID, tickets, options)
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: EVENT_ID, status: 'published', title: 'Gate-filtered event' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: serverManifest })
      if (url.endsWith('/search')) return Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
      return Promise.resolve({ data: { counts: {}, permissions: {}, recent_actions: [] } })
    })
    apiClient.post.mockImplementation((url, payload) => {
      if (url.endsWith('/scanner_devices')) return Promise.resolve({ data: device })
      if (url.endsWith('/scan')) return Promise.resolve({ data: { status: 'ready', ticket: tickets.find(t => t.ticket_id === payload.ticket_id) } })
      if (url.endsWith('/sync')) return Promise.resolve({ data: { device: { ...device, last_sequence: payload.actions.at(-1).sequence },
        results: payload.actions.map(action => ({ ...action, result: 'accepted' })), summary: {} } })
      throw new Error(`Unexpected POST ${url}`)
    })
    render(<MemoryRouter initialEntries={[`/dashboard/scanner?event=${EVENT_ID}`]}><ScannerPage /></MemoryRouter>)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Sync now' })).toBeEnabled())
    await waitFor(() => expect(screen.getByTestId('scanner-list-age')).toHaveTextContent('List updated just now'))
  }

  it('refuses a wrong-lane scan without a preview POST or a queued admission', async () => {
    const online1 = await makeTicket(1001, 'online-athlete-qr', { ticket_type: 'Athlete Check-In', attendee_name: 'Mina Cruz' })
    const online2 = await makeTicket(1002, 'online-vip-qr', { ticket_type: 'VIP', attendee_name: 'Ana Taitano' })
    await prepareOnline([online1, online2], { schema_version: 2 })
    const user = userEvent.setup()
    await openPicker(user)
    await user.click(screen.getByTestId('scanner-gate-filter-option-Athlete Check-In'))
    await user.click(screen.getByTestId('scanner-gate-filter-save'))
    expect(screen.getByTestId('scanner-gate-filter-label')).toHaveTextContent('Athlete Check-In')

    const scansAtSetup = apiClient.post.mock.calls.filter(([url]) => url.endsWith('/scan')).length

    await enterCode('online-vip-qr')
    await waitFor(() => expect(overlay()).toHaveAttribute('data-result', 'warning'))
    expect(overlay()).toHaveTextContent('Wrong gate')
    expect(overlay()).toHaveTextContent(/This ticket is a VIP/)
    expect(overlay()).toHaveTextContent(/This phone admits Athlete Check-In/)
    expect(await queuedActions(EVENT_ID, device.id)).toHaveLength(0)
    const scansNow = apiClient.post.mock.calls.filter(([url]) => url.endsWith('/scan')).length
    expect(scansNow).toBe(scansAtSetup)

    // And the right lane still goes through the normal flow.
    await dismissOverlay()
    await enterCode('online-athlete-qr')
    await waitFor(() => expect(apiClient.post.mock.calls.some(([url]) => url.endsWith('/scan'))).toBe(true))
  })
})
