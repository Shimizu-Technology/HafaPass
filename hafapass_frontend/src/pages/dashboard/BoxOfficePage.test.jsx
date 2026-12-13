import { beforeEach, describe, expect, it, vi } from 'vitest'
import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../../api/client'
import BoxOfficePage from './BoxOfficePage'

vi.mock('../../api/client', async importOriginal => ({ ...(await importOriginal()), default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('../../components/SeatSelector', () => ({ default: () => null }))
vi.mock('../../components/QRCode', () => ({ default: () => null }))

function mountBoxOffice() { return render(<MemoryRouter initialEntries={['/dashboard/events/37/box-office']}><Routes><Route path="/dashboard/events/:id/box-office" element={<BoxOfficePage />} /></Routes></MemoryRouter>) }

// A retry keeps the operation fixed but receives its own cancellable transport.
const receipt = {
  id: 922, reference: 'DEMO-DOOR-1', status: 'completed', total_cents: 500,
  event_title: 'Demo Door Event', admissions: [], email_available: true,
}

const operation = ([url, payload, { signal: _signal, ...config }]) => [url, payload, config]

describe('uncertain box office sale', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: { door_card: true } } : url === '/organizer/card_present_account' ? { payment_ready: true } : url.endsWith('/summary') ? {} : url.endsWith('/orders/922') ? receipt : { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event', ticket_types: [{ id: 7, name: 'Admission', price_cents: 500, quantity_available: 10, quantity_sold: 0 }] } }))
  })

  it('retries the original operation and immutable payload after losing a response and reloading', async () => {
    apiClient.post.mockRejectedValueOnce(new Error('response lost'))
    const first = mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: 'Card at Door' }))
    await user.click(screen.getByRole('button', { name: 'Add buyer info' }))
    await user.type(screen.getByLabelText('Buyer name'), 'Door Buyer')
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    await screen.findByText('Do not charge the card again')
    const [url, payload, options] = apiClient.post.mock.calls[0]
    expect(options.headers['Idempotency-Key']).toBeTruthy()
    expect(payload.expected_total_cents).toBe(500)
    expect(screen.getByLabelText('Buyer name')).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Cash' })).toBeDisabled()
    first.unmount()
    apiClient.post.mockResolvedValueOnce({ data: { id: 922, status: 'completed', buyer_name: 'Door Buyer', total_cents: 500, tickets: [] } })
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(2))
    expect(operation(apiClient.post.mock.calls[1])).toEqual(operation([url, payload, options]))
    expect(await screen.findByText('Sale complete!')).toBeInTheDocument()
    expect(window.sessionStorage.getItem('hafapass:pending-box-office:v2:local-preview:default:37')).toBeNull()
  })

  it('shows the active tier and sends its $30 quote instead of the $25 base price', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: { door_card: true } } : url === '/organizer/card_present_account' ? { payment_ready: true } : url.endsWith('/summary') ? {} : { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Tiered Door Event', ticket_types: [{ id: 7, name: 'Admission', price_cents: 2500, current_price_cents: 3000, quantity_available: 10, quantity_sold: 0 }] } }))
    apiClient.post.mockResolvedValue({ data: { id: 1, total_cents: 3000, tickets: [] } })
    mountBoxOffice()
    const user = userEvent.setup()
    expect(await screen.findByText(/\$30\.00 · 10 at door/)).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(apiClient.post.mock.calls[0][1].expected_total_cents).toBe(3000)
  })

  it('releases a saved sale after a confirmed price conflict so staff can review the new quote', async () => {
    apiClient.post.mockRejectedValue({ response: { status: 409, data: { code: 'price_changed', terminal_state: 'failed', error: 'Ticket price changed. Review the updated total before paying.' } } })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(await screen.findByText('Ticket price changed. Review the updated total before paying.')).toBeInTheDocument()
    expect(screen.queryByText('A saved sale needs confirmation')).not.toBeInTheDocument()
  })

  it('refreshes stock after a confirmed sold-out race and preserves the cart and buyer draft', async () => {
    const originalGet = apiClient.get.getMockImplementation()
    let sold = 0
    apiClient.get.mockImplementation(async (...args) => {
      const response = await originalGet(...args)
      if (args[0] !== '/organizer/events/37') return response
      const [ticket] = response.data.ticket_types
      return { data: { ...response.data, ticket_types: [{ ...ticket, quantity_available: 1, quantity_sold: sold }] } }
    })
    apiClient.post.mockImplementationOnce(() => {
      sold = 1
      return Promise.reject({ response: { status: 422, data: {
        code: 'stock_unavailable', terminal_state: 'failed', error: 'Only 0 tickets available for Admission',
      } } })
    })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    const buyerToggle = screen.getByRole('button', { name: 'Add buyer info' })
    expect(buyerToggle).toHaveAttribute('aria-expanded', 'false')
    expect(screen.queryByRole('textbox', { name: 'Buyer name' })).not.toBeInTheDocument()
    await user.click(buyerToggle)
    await user.type(screen.getByRole('textbox', { name: 'Buyer name' }), 'Door draft')
    await user.click(screen.getByRole('button', { name: /Process sale/ }))

    expect(await screen.findByText(/0 at door/)).toBeVisible()
    expect(screen.getByRole('button', { name: 'Add Admission' })).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Remove Admission' })).toBeEnabled()
    expect(screen.getByRole('button', { name: /Process sale/ })).toBeDisabled()
    expect(screen.getByRole('textbox', { name: 'Buyer name' })).toHaveValue('Door draft')
    expect(screen.getByText('Only 0 tickets available for Admission')).toBeVisible()
  })

  it('wraps sibling long ticket names up to 2 lines instead of single-line truncation', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/config' ? { launch_capabilities: { door_card: true } }
        : url === '/organizer/card_present_account' ? { payment_ready: true }
          : url.endsWith('/summary') ? {}
            : {
                id: 37,
                organization_id: 1,
                permissions: { box_office: true },
                title: 'FD Alumni Night',
                ticket_types: [
                  { id: 11, name: 'Free Alumni (ID check)', price_cents: 0, quantity_available: 50, quantity_sold: 0 },
                  { id: 12, name: 'Free Alumni Senior', price_cents: 0, quantity_available: 50, quantity_sold: 0 },
                ],
              },
    }))
    mountBoxOffice()
    const idCheck = await screen.findByText('Free Alumni (ID check)')
    const senior = screen.getByText('Free Alumni Senior')
    for (const label of [idCheck, senior]) {
      expect(label).toHaveClass('line-clamp-2', 'break-words')
      expect(label).not.toHaveClass('truncate')
      expect(label).toHaveAttribute('title', label.textContent)
    }
    expect(screen.getByRole('button', { name: 'Add Free Alumni (ID check)' })).toBeEnabled()
    expect(screen.getByRole('button', { name: 'Add Free Alumni Senior' })).toBeEnabled()
  })

  it('drops deleted and newly hidden choices from a refreshed cart while keeping door-only choices', async () => {
    const originalGet = apiClient.get.getMockImplementation()
    let refreshed = false
    apiClient.get.mockImplementation(async (...args) => {
      const response = await originalGet(...args)
      if (args[0] !== '/organizer/events/37') return response
      const [base] = response.data.ticket_types
      const types = [
        { ...base, id: 8, name: 'Deleted admission' },
        { ...base, id: 9, name: 'Newly hidden admission', visibility: refreshed ? 'hidden' : 'public' },
        { ...base, id: 10, name: 'Door-only admission', visibility: 'hidden' },
      ]
      return { data: { ...response.data, ticket_types: refreshed ? types.slice(1) : types } }
    })
    apiClient.post.mockImplementationOnce(() => {
      refreshed = true
      return Promise.reject({ response: { status: 422, data: {
        code: 'stock_unavailable', terminal_state: 'failed', error: 'Stock changed',
      } } })
    })
    apiClient.post.mockResolvedValueOnce({ data: { id: 922, status: 'completed' } })
    mountBoxOffice()
    const user = userEvent.setup()
    for (const name of ['Deleted admission', 'Newly hidden admission', 'Door-only admission']) {
      await user.click(await screen.findByRole('button', { name: `Add ${name}` }))
    }
    const sale = screen.getByRole('button', { name: /Process sale/ })
    await user.click(sale)
    await waitFor(() => expect(sale).toBeEnabled())
    expect(screen.queryByRole('button', { name: 'Remove Deleted admission' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Remove Newly hidden admission' })).toBeDisabled()
    await user.click(sale)
    expect(apiClient.post.mock.calls[1][1].line_items).toEqual([{ ticket_type_id: 10, quantity: 1 }])
  })

  it('uses combined admissions across pass types after a shared-night stock race', async () => {
    const originalGet = apiClient.get.getMockImplementation()
    let remaining = 3
    apiClient.get.mockImplementation(async (...args) => {
      const response = await originalGet(...args)
      if (args[0] !== '/organizer/events/37') return response
      const [base] = response.data.ticket_types
      return { data: { ...response.data,
        box_office_pass_capacity_groups: [{ ticket_type_ids: [7, 8], remaining }],
        ticket_types: [
          { ...base, name: 'Family pass', is_pass: true, admissions_per_night: 2, box_office_pass_capacity_remaining: Math.floor(remaining / 2) },
          { ...base, id: 8, name: 'Single pass', is_pass: true, admissions_per_night: 1, box_office_pass_capacity_remaining: remaining },
        ],
      } }
    })
    apiClient.post.mockImplementationOnce(() => {
      remaining = 2
      return Promise.reject({ response: { status: 422, data: {
        code: 'stock_unavailable', terminal_state: 'failed', error: 'Only 2 spots remain',
      } } })
    })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Family pass' }))
    await user.click(screen.getByRole('button', { name: 'Add Single pass' }))
    const sale = screen.getByRole('button', { name: /Process sale/ })
    expect(sale).toBeEnabled()
    await user.click(sale)
    await screen.findByText('Only 2 spots remain')
    const remove = screen.getByRole('button', { name: 'Remove Single pass' })
    await waitFor(() => expect(remove).toBeEnabled())
    expect(sale).toBeDisabled()
    await user.click(remove)
    expect(sale).toBeEnabled()
  })

  it('retains the same key after an unfenced price conflict', async () => {
    const failure = { response: { status: 409, data: { code: 'price_changed', error: 'Ticket price changed.' } } }
    apiClient.post.mockRejectedValueOnce(failure).mockRejectedValueOnce(failure)
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    const retry = await screen.findByRole('button', { name: /Retry saved sale/i })
    const key = apiClient.post.mock.calls[0][2].headers['Idempotency-Key']
    expect(Object.values(window.sessionStorage).some(value => value.includes(key))).toBe(true)

    await user.click(retry)
    expect(apiClient.post.mock.calls[1][2].headers['Idempotency-Key']).toBe(key)
    expect(Object.values(window.sessionStorage).some(value => value.includes(key))).toBe(true)
  })

  it('preserves a cash sale identity across a lost response and reload', async () => {
    apiClient.post.mockRejectedValueOnce(new Error('cash response lost'))
    const first = mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    await screen.findByText('A saved sale needs confirmation')
    expect(screen.getByText('Do not record another cash sale')).toBeInTheDocument()
    const original = apiClient.post.mock.calls[0]
    expect(original[1].payment_method).toBe('door_cash')
    first.unmount()
    apiClient.post.mockResolvedValueOnce({ data: { id: 922, status: 'completed', buyer_name: 'Walk-in', total_cents: 500, tickets: [] } })
    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/ }))
    await screen.findByText('Sale complete!')
    expect(operation(apiClient.post.mock.calls[1])).toEqual(operation(original))
    expect(window.sessionStorage.getItem('hafapass:pending-box-office:v2:local-preview:default:37')).toBeNull()
  })

  it('reloads the confirmed order and adds a missing email through fulfillment', async () => {
    apiClient.post.mockResolvedValueOnce({ data: { id: 922, status: 'completed' } })
    const user = userEvent.setup()
    const first = mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    await screen.findByRole('button', { name: 'Email tickets' })
    first.unmount()
    mountBoxOffice()

    await user.click(await screen.findByRole('button', { name: 'Email tickets' }))
    await user.type(screen.getByLabelText('Confirm buyer email'), 'buyer@example.test')
    apiClient.post.mockResolvedValueOnce({ data: { email: 'buyer@example.test', email_status: 'queued' } })
    await user.click(screen.getByRole('button', { name: 'Send tickets' }))
    expect(await screen.findByText('Ticket email queued for buyer@example.test.')).toBeInTheDocument()
    expect(apiClient.post.mock.lastCall.slice(0, 2)).toEqual([
      '/organizer/events/37/box_office/orders/922/email', { email: 'buyer@example.test' },
    ])
  })

  it('retains the original card key and locks new sales when an initiated replay requires reconciliation', async () => {
    apiClient.post.mockRejectedValueOnce(new Error('original response interrupted'))
    const first = mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: 'Card at Door' }))
    await user.click(screen.getByRole('button', { name: 'Add buyer info' }))
    await user.type(screen.getByLabelText('Buyer name'), 'Interrupted Buyer')
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    await screen.findByText('Do not charge the card again')
    const original = apiClient.post.mock.calls[0]
    const storageKey = 'hafapass:pending-box-office:v2:local-preview:default:37'
    const saved = window.sessionStorage.getItem(storageKey)
    first.unmount()

    // Exact backend contract for a persisted initiated attempt's replay.
    apiClient.post.mockRejectedValue({ response: { status: 502, data: {
      error: 'Card payment requires reconciliation before another submission',
      payment_status: 'result_unknown', reconciliation_required: true, order_id: 922,
    } } })
    const second = mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/ }))
    await screen.findByText('Card payment requires reconciliation before another submission')
    expect(window.sessionStorage.getItem(storageKey)).toBe(saved)
    expect(screen.getByLabelText('Buyer name')).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Cash' })).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Add Admission' })).toBeDisabled()
    expect(screen.queryByRole('button', { name: /Process sale/ })).not.toBeInTheDocument()
    second.unmount()

    mountBoxOffice()
    await user.click(await screen.findByRole('button', { name: /Retry saved sale/ }))
    await screen.findByText('Card payment requires reconciliation before another submission')
    expect(apiClient.post).toHaveBeenCalledTimes(3)
    for (const call of apiClient.post.mock.calls) expect(operation(call)).toEqual(operation(original))
    expect(window.sessionStorage.getItem(storageKey)).toBe(saved)
    expect(screen.queryByText('Sale complete!')).not.toBeInTheDocument()
  })
})

