import { useState } from 'react'
import { Link, useParams } from 'react-router-dom'
import { AlertTriangle, Loader2 } from 'lucide-react'
import apiClient from '../../api/client'
import AdminLayout from './AdminLayout'
import AdminSessionGate from './AdminSessionGate'
import { errorMessage, formatDateTime, money, useAdminList } from './adminOperations'
import { formatDay } from '../../utils/payoutStatement'
import { toEventLocalInput } from '../../utils/eventTime'

// Admin → Payouts → Due → Organizer fees for one event: the 50¢ cash ticket
// fee and assisted event days. Off until an agreement is activated. Every
// figure comes from the API's fee entries; this page only formats them and
// sends finance's actions, which the API rechecks under its locks. Finance and
// the organizer workspace are English-only until the translation work lands.

const LINE_LABELS = { cash_ticket_fee: 'Cash ticket fee', assisted_day: 'Event support package' }
const ENTRY_LABELS = {
  charge: 'Charged', credit: 'Credited', deduction: 'Deducted from card proceeds', deduction_reversal: 'Returned to card proceeds',
  collection: 'Paid outside HåfaPass', collection_refund: 'Payment handed back', invoice: 'Invoiced', invoice_void: 'Invoice withdrawn',
}

const toCents = value => (/^\d+(\.\d{1,2})?$/.test(String(value).trim()) ? Math.round(Number(String(value).trim()) * 100) : null)
// The request each form sends. A reset compares these, not the raw forms, so a
// whitespace-only edit made while the request was pending still counts as what
// was sent, while an edit that changes the request is kept.
const paymentBodyOf = form => ({ amount_cents: toCents(form.amount), reference: form.reference.trim(), balance_adjustment_id: form.adjustment.trim() || undefined, invoice_reference: form.invoice || undefined })
const voidBodyOf = form => ({ amount_cents: toCents(form.amount), reason: form.reason.trim(), invoice_reference: form.invoice || undefined })
const correctionBodyOf = form => ({ kind: form.kind, line: form.kind === 'collection_refund' ? undefined : form.line, amount_cents: toCents(form.amount), reason: form.reason.trim() })
const sameRequest = (current, sent) => JSON.stringify(current) === JSON.stringify(sent)
const newKey = () => window.crypto.randomUUID()

// One idempotency key per submission: a retry of the same fields (after a
// lost response) reuses it, so the API replays instead of posting twice.
// Changed fields or a confirmed write get a new key.
function useSubmissionKey() {
  const [pending, setPending] = useState(null)
  return {
    keyFor: body => {
      const signature = JSON.stringify(body)
      if (pending?.signature === signature) return pending.key
      const key = newKey()
      setPending({ signature, key })
      return key
    },
    done: () => setPending(null),
  }
}

export default function AdminOrganizerFeesPage() {
  const { eventId } = useParams()
  return <AdminSessionGate resourcePath={`/admin/payouts/organizer-fees/${eventId}`} Session={OrganizerFeesSession} />
}

