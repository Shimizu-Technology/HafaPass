import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import PromoCodesPage from './PromoCodesPage'
import { saveBlob } from '../../utils/download'

vi.mock('../../api/client', async importOriginal => ({ ...(await importOriginal()), default: {
  get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn(),
} }))
vi.mock('../../hooks/useLaunchCapabilities', () => ({ default: () => ({}), useLaunchCapabilityState: () => ({ capabilities: ({}), status: 'ready', retry: () => {} }) }))
vi.mock('../../utils/download', () => ({ saveBlob: vi.fn() }))

const event = { id: 11, organization_id: 1, slug: 'fd-tourney', title: 'FD Alumni Tourney', status: 'published', timezone: 'Pacific/Guam',
  permissions: { manage_marketing: true },
  ticket_types: [{ id: 8, name: 'Spectator', visibility: 'public' }, { id: 9, name: 'Class of 1997 presale', visibility: 'hidden' }] }
const accessCode = { id: 70, code: 'CLASS97', kind: 'access', active: true, discount_type: 'fixed', discount_value: 500, discount_scope: 'ticket',
  ticket_type_ids: [9], expires_at: '2099-11-20T09:00:00.000Z', max_uses: 40, usage_unit: 'tickets', max_per_buyer: 4, current_uses: 12,
  share_url: 'https://hafapass.example/events/fd-tourney?code=CLASS97',
  report: { uses: 5, tickets: 12, discount_cents: 6000, gross_cents: 36000, net_cents: 30000, refunded_cents: 0 } }
let codes, clearAuth

const mount = () => render(<MemoryRouter initialEntries={['/dashboard/events/11/promo-codes']}>
  <Routes><Route path="/dashboard/events/:id/promo-codes" element={<PromoCodesPage />} /></Routes>
</MemoryRouter>)

beforeEach(() => {
  vi.clearAllMocks(); window.localStorage.clear(); window.sessionStorage.clear()
  window.localStorage.setItem('hafapass_organization_id', '1')
  window.localStorage.setItem('hafapass_scanner_user_id', 'actor-a')
  clearAuth = setAuthTokenGetter(() => Promise.resolve('synthetic-token'), { userId: 'actor-a', sessionId: 'one', ready: true })
  codes = [accessCode]
  apiClient.get.mockImplementation((path, config = {}) => {
    if (path === '/organizer/organizations') return Promise.resolve({ data: [{ id: 1, name: 'Synthetic organizer' }] })
    if (path.endsWith('/promo_codes/export')) return Promise.resolve({ data: new Blob(['Code\n']), params: config.params })
    if (path.endsWith('/promo_codes')) return Promise.resolve({ data: codes })
    return Promise.resolve({ data: event })
  })
})
afterEach(() => { cleanup(); clearAuth?.(); vi.restoreAllMocks() })