describe('admission context and age alerts', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
  })

  const baseEvent = (overrides = {}) => ({
    id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event',
    starts_at: new Date(Date.now() - 3600000).toISOString(),
    ends_at: new Date(Date.now() + 18000000).toISOString(),
    box_office_admit_window: {
      opens_at: new Date(Date.now() - 3600000).toISOString(),
      closes_at: new Date(Date.now() + 18000000).toISOString(),
      server_now: new Date().toISOString(),
      open: true,
    },
    ...overrides,
  })

  it('shows age alert for restricted types from admission context', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data:
      url === '/config' ? { launch_capabilities: { door_card: true } }
      : url === '/organizer/card_present_account' ? { payment_ready: true }
      : url.endsWith('/summary') ? {}
      : url.endsWith('/admission_context') ? { rows: [
        { ticket_type_id: 7, ticket_type_name: 'VIP', admission_event_id: 37, restricted: true,
          door_check_mode: 'verify', door_alert_label: 'CHECK ID · 18+ · VIP only', min_age: 18,
          stored_door_check_mode: 'instant', stored_door_alert_label: 'VIP only', admissions_per_night: 1,
          rule_version: 1, service_day: new Date().toISOString().slice(0, 10) }
      ] }
      : baseEvent({
          ticket_types: [{ id: 7, name: 'VIP', price_cents: 2000, current_price_cents: 2000,
            door_check_mode: 'instant', quantity_available: 10, quantity_sold: 0 }]
        })
    }))
    mountBoxOffice()
    expect(await screen.findByText('CHECK ID · 18+ · VIP only')).toBeInTheDocument()
  })

  it('hard-blocks admit-now for stored verify type even when admission context loaded', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data:
      url === '/config' ? { launch_capabilities: { door_card: true } }
      : url === '/organizer/card_present_account' ? { payment_ready: true }
      : url.endsWith('/summary') ? {}
      : url.endsWith('/admission_context') ? { rows: [
        { ticket_type_id: 7, ticket_type_name: 'GA', admission_event_id: 37, restricted: false,
          door_check_mode: 'verify', door_alert_label: null, min_age: null,
          stored_door_check_mode: 'verify', stored_door_alert_label: null, admissions_per_night: 1,
          rule_version: 1, service_day: new Date().toISOString().slice(0, 10) }
      ] }
      : baseEvent({
          ticket_types: [{ id: 7, name: 'GA', price_cents: 1000, current_price_cents: 1000,
            door_check_mode: 'verify', quantity_available: 10, quantity_sold: 0 }]
        })
    }))
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add GA' }))
    const checkbox = screen.getByLabelText(/Sell and admit now/)
    expect(checkbox).toBeDisabled()
    expect(screen.queryByText(/ID checked for all/)).not.toBeInTheDocument()
  })

  it('shows "ID checked for all N" for age-restricted types stored as instant', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data:
      url === '/config' ? { launch_capabilities: { door_card: true } }
      : url === '/organizer/card_present_account' ? { payment_ready: true }
      : url.endsWith('/summary') ? {}
      : url.endsWith('/admission_context') ? { rows: [
        { ticket_type_id: 7, ticket_type_name: 'GA', admission_event_id: 37, restricted: true,
          door_check_mode: 'verify', door_alert_label: 'CHECK ID · 21+', min_age: 21,
          stored_door_check_mode: 'instant', stored_door_alert_label: null, admissions_per_night: 1,
          rule_version: 1, service_day: new Date().toISOString().slice(0, 10) }
      ] }
      : baseEvent({
          ticket_types: [{ id: 7, name: 'GA', price_cents: 1000, current_price_cents: 1000,
            door_check_mode: 'instant', quantity_available: 10, quantity_sold: 0 }]
        })
    }))
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add GA' }))
    const admitCheckbox = screen.getByLabelText(/Sell and admit now/)
    expect(admitCheckbox).toBeEnabled()
    expect(await screen.findByText('ID checked for all 1')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Process sale/ })).toBeDisabled()
    await user.click(screen.getByLabelText(/ID checked for all 1/))
    expect(screen.getByRole('button', { name: /Process sale/ })).toBeEnabled()
  })

  it('displays scan_now directive after a restricted cash sale completes unadmitted', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data:
      url === '/config' ? { launch_capabilities: { door_card: true } }
      : url === '/organizer/card_present_account' ? { payment_ready: true }
      : url.endsWith('/summary') ? {}
      : url.endsWith('/admission_context') ? { rows: [] }
      : baseEvent({
          ticket_types: [{ id: 7, name: 'VIP', price_cents: 2000, current_price_cents: 2000,
            door_check_mode: 'instant', quantity_available: 10, quantity_sold: 0 }]
        })
    }))
    apiClient.post.mockResolvedValueOnce({ data: {
      id: 922, status: 'completed', total_cents: 2000, admitted_count: 0,
      receipt: { id: 922, reference: 'HP-922', status: 'completed', total_cents: 2000,
        event_title: 'Door Event', admissions: [], email_available: true },
      scan_now: { message: 'Scan now · check ID',
        restricted_types: [{ ticket_type_id: 7, name: 'VIP', min_age: 18 }],
        admission_event_id: 37 }
    } })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add VIP' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(await screen.findByText('Scan now · check ID')).toBeInTheDocument()
    expect(screen.getByText(/VIP — CHECK ID · 18\+/)).toBeInTheDocument()
  })

  it('renders server refusal when admission_context is unavailable and admit_now submitted', async () => {
    apiClient.get.mockImplementation(url => {
      if (url.endsWith('/admission_context')) return Promise.reject({ response: { status: 404 } })
      return Promise.resolve({ data:
        url === '/config' ? { launch_capabilities: { door_card: true } }
        : url === '/organizer/card_present_account' ? { payment_ready: true }
        : url.endsWith('/summary') ? {}
        : baseEvent({
            ticket_types: [{ id: 7, name: 'GA', price_cents: 1000, current_price_cents: 1000,
              door_check_mode: 'instant', quantity_available: 10, quantity_sold: 0 }]
          })
      })
    })
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: {
      error: "Tickets requiring door verification cannot be admitted at the time of sale. Turn off 'Sell and admit now' so the scanner verifies them at entry.",
      terminal_state: 'failed'
    } } })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add GA' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
    expect(await screen.findByText(/door verification/)).toBeInTheDocument()
  })

  it('strips admit_now from card sale payloads', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data:
      url === '/config' ? { launch_capabilities: { door_card: true } }
      : url === '/organizer/card_present_account' ? { payment_ready: true }
      : url.endsWith('/summary') ? {}
      : url.endsWith('/admission_context') ? { rows: [] }
      : { ...baseEvent(), online_door_card_enabled: true, buyer_fee_percent: 0,
          ticket_types: [{ id: 7, name: 'GA', price_cents: 1000, current_price_cents: 1000,
            door_check_mode: 'instant', quantity_available: 10, quantity_sold: 0 }] }
    }))
    apiClient.post.mockResolvedValueOnce({ data: { id: 1, reference: 'R-1', status: 'waiting', payment_method: 'door_card_keyed', total_cents: 1000, pending: true, expires_at: new Date(Date.now() + 600000).toISOString(), tickets: [] } })
    mountBoxOffice()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Add GA' }))
    await user.click(screen.getByRole('button', { name: /Enter card on this device/ }))
    // Online card methods auto-open buyer info
    await user.type(screen.getByLabelText('Buyer name'), 'Card Buyer')
    await user.click(screen.getByRole('button', { name: /Prepare Stripe checkout/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(1))
    const payload = apiClient.post.mock.calls[0][1]
    expect(payload).not.toHaveProperty('admit_now')
    expect(payload).not.toHaveProperty('id_check_capable')
  })
})