function OrganizerFeesSession({ identity, resourcePath }) {
  const { eventId } = useParams()
  const account = useAdminList(identity, resourcePath, `/admin/organizer_fees/${eventId}`, {})
  const [notice, setNotice] = useState('')
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  // The account a write returned, shown until the reload after it lands, so a
  // failed reload never leaves the page showing the state before the write.
  const [written, setWritten] = useState(null)
  const data = written && written.base === account.data ? written.data : account.data

  const send = async (method, path, body, success, headers) => {
    const request = account.beginRequest()
    if (!request) return false
    setBusy(true); setError(''); setNotice('')
    try {
      const response = await apiClient[method](`/admin/organizer_fees/${eventId}${path}`, body, headers ? { ...request.config, headers } : request.config)
      if (request.current()) {
        if (response?.data?.event) setWritten({ data: response.data, base: account.data })
        setNotice(success)
        account.reload()
      }
      return true
    } catch (failure) {
      if (request.current() && !request.handleError(failure)) setError(errorMessage(failure, 'That step did not complete. Check your connection and try again.'))
      return false
    } finally { request.release(); setBusy(false) }
  }

  if (account.loading && !data) return <AdminLayout><div className="flex justify-center py-12"><Loader2 aria-label="Loading" className="h-6 w-6 animate-spin text-brand-500" /></div></AdminLayout>
  if (account.error && !data) return <AdminLayout><div role="alert" className="p-5 text-sm text-red-700">The organizer fees could not be loaded. <button type="button" onClick={account.reload} className="min-h-11 rounded px-2 font-semibold underline">Try again</button></div></AdminLayout>

  const currency = 'usd'
  const { event, agreement, totals } = data
  const active = agreement?.status === 'active'
  return (
    <AdminLayout>
      <Link to="/admin/payouts?view=due" className="text-sm font-semibold text-brand-800 underline underline-offset-2">Back to payouts due</Link>
      <header className="mt-3 mb-5">
        <h1 className="text-xl font-bold text-neutral-950 [overflow-wrap:anywhere]">Organizer fees · {event.title}</h1>
        <p className="text-sm text-content-muted [overflow-wrap:anywhere]">{event.organization_name} · {event.status} · {event.timezone} time</p>
      </header>
      {notice && <p role="status" className="mb-4 rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900">{notice}</p>}
      {account.error && <p role="alert" className="mb-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">The latest organizer fees could not be loaded; this page may be out of date. <button type="button" onClick={account.reload} className="min-h-11 rounded px-2 font-semibold underline">Try again</button></p>}
      {error && <p role="alert" className="mb-4 rounded-xl border border-red-200 bg-red-50 p-3 text-sm text-red-800">{error}</p>}

      <section aria-labelledby="fee-status" className={`mb-5 rounded-2xl p-4 ring-1 ${active ? 'bg-brand-50 text-brand-950 ring-brand-200' : 'bg-neutral-100 text-neutral-800 ring-neutral-200'}`}>
        <h2 id="fee-status" className="font-semibold">{active ? 'Active: organizer fees apply to this event' : agreement ? 'Draft: nothing is charged until activation' : 'Off: nothing is charged'}</h2>
        <p className="mt-1 text-sm">Card and phone checkout keeps the buyer-paid 5% + $1. Free, roster, comp and guest-list tickets are $0. Cash collected at the door stays with the organizer.</p>
      </section>

      {active ? <AgreementSummary agreement={agreement} currency={currency} /> : <AgreementForm key={`${agreement?.id || 'new'}:${agreement?.revision || ''}`} agreement={agreement} event={event} busy={busy} send={send} />}

      {data.chargeable && <>
        <CountPanel data={data} currency={currency} busy={busy} send={send} />
        <section aria-labelledby="fee-account" className="mb-5 card p-5">
          <h2 id="fee-account" className="text-base font-semibold text-neutral-950">Fee account</h2>
          <dl className="mt-3 grid grid-cols-2 gap-x-4 gap-y-2 text-sm sm:grid-cols-4">
            <Figure label="Charged" value={money(totals.charged_cents, currency)} />
            <Figure label="Credited" value={money(totals.credited_cents, currency)} />
            <Figure label="Deducted from card proceeds" value={money(totals.deducted_cents, currency)} />
            <Figure label="Paid outside HåfaPass" value={money(totals.collected_cents, currency)} />
            <Figure label="Invoiced" value={money(totals.invoiced_cents, currency)} />
            <Figure label="Open on invoices" value={money(totals.invoice_open_cents, currency)} />
            <Figure label="Still due" value={money(totals.due_cents, currency)} strong />
            <Figure label="Due and not invoiced" value={money(totals.uninvoiced_due_cents, currency)} />
          </dl>
          {(data.invoices || []).some(invoice => invoice.open_cents > 0) && <ul className="mt-3 space-y-1 text-sm" aria-label="Open invoices">
            {data.invoices.filter(invoice => invoice.open_cents > 0).map(invoice => <li key={invoice.reference} className="flex justify-between gap-4"><span className="[overflow-wrap:anywhere]">Invoice {invoice.reference} · due {formatDay(invoice.due_on)}</span><span className="tabular-nums font-medium">{money(invoice.open_cents, currency)} open of {money(invoice.amount_cents, currency)}</span></li>)}
          </ul>}
          {data.payout_blocker && <p className="mt-3 flex items-start gap-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950"><AlertTriangle aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />{data.payout_blocker}. Payouts for this event wait until fees are settled.</p>}
          <div className="mt-4 flex flex-wrap gap-2">
            <button type="button" disabled={busy || data.blockers.length > 0} onClick={() => send('post', '/settle', {}, 'Organizer fees settled. Finalize a new statement before requesting the payout.')} className="btn-primary !px-4 !py-2 text-sm">Settle organizer fees</button>
          </div>
          <p className="mt-2 text-xs text-content-muted">Settling records the current count and deducts what is due from this event's card proceeds, after the reserve and any transfers. It moves no money.</p>
        </section>
        <FinanceActions data={data} busy={busy} send={send} currency={currency} />
      </>}
      {agreement && !data.chargeable && <CollectionForm busy={busy} send={send} invoices={[]} hint="Record fees settled by hand before activation, so activation cannot charge them again." />}
      <EntriesTable entries={data.entries} currency={currency} />
    </AdminLayout>
  )
}

