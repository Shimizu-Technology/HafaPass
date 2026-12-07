import { act, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import { saveBlob } from '../../utils/download'
import { signUrl } from '../../utils/doorKitSign'
import UndoLastSale from '../../components/boxOffice/UndoLastSale'
import DoorKitPage from './DoorKitPage'
import NightSummaryPage from './NightSummaryPage'

vi.mock('../../api/client', async original => ({ ...(await original()), default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('../../utils/download', () => ({ saveBlob: vi.fn() }))

const event = {
  id: 12, organization_id: 1, title: 'Copa de Marianas', status: 'published', timezone: 'Pacific/Guam',
  starts_at: '2027-01-30T08:00:00+10:00',
  permissions: { view_events: true, manage_events: true, box_office: true, view_finance: true, view_attendees: true },
}

const doorKit = {
  event: { id: 12, title: 'Copa de Marianas', slug: 'copa', status: 'published', starts_at: '2027-01-30T08:00:00+10:00',
    timezone: 'Pacific/Guam', venue_name: 'UOG Calvo Fieldhouse' },
  public_url: 'https://hafapass.com/events/copa',
  ticket_types: [
    { id: 1, name: 'Adult', price_cents: 1000, all_in_price_cents: 1075, is_pass: false, sold_out: false },
    { id: 2, name: 'Under 5', price_cents: 0, all_in_price_cents: 0, is_pass: false, sold_out: false },
  ],
  access_codes: [{ code: 'DOOR', discounts: false, remaining_uses: null,
    ticket_types: [{ id: 3, name: 'Adult (door)', price_cents: 1200, all_in_price_cents: 1285, is_pass: false, sold_out: false }] }],
  can_manage_codes: true,
}

const channel = (key, values) => ({ key, ...values })
const summary = {
  event: { id: 12, title: 'Copa de Marianas', slug: 'copa', timezone: 'Pacific/Guam' },
  generated_at: '2027-01-30T22:00:00+10:00', currency: 'USD', includes_amounts: true, includes_counts: true,
  channels: [
    channel('online', { orders_count: 2, tickets_count: 2, gross_cents: 4900, refunded_cents: 1300, net_cents: 3600 }),
    channel('door_card', { orders_count: 1, tickets_count: 1, gross_cents: 1700, refunded_cents: 0, net_cents: 1700 }),
    channel('door_cash', { orders_count: 3, tickets_count: 4, gross_cents: 6300, refunded_cents: 1700, net_cents: 4600 }),
    channel('comps', { orders_count: 1, tickets_count: 1, gross_cents: 0, refunded_cents: 0, net_cents: 0 }),
  ],
  channel_totals: { orders_count: 7, tickets_count: 8, gross_cents: 12900, refunded_cents: 3000, net_cents: 9900 },
  ticket_types: [
    { name: 'Adult', sold_count: 6, active_count: 6, free: false, pass: false, gross_cents: 10200 },
    { name: 'Under 5', sold_count: 1, active_count: 1, free: true, pass: false, gross_cents: 0 },
  ],
  refunds: { refunds_count: 2, voids_count: 1, refunded_cents: 1800, voided_cents: 1200 },
  check_ins: { admitted_count: 4, door_sold_admitted_count: 3, online_admitted_count: 1, guest_list_admitted_count: 0, re_entry_count: 1 },
  id_checks: { passed_count: 2, denied_count: 1, not_recorded_count: 0, legacy_count: 1 },
  drawer: {
    by_seller: [{ seller_name: 'Ana Cruz', cash_orders_count: 2, cash_cents: 3400 }, { seller_name: 'Ben Santos', cash_orders_count: 1, cash_cents: 1200 }],
    by_location: [{ location: 'Door', cash_orders_count: 2, cash_cents: 3400 }, { location: 'Gate B', cash_orders_count: 1, cash_cents: 1200 }],
    totals: { orders_count: 4 },
  },
  payout: { status_label: 'Sales open', door_cash_cents: 4600, organizer_terminal_cents: 1700, hafapass_holds_cents: 3210,
    net_proceeds_cents: 4910, transferred_cents: 0, in_progress_cents: 0,
    reserve_held_cents: 0, still_to_come_cents: 4910 },
  reconciles: true,
}

let clearAuth
function respond(routes) {
  apiClient.get.mockImplementation(url => {
    if (url === '/organizer/events/12') return Promise.resolve({ data: event })
    if (url.startsWith('/organizer/organizations')) return Promise.resolve({ data: [{ id: 1, name: 'Copa', role: 'owner' }] })
    const match = Object.entries(routes).find(([path]) => url === path)
    if (!match) return Promise.reject(Object.assign(new Error(`unexpected ${url}`), { response: { status: 404 } }))
    return typeof match[1] === 'function' ? match[1]() : Promise.resolve({ data: match[1] })
  })
}
function mount(path, element, pattern) {
  return render(<MemoryRouter initialEntries={[path]}><Routes><Route path={pattern} element={element} /></Routes></MemoryRouter>)
}

beforeEach(() => {
  vi.clearAllMocks(); apiClient.get.mockReset(); apiClient.post.mockReset(); window.localStorage.clear(); window.sessionStorage.clear()
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
  window.localStorage.setItem('hafapass_scanner_user_id', 'actor-a'); window.localStorage.setItem('hafapass_organization_id', '1')
  clearAuth = setAuthTokenGetter(() => Promise.resolve('synthetic-token'), { userId: 'actor-a', sessionId: 'session-a', ready: true })
})
afterEach(() => { clearAuth?.(); vi.unstubAllEnvs(); vi.restoreAllMocks(); vi.useRealTimers() })

describe('signUrl', () => {
  it('adds an access code to the public event link', () => {
    expect(signUrl('https://hafapass.com/events/copa', '')).toBe('https://hafapass.com/events/copa')
    expect(signUrl('https://hafapass.com/events/copa', 'DOOR 1')).toBe('https://hafapass.com/events/copa?code=DOOR+1')
  })
})

describe('DoorKitPage', () => {
  it('shows a printable Buy here sign and adds an access code with its hidden door price', async () => {
    respond({ '/organizer/events/12/door_kit': doorKit })
    const print = vi.spyOn(window, 'print').mockImplementation(() => {})
    mount('/dashboard/events/12/door-kit', <DoorKitPage />, '/dashboard/events/:id/door-kit')
    const preview = await screen.findByTestId('door-kit-sign-preview')
    expect(within(preview).getByText('Buy here')).toBeInTheDocument()
    expect(within(preview).getByText('Copa de Marianas')).toBeInTheDocument()
    expect(within(preview).getByText('Adult').closest('li')).toHaveTextContent('$10.75')
    expect(within(preview).getByText('Under 5').closest('li')).toHaveTextContent('Free')
    expect(within(preview).getByText('Pay with card on your phone, show your ticket at the door.')).toBeInTheDocument()
    expect(within(preview).getByRole('img', { name: 'QR code for https://hafapass.com/events/copa' })).toBeInTheDocument()
    expect(within(preview).queryByText('Adult (door)')).not.toBeInTheDocument()

    await userEvent.selectOptions(screen.getByLabelText('Access code on the sign'), 'DOOR')
    expect(within(preview).getByRole('img', { name: 'QR code for https://hafapass.com/events/copa?code=DOOR' })).toBeInTheDocument()
    expect(within(preview).getByText('Adult (door)').closest('li')).toHaveTextContent('$12.85')

    await userEvent.click(screen.getByRole('button', { name: 'Print sign' }))
    expect(print).toHaveBeenCalled()
    expect(document.querySelector('.door-kit-print .door-kit-sign-page')).toHaveTextContent('?code=DOOR')
  })

  it('labels code prices as before the discount and hides buying prompts when sales are paused', async () => {
    const paused = { ...doorKit, sales_status: { on_sale: false, reason: 'sales_paused', message: 'Sales paused.' },
      access_codes: [{ ...doorKit.access_codes[0], discounts: true, discount_label: '50% off each ticket' }] }
    respond({ '/organizer/events/12/door_kit': paused })
    mount('/dashboard/events/12/door-kit', <DoorKitPage />, '/dashboard/events/:id/door-kit')
    const preview = await screen.findByTestId('door-kit-sign-preview')
    expect(within(preview).getByRole('alert')).toHaveTextContent("Tickets aren't on sale online right now: Sales paused.")
    expect(within(preview).getByText('Tickets not on sale right now')).toBeInTheDocument()
    expect(within(preview).queryByText('Buy here')).not.toBeInTheDocument()
    expect(document.querySelector('.door-kit-print')).not.toHaveTextContent('Buy here')
    expect(within(preview).queryByText('Pay with card on your phone, show your ticket at the door.')).not.toBeInTheDocument()
    expect(within(preview).queryByRole('img')).not.toBeInTheDocument()
    await userEvent.selectOptions(screen.getByLabelText('Access code on the sign'), 'DOOR')
    expect(within(preview).getByText('Prices before the code discount (50% off each ticket), applied at checkout.')).toBeInTheDocument()
  })

  it('explains when the role does not include the door kit', async () => {
    respond({ '/organizer/events/12/door_kit': () => Promise.reject(Object.assign(new Error('denied'), { response: { status: 403 } })) })
    mount('/dashboard/events/12/door-kit', <DoorKitPage />, '/dashboard/events/:id/door-kit')
    expect(await screen.findByText('Door kit is for owners, managers and box office staff on this event.')).toBeInTheDocument()
  })
})

describe('NightSummaryPage', () => {
  it('lays out channels, types, drawers, check-ins and the payout picture, and exports the CSV', async () => {
    respond({ '/organizer/events/12/night_summary': summary, '/organizer/events/12/night_summary/export': new Blob(['csv']) })
    mount('/dashboard/events/12/night-summary', <NightSummaryPage />, '/dashboard/events/:id/night-summary')
    const page = await screen.findByTestId('night-summary')
    expect(await within(page).findByText('Matches the drawer report and payout statement to the cent.')).toBeInTheDocument()
    expect(within(page).getByRole('rowheader', { name: 'Door cash' }).closest('tr')).toHaveTextContent('43$17.00$46.00')
    expect(within(page).getByRole('rowheader', { name: /Under 5/ }).closest('tr')).toHaveTextContent('$0')
    expect(within(page).getByRole('rowheader', { name: 'Ana Cruz' }).closest('tr')).toHaveTextContent('2$34.00')
    expect(within(page).getByText('Door cash you collected').closest('div')).toHaveTextContent('$46.00Already with you.')
    expect(within(page).getByText('Card sales on your own terminal').closest('div')).toHaveTextContent('$17.00Paid to you by your card processor. Already with you.')
    expect(within(page).getByText('HåfaPass holds for you now').closest('div')).toHaveTextContent('$32.10')
    expect(within(page).getByText('Net proceeds').closest('div')).toHaveTextContent('$49.10')
    expect(within(page).getByText('Door-sold tickets admitted').closest('div')).toHaveTextContent('3')
    expect(within(page).getByText('Undone door sales').closest('div')).toHaveTextContent('1$12.00')
    expect(within(page).getByText('Passed').closest('div')).toHaveTextContent('2')
    expect(within(page).getByText('Denied').closest('div')).toHaveTextContent('1')
    expect(within(page).getByText('Not recorded').closest('div')).toHaveTextContent('0')
    expect(within(page).getByText('ID confirmed (legacy scanner)').closest('div')).toHaveTextContent('1')

    await userEvent.click(screen.getByRole('button', { name: 'Download CSV' }))
    expect(apiClient.get).toHaveBeenCalledWith('/organizer/events/12/night_summary/export', expect.objectContaining({ responseType: 'blob' }))
    expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'copa-night-summary.csv')
  })

  it('shows counts without money for box office staff, and warns when numbers do not reconcile', async () => {
    const countsOnly = { ...summary, includes_amounts: false, drawer: undefined, payout: undefined, reconciles: undefined,
      channels: summary.channels.map(({ key, orders_count, tickets_count }) => ({ key, orders_count, tickets_count })),
      channel_totals: { orders_count: 7, tickets_count: 8 }, refunds: { refunds_count: 2, voids_count: 1 } }
    respond({ '/organizer/events/12/night_summary': countsOnly })
    mount('/dashboard/events/12/night-summary', <NightSummaryPage />, '/dashboard/events/:id/night-summary')
    const page = await screen.findByTestId('night-summary')
    expect(await within(page).findByText('Amounts are shown to people with finance access.')).toBeInTheDocument()
    expect(screen.queryByText('Where the money is')).not.toBeInTheDocument()
    expect(screen.queryByText('$46.00')).not.toBeInTheDocument()
    expect(within(page).getByText('Door-sold tickets admitted').closest('div')).toHaveTextContent('3')
  })

  it('warns before closeout when the numbers do not match', async () => {
    respond({ '/organizer/events/12/night_summary': { ...summary, reconciles: false } })
    mount('/dashboard/events/12/night-summary', <NightSummaryPage />, '/dashboard/events/:id/night-summary')
    expect(await screen.findByRole('alert')).toHaveTextContent('Do not close out until HåfaPass support has checked them.')
  })

  it('hides the ID checks section when the API omits id_checks (Netlify ahead of API)', async () => {
    const { id_checks: _, ...withoutIdChecks } = summary
    respond({ '/organizer/events/12/night_summary': withoutIdChecks })
    mount('/dashboard/events/12/night-summary', <NightSummaryPage />, '/dashboard/events/:id/night-summary')
    const page = await screen.findByTestId('night-summary')
    expect(within(page).queryByText('ID confirmed (legacy scanner)')).not.toBeInTheDocument()
    expect(within(page).getByText('Door-sold tickets admitted')).toBeInTheDocument()
    expect(page.textContent).not.toContain('NaN')
  })

  it('renders the ID checks section with all four buckets when id_checks are present', async () => {
    respond({ '/organizer/events/12/night_summary': summary })
    mount('/dashboard/events/12/night-summary', <NightSummaryPage />, '/dashboard/events/:id/night-summary')
    const page = await screen.findByTestId('night-summary')
    expect(await within(page).findByText('ID checks')).toBeInTheDocument()
    expect(within(page).getByText('Required ID checks the door recorded, by outcome. A wristband re-entry on an already checked credential adds zero.')).toBeInTheDocument()
    // All four bucket labels render exactly once in the ID checks section.
    expect(within(page).getByText('Passed')).toBeInTheDocument()
    expect(within(page).getByText('Denied')).toBeInTheDocument()
    expect(within(page).getByText('Not recorded')).toBeInTheDocument()
    expect(within(page).getByText('ID confirmed (legacy scanner)')).toBeInTheDocument()
  })
})

describe('UndoLastSale', () => {
  const sale = { order_id: 77, reference: 'HP-77', total_cents: 3400, can_undo: true, admitted_count: 2,
    undo_until: '2027-01-30T10:05:00Z', lines: [{ name: 'Adult', quantity: 2 }] }

  function renderUndo(requestApi, onUndone = vi.fn()) {
    render(<UndoLastSale eventId={12} requestApi={requestApi} current={() => true} onUndone={onUndone} />)
    return onUndone
  }

  it('offers the seller’s last cash sale, asks before undoing it, and says how much cash to hand back', async () => {
    const requestApi = vi.fn((method) => method === 'get'
      ? Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })
      : Promise.resolve({ data: { status: 'refunded', replayed: false, returned_cents: 3400 } }))
    const onUndone = renderUndo(requestApi)
    const panel = await screen.findByTestId('undo-last-sale')
    expect(panel).toHaveTextContent('HP-77 · 2 × Adult · $34.00 · 2 admitted')
    expect(panel).toHaveTextContent('Undo available for 4:00')
    // Only Owner and Finance hold refund permission; a Manager cannot, so the help never sends anyone to "a manager".
    expect(panel).toHaveTextContent('An Owner or Finance user can refund other sales.')
    expect(panel).not.toHaveTextContent(/Managers can refund/)

    await userEvent.click(screen.getByRole('button', { name: 'Undo last sale' }))
    // The confirmation never tells the cashier to hand back cash before the undo is saved.
    expect(screen.getByText('The tickets from this sale will stop working and go back on sale.')).toBeInTheDocument()
    expect(screen.queryByText(/Hand back/)).not.toBeInTheDocument()
    await userEvent.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    expect(requestApi).toHaveBeenCalledWith('post', '/organizer/events/12/box_office_undo', { order_id: 77 })
    expect(await screen.findByRole('status')).toHaveTextContent('Sale HP-77 undone. Hand back $34.00.')
    expect(onUndone).toHaveBeenCalled()
  })

  it('says a replayed undo was already done and never asks for cash again', async () => {
    const requestApi = vi.fn((method) => method === 'get'
      ? Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })
      : Promise.resolve({ data: { status: 'refunded', replayed: true, returned_cents: 3400, recorded_at: '2027-01-30T09:04:00Z',
        recorded_by: 'Ana Cruz', timezone: 'Pacific/Guam' } }))
    renderUndo(requestApi)
    await userEvent.click(await screen.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    const message = await screen.findByRole('alert')
    expect(message).toHaveTextContent('This sale was already undone at 7:04 PM Guam time by Ana Cruz. Confirm the cash was handed back before giving any more.')
    expect(screen.queryByText(/Hand back \$34/)).not.toBeInTheDocument()
  })

  it('keeps the sale to check when the undo response is lost, and never asks for cash on a check', async () => {
    const voided = { ...sale, can_undo: false, status: 'refunded',
      void: { returned_cents: 3400, recorded_at: '2027-01-30T09:04:00Z', recorded_by: 'Ana Cruz' } }
    const requestApi = vi.fn((method, url, payload) => {
      if (method === 'post') return Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
      if (payload?.params?.order_id === 77) return Promise.resolve({ data: { sale: voided, checked_at: '2027-01-30T10:02:00Z', timezone: 'Pacific/Guam' } })
      return Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })
    })
    const onUndone = renderUndo(requestApi)
    await userEvent.click(await screen.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    expect(await screen.findByRole('alert')).toHaveTextContent("We couldn't confirm whether HP-77 was undone. Check the sale before handing back any cash.")
    expect(screen.queryByRole('button', { name: 'Undo last sale' })).not.toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: 'Check HP-77' }))
    expect(requestApi).toHaveBeenCalledWith('get', '/organizer/events/12/box_office_undo', { params: { order_id: 77 } })
    expect(await screen.findByRole('alert')).toHaveTextContent('This sale was already undone at 7:04 PM Guam time by Ana Cruz.')
    expect(screen.queryByText(/Hand back/)).not.toBeInTheDocument()
    expect(onUndone).toHaveBeenCalled()
    expect(requestApi.mock.calls.filter(([method]) => method === 'post')).toHaveLength(1)
  })

  it('tells only the cashier whose undo created the void to hand back cash', async () => {
    const voided = { ...sale, can_undo: false, status: 'refunded',
      void: { returned_cents: 3400, recorded_at: '2027-01-30T09:04:00Z', recorded_by: 'Ana Cruz' } }
    let undone = false
    // Two tabs on the same sale. A's undo commits; B's request is lost, so B checks.
    const tab = lostResponse => vi.fn((method, url, payload) => {
      if (method === 'post') {
        if (lostResponse) return Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
        undone = true
        return Promise.resolve({ data: { replayed: false, returned_cents: 3400, recorded_at: '2027-01-30T09:04:00Z', recorded_by: 'Ana Cruz' } })
      }
      if (payload?.params?.order_id === 77) return Promise.resolve({ data: { sale: undone ? voided : sale, checked_at: '2027-01-30T10:02:00Z', timezone: 'Pacific/Guam' } })
      return Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })
    })
    render(<>
      <div data-testid="tab-a"><UndoLastSale eventId={12} requestApi={tab(false)} current={() => true} /></div>
      <div data-testid="tab-b"><UndoLastSale eventId={12} requestApi={tab(true)} current={() => true} /></div>
    </>)
    const tabA = within(screen.getByTestId('tab-a'))
    const tabB = within(screen.getByTestId('tab-b'))
    await userEvent.click(await tabB.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(tabB.getByRole('button', { name: 'Yes, undo sale' }))
    await tabB.findByRole('button', { name: 'Check HP-77' })

    await userEvent.click(await tabA.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(tabA.getByRole('button', { name: 'Yes, undo sale' }))
    expect(await tabA.findByRole('status')).toHaveTextContent('Sale HP-77 undone. Hand back $34.00.')

    await userEvent.click(tabB.getByRole('button', { name: 'Check HP-77' }))
    expect(await tabB.findByText(/This sale was already undone at 7:04 PM Guam time by Ana Cruz\./)).toBeInTheDocument()
    expect(tabB.queryByText(/Hand back/)).not.toBeInTheDocument()
  })

  it('offers a retry when the last sale cannot be loaded', async () => {
    let fail = true
    const requestApi = vi.fn(() => (fail ? Promise.reject(Object.assign(new Error('offline'), { code: 'ERR_NETWORK' }))
      : Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })))
    renderUndo(requestApi)
    expect(await screen.findByRole('alert')).toHaveTextContent("Your last cash sale couldn't be loaded")
    fail = false
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }))
    expect(await screen.findByRole('button', { name: 'Undo last sale' })).toBeInTheDocument()
  })

  it('stops offering a sale that a check shows can no longer be undone', async () => {
    const refused = { ...sale, can_undo: false, unavailable_reason: 'A ticket from this sale has been scanned since. Ask an Owner or Finance user to use Refunds.' }
    let checked = false
    const requestApi = vi.fn((method, url, payload) => {
      if (method === 'post') return Promise.reject(Object.assign(new Error('Network Error'), { code: 'ERR_NETWORK' }))
      if (payload?.params?.order_id === 77) { checked = true; return Promise.resolve({ data: { sale: refused, checked_at: '2027-01-30T10:02:00Z' } }) }
      return Promise.resolve({ data: { sale: checked ? refused : sale, checked_at: '2027-01-30T10:01:00Z' } })
    })
    renderUndo(requestApi)
    await userEvent.click(await screen.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    await userEvent.click(await screen.findByRole('button', { name: 'Check HP-77' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('scanned since')
    expect(screen.queryByRole('button', { name: 'Undo last sale' })).not.toBeInTheDocument()
  })

  it('shows the server’s reason when the undo is refused', async () => {
    const requestApi = vi.fn((method) => method === 'get'
      ? Promise.resolve({ data: { sale, checked_at: '2027-01-30T10:01:00Z' } })
      : Promise.reject({ response: { data: { error: 'A ticket from this sale has been scanned since. Ask an Owner or Finance user to use Refunds.' } } }))
    renderUndo(requestApi)
    await userEvent.click(await screen.findByRole('button', { name: 'Undo last sale' }))
    await userEvent.click(screen.getByRole('button', { name: 'Yes, undo sale' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('scanned since')
  })

  it('stays hidden when there is nothing to undo', async () => {
    const requestApi = vi.fn(() => Promise.resolve({ data: { sale: { ...sale, can_undo: false }, checked_at: '2027-01-30T10:01:00Z' } }))
    renderUndo(requestApi)
    await act(async () => {})
    expect(screen.queryByTestId('undo-last-sale')).not.toBeInTheDocument()
  })
})