it.each([
  [false, true, "Clover reader payments are unavailable. Use cash. Never record a card payment manually."],
  [false, false, "Clover reader payments are unavailable. Use cash. Never record a card payment manually."],
  [true, false, 'Card sales stay disabled until a Bank of Hawaii Clover merchant and terminal are verified by HåfaPass. Never record a card sale manually.'],
])('explains disabled card sales for capability %s and merchant %s', async (enabled, ready, message) => {
  window.sessionStorage.clear()
  apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: { door_card: enabled } } : url === '/organizer/card_present_account' ? { payment_ready: ready } : url.endsWith('/summary') ? {} : { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event', ticket_types: [] } }))
  mountBoxOffice()
  expect(await screen.findByText(message)).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Card at Door' })).toBeDisabled()
  expect(screen.getByRole('button', { name: 'Cash' })).toBeEnabled()
})

it.each(['door_cash', 'door_card'])('does not suggest cash while a saved %s sale is unresolved, including after reload', async paymentMethod => {
  window.sessionStorage.clear()
  apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: { door_card: false } } : url === '/organizer/card_present_account' ? { payment_ready: false } : url.endsWith('/summary') ? {} : { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event', ticket_types: [] } }))
  window.sessionStorage.setItem('hafapass:pending-box-office:v2:local-preview:default:37', JSON.stringify({
    key: 'saved-operation', total_cents: 500,
    payload: { payment_method: paymentMethod, line_items: [{ ticket_type_id: 7, quantity: 1 }] },
  }))
  const first = mountBoxOffice()
  const unavailable = await screen.findByText(/Clover reader payments are unavailable/)
  expect(unavailable).not.toHaveTextContent('Use cash')
  expect(screen.getByRole('button', { name: 'Cash' })).toBeDisabled()
  expect(screen.getByRole('button', { name: /Retry saved sale/ })).toBeInTheDocument()
  first.unmount()
  mountBoxOffice()
  expect(await screen.findByText(/Clover reader payments are unavailable/)).not.toHaveTextContent('Use cash')
  expect(screen.getByRole('button', { name: 'Cash' })).toBeDisabled()
})

