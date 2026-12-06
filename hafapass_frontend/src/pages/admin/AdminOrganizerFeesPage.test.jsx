import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import AdminOrganizerFeesPage from './AdminOrganizerFeesPage'

vi.mock('../../api/client', async importOriginal => ({ ...await importOriginal(), default: { get: vi.fn(), put: vi.fn(), post: vi.fn() } }))
vi.mock('./AdminLayout', () => ({ default: ({ children }) => <div>{children}</div> }))

const event = { id: 9, title: 'Island Open Exhibition', status: 'completed', organization_id: 3, organization_name: 'Fictional Grappling League', timezone: 'Pacific/Guam', starts_on: '2027-01-30', ends_on: '2027-01-30' }
const zero = { charged_cents: 0, credited_cents: 0, deducted_cents: 0, collected_cents: 0, invoiced_cents: 0, invoice_voided_cents: 0, invoice_open_cents: 0, due_cents: 0, uninvoiced_due_cents: 0 }
const off = { event, agreement: null, chargeable: false, count: null, blockers: [], targets: { cash_ticket_fee: 0, assisted_day: 0 }, assessment_current: true, lines: [], totals: zero, payout_blocker: null, entries: [] }
const agreement = {
  id: 4, status: 'active', cash_ticket_fee_cents: 50, assisted_day_rate_cents: 45000, invoice_due_days: 15, terms_revision: 'copa-2027-terms-2026-12-04',
  covered_sales_starts_at: '2026-12-31T14:00:00Z', covered_sales_ends_at: '2027-01-31T14:00:00Z', organizer_assent_at: '2026-12-09T23:00:00Z',
  organizer_assent_reference: 'Reply email from the organizer', activation_approved_at: '2026-12-12T00:00:00Z', activation_approval_reference: 'Approval email, Dec 12',
  assisted_days: ['2027-01-30'], activation_approved_by: 'finance@example.com',
}
const active = {
  ...off, agreement, chargeable: true, targets: { cash_ticket_fee: 600, assisted_day: 45000 }, assessment_current: false,
  count: { units: 12, orders: [], amount_only_returns: [], open_pack_ids: [] },
  lines: [{ key: 'cash_ticket_fee', label: 'Cash ticket fee', charged_cents: 0, units: 0, rate_cents: 50 }, { key: 'assisted_day', label: 'Event support package', charged_cents: 0, units: 1, rate_cents: 45000, dates: ['2027-01-30'] }],
  payout_blocker: 'Settle organizer fees before paying out this event',
}

const mount = () => render(<MemoryRouter initialEntries={['/admin/payouts/organizer-fees/9']}><Routes><Route path="/admin/payouts/organizer-fees/:eventId" element={<AdminOrganizerFeesPage />} /></Routes></MemoryRouter>)