describe('codes page', () => {
  it('shows each code with its scope, caps, results and share link', async () => {
    mount()
    const card = (await screen.findByText('CLASS97')).closest('.card')
    expect(within(card).getByText('Access code')).toBeInTheDocument()
    expect(within(card).getByText(/\$5\.00 off each ticket · Expires .* Guam time/)).toBeInTheDocument()
    expect(within(card).getByText(/Unlocks Class of 1997 presale · 12\/40 tickets used · 4 tickets per buyer/)).toBeInTheDocument()
    expect(within(card).getByText('$360.00')).toBeInTheDocument()
    expect(within(card).getByText('$300.00')).toBeInTheDocument()

    await userEvent.click(within(card).getByRole('button', { name: 'Show QR code for CLASS97' }))
    expect(within(card).getByLabelText('Link')).toHaveValue('https://hafapass.example/events/fd-tourney?code=CLASS97')
    expect(within(card).getByTitle('QR code for CLASS97')).toBeInTheDocument()
  })

  it('shows only counts when the API leaves out sales totals for a marketing-only member', async () => {
    codes = [{ ...accessCode, report: { uses: 5, tickets: 12 } }]
    mount()
    const card = (await screen.findByText('CLASS97')).closest('.card')
    expect(within(card).getByText('Orders')).toBeInTheDocument()
    expect(within(card).getByText('Tickets')).toBeInTheDocument()
    expect(within(card).queryByText('Gross')).not.toBeInTheDocument()
    expect(within(card).queryByText('Net')).not.toBeInTheDocument()
    expect(within(card).queryByText('Discount')).not.toBeInTheDocument()
    expect(within(card).queryByText('$0.00')).not.toBeInTheDocument()
  })

  it('starts New code from an empty form after an edit is cancelled', async () => {
    mount()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Edit access code CLASS97' }))
    expect(screen.getByLabelText('Code')).toHaveValue('CLASS97')
    await user.click(screen.getByRole('button', { name: 'Cancel' }))
    await user.click(screen.getByRole('button', { name: 'New code' }))
    expect(screen.getByLabelText('Code')).toHaveValue('')
    expect(screen.getByLabelText(/Class of 1997 presale/)).not.toBeChecked()
  })

  it('creates an access code for a hidden type, counted in tickets with a per-buyer cap', async () => {
    codes = []
    apiClient.post.mockResolvedValue({ data: accessCode })
    mount()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'New code' }))
    await user.click(screen.getByLabelText(/Access code/))
    expect(screen.getByRole('heading', { name: 'Create access code' })).toBeInTheDocument()
    await user.type(screen.getByLabelText('Code'), 'class97')
    await user.click(screen.getByLabelText(/Class of 1997 presale/))
    await user.type(screen.getByLabelText('Usage limit (optional)'), '40')
    await user.type(screen.getByLabelText(/Limit per buyer/), '4')
    await user.click(screen.getByRole('button', { name: 'Create code' }))

    await screen.findByText('Access code created.')
    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/11/promo_codes', expect.objectContaining({
      kind: 'access', code: 'CLASS97', discount_value: 0, ticket_type_ids: [9], max_uses: 40, usage_unit: 'tickets', max_per_buyer: 4,
    }), expect.anything())
  })

  it('refuses an access code without a ticket type to unlock', async () => {
    codes = []
    mount()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'New code' }))
    await user.click(screen.getByLabelText(/Access code/))
    await user.type(screen.getByLabelText('Code'), 'EMPTY')
    await user.click(screen.getByRole('button', { name: 'Create code' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Choose the ticket types this access code unlocks.')
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('generates a batch of single-use codes and downloads its CSV', async () => {
    apiClient.post.mockResolvedValue({ data: { batch_id: 'abcd1234-batch', count: 30, codes: [] } })
    mount()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Generate codes' }))
    await user.clear(screen.getByLabelText('How many'))
    await user.type(screen.getByLabelText('How many'), '30')
    await user.type(screen.getByLabelText(/Prefix/), 'reunion-')
    await user.type(screen.getByLabelText('Discount (%)'), '15')
    await user.click(screen.getByRole('button', { name: 'Generate and download' }))

    await screen.findByText('Created 30 single-use codes. The CSV download has started.')
    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/11/promo_codes/bulk', expect.objectContaining({
      count: 30, prefix: 'REUNION-', length: 8, discount_type: 'percentage', discount_value: 15,
    }), expect.anything())
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'fd-tourney-codes-abcd1234.csv'))
    expect(apiClient.get).toHaveBeenCalledWith('/organizer/events/11/promo_codes/export',
      expect.objectContaining({ params: { batch_id: 'abcd1234-batch' }, responseType: 'blob' }))
  })
  it('generates single-use access codes with no discount for a hidden type', async () => {
    apiClient.post.mockResolvedValue({ data: { batch_id: 'feed5678-batch', count: 2, codes: [] } })
    mount()
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Generate codes' }))
    await user.click(screen.getByRole('radio', { name: /Access code/ }))
    await user.clear(screen.getByLabelText('How many'))
    await user.type(screen.getByLabelText('How many'), '2')
    await user.click(screen.getByRole('button', { name: 'Generate and download' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Choose the ticket types these access codes unlock.')
    expect(apiClient.post).not.toHaveBeenCalled()

    expect(screen.getByText('Unlocks these ticket types')).toBeInTheDocument()
    await user.click(screen.getByRole('checkbox', { name: /Class of 1997 presale/ }))
    await user.click(screen.getByRole('button', { name: 'Generate and download' }))
    await screen.findByText('Created 2 single-use codes. The CSV download has started.')
    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/11/promo_codes/bulk', expect.objectContaining({
      kind: 'access', count: 2, discount_value: 0, ticket_type_ids: [9],
    }), expect.anything())
  })
})
