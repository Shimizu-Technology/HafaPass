import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import { saveBlob } from '../../utils/download'
import { statusSummary } from '../../utils/payoutStatement'
import PayoutStatementPage from './PayoutStatementPage'
import { coveredRefund, finalNegative, payoutReceipt, reserveHeld, salesOpen, waitingForPayout } from '../../demo/fixtures/payoutStatements'

vi.mock('../../api/client', async original => ({ ...(await original()), default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('../../utils/download', () => ({ saveBlob: vi.fn() }))

let clearAuth
function mount(path = '/dashboard/events/12/statement') {
  return render(<MemoryRouter initialEntries={[path]}><Routes><Route path="/dashboard/events/:id/statement" element={<PayoutStatementPage />} /></Routes></MemoryRouter>)
}
const respondWith = data => apiClient.get.mockImplementation(url => Promise.resolve({ data: url.includes('payout_statement_export') ? new Blob(['csv']) : data }))

beforeEach(() => {
  vi.clearAllMocks(); apiClient.get.mockReset(); window.localStorage.clear()
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
  window.localStorage.setItem('hafapass_scanner_user_id', 'actor-a'); window.localStorage.setItem('hafapass_organization_id', '1')
  clearAuth = setAuthTokenGetter(() => Promise.resolve('synthetic-token'), { userId: 'actor-a', sessionId: 'session-a', ready: true })
})
afterEach(() => { clearAuth?.(); vi.unstubAllEnvs(); vi.restoreAllMocks() })

describe('PayoutStatementPage', () => {
  it('explains a paid event with its reserve, every line and the bank transfer', async () => {
    respondWith(reserveHeld)
    mount()
    expect(await screen.findByTestId('statement-status')).toHaveTextContent('Paid — reserve held until Mar 1, 2027')
    expect(screen.getByText(/We sent \$8,050\.57 to your bank account\. \$894\.51 is held until Mar 1, 2027/)).toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledWith('/organizer/events/12/finance/payout_statement', expect.anything())
    const lines = screen.getByRole('region', { name: 'How your payout adds up' })
    expect(within(lines).getByText('Door cash you collected').closest('div')).toHaveTextContent('−$51.00')
    expect(within(lines).getByText('You already have this cash, so it is not part of the bank transfer.')).toBeInTheDocument()
    expect(within(lines).getByText('Reserve held').closest('div')).toHaveTextContent('−$894.51')
    expect(within(lines).getByText('Bank transfer to account ending 4321').closest('div')).toHaveTextContent('Ref TRF-20270201-07')
    expect(screen.getByText('Balance after transfers, not counting the reserve').closest('div')).toHaveTextContent('$0.00')
    expect(screen.getByTestId('balance-remaining')).toHaveTextContent('Still to come$894.51')
    expect(screen.getAllByText('Still to come')[0].closest('div')).toHaveTextContent('$894.51Includes the $894.51 reserve, due Mar 1, 2027')
    const sales = screen.getByRole('region', { name: 'Sales by ticket' })
    expect(within(sales).getByText('Adult spectator').closest('tr')).toHaveTextContent('415$7,055.00')
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('prints and downloads the CSV for the same statement', async () => {
    respondWith(reserveHeld)
    const print = vi.spyOn(window, 'print').mockImplementation(() => {})
    mount()
    await screen.findByTestId('statement-status')
    await userEvent.click(screen.getByRole('button', { name: 'Print' }))
    expect(print).toHaveBeenCalled()
    await userEvent.click(screen.getByRole('button', { name: 'Download CSV' }))
    expect(apiClient.get).toHaveBeenCalledWith('/organizer/events/12/finance/payout_statement_export', expect.objectContaining({ responseType: 'blob' }))
    expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'island-open-exhibition-payout-statement.csv')
  })

  it('shows one transfer with the version it was paid from', async () => {
    respondWith(payoutReceipt)
    mount(`/dashboard/events/12/statement?payout=${payoutReceipt.payout.id}`)
    const receipt = await screen.findByTestId('payout-receipt')
    expect(apiClient.get).toHaveBeenCalledWith(`/organizer/events/12/finance/payout_statement?payout_id=${payoutReceipt.payout.id}`, expect.anything())
    expect(receipt).toHaveTextContent('$8,050.57')
    expect(receipt).toHaveTextContent('To account ending4321')
    expect(receipt).toHaveTextContent('Paid from statement version 1')
  })

  it('says plainly when the organizer owes money after chargebacks', async () => {
    respondWith(finalNegative)
    mount()
    expect(await screen.findByTestId('statement-status')).toHaveTextContent('Final')
    expect(screen.getByText('This event is closed. You owe $62.16, which comes out of your next payout.')).toBeInTheDocument()
    expect(screen.getByTestId('balance-remaining')).toHaveTextContent('You owe−$62.16')
    expect(screen.getByText('Chargebacks').closest('div')).toHaveTextContent('−$72.00')
  })

  // Review finding 5: a refund after the payout that the reserve covers is not a debt.
  it('does not say the organizer owes money the held reserve covers', async () => {
    respondWith(coveredRefund)
    mount()
    await screen.findByTestId('statement-status')
    expect(screen.queryByText(/you owe/i)).not.toBeInTheDocument()
    expect(screen.getByText('Reserve still held').closest('div')).toHaveTextContent('$894.51')
    expect(screen.getByText('Balance after transfers, not counting the reserve').closest('div')).toHaveTextContent('−$17.00')
    expect(screen.getByTestId('balance-remaining')).toHaveTextContent('Still to come$877.51')
    expect(screen.getByText(/Later refunds or chargebacks come out of it, so \$877\.51 will be sent to you/)).toBeInTheDocument()
    // Round 2: the headline card must not claim the $877.51 "includes" the whole $894.51 reserve.
    expect(screen.queryByText(/Includes the \$894\.51 reserve/)).not.toBeInTheDocument()
    expect(screen.getByText('What is left of the $894.51 reserve after later refunds or chargebacks ($17.00), due Mar 1, 2027')).toBeInTheDocument()
  })

  it('names a wording contradiction without claiming the statement is off by $0.00', async () => {
    respondWith({ ...reserveHeld, reconciles: false, difference_cents: 0, contradictions: ['owe_note_mismatch'] })
    mount()
    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Some wording on this statement does not match its numbers. Please contact HåfaPass before relying on it.')
    expect(alert).not.toHaveTextContent('$0.00')
  })

  it('describes sales-open and waiting states', () => {
    expect(statusSummary(salesOpen)).toBe('Sales are still open, so these numbers will change until the event ends.')
    expect(statusSummary(waitingForPayout)).toBe('The event has ended. HåfaPass sends your bank transfer within 2–3 business days, by Feb 3, 2027.')
  })

  it('tells door staff that finances are not part of their role', async () => {
    apiClient.get.mockRejectedValue({ response: { status: 403 } })
    mount()
    expect(await screen.findByText('Finances aren’t part of your role')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Download CSV' })).not.toBeInTheDocument()
  })

  it('explains organizer-paid fees: count, rate, agreed day, deduction and invoice', async () => {
    respondWith({ ...reserveHeld, organizer_fees: {
      terms_revision: 'copa-2027-terms-2026-12-04', timezone: 'Pacific/Guam', assessment_current: true,
      lines: [
        { key: 'cash_ticket_fee', label: 'Cash ticket fee', charged_cents: 40000, gross_cents: 40000, credited_cents: 0, units: 800, rate_cents: 50 },
        { key: 'assisted_day', label: 'Event support package', charged_cents: 45000, gross_cents: 45000, credited_cents: 0, units: 1, rate_cents: 45000, dates: ['2027-01-30'] },
      ],
      totals: { charged_cents: 85000, credited_cents: 0, net_charged_cents: 85000, deducted_cents: 60000, collected_cents: 0, invoiced_cents: 25000, invoice_voided_cents: 0, invoice_paid_cents: 0, invoice_open_cents: 25000, due_cents: 25000, uninvoiced_due_cents: 0 },
      invoices: [{ reference: 'INV-2027-001', due_on: '2027-02-16', amount_cents: 25000, open_cents: 25000 }],
    } })
    mount()
    const fees = within(await screen.findByTestId('statement-organizer-fees'))
    expect(fees.getByText('Cash ticket fee: 800 × $0.50').closest('div')).toHaveTextContent('$400.00')
    expect(fees.getByText('Agreed event days: Jan 30, 2027')).toBeInTheDocument()
    expect(fees.getByTestId('organizer-fees-charged')).toHaveTextContent('Fees charged$850.00')
    expect(fees.getByText('Taken from your card-sale proceeds').closest('div')).toHaveTextContent('−$600.00')
    expect(fees.getByTestId('organizer-fee-invoice-INV-2027-001')).toHaveTextContent('Open on invoice INV-2027-001Due Feb 16, 2027$250.00')
    expect(fees.getByTestId('organizer-fees-due')).toHaveTextContent('Still dueIncludes $250.00 on an invoice$250.00')
  })

  // A routine return after settlement: 4 tickets charged, 1 returned. The
  // line is already net of the credit, so no separate Credits row subtracts
  // it again, and every invoice is listed with its own amount and date.
  it('shows each credit once and every open invoice, so the fee section adds up', async () => {
    const lines = [
      { key: 'cash_ticket_fee', label: 'Cash ticket fee', charged_cents: 150, gross_cents: 200, credited_cents: 50, units: 3, rate_cents: 50 },
      { key: 'assisted_day', label: 'Event support package', charged_cents: 40000, gross_cents: 45000, credited_cents: 5000, units: 1, rate_cents: 45000, dates: ['2027-01-30'] },
    ]
    const totals = { charged_cents: 45200, credited_cents: 5050, net_charged_cents: 40150, deducted_cents: 0, collected_cents: 10000, invoiced_cents: 45200, invoice_voided_cents: 5250, invoice_paid_cents: 10000, invoice_open_cents: 29950, due_cents: 30150, uninvoiced_due_cents: 200 }
    const invoices = [
      { reference: 'INV-2027-001', due_on: '2027-02-16', amount_cents: 40000, open_cents: 24950 },
      { reference: 'INV-2027-002', due_on: '2027-02-20', amount_cents: 5200, open_cents: 5000 },
    ]
    respondWith({ ...reserveHeld, organizer_fees: { terms_revision: 'copa-2027-terms-2026-12-04', timezone: 'Pacific/Guam', assessment_current: true, lines, totals, invoices } })
    mount()
    const fees = within(await screen.findByTestId('statement-organizer-fees'))
    expect(fees.queryByText('Credits')).not.toBeInTheDocument()
    expect(fees.getByTestId('organizer-fee-line-cash_ticket_fee')).toHaveTextContent('Cash ticket fee: 3 × $0.50')
    expect(fees.getByTestId('organizer-fee-line-cash_ticket_fee')).toHaveTextContent('$2.00 charged, $0.50 credited$1.50')
    expect(fees.getByTestId('organizer-fees-charged')).toHaveTextContent('Fees charged$452.00 charged, $50.50 credited$401.50')
    expect(fees.getByTestId('organizer-fees-collected')).toHaveTextContent('−$100.00')
    expect(fees.getByTestId('organizer-fees-due')).toHaveTextContent('Still dueIncludes $299.50 on invoices$301.50')
    expect(fees.getByTestId('organizer-fee-invoice-INV-2027-001')).toHaveTextContent('Due Feb 16, 2027$249.50')
    expect(fees.getByTestId('organizer-fee-invoice-INV-2027-002')).toHaveTextContent('Due Feb 20, 2027$50.00')
    const invoiceBlock = within(fees.getByTestId('organizer-fee-invoices'))
    expect(invoiceBlock.getByText('Invoice withdrawn').closest('div')).toHaveTextContent('−$52.50')
    expect(invoiceBlock.getByText('Paid on invoices').closest('div')).toHaveTextContent('−$100.00')
    expect(invoiceBlock.getByText('Open on invoices').closest('div')).toHaveTextContent('$299.50')
    // The figures shown reconcile the same way the API and CSV do.
    expect(lines.reduce((sum, line) => sum + line.charged_cents, 0)).toBe(totals.net_charged_cents)
    expect(totals.net_charged_cents - totals.deducted_cents - totals.collected_cents).toBe(totals.due_cents)
    expect(totals.invoiced_cents - totals.invoice_voided_cents - totals.invoice_paid_cents).toBe(invoices.reduce((sum, invoice) => sum + invoice.open_cents, 0))
  })

  it('does not say nothing is owed while organizer fees are still due', () => {
    const closed = { ...finalNegative, status: 'final', totals: { ...finalNegative.totals, still_to_come_cents: 0, transferred_cents: 0 } }
    expect(statusSummary(closed)).toBe('This event is closed. Nothing is owed.')
    expect(statusSummary({ ...closed, organizer_fees: { totals: { due_cents: 45000 } } }))
      .toBe('This event is closed and no payout is due. $450.00 in HåfaPass organizer fees is still due; see below.')
    expect(statusSummary({ ...closed, totals: { ...closed.totals, transferred_cents: 1000 }, organizer_fees: { totals: { due_cents: 400 } } }))
      .toBe('Your payouts for this event are complete: $10.00 in total. $4.00 in HåfaPass organizer fees is still due; see below.')
    // Charged $4.00, paid $5.00 directly.
    expect(statusSummary({ ...closed, organizer_fees: { totals: { due_cents: -100 } } }))
      .toBe('This event is closed and no payout is due. HåfaPass owes you $1.00 in overpaid organizer fees; see below.')
    expect(statusSummary({ ...closed, organizer_fees: { totals: { due_cents: 0 } } })).toBe('This event is closed. Nothing is owed.')
  })

  it('shows no organizer fee section without an active agreement', async () => {
    respondWith(reserveHeld)
    mount()
    await screen.findByTestId('statement-status')
    expect(screen.queryByTestId('statement-organizer-fees')).not.toBeInTheDocument()
  })

  it('warns instead of hiding a statement that does not add up', async () => {
    respondWith({ ...reserveHeld, reconciles: false, difference_cents: 1 })
    mount()
    expect(await screen.findByRole('alert')).toHaveTextContent('off by $0.01')
  })
})
