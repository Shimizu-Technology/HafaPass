import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import SponsorsPage from './SponsorsPage'

vi.mock('../../api/client', async importOriginal => ({
  ...(await importOriginal()), default: { get: vi.fn(), request: vi.fn() },
}))

const directory = {
  linking_enabled: true,
  sponsors: [{ id: 3, name: 'Demo Sponsor' }],
  packages: [{ id: 5, sponsor_id: 3, name: 'Two-night package' }],
  events: [],
  series: [{ id: 6, name: 'Demo series' }],
}
const firstHold = { id: 7, name: 'Opening night block', event_name: 'Opening night', ticket_type_name: 'Admission' }
const path = '/organizer/sponsor_packages/5'
const line = {
  ...firstHold, event_id: 12, quantity: 4, guest_quantity: 2, released_quantity: 0, remaining_quantity: 2,
  issued_quantity: 0, net_issued_quantity: 0, returned_quantity: 0, can_manage_assignments: true,
  assignments: [{ id: 8, guest_name: 'Demo Guest', quantity: 2, redeemed: false }],
}

let detail
let clearAuth
beforeEach(() => {
  localStorage.setItem('hafapass_organization_id', '1')
  localStorage.setItem('hafapass_scanner_user_id', 'demo-operator')
  clearAuth = setAuthTokenGetter(() => Promise.resolve('synthetic-token'), {
    userId: 'demo-operator', sessionId: 'test-session', ready: true,
  })
  detail = {
    id: 5, name: 'Two-night package', sponsor_id: 3, event_series_id: 6, state: 'draft',
    claim_deadline_at: '2099-01-02T04:00:00Z', timezone: 'Pacific/Guam', eligible_holds: [firstHold],
    linking_enabled: true, accepts_assignments: false, cutoff: false, lines: [],
  }
  apiClient.get.mockReset().mockImplementation(async url => ({ data: url === path ? detail : directory }))
  apiClient.request.mockReset()
})
afterEach(() => {
  cleanup()
  clearAuth()
  localStorage.clear()
})

function mount(initialPath = '/dashboard/sponsors?package=5') {
  return render(<MemoryRouter initialEntries={[initialPath]}><SponsorsPage /></MemoryRouter>)
}

describe('Sponsors workspace', () => {
  it('links a series sponsor hold and enables opening only after the refreshed report includes it', async () => {
    const user = userEvent.setup()
    apiClient.request.mockImplementation(async () => {
      detail = { ...detail, eligible_holds: [], lines: [line] }
      return {}
    })
    mount()
    expect(await screen.findByRole('button', { name: 'Open package' })).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Add sponsor' })).toBeEnabled()
    expect(screen.getByRole('button', { name: 'Create package' })).toBeEnabled()
    expect(screen.queryByRole('region', { name: 'Sponsor packages unavailable' })).not.toBeInTheDocument()
    await user.selectOptions(screen.getByLabelText('Sponsor hold'), '7')
    await user.click(screen.getByRole('button', { name: 'Link hold' }))
    expect(apiClient.request).toHaveBeenCalledWith(expect.objectContaining({
      url: `${path}/lines`, method: 'post', organizationId: '1', data: { allocation_id: '7' },
    }))
    expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
    expect(screen.getByRole('button', { name: 'Open package' })).toBeEnabled()
  })

  it('shows an unavailable state and hides creation actions when navigated directly with linking off', async () => {
    apiClient.get.mockImplementation(async () => ({
      data: { linking_enabled: false, sponsors: [], packages: [], events: [], series: [] },
    }))
    mount('/dashboard/sponsors')
    const notice = await screen.findByRole('region', { name: 'Sponsor packages unavailable' })
    expect(within(notice).getByRole('heading', { name: 'Sponsor packages are currently unavailable' })).toBeVisible()
    expect(within(notice).getByText(/not enabled right now/i)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Create package' })).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Sponsor package')).not.toBeInTheDocument()
    expect(apiClient.request).not.toHaveBeenCalled()
  })

  it('hides creation actions while keeping existing packages manageable when linking is switched off', async () => {
    apiClient.get.mockImplementation(async url => ({
      data: url === path ? { ...detail, linking_enabled: false, eligible_holds: [], lines: [line] } : { ...directory, linking_enabled: false },
    }))
    mount()
    const notice = await screen.findByRole('region', { name: 'Sponsor packages unavailable' })
    expect(within(notice).getByText(/Existing packages remain available to manage below/i)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Create package' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Edit sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Sponsor hold')).not.toBeInTheDocument()
    expect(screen.getByLabelText('Sponsor package')).toBeVisible()
    expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
  })

  it('allows a cutoff reduction and points staff to the existing named redemption flow', async () => {
    const user = userEvent.setup()
    detail = { ...detail, state: 'closed', cutoff: true, eligible_holds: [], linking_enabled: false, lines: [line] }
    apiClient.request.mockImplementation(async () => {
      detail = { ...detail, lines: [{ ...line, guest_quantity: 1, released_quantity: 1,
        assignments: [{ ...line.assignments[0], quantity: 1 }] }] }
      return {}
    })
    mount()
    expect(await screen.findByText(/Reducing or cancelling an assignment releases/)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add guest assignment' })).not.toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Redeem from event guest list' })).toHaveAttribute(
      'href', '/dashboard/events/12/guest-list',
    )
    await user.click(screen.getByRole('button', { name: 'Edit assignment' }))
    const editor = screen.getByRole('button', { name: 'Save assignment' }).closest('form')
    const quantity = within(editor).getByRole('spinbutton', { name: 'Tickets' })
    expect(quantity).toHaveAttribute('max', '2')
    await user.clear(quantity)
    await user.type(quantity, '1')
    await user.click(within(editor).getByRole('button', { name: 'Save assignment' }))
    await waitFor(() => expect(apiClient.request).toHaveBeenCalledWith(expect.objectContaining({
      url: `${path}/lines/7/assignments/8`, method: 'patch', data: expect.objectContaining({ quantity: '1' }),
    })))
    expect(await screen.findByText('Demo Guest · 1 ticket')).toBeVisible()
  })
})