describe('receipt stays dependable on bad signal', () => {
  const eventBody = { id: 37, organization_id: 1, permissions: { box_office: true }, title: 'Door Event', ticket_types: [{ id: 7, name: 'Admission', price_cents: 500, quantity_available: 10, quantity_sold: 0 }] }
  const sale = (id, reference) => ({ data: { id, status: 'completed', total_cents: 500, receipt: { ...receipt, id, reference } } })
  const receiptKey = 'hafapass:box-office-receipt:local-preview:default:37'

  // `eventReply` decides how each event request after the first one answers.
  const serve = eventReply => {
    let eventCalls = 0
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: { launch_capabilities: { door_card: true } } })
      if (url === '/organizer/card_present_account') return Promise.resolve({ data: { payment_ready: true } })
      if (url.endsWith('/summary')) return Promise.resolve({ data: {} })
      if (url.endsWith('/admission_context')) return Promise.resolve({ data: { rows: [] } })
      eventCalls += 1
      return eventCalls === 1 ? Promise.resolve({ data: eventBody }) : eventReply()
    })
  }
  const sell = async user => {
    await user.click(await screen.findByRole('button', { name: 'Add Admission' }))
    await user.click(screen.getByRole('button', { name: /Process sale/ }))
  }

  beforeEach(() => { vi.clearAllMocks(); window.sessionStorage.clear() })

  it.each([
    ['a lost connection', () => Promise.reject(new Error('Network Error'))],
    ['a server error', () => Promise.reject({ response: { status: 503 } })],
  ])('keeps the receipt when the count refresh after a sale fails with %s', async (_label, eventReply) => {
    serve(eventReply)
    apiClient.post.mockResolvedValueOnce(sale(922, 'DEMO-A'))
    mountBoxOffice()
    const user = userEvent.setup()
    await sell(user)
    expect(await screen.findByText('Sale complete!')).toBeInTheDocument()
    expect(await screen.findByText('Ticket counts may be out of date.')).toBeInTheDocument()
    expect(screen.getByText(/DEMO-A/)).toBeInTheDocument()
    expect(screen.queryByText('Failed to load event.')).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Add Admission' })).toBeEnabled()

    apiClient.get.mockImplementation(url => Promise.resolve({ data: url.endsWith('/summary') ? {} : eventBody }))
    await user.click(screen.getByRole('button', { name: 'Retry' }))
    await waitFor(() => expect(screen.queryByText('Ticket counts may be out of date.')).not.toBeInTheDocument())
    expect(screen.getByText('Sale complete!')).toBeInTheDocument()
  })

  it.each([401, 404])('still fails closed when the refresh after a sale reports %s', async status => {
    serve(() => Promise.reject({ response: { status } }))
    apiClient.post.mockResolvedValueOnce(sale(922, 'DEMO-A'))
    mountBoxOffice()
    const user = userEvent.setup()
    await sell(user)
    expect(await screen.findByText('Failed to load event.')).toBeInTheDocument()
    expect(screen.queryByText('Sale complete!')).not.toBeInTheDocument()
  })

  it('shows the access notice for a direct box office request denied with 403', async () => {
    apiClient.get.mockRejectedValue({ response: { status: 403 } })
    mountBoxOffice()
    expect(await screen.findByText('Your role doesn’t include box office access for this event.')).toBeVisible()
    expect(screen.getByRole('link', { name: 'Back to dashboard' })).toHaveAttribute('href', '/dashboard')
    expect(screen.queryByRole('button', { name: 'Retry event' })).not.toBeInTheDocument()
  })

  it.each([922, 923])('dismisses the receipt only if the undone order (%s) matches it', async undoneId => {
    const now = Date.now()
    const originalSale = sale(922, 'HP-DEMO-922')
    originalSale.data.receipt.admitted = true
    originalSale.data.receipt.admissions = [{ id: 7, event: { starts_at: new Date(now).toISOString() } }]
    const offer = { order_id: undoneId, reference: 'HP-UNDO', can_undo: true, undo_until: new Date(now + 60_000).toISOString(), lines: [] }
    let undone = false
    apiClient.get.mockImplementation(async url => {
      if (url.endsWith('/box_office_undo')) return { data: { sale: undone ? null : offer, checked_at: new Date(now).toISOString() } }
      if (url.endsWith('/admission_context')) return { data: { rows: [] } }
      if (url === '/organizer/events/37') return { data: eventBody }
      return { data: {} }
    })
    apiClient.post.mockResolvedValueOnce(originalSale).mockImplementationOnce(async () => {
      undone = true
      return { data: { replayed: false, returned_cents: 500 } }
    })
    const user = userEvent.setup()
    const page = mountBoxOffice()
    await sell(user)
    expect(await screen.findByText('Sale complete!')).toBeVisible()
    expect(screen.getByTestId('receipt-admitted-badge')).toBeVisible()
    expect(window.sessionStorage.getItem(receiptKey)).toBe('922')

    await user.click(await screen.findByRole('button', { name: 'Undo last sale' }))
    await user.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    expect(await screen.findByText('Sale HP-UNDO undone. Hand back $5.00.')).toBeVisible()
    expect(apiClient.post.mock.lastCall[1]).toEqual({ order_id: undoneId })

    if (undoneId === 922) {
      expect(screen.queryByText('Sale complete!')).not.toBeInTheDocument()
      expect(screen.queryByTestId('receipt-admitted-badge')).not.toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /^(Show QR|Print tickets|Email tickets)$/ })).not.toBeInTheDocument()
      expect(window.sessionStorage.getItem(receiptKey)).toBeNull()
      page.unmount()
      mountBoxOffice()
      await screen.findByRole('button', { name: 'Add Admission' })
      expect(screen.queryByText('Sale complete!')).not.toBeInTheDocument()
    } else {
      expect(screen.getByText('Sale complete!')).toBeVisible()
      expect(window.sessionStorage.getItem(receiptKey)).toBe('922')
    }
  })

  it('fails closed when the refreshed event no longer grants box office access', async () => {
    serve(() => Promise.resolve({ data: { ...eventBody, permissions: { box_office: false } } }))
    apiClient.post.mockResolvedValueOnce(sale(922, 'DEMO-A'))
    mountBoxOffice()
    const user = userEvent.setup()
    await sell(user)
    expect(await screen.findByText('Your role doesn’t include box office access for this event.')).toBeInTheDocument()
  })

  it.each([
    ['sold out', { response: { status: 422, data: { error: 'Only 0 Admission left.' } } }, 'Only 0 Admission left.'],
    ['price changed', { response: { status: 409, data: { code: 'price_changed', error: 'Ticket price changed. Review the updated total before paying.' } } }, 'Ticket price changed. Review the updated total before paying.'],
  ])('dismisses the previous buyer\'s receipt and focuses the error when the next sale is %s', async (_label, failure, message) => {
    serve(() => Promise.resolve({ data: eventBody }))
    apiClient.post.mockResolvedValueOnce(sale(922, 'DEMO-A'))
    mountBoxOffice()
    const user = userEvent.setup()
    await sell(user)
    expect(await screen.findByText('Sale complete!')).toBeInTheDocument()
    expect(window.sessionStorage.getItem(receiptKey)).toBe('922')

    apiClient.post.mockRejectedValueOnce(failure)
    await sell(user)
    const alert = await screen.findByText(message)
    expect(screen.queryByText('Sale complete!')).not.toBeInTheDocument()
    expect(screen.queryByText(/DEMO-A/)).not.toBeInTheDocument()
    expect(window.sessionStorage.getItem(receiptKey)).toBeNull()
    expect(document.activeElement).toBe(alert.closest('[role="alert"]'))
  })

  it('shows only the newest buyer\'s receipt after two sales', async () => {
    serve(() => Promise.resolve({ data: eventBody }))
    apiClient.post.mockResolvedValueOnce(sale(922, 'DEMO-A')).mockResolvedValueOnce(sale(923, 'DEMO-B'))
    mountBoxOffice()
    const user = userEvent.setup()
    await sell(user)
    await screen.findByText(/DEMO-A/)
    await sell(user)
    expect(await screen.findByText(/DEMO-B/)).toBeInTheDocument()
    expect(screen.queryByText(/DEMO-A/)).not.toBeInTheDocument()
    expect(window.sessionStorage.getItem(receiptKey)).toBe('923')
  })
})