describe('AdminOrganizerFeesPage', () => {
  beforeEach(() => { vi.clearAllMocks() })

  it('shows fees off by default and saves a draft agreement in the event time zone', async () => {
    const user = userEvent.setup()
    apiClient.get.mockResolvedValue({ data: off })
    apiClient.put.mockResolvedValue({ data: off })
    mount()
    expect(await screen.findByRole('heading', { name: 'Off: nothing is charged' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Settle organizer fees' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Activate organizer fees' })).not.toBeInTheDocument()
    await user.type(screen.getByLabelText('Approved terms revision'), 'copa-2027-terms-2026-12-04')
    await user.type(screen.getByLabelText(/Assisted days/), '2027-01-30')
    await user.click(screen.getByRole('button', { name: 'Save draft' }))
    expect(apiClient.put).toHaveBeenCalledWith('/admin/organizer_fees/9/agreement', { agreement: expect.objectContaining({
      terms_revision: 'copa-2027-terms-2026-12-04', assisted_days: ['2027-01-30'], cash_ticket_fee_cents: 50, assisted_day_rate_cents: 45000,
    }) }, expect.anything())
    expect(await screen.findByText(/Draft saved\. Nothing is charged/)).toBeInTheDocument()
  })

  it('needs an approval reference before activation', async () => {
    const user = userEvent.setup()
    apiClient.get.mockResolvedValue({ data: { ...off, agreement: { ...agreement, status: 'draft', activation_approved_at: null, activation_approval_reference: null } } })
    apiClient.post.mockResolvedValue({ data: active })
    mount()
    const activate = await screen.findByRole('button', { name: 'Activate organizer fees' })
    expect(screen.getByRole('heading', { name: 'Draft: nothing is charged until activation' })).toBeInTheDocument()
    expect(activate).toBeDisabled()
    await user.type(screen.getByLabelText('Where the activation approval is'), 'Approval email, Dec 12 2026')
    await user.click(activate)
    expect(apiClient.post).toHaveBeenCalledWith('/admin/organizer_fees/9/activate', { approval_reference: 'Approval email, Dec 12 2026' }, expect.anything())
  })

  it('shows the frozen agreement, the count and the payout hold, then settles', async () => {
    const user = userEvent.setup()
    apiClient.get.mockResolvedValue({ data: active })
    apiClient.post.mockResolvedValue({ data: active })
    mount()
    expect(await screen.findByRole('heading', { name: 'Agreement (frozen)' })).toBeInTheDocument()
    expect(screen.getByText(/\$0\.50 per paid cash ticket · \$450\.00 per assisted day · invoices due in 15 days/)).toBeInTheDocument()
    expect(screen.getByText(/12 paid cash tickets count now: \$6\.00 cash ticket fee, \$450\.00 event support package\. This differs/)).toBeInTheDocument()
    expect(screen.getByText(/Settle organizer fees before paying out this event/)).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Settle organizer fees' }))
    expect(apiClient.post).toHaveBeenCalledWith('/admin/organizer_fees/9/settle', {}, expect.anything())
    expect(await screen.findByText(/Organizer fees settled\. Finalize a new statement/)).toBeInTheDocument()
  })

  it('blocks settling while an amount-only cash return is unreconciled and explains why', async () => {
    apiClient.get.mockResolvedValue({ data: { ...active,
      blockers: ['Reconcile 1 partial cash return recorded by amount only (no tickets selected) before issuing organizer fees'],
      count: { ...active.count, amount_only_returns: [{ order_id: 41, refund_id: 7, amount_cents: 500 }] } } })
    mount()
    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Resolve before settling')
    expect(alert).toHaveTextContent('order 41 ($5.00)')
    expect(screen.getByRole('button', { name: 'Settle organizer fees' })).toBeDisabled()
  })

  it('records how many tickets an amount-only return covered', async () => {
    const user = userEvent.setup()
    apiClient.get.mockResolvedValue({ data: { ...active,
      blockers: ['Reconcile 1 partial cash return recorded by amount only (no tickets selected) before issuing organizer fees'],
      count: { ...active.count, amount_only_returns: [{ order_id: 41, refund_id: 7, amount_cents: 1200, returned_at: null }] } } })
    apiClient.post.mockResolvedValue({ data: active })
    mount()
    const panel = within(await screen.findByTestId('return-7'))
    const record = panel.getByRole('button', { name: 'Record ticket count' })
    expect(record).toBeDisabled()
    await user.type(panel.getByLabelText('Tickets this return covered'), '1')
    await user.type(panel.getByLabelText('Evidence (drawer note, receipt)'), 'Drawer note: one ticket returned')
    await user.click(record)
    expect(apiClient.post).toHaveBeenCalledWith('/admin/organizer_fees/9/return_reconciliations',
      { refund_id: 7, excluded_units: 1, reason: 'Drawer note: one ticket returned' }, expect.anything())
  })

  it('records an invoice and a payment with an idempotency key', async () => {
    const user = userEvent.setup()
    const owed = { ...active, assessment_current: true, payout_blocker: null, totals: { ...zero, charged_cents: 45600, deducted_cents: 30000, due_cents: 15600, uninvoiced_due_cents: 15600 } }
    apiClient.get.mockResolvedValue({ data: owed })
    apiClient.post.mockResolvedValue({ data: owed })
    mount()
    const actions = within(await screen.findByRole('region', { name: 'Invoices, payments and corrections' }))
    await user.type(actions.getByLabelText('Invoice number'), 'INV-2027-001')
    await user.click(actions.getByRole('button', { name: 'Record invoice' }))
    expect(apiClient.post).toHaveBeenCalledWith('/admin/organizer_fees/9/invoice', { invoice_reference: 'INV-2027-001' }, expect.anything())
    await waitFor(() => expect(apiClient.get).toHaveBeenCalledTimes(2))
    // The first amount field belongs to the payment form; the correction has its own.
    await user.type(actions.getAllByLabelText('Amount ($)')[0], '156.00')
    await user.type(actions.getByLabelText('Reference (check number, receipt)'), 'Check 1042')
    await user.click(actions.getByRole('button', { name: 'Record payment' }))
    expect(apiClient.post).toHaveBeenLastCalledWith('/admin/organizer_fees/9/collections', { amount_cents: 15600, reference: 'Check 1042', balance_adjustment_id: undefined },
      expect.objectContaining({ headers: { 'Idempotency-Key': expect.any(String) } }))
  })
})