function Figure({ label, value, strong = false }) {
  return <div><dt className="text-xs text-content-muted">{label}</dt><dd className={`tabular-nums ${strong ? 'text-base font-bold text-neutral-950' : 'font-medium text-neutral-900'}`}>{value}</dd></div>
}

function AgreementSummary({ agreement, currency }) {
  return <section aria-labelledby="fee-agreement" className="mb-5 card p-5 text-sm">
    <h2 id="fee-agreement" className="text-base font-semibold text-neutral-950">Agreement (frozen)</h2>
    <dl className="mt-3 grid grid-cols-1 gap-2 sm:grid-cols-2">
      <div><dt className="text-xs text-content-muted">Terms revision</dt><dd className="[overflow-wrap:anywhere]">{agreement.terms_revision}</dd></div>
      <div><dt className="text-xs text-content-muted">Rates</dt><dd>{money(agreement.cash_ticket_fee_cents, currency)} per paid cash ticket · {money(agreement.assisted_day_rate_cents, currency)} per assisted day · invoices due in {agreement.invoice_due_days} days</dd></div>
      <div><dt className="text-xs text-content-muted">Covered sales</dt><dd>{formatDateTime(agreement.covered_sales_starts_at)} to {formatDateTime(agreement.covered_sales_ends_at)}</dd></div>
      <div><dt className="text-xs text-content-muted">Assisted days</dt><dd>{agreement.assisted_days.length ? agreement.assisted_days.map(formatDay).join(', ') : 'None'}</dd></div>
      <div><dt className="text-xs text-content-muted">Organizer assent</dt><dd className="[overflow-wrap:anywhere]">{formatDateTime(agreement.organizer_assent_at)} · {agreement.organizer_assent_reference}</dd></div>
      <div><dt className="text-xs text-content-muted">Activation approval</dt><dd className="[overflow-wrap:anywhere]">{formatDateTime(agreement.activation_approved_at)} · {agreement.activation_approval_reference} · recorded by {agreement.activation_approved_by}</dd></div>
    </dl>
    <p className="mt-3 text-xs text-content-muted">An active agreement cannot be edited. Use a correction below for any change, so covered sales and finalized statements are never restated.</p>
  </section>
}

