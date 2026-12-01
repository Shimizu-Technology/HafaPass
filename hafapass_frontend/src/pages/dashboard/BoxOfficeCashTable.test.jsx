import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../../api/client'
import BoxOfficePage from './BoxOfficePage'
import SalesLocationsSettings from '../../components/boxOffice/SalesLocationsSettings'
import PayoutStatementPage from './PayoutStatementPage'

vi.mock('../../api/client', async importOriginal => ({
  ...(await importOriginal()),
  default: { get: vi.fn(), post: vi.fn() },
}))
vi.mock('../../components/SeatSelector', () => ({ default: () => null }))
vi.mock('../../components/QRCode', () => ({ default: () => null }))

const baseEvent = {
  id: 37,
  organization_id: 1,
  slug: 'copa-2027',
  title: 'Copa de Marianas 2027',
  permissions: { box_office: true },
  box_office_locations: ['Door', 'Deal Depot'],
  ticket_types: [
    { id: 7, name: 'Adult Spectator', price_cents: 1700, quantity_available: 100, quantity_sold: 0, is_pass: false },
    { id: 8, name: 'Weekend Pass', price_cents: 4500, quantity_available: 50, quantity_sold: 0, is_pass: true },
  ],
}

const sampleDrawerReport = {
  event_id: 37,
  currency: 'USD',
  scope: 'all',
  totals: {
    orders_count: 2,
    tickets_count: 3,
    cash_cents: 5100,
    cash_refunded_cents: 0,
    card_cents: 0,
    card_refunded_cents: 0,
    total_cents: 5100,
  },
  by_seller: [
    { seller_id: 10, seller_name: 'Ana Cruz', orders_count: 1, tickets_count: 2, cash_cents: 3400, cash_refunded_cents: 0, card_cents: 0, total_cents: 3400 },
    { seller_id: 11, seller_name: 'Ben Santos', orders_count: 1, tickets_count: 1, cash_cents: 1700, cash_refunded_cents: 0, card_cents: 0, total_cents: 1700 },
  ],
  by_location: [
    { location: 'Deal Depot', orders_count: 1, tickets_count: 1, cash_cents: 1700, cash_refunded_cents: 0, card_cents: 0, total_cents: 1700 },
    { location: 'Door', orders_count: 1, tickets_count: 2, cash_cents: 3400, cash_refunded_cents: 0, card_cents: 0, total_cents: 3400 },
  ],
}

function mountBoxOffice() {
  return render(
    <MemoryRouter initialEntries={['/dashboard/events/37/box-office']}>
      <Routes>
        <Route path="/dashboard/events/:id/box-office" element={<BoxOfficePage />} />
      </Routes>
    </MemoryRouter>,
  )
}

