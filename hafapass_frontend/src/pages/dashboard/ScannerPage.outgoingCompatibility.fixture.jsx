// Copy as a .test.jsx next to ScannerPage in the pinned outgoing archive.
import 'fake-indexeddb/auto'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import { signedManifest } from '../../test/manifestFixture'
import { clearAllAdmissionData, localScanState, queueAdmission, queuedActions, saveDevice, sha256Hex } from '../../utils/admissionStore'
import { journalExport, parseJournal } from '../../utils/admissionJournal'
import ScannerPage from './ScannerPage'

vi.mock('../../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() }, getApiAuthContext: () => null, subscribeApiAuthContext: () => () => {} }))

const eventId = 93502
const ticketId = 71
const serverTime = Date.parse('2027-04-19T22:00:00+10:00')
const event = { id: eventId, title: 'Synthetic restricted door', status: 'published', timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' }
const device = { id: 91, identifier: 'outgoing-gate', effective: true, last_sequence: 0, authorization_expires_at: new Date(serverTime + 3_600_000).toISOString() }
const page = () => render(<MemoryRouter initialEntries={[`/dashboard/scanner?event=${eventId}`]}><ScannerPage /></MemoryRouter>)

beforeEach(async () => {
  vi.clearAllMocks()
  window.localStorage.setItem('hafapass_scanner_user_id', 'synthetic-outgoing-staff')
  await clearAllAdmissionData()
})
afterEach(async () => {
  cleanup()
  vi.restoreAllMocks()
  await clearAllAdmissionData()
  window.localStorage.clear()
})

async function setup(reEntry) {
  const hash = await sha256Hex('synthetic-outgoing-qr')
  const ticket = {
    ticket_id: ticketId, code: `HP-T${ticketId}`, credential_hash: hash, attendee_name: 'Test Guest', ticket_type: 'General',
    door_check_mode: 'verify', door_alert_label: 'CHECK ID · 21+', state: reEntry ? 'admitted' : 'valid',
    occupancy_state: reEntry ? 'outside' : null, occupancy_day: '2027-04-19', re_entry_count: 0,
  }
  const envelope = await signedManifest(eventId, [ticket], { schema_version: 2, event, generated_at: new Date(serverTime - 60_000).toISOString() })
  apiClient.get.mockImplementation(async url => ({ data: url.endsWith('/manifest') ? envelope
    : url === '/organizer/events' ? { events: [event] } : { event, counts: {}, permissions: {}, recent_actions: [] } }))
  const previews = [], batches = []
  apiClient.post.mockImplementation(async (url, payload) => {
    if (url.endsWith('/scan')) {
      previews.push(payload)
      return { data: { status: 'verification_required', verification_required: true, re_entry: false, ticket } }
    }
    if (url.endsWith('/sync')) {
      batches.push(payload.actions)
      return { data: { summary: { admitted: 1 }, device: { ...device, last_sequence: payload.actions.at(-1).sequence }, results: payload.actions.map(action => ({
        action_uuid: action.action_uuid, ticket_id: ticketId, kind: action.kind, result: 'accepted', occurred_at: action.occurred_at,
        reason_code: action.kind === 'id_denied' ? 'id_denied' : reEntry ? 're_entered' : 'admitted',
        ...(action.kind === 'admit' ? { ticket: { occupancy_state: 'inside', re_entry_count: reEntry ? 1 : 0 } } : {}),
      })) } }
    }
    return { data: device }
  })
  return { envelope, ticket, hash, previews, batches }
}

it.each([false, true])('the pinned scanner previews once and syncs a slow-clock confirmation (re-entry %s)', async reEntry => {
  const clock = vi.spyOn(Date, 'now').mockReturnValue(serverTime - 5000)
  const { hash, previews, batches } = await setup(reEntry)
  page()
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
  const field = screen.getByLabelText('Ticket QR code')
  fireEvent.change(field, { target: { value: 'synthetic-outgoing-qr' } })
  fireEvent.submit(field.closest('form'))
  const confirm = await screen.findByRole('button', { name: 'Confirm & Admit' })
  expect(previews).toEqual([{ ticket_id: ticketId, credential_hash: hash, manifest_version: 1 }])
  clock.mockReturnValue(serverTime + 2000 - 5000)
  fireEvent.click(confirm)
  await waitFor(() => expect(batches).toHaveLength(1))
  expect(previews).toHaveLength(1)
  expect(batches[0]).toEqual([{
    action_uuid: expect.any(String), kind: 'admit', source: 'online', sequence: 1, manifest_version: 1,
    occurred_at: new Date(serverTime - 3000).toISOString(), ticket_id: ticketId, credential_hash: hash,
    client_status: 'locally_accepted', confirmed: true,
  }])
  await waitFor(async () => expect(await localScanState(eventId, ticketId)).toMatchObject({ status: 'accepted', occupancy_state: 'inside' }))
})

it.skipIf(import.meta.env.VITE_P106_ROLLBACK !== '1')('the outgoing UI with compatible storage exports and acknowledges typed journals', async () => {
  vi.spyOn(Date, 'now').mockReturnValue(serverTime)
  const { envelope, hash, ticket, batches } = await setup(false)
  await saveDevice(eventId, device)
  const scope = { min_age: 21, rule_version: 2, service_day: '2027-04-19', credential_hash: hash }
  const base = { eventId, deviceId: device.id, manifestVersion: 1, ticket, credentialHash: hash, source: 'offline',
    reEntryMode: 'exit_scan', eventMeta: event, scannedAt: serverTime }
  const proof = { id_check_capable: true, id_check: scope, manifest_digest: envelope.digest }
  const denial = await queueAdmission({ ...base, idDenied: true, idEvidence: { ...proof, id_check_outcome: 'denied' } })
  expect((await localScanState(eventId, ticketId)).occupancy_state).toBeUndefined()
  const admission = await queueAdmission({ ...base, confirmed: true, scannedAt: serverTime + 1000, idEvidence: { ...proof, id_check_outcome: 'ok' } })
  const pending = await queuedActions(eventId, device.id)
  const journal = parseJournal(JSON.stringify(journalExport(eventId, { device_id: device.id }, pending)), eventId)
  expect(journal.actions).toMatchObject([
    { ...proof, action_uuid: denial.action_uuid, kind: 'id_denied', id_check_outcome: 'denied' },
    { ...proof, action_uuid: admission.action_uuid, kind: 'admit', id_check_outcome: 'ok' },
  ])
  page()
  const sync = await screen.findByRole('button', { name: 'Sync now' })
  await waitFor(() => expect(sync).toBeEnabled())
  fireEvent.click(sync)
  await waitFor(() => expect(batches.flat().map(action => action.action_uuid)).toEqual([denial.action_uuid, admission.action_uuid]))
  await waitFor(async () => expect(await queuedActions(eventId, device.id)).toHaveLength(0))
  expect(await localScanState(eventId, ticketId)).toMatchObject({
    occupancy_state: 'inside', re_entry_count: 0, status: 'accepted', action_uuid: admission.action_uuid,
    last_id_denial: { action_uuid: denial.action_uuid }, pending_id_denial: null,
  })
})
