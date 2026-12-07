// B3: Verifies that ScannerPage passes sponsor_comp_label from an offline
// signed manifest row through to DoorScanCard unchanged.
import 'fake-indexeddb/auto'
import { render as testingRender, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import { clearAllAdmissionData, saveDevice, saveVerifiedManifest, sha256Hex } from '../../utils/admissionStore'
import { signedManifest } from '../../test/manifestFixture'
import ScannerPage from './ScannerPage'

const render = element => testingRender(<MemoryRouter>{element}</MemoryRouter>)

vi.mock('../../api/client', () => ({
  default: { get: vi.fn(), post: vi.fn() },
  getApiAuthContext: () => null,
  subscribeApiAuthContext: () => () => {},
}))
vi.mock('@zxing/browser', () => ({
  BrowserQRCodeReader: class {
    decodeFromConstraints(_constraints, _video, _callback) {
      return Promise.resolve({ stop: vi.fn() })
    }
  },
}))

describe('ScannerPage offline manifest — sponsor comp label (p1.20)', () => {
  const eventId = 93001
  const deviceId = 93
  const credential = 'sponsor-comp-offline-credential'

  beforeEach(async () => {
    vi.clearAllMocks()
    window.localStorage.clear()
    await clearAllAdmissionData()
  })
  afterEach(() => { vi.restoreAllMocks(); window.localStorage.clear() })

  it('renders the sponsor comp pill from an offline signed manifest ticket', async () => {
    const credHash = await sha256Hex(credential)
    const ticket = {
      ticket_id: 93101,
      state: 'valid',
      code: 'HP-T93101',
      credential_hash: credHash,
      attendee_name: 'Ana Cruz',
      ticket_type: 'Courtside',
      door_check_mode: 'instant',
      stored_door_check_mode: 'instant',
      sponsor_comp_label: 'Sponsor comp · Neon Co',
    }

    const device = {
      id: deviceId,
      identifier: 'sponsor-comp-gate',
      effective: true,
      authorization_expires_at: new Date(Date.now() + 600_000).toISOString(),
    }

    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [ticket]))
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))

    apiClient.get.mockResolvedValue({ data: { counts: {}, permissions: {}, recent_actions: [] } })
    apiClient.post.mockResolvedValue({ data: device })

    render(<ScannerPage offlineOnly />)
    await screen.findByText('Ticket list ready · 1 ticket')

    await userEvent.type(screen.getByLabelText('Ticket QR code'), credential)
    await userEvent.click(screen.getByRole('button', { name: 'Check in ticket' }))

    // The sponsor comp pill must appear in the scan result DoorScanCard
    expect(await screen.findByText('Sponsor comp · Neon Co')).toBeInTheDocument()
  })

  it('does not show a sponsor pill for a ticket without sponsor_comp_label in the offline manifest', async () => {
    const credHash = await sha256Hex('no-sponsor-credential')
    const ticket = {
      ticket_id: 93102,
      state: 'valid',
      code: 'HP-T93102',
      credential_hash: credHash,
      attendee_name: 'Ben Reyes',
      ticket_type: 'General Admission',
      door_check_mode: 'instant',
      stored_door_check_mode: 'instant',
    }

    const device = {
      id: deviceId,
      identifier: 'no-sponsor-gate',
      effective: true,
      authorization_expires_at: new Date(Date.now() + 600_000).toISOString(),
    }

    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [ticket]))
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))

    apiClient.get.mockResolvedValue({ data: { counts: {}, permissions: {}, recent_actions: [] } })
    apiClient.post.mockResolvedValue({ data: device })

    render(<ScannerPage offlineOnly />)
    await screen.findByText('Ticket list ready · 1 ticket')

    await userEvent.type(screen.getByLabelText('Ticket QR code'), 'no-sponsor-credential')
    await userEvent.click(screen.getByRole('button', { name: 'Check in ticket' }))

    await screen.findByText('Ben Reyes')
    expect(screen.queryByText(/Sponsor comp/i)).not.toBeInTheDocument()
  })
})
