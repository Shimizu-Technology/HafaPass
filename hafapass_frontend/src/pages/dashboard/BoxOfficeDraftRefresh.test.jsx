import { beforeEach, describe, expect, it, vi } from 'vitest'
import { act, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../../api/client'
import BoxOfficePage from './BoxOfficePage'

vi.mock('../../api/client', async importOriginal => ({ ...(await importOriginal()), default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('../../components/SeatSelector', () => ({ default: () => null }))
vi.mock('../../components/QRCode', () => ({ default: () => null }))

// Capture the page's offline-sync callback while keeping the real hook.
const offlineSync = { onChange: null }
vi.mock('../../hooks/useOfflineCash', async importOriginal => {
  const actual = await importOriginal()
  return {
    ...actual,
    default: props => {
      if (props?.onChange) offlineSync.onChange = props.onChange
      return actual.default(props)
    },
  }
})

const eventBody = { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event',
  box_office_locations: [{ name: 'Door', admits_at_door: true }, { name: 'Side Door', admits_at_door: true }],
  ticket_types: [{ id: 7, name: 'Admission', price_cents: 500, quantity_available: 10, quantity_sold: 0 }] }

function mountBoxOffice() {
  return render(<MemoryRouter initialEntries={['/dashboard/events/37/box-office']}><Routes>
    <Route path="/dashboard/events/:id/box-office" element={<BoxOfficePage />} />
  </Routes></MemoryRouter>)
}

describe('box office refreshes keep the next sale’s cart', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    window.localStorage.clear()
    offlineSync.onChange = null
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: {} }
      : url === '/organizer/card_present_account' ? { payment_ready: false } : url.endsWith('/summary') ? {}
        : url.endsWith('/box_office/orders') ? { orders: [] } : url.endsWith('/box_office_undo') ? { sale: null }
          : url.endsWith('/drawer_report') ? {} : eventBody }))
  })

  it('keeps ticket quantities, location, admission preference, and buyer info on an offline sync refresh', async () => {
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: 'Side Door' }))
    const admit = screen.getByRole('checkbox', { name: /Sell and admit now/i })
    await user.click(admit)
    await user.click(screen.getByRole('button', { name: 'Add buyer info' }))
    await user.type(screen.getByRole('textbox', { name: 'Buyer name' }), 'Next customer')
    expect(screen.getByRole('button', { name: 'Remove Admission' })).toBeEnabled()
    await waitFor(() => expect(offlineSync.onChange).toBeTypeOf('function'))
    const eventLoads = () => apiClient.get.mock.calls.filter(([url]) => url === '/organizer/events/37').length
    const before = eventLoads()

    await act(async () => { offlineSync.onChange() })
    await waitFor(() => expect(eventLoads()).toBeGreaterThan(before))
    await act(async () => {})
    expect(screen.getByRole('button', { name: 'Remove Admission' })).toBeEnabled()
    expect(screen.getByRole('button', { name: 'Side Door' })).toHaveAttribute('aria-pressed', 'true')
    expect(admit).not.toBeChecked()
    expect(screen.getByRole('textbox', { name: 'Buyer name' })).toHaveValue('Next customer')
  })

  it('prunes removed types and resolves a replacement when the selected door is removed', async () => {
    let locations = eventBody.box_office_locations
    let types = [{ id: 7, name: 'Admission', price_cents: 500, quantity_available: 10, quantity_sold: 0 },
      { id: 8, name: 'Child', price_cents: 300, quantity_available: 10, quantity_sold: 0 }]
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: {} }
      : url === '/organizer/card_present_account' ? { payment_ready: false } : url.endsWith('/summary') ? {}
        : url.endsWith('/box_office/orders') ? { orders: [] } : url.endsWith('/box_office_undo') ? { sale: null }
          : url.endsWith('/drawer_report') ? {} : { ...eventBody, ticket_types: types, box_office_locations: locations } }))
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: 'Add Child' }))
    await waitFor(() => expect(offlineSync.onChange).toBeTypeOf('function'))
    types = [types[0]]
    locations = [{ name: 'Lobby', admits_at_door: true }]
    await act(async () => { offlineSync.onChange() })
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Add Child' })).not.toBeInTheDocument())
    expect(screen.getByRole('button', { name: 'Remove Admission' })).toBeEnabled()
    expect(screen.getByRole('button', { name: /Process sale/ })).toHaveTextContent('$5.00 (1 ticket)')
    expect(screen.getByTestId('active-sales-location')).toHaveTextContent('Lobby')
  })
})
