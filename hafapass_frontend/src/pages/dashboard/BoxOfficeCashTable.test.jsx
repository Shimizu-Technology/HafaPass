import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { act, render, screen, within } from '@testing-library/react'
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
  timezone: 'Pacific/Guam',
  permissions: { box_office: true },
  box_office_locations: [
    { name: 'Door', admits_at_door: true },
    { name: 'Deal Depot', admits_at_door: false },
  ],
  box_office_admit_window: {
    server_now: '2027-01-30T08:30:00+10:00',
    opens_at: '2027-01-30T08:00:00+10:00',
    closes_at: '2027-01-30T18:00:00+10:00',
    open: true,
  },
  ticket_types: [
    { id: 7, name: 'Adult Spectator', price_cents: 1700, quantity_available: 100, quantity_sold: 0, is_pass: false, door_check_mode: 'instant' },
    { id: 8, name: 'Weekend Pass', price_cents: 4500, quantity_available: 50, quantity_sold: 0, is_pass: true, door_check_mode: 'instant' },
    { id: 9, name: 'VIP ID Check', price_cents: 5000, quantity_available: 25, quantity_sold: 0, is_pass: false, door_check_mode: 'verify' },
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

  it('computes quick tender change due and amount short without changing the sale total and disables admit-now at non-admitting locations', async () => {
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
          admitted: false,
          admitted_count: 0,
          event_title: 'Copa de Marianas 2027',
          email_available: true,
          admissions: [{
            id: 901,
            scan_credential: 'cred-1',
            tier: 'Adult Spectator',
            admitted: false,
            status: 'issued',
            event: { title: 'Copa de Marianas 2027', starts_at: '2027-01-30T09:00:00+10:00', timezone: 'Pacific/Guam' },
          }],
        },
      },
    })

    const user = userEvent.setup()
    mountBoxOffice()

    // Door defaults Sell and admit now ON during open window
    const admitToggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(admitToggle).toBeChecked()
    expect(admitToggle).toBeEnabled()

    // Switching to Deal Depot (admits_at_door: false) turns Sell and admit now OFF and disables it
    await user.click(screen.getByRole('button', { name: 'Deal Depot' }))
    expect(window.localStorage.getItem('hafapass:box-office-location:default:37')).toBe('Deal Depot')
    expect(admitToggle).not.toBeChecked()
    expect(admitToggle).toBeDisabled()
    expect(screen.getByText(/Off at Deal Depot/i)).toBeInTheDocument()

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

    // Tap $20 again and process sale at Deal Depot -> admit_now: false
    await user.click(screen.getByRole('button', { name: '$20' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))

    expect(apiClient.post).toHaveBeenCalledTimes(1)
    const [, payload] = apiClient.post.mock.calls[0]
    expect(payload).toMatchObject({
      payment_method: 'door_cash',
      expected_total_cents: 1700,
      admit_now: false,
      sales_location: 'Deal Depot',
    })

    // Receipt shows tender summary and NOT Admitted badge (presale stays issued)
    expect(await screen.findByTestId('receipt-tender-summary')).toHaveTextContent('Tendered $20.00 · Change due $3.00')
    expect(screen.queryByTestId('receipt-admitted-badge')).not.toBeInTheDocument()
  })

  it('disables Sell and admit now outside the admission window and for verify-mode tickets', async () => {
    const closedWindowEvent = {
      ...baseEvent,
      box_office_admit_window: {
        server_now: '2027-01-30T07:30:00+10:00',
        opens_at: '2027-01-30T08:00:00+10:00',
        closes_at: '2027-01-30T18:00:00+10:00',
        open: false,
      },
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      return Promise.resolve({ data: closedWindowEvent })
    })

    const { unmount } = mountBoxOffice()
    const closedToggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(closedToggle).not.toBeChecked()
    expect(closedToggle).toBeDisabled()
    expect(screen.getByText(/Off until doors open/i)).toBeInTheDocument()
    unmount()

    // Open window, verify-mode ticket in cart disables admit-now
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      return Promise.resolve({ data: baseEvent })
    })
    const user = userEvent.setup()
    mountBoxOffice()
    const openToggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(openToggle).toBeChecked()
    await user.click(screen.getByRole('button', { name: 'Add VIP ID Check' }))
    expect(openToggle).not.toBeChecked()
    expect(openToggle).toBeDisabled()
    expect(screen.getByText(/require door verification/i)).toBeInTheDocument()
  })

  it('disables instant admission when a selected ticket requires a waiver', async () => {
    const originalGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, ...args) => url !== '/organizer/events/37' ? originalGet(url, ...args) : Promise.resolve({
      data: { ...baseEvent, ticket_types: baseEvent.ticket_types.map(type => type.id === 7
        ? { ...type, box_office_waiver_required: true } : type) },
    }))
    const user = userEvent.setup()
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: 'Add Adult Spectator' }))
    expect(screen.getByRole('checkbox', { name: /Sell and admit now/i })).toBeDisabled()
    expect(screen.getByText('Waiver required — sell, then scan to verify the waiver at the door')).toBeVisible()
  })

  it.each([false, true])('uses the included night window for sell and admit (open: %s)', async open => {
    const originalGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, ...args) => url !== '/organizer/events/37' ? originalGet(url, ...args) : Promise.resolve({
      data: { ...baseEvent, ticket_types: baseEvent.ticket_types.map(type => type.is_pass ? {
        ...type, box_office_admit_windows: [{ event_id: 38, title: 'Night one', opens_at: '2027-01-30T08:00:00+10:00',
          closes_at: open ? '2027-01-30T18:00:00+10:00' : '2027-01-30T08:15:00+10:00' }],
      } : type) },
    }))
    apiClient.post.mockResolvedValueOnce({
      data: { id: 502, status: 'completed', total_cents: 4500, receipt: { id: 502, reference: 'HP-PASS-1', status: 'completed', total_cents: 4500, admitted: false, admissions: [] } },
    })

    const user = userEvent.setup()
    mountBoxOffice()

    const admitToggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(admitToggle).toBeChecked()
    expect(admitToggle).toBeEnabled()

    await user.click(screen.getByRole('button', { name: 'Add Weekend Pass' }))
    if (open) {
      expect(admitToggle).toBeChecked()
      expect(admitToggle).toBeEnabled()
      expect(screen.getByText(/Check in for Night one/)).toBeVisible()
    } else {
      expect(admitToggle).not.toBeChecked()
      expect(admitToggle).toBeDisabled()
      expect(screen.getByText(/share an included night open/)).toBeVisible()
    }

    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(apiClient.post.mock.calls[0][1].admit_now).toBe(open)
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
            orders: [
              {
                id: 777,
                reference: 'HP-HANDOFF-7',
                seller_name: 'Ana Cruz',
                sales_location: 'Door',
                total_cents: 3400,
                status: 'completed',
                admitted: true,
              },
              {
                id: 778,
                reference: 'HP-OTHER-8',
                seller_name: 'Ben Santos',
                sales_location: 'Deal Depot',
                status: 'completed',
                admitted: false,
              },
            ],
          },
        })
      }
      if (url.endsWith('/box_office/orders/777')) return Promise.resolve({ data: recentReceipt })
      if (url.endsWith('/box_office/recover')) {
        return Promise.resolve({
          data: {
            found: true,
            state: 'completed',
            order_id: 777,
            status: 'completed',
            payment_method: 'door_cash',
            receipt: recentReceipt,
          },
        })
      }
      return Promise.resolve({ data: baseEvent })
    })

    const user = userEvent.setup()
    mountBoxOffice()

    const list = await screen.findByTestId('recent-sales-list')
    expect(within(list).getByText('HP-HANDOFF-7')).toBeInTheDocument()
    expect(within(list).getByText('$34.00')).toBeInTheDocument()
    expect(within(list).getByText(/Ana Cruz · Door · Paid/)).toBeInTheDocument()
    // Other seller's order with omitted total_cents renders without a dollar amount
    expect(within(list).getByText('HP-OTHER-8')).toBeInTheDocument()
    expect(within(list).getByText(/Ben Santos · Deal Depot · Paid/)).toBeInTheDocument()

    // Open receipt from Recent sales
    await user.click(within(list).getAllByRole('button', { name: 'Open receipt' })[0])
    expect(await screen.findByText(/HP-HANDOFF-7 · \$34\.00 · Door · Ana Cruz/)).toBeInTheDocument()

    // Recover by reference key
    await user.type(screen.getByPlaceholderText('box-office-…'), 'box-office-lost-key-123')
    await user.click(screen.getByRole('button', { name: 'Check sale' }))
    expect(apiClient.get).toHaveBeenCalledWith(
      '/organizer/events/37/box_office/recover',
      expect.objectContaining({ headers: expect.objectContaining({ 'Idempotency-Key': 'box-office-lost-key-123' }) }),
    )
  })

  it('keeps the saved key locked when recovery returns outcome_unknown or pending_payment and never opens a generic receipt', async () => {
    const saleKey = 'box-office-clover-unknown-key-123456'
    window.sessionStorage.setItem(
      'hafapass:pending-box-office:v2:local-preview:default:37',
      JSON.stringify({
        key: saleKey,
        total_cents: 1700,
        payload: {
          payment_method: 'door_card',
          line_items: [{ ticket_type_id: 7, quantity: 1 }],
        },
      }),
    )

    apiClient.get.mockImplementation((url, config) => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: true } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: true } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office/recover')) {
        const key = config?.headers?.['Idempotency-Key']
        if (key === saleKey) {
          return Promise.resolve({
            data: {
              found: true,
              state: 'outcome_unknown',
              order_id: 901,
              status: 'pending',
              payment_method: 'door_card',
              receipt: null,
            },
          })
        }
        return Promise.resolve({
          data: {
            found: true,
            state: 'pending_payment',
            order_id: 902,
            status: 'pending',
            payment_method: 'door_card_link',
            card_sale_accessible: false,
            receipt: null,
          },
        })
      }
      return Promise.resolve({ data: baseEvent })
    })

    const user = userEvent.setup()
    mountBoxOffice()

    await user.click(await screen.findByRole('button', { name: 'Check server status' }))
    expect(await screen.findByText(/Payment outcome is unknown/i)).toBeInTheDocument()
    // Saved sale banner MUST remain locked and sessionStorage key MUST NOT be cleared!
    expect(screen.getByText(/A saved sale needs confirmation/i)).toBeInTheDocument()
    expect(window.sessionStorage.getItem('hafapass:pending-box-office:v2:local-preview:default:37')).toContain(saleKey)

    // Manual lookup for a pending payment shows a warning and does NOT open a receipt
    await user.type(screen.getByPlaceholderText('box-office-…'), 'box-office-pending-stripe-123456')
    await user.click(screen.getByRole('button', { name: 'Check sale' }))
    expect(await screen.findByText(/still waiting for payment/i)).toBeInTheDocument()
    expect(screen.queryByText(/Sale complete/i)).not.toBeInTheDocument()
  })

  it('resumes the online card workflow when pending recovery reports pending_payment and ignores stale lookup responses', async () => {
    const saleKey = 'box-office-online-card-key-123456'
    window.sessionStorage.setItem(
      'hafapass:pending-box-office:v2:local-preview:default:37',
      JSON.stringify({
        key: saleKey,
        total_cents: 1700,
        online_quote: { total: 1850, fee: 150 },
        payload: {
          payment_method: 'door_card_link',
          line_items: [{ ticket_type_id: 7, quantity: 1 }],
        },
      }),
    )

    let resolveRecover
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office/recover')) {
        return new Promise(resolve => { resolveRecover = resolve })
      }
      if (url.endsWith('/box_office_card_sales')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office_card_sales/915')) {
        return Promise.resolve({
          data: {
            id: 915,
            reference: 'HP-CARD-915',
            status: 'waiting',
            payment_method: 'door_card_link',
            total_cents: 1850,
            checkout_url: 'https://checkout.stripe.com/c/pay/cs_test_915',
            pending: true,
          },
        })
      }
      return Promise.resolve({ data: { ...baseEvent, online_door_card_enabled: true } })
    })

    const user = userEvent.setup()
    mountBoxOffice()

    await user.click(await screen.findByRole('button', { name: 'Check server status' }))
    resolveRecover({
      data: {
        found: true,
        state: 'pending_payment',
        order_id: 915,
        status: 'pending',
        payment_method: 'door_card_link',
        card_sale_accessible: true,
        receipt: null,
      },
    })

    // Original online card sale workflow resumes and preserves the saved key with online_order_id
    expect(await screen.findByText(/HP-CARD-915/i)).toBeInTheDocument()
    const saved = JSON.parse(window.sessionStorage.getItem('hafapass:pending-box-office:v2:local-preview:default:37'))
    expect(saved).toMatchObject({ key: saleKey, online_order_id: 915 })
  })

  it('blocks retry while checking a saved sale and keeps the key when it is still in progress', async () => {
    const oldKey = 'box-office-stale-key-111111'
    window.sessionStorage.setItem(
      'hafapass:pending-box-office:v2:local-preview:default:37',
      JSON.stringify({
        key: oldKey,
        total_cents: 1700,
        payload: {
          payment_method: 'door_cash',
          line_items: [{ ticket_type_id: 7, quantity: 1 }],
        },
      }),
    )

    let resolveRecover
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office/recover')) {
        return new Promise(resolve => { resolveRecover = resolve })
      }
      return Promise.resolve({ data: baseEvent })
    })
    apiClient.post.mockResolvedValueOnce({
      data: {
        id: 801,
        reference: 'HP-RETRY-801',
        status: 'completed',
        total_cents: 1700,
        receipt: {
          id: 801,
          reference: 'HP-RETRY-801',
          status: 'completed',
          total_cents: 1700,
          sales_location: 'Door',
          seller_name: 'Ana Cruz',
          admitted: true,
          admitted_count: 1,
          event_title: 'Copa de Marianas 2027',
          email_available: true,
          admissions: [],
        },
      },
    })

    const user = userEvent.setup()
    mountBoxOffice()

    await user.click(await screen.findByRole('button', { name: 'Check server status' }))
    const retry = screen.getByRole('button', { name: /Retry saved sale/i })
    expect(retry).toBeDisabled()
    await user.click(retry)
    expect(apiClient.post).not.toHaveBeenCalled()

    await act(async () => resolveRecover({ data: { state: 'outcome_unknown', reason: 'in_progress' } }))
    expect(await screen.findByText(/This sale is still in progress/i)).toBeInTheDocument()
    expect(JSON.parse(window.sessionStorage.getItem('hafapass:pending-box-office:v2:local-preview:default:37')).key).toBe(oldKey)

    expect(retry).toBeEnabled()
    await user.click(retry)
    expect(await screen.findByText(/HP-RETRY-801/)).toBeInTheDocument()
  })

  it('shows closed admission window copy (not opens-at) after an event has ended', async () => {
    const endedWindowEvent = {
      ...baseEvent,
      box_office_admit_window: {
        opens_at: '2020-01-30T08:00:00+10:00',
        closes_at: '2020-01-30T18:00:00+10:00',
        open: false,
      },
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      return Promise.resolve({ data: endedWindowEvent })
    })

    mountBoxOffice()
    const toggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
    expect(toggle).not.toBeChecked()
    expect(toggle).toBeDisabled()
    expect(screen.getByText(/Off outside the door admission window/i)).toBeInTheDocument()
    expect(screen.queryByText(/Off until doors open/i)).not.toBeInTheDocument()
  })

  it('expands the drawer report, labels event timezone, and sends raw wall times without browser UTC conversion', async () => {
    const user = userEvent.setup()
    mountBoxOffice()

    const toggleBtn = await screen.findByRole('button', { name: 'Drawer report' })
    await user.click(toggleBtn)

    const section = screen.getByTestId('drawer-report-section')
    expect(await within(section).findByText('Ana Cruz')).toBeInTheDocument()
    expect(within(section).getByText('Ben Santos')).toBeInTheDocument()
    expect(within(section).getByText('Deal Depot')).toBeInTheDocument()
    expect(within(section).getByText('Door')).toBeInTheDocument()
    expect(within(section).getByTestId('drawer-shift-timezone-note')).toHaveTextContent('Pacific/Guam')

    const fromInput = within(section).getByLabelText(/Shift start \(Pacific\/Guam\)/i)
    const toInput = within(section).getByLabelText(/Shift end \(Pacific\/Guam\)/i)
    await user.type(fromInput, '2027-01-30T08:00')
    await user.type(toInput, '2027-01-30T12:00')
    await user.click(within(section).getByRole('button', { name: 'Apply shift filter' }))

    const reportCalls = apiClient.get.mock.calls.filter(([url]) => url.endsWith('/box_office/drawer_report'))
    const latestCall = reportCalls[reportCalls.length - 1]
    expect(latestCall[1].params).toEqual({ from: '2027-01-30T08:00', to: '2027-01-30T12:00' })
  })

  it('hides previous drawer totals and blocks CSV export when the selected shift fails to load', async () => {
    const getDefault = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url.endsWith('/box_office/drawer_report') && config?.params.from) {
        return Promise.reject(new Error('Shift lookup failed'))
      }
      return getDefault(url, config)
    })
    const user = userEvent.setup()
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: 'Drawer report' }))
    const section = within(screen.getByTestId('drawer-report-section'))
    expect(await section.findByText('Ana Cruz')).toBeInTheDocument()
    const download = section.getByRole('button', { name: 'Download CSV' })
    expect(download).toBeEnabled()

    await user.type(section.getByLabelText(/Shift start/i), '2027-01-30T08:00')
    await user.click(section.getByRole('button', { name: 'Apply shift filter' }))
    expect(await section.findByRole('alert')).toHaveTextContent('Could not load drawer report.')
    expect(section.queryByText('Ana Cruz')).not.toBeInTheDocument()
    expect(download).toBeDisabled()
    await user.click(download)
    expect(apiClient.get.mock.calls.some(([url]) => url.endsWith('/drawer_report_export'))).toBe(false)
  })

  it('manages box office sales locations and admits_at_door flags in SalesLocationsSettings', async () => {
    const onChange = vi.fn()
    const user = userEvent.setup()
    render(<SalesLocationsSettings locations={[{ name: 'Door', admits_at_door: true }]} onChange={onChange} />)

    await user.type(screen.getByPlaceholderText('e.g., Deal Depot'), 'Deal Depot')
    await user.click(screen.getByRole('button', { name: 'Add location' }))
    expect(onChange).toHaveBeenCalledWith([
      { name: 'Door', admits_at_door: true },
      { name: 'Deal Depot', admits_at_door: false },
    ])

    await user.click(screen.getByRole('checkbox', { name: 'Door admits at door' }))
    expect(onChange).toHaveBeenLastCalledWith([{ name: 'Door', admits_at_door: false }])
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

  it('retains a saved Stripe sale key on non-terminal 422 retry errors and clears only on explicit terminal_state', async () => {
    const saleKey = 'box-office-stripe-loc-edit-123456'
    const storageKey = 'hafapass:pending-box-office:v2:local-preview:default:37'
    window.sessionStorage.setItem(
      storageKey,
      JSON.stringify({
        key: saleKey,
        total_cents: 1700,
        online_quote: { total: 1850, fee: 150 },
        payload: {
          payment_method: 'door_card_link',
          sales_location: 'Removed Location',
          line_items: [{ ticket_type_id: 7, quantity: 1 }],
        },
      }),
    )

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office_card_sales')) return Promise.resolve({ data: { orders: [] } })
      return Promise.resolve({ data: { ...baseEvent, online_door_card_enabled: true } })
    })

    // Non-terminal 422 (no terminal_state) MUST keep the saved key
    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 422,
        data: { error: 'Unknown sales location for this event.', reconciliation_required: false },
      },
    })

    const user = userEvent.setup()
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/i }))
    expect(await screen.findByText(/Unknown sales location/i)).toBeInTheDocument()
    expect(screen.getByText(/A saved sale needs confirmation/i)).toBeInTheDocument()
    expect(window.sessionStorage.getItem(storageKey)).toContain(saleKey)

    // Explicit terminal_state: 'failed' clears the saved key
    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 409,
        data: { error: 'This checkout was rejected; review the details and start again', reconciliation_required: false, terminal_state: 'failed' },
      },
    })
    await user.click(screen.getByRole('button', { name: /Retry saved sale/i }))
    expect(await screen.findByText(/This checkout was rejected/i)).toBeInTheDocument()
    expect(window.sessionStorage.getItem(storageKey)).toBeNull()
  })

  it('retains a saved Clover sale key if a 2xx retry response is not terminal-completed and guides staff without card access on outcome_unknown', async () => {
    const saleKey = 'box-office-clover-unfulfilled-123456'
    const storageKey = 'hafapass:pending-box-office:v2:local-preview:default:37'
    window.sessionStorage.setItem(
      storageKey,
      JSON.stringify({
        key: saleKey,
        total_cents: 1700,
        payload: {
          payment_method: 'door_card',
          line_items: [{ ticket_type_id: 7, quantity: 1 }],
        },
      }),
    )

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: true } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: true } })
      if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
      if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
      if (url.endsWith('/box_office/recover')) {
        return Promise.resolve({
          data: {
            found: true,
            state: 'outcome_unknown',
            order_id: 950,
            status: 'expired',
            payment_method: 'door_card_link',
            card_sale_accessible: false,
            receipt: null,
          },
        })
      }
      return Promise.resolve({ data: baseEvent })
    })

    // Even if a buggy/legacy 200 OK came back with a non-completed order status, UI MUST NOT clear the key
    apiClient.post.mockResolvedValueOnce({
      data: {
        id: 951,
        status: 'expired',
        total_cents: 1700,
        card_present_payment: { status: 'succeeded', provider: 'boh_clover', reconciliation_required: false },
      },
    })

    const user = userEvent.setup()
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/i }))
    expect(await screen.findByText(/Check payment status — don't charge again/i)).toBeInTheDocument()
    expect(screen.getByText(/A saved sale needs confirmation/i)).toBeInTheDocument()
    expect(window.sessionStorage.getItem(storageKey)).toContain(saleKey)

    // Manual recovery by a second seller without card access shows Check payment status + ask a manager
    await user.type(screen.getByPlaceholderText('box-office-…'), 'box-office-stripe-unclosed-123456')
    await user.click(screen.getByRole('button', { name: 'Check sale' }))
    expect(await screen.findByText(/Only the original seller or a manager can open this Stripe checkout/i)).toBeInTheDocument()
    expect(screen.queryByText(/This sale did not complete/i)).not.toBeInTheDocument()
  })

  it('keeps the Stripe sale key and disables Next sale until Stripe confirms closure', async () => {
    const storageKey = 'hafapass:pending-box-office:v2:local-preview:default:37'
    const saleKey = 'box-office-expired-unknown-37'
    const salePath = '/organizer/events/37/box_office_card_sales/950'
    const expired = { id: 950, status: 'expired', pending: false, payment_checked: false, payment_method: 'door_card_link' }
    window.sessionStorage.setItem(storageKey, JSON.stringify({
      key: saleKey, online_order_id: 950, total_cents: 1700, payload: { payment_method: 'door_card_link', line_items: [{ ticket_type_id: 7, quantity: 1 }] },
    }))
    const get = apiClient.get.getMockImplementation()
    let closed = false
    apiClient.get.mockImplementation((url, options) => {
      if (url === '/organizer/events/37') return Promise.resolve({ data: { ...baseEvent, online_door_card_enabled: true } })
      if (url !== salePath) return get(url, options)
      if (options?.params?.check_provider !== '1') return Promise.resolve({ data: expired })
      return Promise.resolve({ data: { ...expired, payment_checked: true, terminal_state: closed ? 'failed' : null } })
    })

    const user = userEvent.setup()
    mountBoxOffice()
    const check = await screen.findByRole('button', { name: 'Check payment status' })
    const next = screen.getByRole('button', { name: 'Start next sale' })
    await user.click(check)
    expect(await screen.findByText(/Payment status unknown/)).toBeInTheDocument()
    expect(next).toBeDisabled()
    expect(window.sessionStorage.getItem(storageKey)).toContain(saleKey)
    expect(apiClient.post).not.toHaveBeenCalled()

    closed = true
    await user.click(check)
    expect(await screen.findByText(/ended without payment/)).toBeInTheDocument()
    expect(next).toBeEnabled()
    await user.click(next)
    expect(window.sessionStorage.getItem(storageKey)).toBeNull()
  })

  it('uses server time at both admission boundaries when the device clock is wrong', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    try {
      const startMs = Date.parse('2026-12-02T11:59:30+10:00')
      vi.setSystemTime(startMs)
      const boundaryEvent = {
        ...baseEvent,
        box_office_admit_window: {
          server_now: '2026-12-02T07:59:30+10:00',
          opens_at: '2026-12-02T08:00:00+10:00',
          closes_at: '2026-12-02T08:02:00+10:00',
          open: false,
        },
      }
      apiClient.get.mockImplementation(url => {
        if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: false } } })
        if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: false } })
        if (url.endsWith('/box_office/summary')) return Promise.resolve({ data: { total_orders: 0, total_tickets: 0, total_revenue_cents: 0, by_payment_method: {} } })
        if (url.endsWith('/box_office/orders')) return Promise.resolve({ data: { orders: [] } })
        return Promise.resolve({ data: boundaryEvent })
      })

      mountBoxOffice()
      const toggle = await screen.findByRole('checkbox', { name: /Sell and admit now/i })
      expect(toggle).toBeDisabled()
      expect(screen.getByText(/Off until doors open/i)).toBeInTheDocument()

      // Advance 60 seconds across opens_at (08:00:30) -> window opens automatically
      await vi.advanceTimersByTimeAsync(60_000)
      expect(toggle).toBeEnabled()
      expect(toggle).toBeChecked()

      // Advance 2 more minutes across closes_at (08:02:30) -> window closes automatically
      await vi.advanceTimersByTimeAsync(120_000)
      expect(toggle).toBeDisabled()
      expect(screen.getByText(/Off outside the door admission window/i)).toBeInTheDocument()
    } finally {
      vi.useRealTimers()
    }
  })
})