describe('box office cash table UI', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    window.localStorage.clear()
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office/drawer_report')) return Promise.resolve({ data: sampleDrawerReport })
      return Promise.resolve({ data: baseEvent })
    })
  })

  afterEach(() => {
    window.localStorage.clear()
    window.sessionStorage.clear()
  })

  it('computes quick tender change due and amount short without changing the sale total', async () => {
    apiClient.post.mockResolvedValueOnce({
      data: {
        id: 501,
        status: 'completed',
        total_cents: 1700,
        receipt: {
          id: 501,
          reference: 'HP-CASH-1',
          status: 'completed',
          total_cents: 1700,
          sales_location: 'Deal Depot',
          seller_name: 'Ana Cruz',
          admitted: true,
          admitted_count: 1,
          event_title: 'Copa de Marianas 2027',
          email_available: true,
          admissions: [{
            id: 901,
            scan_credential: 'cred-1',
            tier: 'Adult Spectator',
            admitted: true,
            status: 'checked_in',
            event: { title: 'Copa de Marianas 2027', starts_at: '2027-01-30T09:00:00+10:00', timezone: 'Pacific/Guam' },
          }],
        },
      },
    })

    const user = userEvent.setup()
    mountBoxOffice()

    // Select Deal Depot location and add 1 Adult ($17)
    await user.click(await screen.findByRole('button', { name: 'Deal Depot' }))
    expect(window.localStorage.getItem('hafapass:box-office-location:default:37')).toBe('Deal Depot')

    await user.click(screen.getByRole('button', { name: 'Add Adult Spectator' }))

    // Tap $20 -> Change due $3.00
    await user.click(screen.getByRole('button', { name: '$20' }))
    expect(screen.getByTestId('tender-readout')).toHaveTextContent('Change due')
    expect(screen.getByTestId('tender-readout')).toHaveTextContent('$3.00')

    // Custom short amount $10 -> Amount short $7.00
    const customInput = screen.getByLabelText('Custom amount')
    await user.type(customInput, '10')
    expect(screen.getByTestId('tender-readout')).toHaveTextContent('Amount short')
    expect(screen.getByTestId('tender-readout')).toHaveTextContent('$7.00')

    // Tap $20 again and process sale
    await user.click(screen.getByRole('button', { name: '$20' }))
    const admitToggle = screen.getByRole('checkbox', { name: /Sell and admit now/i })
    expect(admitToggle).toBeChecked()

    await user.click(screen.getByRole('button', { name: /Process sale/ }))

    expect(apiClient.post).toHaveBeenCalledTimes(1)
    const [, payload] = apiClient.post.mock.calls[0]
    expect(payload).toMatchObject({
      payment_method: 'door_cash',
      expected_total_cents: 1700,
      admit_now: true,
      sales_location: 'Deal Depot',
    })

    // Receipt shows Admitted badge and tender summary
    expect(await screen.findByTestId('receipt-admitted-badge')).toHaveTextContent('Admitted')
    expect(screen.getByTestId('receipt-tender-summary')).toHaveTextContent('Tendered $20.00 · Change due $3.00')
  })

  it('turns Sell and admit now OFF and disables it when a multi-night pass is in the cart', async () => {
    apiClient.post.mockResolvedValueOnce({
      data: { id: 502, status: 'completed', total_cents: 4500, receipt: { id: 502, reference: 'HP-PASS-1', status: 'completed', total_cents: 4500, admitted: false, admissions: [] } },
    })

    const user = userEvent.setup()
    mountBoxOffice()

    const admitToggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(admitToggle).toBeChecked()
    expect(admitToggle).toBeEnabled()

    await user.click(screen.getByRole('button', { name: 'Add Weekend Pass' }))
    expect(admitToggle).not.toBeChecked()
    expect(admitToggle).toBeDisabled()
    expect(screen.getByText(/Off for multi-night passes/i)).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(apiClient.post.mock.calls[0][1].admit_now).toBe(false)
  })

  it('shows recent sales newest first and recovers a lost sale from the server by reference key', async () => {
    const recentReceipt = {
      id: 777,
      reference: 'HP-HANDOFF-7',
      status: 'completed',
      total_cents: 3400,
      sales_location: 'Door',
      seller_name: 'Ana Cruz',
      admitted: true,
      admitted_count: 2,
      event_title: 'Copa de Marianas 2027',
      email_available: true,
      admissions: [],
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: {} } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 1, total_tickets: 2, total_revenue_cents: 3400, by_payment_method: { door_cash: 3400 } } })
      if (url.endsWith('/box_office/orders')) {
        return Promise.resolve({
          data: {
            orders: [{
              id: 777,
              reference: 'HP-HANDOFF-7',
              seller_name: 'Ana Cruz',
              sales_location: 'Door',
              total_cents: 3400,
              status: 'completed',
              admitted: true,
            }],
          },
        })
      }
      if (url.endsWith('/box_office/orders/777')) return Promise.resolve({ data: recentReceipt })
      if (url.endsWith('/box_office/recover')) {
        return Promise.resolve({ data: { found: true, order: { id: 777, status: 'completed', receipt: recentReceipt } } })
      }
      return Promise.resolve({ data: baseEvent })
    })

    const user = userEvent.setup()
    mountBoxOffice()

    const list = await screen.findByTestId('recent-sales-list')
    expect(within(list).getByText('HP-HANDOFF-7')).toBeInTheDocument()
    expect(within(list).getByText(/Ana Cruz · Door · Paid/)).toBeInTheDocument()

    // Open receipt from Recent sales
    await user.click(within(list).getByRole('button', { name: 'Open receipt' }))
    expect(await screen.findByText(/HP-HANDOFF-7 · \$34\.00 · Door · Ana Cruz/)).toBeInTheDocument()

    // Recover by reference key
    await user.type(screen.getByPlaceholderText('box-office-…'), 'box-office-lost-key-123')
    await user.click(screen.getByRole('button', { name: 'Check sale' }))
    expect(apiClient.get).toHaveBeenCalledWith(
      '/organizer/events/37/box_office/recover',
      expect.objectContaining({ headers: expect.objectContaining({ 'Idempotency-Key': 'box-office-lost-key-123' }) }),
    )
  })

  it('expands the drawer report showing seller and location breakdowns', async () => {
    const user = userEvent.setup()
    mountBoxOffice()

    const toggleBtn = await screen.findByRole('button', { name: 'Drawer report' })
    await user.click(toggleBtn)

    const section = screen.getByTestId('drawer-report-section')
    expect(await within(section).findByText('Ana Cruz')).toBeInTheDocument()
    expect(within(section).getByText('Ben Santos')).toBeInTheDocument()
    expect(within(section).getByText('Deal Depot')).toBeInTheDocument()
    expect(within(section).getByText('Door')).toBeInTheDocument()
  })

  it('manages box office sales locations in SalesLocationsSettings', async () => {
    const onChange = vi.fn()
    const user = userEvent.setup()
    render(<SalesLocationsSettings locations={['Door']} onChange={onChange} />)

    await user.type(screen.getByPlaceholderText('e.g., Deal Depot'), 'Deal Depot')
    await user.click(screen.getByRole('button', { name: 'Add location' }))
    expect(onChange).toHaveBeenCalledWith(['Door', 'Deal Depot'])
  })

  it('renders box office breakdown by seller and location on PayoutStatementPage', async () => {
    apiClient.get.mockResolvedValueOnce({
      data: {
        event: { id: 37, title: 'Copa 2027', slug: 'copa-2027', status: 'completed', timezone: 'Pacific/Guam' },
        organization: { id: 1, name: 'Guam Jiu-Jitsu' },
        currency: 'USD',
        generated_at: '2027-02-02T00:00:00Z',
        status: 'final',
        status_label: 'Final',
        schedule: { ended: true },
        sales_by_ticket: [{ name: 'Adult', quantity: 3, gross_cents: 5100, discount_cents: 0, proceeds_cents: 5100 }],
        box_office_breakdown: {
          by_seller: sampleDrawerReport.by_seller,
          by_location: sampleDrawerReport.by_location,
          totals: sampleDrawerReport.totals,
        },
        sections: [{ key: 'proceeds', title: 'Ticket sales', lines: [], total_label: 'Your ticket proceeds', total_cents: 5100 }],
        totals: { net_proceeds_cents: 0, transferred_cents: 0, in_progress_cents: 0, reserve_held_cents: 0, still_to_come_cents: 0 },
        closing: { lines: [], total_label: 'Still to come', total_cents: 0 },
        reconciles: true,
        difference_cents: 0,
        contradictions: [],
        notes: [],
        transfers: [],
      },
    })

    render(
      <MemoryRouter initialEntries={['/dashboard/events/37/statement']}>
        <Routes>
          <Route path="/dashboard/events/:id/statement" element={<PayoutStatementPage />} />
        </Routes>
      </MemoryRouter>,
    )

    const breakdown = await screen.findByTestId('statement-box-office-breakdown')
    expect(within(breakdown).getByText('Ana Cruz')).toBeInTheDocument()
    expect(within(breakdown).getByText('Ben Santos')).toBeInTheDocument()
    expect(within(breakdown).getByText('Deal Depot')).toBeInTheDocument()
    expect(within(breakdown).getByText('Door')).toBeInTheDocument()
  })
})