function AgreementForm({ agreement, event, busy, send }) {
  const zone = event.timezone
  const [saved] = useState(() => ({
    terms_revision: agreement?.terms_revision || '',
    covered_sales_starts_at: toEventLocalInput(agreement?.covered_sales_starts_at, zone),
    covered_sales_ends_at: toEventLocalInput(agreement?.covered_sales_ends_at, zone),
    organizer_assent_at: toEventLocalInput(agreement?.organizer_assent_at, zone),
    organizer_assent_reference: agreement?.organizer_assent_reference || '',
    assisted_days: (agreement?.assisted_days || []).join(', '),
    cash_fee: ((agreement?.cash_ticket_fee_cents ?? 50) / 100).toFixed(2),
    day_rate: ((agreement?.assisted_day_rate_cents ?? 45000) / 100).toFixed(2),
  }))
  const [form, setForm] = useState(saved)
  // Activation freezes the saved draft, so it waits until what the form shows
  // is what was saved.
  const dirty = Object.keys(saved).some(name => (['cash_fee', 'day_rate'].includes(name) ? toCents(form[name]) !== toCents(saved[name]) : form[name] !== saved[name]))
  const [approval, setApproval] = useState('')
  const [localError, setLocalError] = useState('')
  const field = name => ({ value: form[name], onChange: changed => setForm(previous => ({ ...previous, [name]: changed.target.value })) })
  const save = async submitted => {
    submitted.preventDefault()
    const cash = toCents(form.cash_fee)
    const day = toCents(form.day_rate)
    if (cash === null || day === null) { setLocalError('Enter the rates in dollars and cents.'); return }
    setLocalError('')
    await send('put', '/agreement', { agreement: {
      terms_revision: form.terms_revision, covered_sales_starts_at: form.covered_sales_starts_at,
      covered_sales_ends_at: form.covered_sales_ends_at, organizer_assent_at: form.organizer_assent_at,
      organizer_assent_reference: form.organizer_assent_reference, cash_ticket_fee_cents: cash, assisted_day_rate_cents: day,
      assisted_days: form.assisted_days.split(/[\s,]+/).filter(Boolean),
    } }, 'Draft saved. Nothing is charged until the agreement is activated.')
  }
  const activate = () => send('post', '/activate', { approval_reference: approval, reviewed_revision: agreement.revision }, 'Agreement activated. It is now frozen.')
  return <section aria-labelledby="fee-agreement" className="mb-5 card p-5">
    <h2 id="fee-agreement" className="text-base font-semibold text-neutral-950">Agreement</h2>
    <p className="mt-1 text-sm text-content-muted">Record what the organizer agreed to in writing. Dates and times are in {zone} time. Assisted days must be the event's own dates ({event.starts_on}{event.ends_on && event.ends_on !== event.starts_on ? ` to ${event.ends_on}` : ''}).</p>
    <form noValidate onSubmit={save} className="mt-4 grid grid-cols-1 gap-3 sm:grid-cols-2">
      <label className="block text-sm font-medium">Approved terms revision<input {...field('terms_revision')} maxLength={200} className="input mt-1" /></label>
      <label className="block text-sm font-medium">Assisted days (YYYY-MM-DD, comma separated)<input {...field('assisted_days')} placeholder="2027-01-30" className="input mt-1" /></label>
      <label className="block text-sm font-medium">Covered sales from<input type="datetime-local" {...field('covered_sales_starts_at')} className="input mt-1" /></label>
      <label className="block text-sm font-medium">Covered sales until<input type="datetime-local" {...field('covered_sales_ends_at')} className="input mt-1" /></label>
      {agreement && !agreement.organizer_assent_at && <p className="text-sm text-amber-900 sm:col-span-2">No organizer assent is on record for these terms. Changing a term clears earlier assent; record the organizer's written assent to the terms as saved.</p>}
      <label className="block text-sm font-medium">Organizer assent received<input type="datetime-local" {...field('organizer_assent_at')} className="input mt-1" /></label>
      <label className="block text-sm font-medium">Where the written assent is<input {...field('organizer_assent_reference')} maxLength={1000} placeholder="Reply email from the organizer, date" className="input mt-1" /></label>
      <label className="block text-sm font-medium">Fee per paid cash ticket ($)<input type="number" inputMode="decimal" min="0" step="0.01" {...field('cash_fee')} className="input mt-1" /></label>
      <label className="block text-sm font-medium">Fee per assisted day ($)<input type="number" inputMode="decimal" min="0" step="0.01" {...field('day_rate')} className="input mt-1" /></label>
      {localError && <p role="alert" className="text-sm text-red-800 sm:col-span-2">{localError}</p>}
      <div className="sm:col-span-2"><button type="submit" disabled={busy} className="btn-secondary !px-4 !py-2 text-sm">Save draft</button></div>
    </form>
    {agreement && <div className="mt-5 border-t border-neutral-200 pt-4">
      <h3 className="text-sm font-semibold text-neutral-950">Activate</h3>
      <p className="mt-1 text-sm text-content-muted">Activation needs the platform approver's separate written approval. Once active, this agreement is frozen and its fees apply to covered cash sales.</p>
      <label className="mt-3 block text-sm font-medium">Where the activation approval is<input value={approval} onChange={changed => setApproval(changed.target.value)} maxLength={1000} placeholder="Approval email, date" className="input mt-1" /></label>
      {dirty && <p className="mt-2 text-sm text-amber-900">Save the draft before activating. Activation applies the saved terms, not unsaved edits.</p>}
      <button type="button" disabled={busy || dirty || approval.trim().length < 10} onClick={activate} className="btn-primary mt-3 !px-4 !py-2 text-sm">Activate organizer fees</button>
    </div>}
  </section>
}

function CountPanel({ data, currency, busy, send }) {
  const { count, lines, blockers } = data
  return <section aria-labelledby="fee-count" className="mb-5 card p-5 text-sm">
    <h2 id="fee-count" className="text-base font-semibold text-neutral-950">What counts now</h2>
    <ul className="mt-2 space-y-1">
      {lines.map(line => <li key={line.key} className="flex justify-between gap-4"><span>{LINE_LABELS[line.key]}: {line.units} × {money(line.rate_cents, currency)}{line.dates ? ` (${line.dates.map(formatDay).join(', ')})` : ''}</span><span className="tabular-nums font-medium">{money(line.charged_cents, currency)} recorded</span></li>)}
    </ul>
    <p className="mt-2 text-content-muted">{count.units} paid cash {count.units === 1 ? 'ticket counts' : 'tickets count'} now: {money(data.targets.cash_ticket_fee, currency)} cash ticket fee, {money(data.targets.assisted_day, currency)} event support package.{data.assessment_current ? '' : ' This differs from what was last settled.'}</p>
    {blockers.length > 0 && <div role="alert" className="mt-3 rounded-lg bg-red-50 p-3 text-red-900">
      <p className="font-semibold">Resolve before settling</p>
      <ul className="mt-1 list-disc pl-5">{blockers.map(blocker => <li key={blocker}>{blocker}</li>)}</ul>
      {count.amount_only_returns.length > 0 && <p className="mt-2">Amount-only cash returns: {count.amount_only_returns.map(item => `order ${item.order_id} (${money(item.amount_cents, currency)})`).join(', ')}. These name no tickets, so they are neither counted nor excluded until finance reconciles them.</p>}
    </div>}
    {count.amount_only_returns.map(item => <ReturnReconciliation key={item.refund_id} item={item} currency={currency} busy={busy} send={send} />)}
    {(count.reconciled_returns || []).map(item => <ReturnReconciliation key={`${item.refund_id}:${item.reconciliation_id}`} item={item} currency={currency} busy={busy} send={send} />)}
  </section>
}

// Finance's audited answer for one amount-only cash return: how many paid
// tickets it covered. A recorded answer is never edited; a wrong count is
// corrected by a new decision that replaces it, and both stay in the record.
function ReturnReconciliation({ item, currency, busy, send }) {
  const [units, setUnits] = useState('')
  const [reason, setReason] = useState('')
  const correcting = item.reconciliation_id != null
  const body = { refund_id: item.refund_id, excluded_units: Number(units.trim()), reason: reason.trim(), ...(correcting ? { replaces_reconciliation_id: item.reconciliation_id } : {}) }
  return <div className="mt-3 rounded-lg border border-neutral-200 p-3" data-testid={`return-${item.refund_id}`}>
    <p className="font-medium">Order {item.order_id}: {money(item.amount_cents, currency)} returned in cash{item.returned_at ? ` on ${formatDateTime(item.returned_at)}` : ''}</p>
    {correcting && <p className="text-content-muted">Recorded: {item.excluded_units} {item.excluded_units === 1 ? 'ticket' : 'tickets'}. Correct it only with new evidence; the next settlement charges or credits the difference.</p>}
    <div className="mt-2 grid grid-cols-1 gap-3 sm:grid-cols-3">
      <label className="block font-medium">Tickets this return covered<input type="number" inputMode="numeric" min="0" step="1" value={units} onChange={changed => setUnits(changed.target.value)} className="input mt-1" /></label>
      <label className="block font-medium sm:col-span-2">Evidence (drawer note, receipt)<input value={reason} onChange={changed => setReason(changed.target.value)} maxLength={1000} className="input mt-1" /></label>
    </div>
    <button type="button" disabled={busy || !/^\d+$/.test(units.trim()) || reason.trim().length < 10} onClick={() => send('post', '/return_reconciliations', body, correcting ? `Ticket count on order ${item.order_id} corrected.` : `Return on order ${item.order_id} reconciled.`)} className="btn-secondary mt-2 !px-4 !py-2 text-sm">{correcting ? 'Correct ticket count' : 'Record ticket count'}</button>
  </div>
}

function FinanceActions({ data, busy, send, currency }) {
  const [invoiceNumber, setInvoiceNumber] = useState('')
  const [correction, setCorrection] = useState({ kind: 'credit', line: 'cash_ticket_fee', amount: '', reason: '' })
  const [voidForm, setVoidForm] = useState({ amount: '', reason: '', invoice: '' })
  const voidKey = useSubmissionKey()
  const correctionKey = useSubmissionKey()
  const { totals } = data
  const openInvoices = (data.invoices || []).filter(invoice => invoice.open_cents > 0)
  const correctionCents = toCents(correction.amount)
  const voidCents = toCents(voidForm.amount)
  const voidBody = voidBodyOf(voidForm)
  const correctionBody = correctionBodyOf(correction)
  // A confirmed write clears its form, so a second click cannot post the same
  // amount again under a fresh idempotency key. Edits typed while the request
  // was pending are kept: reset only clears a form whose request is still the
  // one that was sent.
  const keyed = async (submission, path, body, success, reset) => {
    if (await send('post', path, body, success, { 'Idempotency-Key': submission.keyFor(body) })) {
      submission.done()
      reset()
    }
  }
  // Cleared once recorded, so a later remainder is not sent under the old
  // number, which the API would answer as a replay of the first invoice.
  const recordInvoice = async () => {
    const sent = invoiceNumber
    if (await send('post', '/invoice', { invoice_reference: sent.trim() }, `Invoice ${sent.trim()} recorded.`)) {
      setInvoiceNumber(current => (current === sent ? '' : current))
    }
  }
  return <section aria-labelledby="fee-actions" className="mb-5 card p-5 text-sm">
    <h2 id="fee-actions" className="text-base font-semibold text-neutral-950">Invoices, payments and corrections</h2>
    <div className="mt-3 grid grid-cols-1 gap-5 lg:grid-cols-2">
      <div>
        <h3 className="font-semibold">Invoice the remainder</h3>
        <p className="mt-1 text-content-muted">For fees card proceeds could not cover ({money(totals.uninvoiced_due_cents, currency)}). Due in {data.agreement.invoice_due_days} days. An invoiced amount is never deducted from a later payout.</p>
        <label className="mt-2 block font-medium">Invoice number<input value={invoiceNumber} onChange={changed => setInvoiceNumber(changed.target.value)} maxLength={100} className="input mt-1" /></label>
        <button type="button" disabled={busy || totals.uninvoiced_due_cents <= 0 || invoiceNumber.trim().length < 3} onClick={recordInvoice} className="btn-secondary mt-2 !px-4 !py-2 text-sm">Record invoice</button>
        {totals.invoice_open_cents > 0 && <div className="mt-4">
          <h3 className="font-semibold">Withdraw part of an invoice</h3>
          <InvoiceChoice invoices={openInvoices} value={voidForm.invoice} onChange={invoice => setVoidForm(previous => ({ ...previous, invoice }))} currency={currency} />
          <label className="mt-2 block font-medium">Amount ($)<input type="number" inputMode="decimal" min="0.01" step="0.01" value={voidForm.amount} onChange={changed => setVoidForm(previous => ({ ...previous, amount: changed.target.value }))} className="input mt-1" /></label>
          <label className="mt-2 block font-medium">Reason<input value={voidForm.reason} onChange={changed => setVoidForm(previous => ({ ...previous, reason: changed.target.value }))} maxLength={1000} className="input mt-1" /></label>
          <button type="button" disabled={busy || !voidCents || voidForm.reason.trim().length < 10} onClick={() => { keyed(voidKey, '/void_invoice', voidBody, 'Invoice reduced.', () => setVoidForm(current => (sameRequest(voidBodyOf(current), voidBody) ? { amount: '', reason: '', invoice: '' } : current))) }} className="btn-secondary mt-2 !px-4 !py-2 text-sm">Withdraw</button>
        </div>}
      </div>
      <CollectionForm busy={busy} send={send} invoices={openInvoices} currency={currency} hint="An invoice payment or a manual settlement. Cite the manual debit if one already took it from this event." embedded />
      <div className="lg:col-span-2">
        <h3 className="font-semibold">Audited correction</h3>
        <div className="mt-2 grid grid-cols-1 gap-3 sm:grid-cols-4">
          <label className="block font-medium">Type<select value={correction.kind} onChange={changed => setCorrection(previous => ({ ...previous, kind: changed.target.value }))} className="input mt-1">
            <option value="credit">Credit</option><option value="charge">Extra charge</option><option value="collection_refund">Hand back a payment</option>
          </select></label>
          {correction.kind !== 'collection_refund' && <label className="block font-medium">Line<select value={correction.line} onChange={changed => setCorrection(previous => ({ ...previous, line: changed.target.value }))} className="input mt-1">
            <option value="cash_ticket_fee">Cash ticket fee</option><option value="assisted_day">Event support package</option>
          </select></label>}
          <label className="block font-medium">Amount ($)<input type="number" inputMode="decimal" min="0.01" step="0.01" value={correction.amount} onChange={changed => setCorrection(previous => ({ ...previous, amount: changed.target.value }))} className="input mt-1" /></label>
          <label className="block font-medium">Reason<input value={correction.reason} onChange={changed => setCorrection(previous => ({ ...previous, reason: changed.target.value }))} maxLength={1000} className="input mt-1" /></label>
        </div>
        <button type="button" disabled={busy || !correctionCents || correction.reason.trim().length < 10} onClick={() => { keyed(correctionKey, '/corrections', correctionBody, 'Correction recorded.', () => setCorrection(current => (sameRequest(correctionBodyOf(current), correctionBody) ? { ...current, amount: '', reason: '' } : current))) }} className="btn-secondary mt-2 !px-4 !py-2 text-sm">Record correction</button>
      </div>
    </div>
  </section>
}

// Which open invoice a withdrawal or payment is for. Left on "oldest first",
// the API applies it to the oldest open invoices.
function InvoiceChoice({ invoices, value, onChange, currency }) {
  if (invoices.length === 0) return null
  return <label className="mt-2 block font-medium">Invoice<select value={value} onChange={changed => onChange(changed.target.value)} className="input mt-1">
    <option value="">Oldest open invoice first</option>
    {invoices.map(invoice => <option key={invoice.reference} value={invoice.reference}>{invoice.reference} ({money(invoice.open_cents, currency)} open, due {formatDay(invoice.due_on)})</option>)}
  </select></label>
}

function CollectionForm({ busy, send, hint, invoices, currency = 'usd', embedded = false }) {
  const [form, setForm] = useState({ amount: '', reference: '', adjustment: '', invoice: '' })
  const submission = useSubmissionKey()
  const cents = toCents(form.amount)
  const payload = paymentBodyOf(form)
  // A confirmed write clears the form unless its request changed while pending.
  const record = async () => {
    if (await send('post', '/collections', payload, 'Payment recorded.', { 'Idempotency-Key': submission.keyFor(payload) })) {
      submission.done()
      setForm(current => (sameRequest(paymentBodyOf(current), payload) ? { amount: '', reference: '', adjustment: '', invoice: '' } : current))
    }
  }
  const body = <>
    <h3 className="font-semibold">Record a payment made outside HåfaPass</h3>
    <p className="mt-1 text-content-muted">{hint}</p>
    <InvoiceChoice invoices={invoices} value={form.invoice} onChange={invoice => setForm(previous => ({ ...previous, invoice }))} currency={currency} />
    <label className="mt-2 block font-medium">Amount ($)<input type="number" inputMode="decimal" min="0.01" step="0.01" value={form.amount} onChange={changed => setForm(previous => ({ ...previous, amount: changed.target.value }))} className="input mt-1" /></label>
    <label className="mt-2 block font-medium">Reference (check number, receipt)<input value={form.reference} onChange={changed => setForm(previous => ({ ...previous, reference: changed.target.value }))} maxLength={200} className="input mt-1" /></label>
    <label className="mt-2 block font-medium">Manual debit adjustment ID (optional)<input inputMode="numeric" value={form.adjustment} onChange={changed => setForm(previous => ({ ...previous, adjustment: changed.target.value }))} className="input mt-1" /></label>
    <button type="button" disabled={busy || !cents || form.reference.trim().length < 3} onClick={record} className="btn-secondary mt-2 !px-4 !py-2 text-sm">Record payment</button>
  </>
  return embedded ? <div>{body}</div> : <section className="mb-5 card p-5 text-sm">{body}</section>
}

function EntriesTable({ entries, currency }) {
  if (!entries.length) return null
  return <section aria-labelledby="fee-entries" className="card p-5 text-sm">
    <h2 id="fee-entries" className="text-base font-semibold text-neutral-950">History</h2>
    <ol className="mt-3 divide-y divide-neutral-100">
      {entries.map(entry => <li key={entry.id} className="flex flex-col gap-1 py-2 sm:flex-row sm:items-baseline sm:justify-between">
        <span className="min-w-0 [overflow-wrap:anywhere]"><span className="font-medium">{ENTRY_LABELS[entry.kind] || entry.kind}{entry.line ? ` · ${LINE_LABELS[entry.line]}` : ''}</span><span className="block text-xs text-content-muted">{entry.reason}{entry.invoice_reference ? ` · Invoice ${entry.invoice_reference}${entry.invoice_due_on ? `, due ${formatDay(entry.invoice_due_on)}` : ''}` : ''}{entry.reference ? ` · ${entry.reference}` : ''} · {formatDateTime(entry.created_at)}{entry.created_by ? ` · ${entry.created_by}` : ''}</span></span>
        <span className="shrink-0 tabular-nums font-medium">{money(entry.amount_cents, currency)}</span>
      </li>)}
    </ol>
  </section>
}
