import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link, useSearchParams } from 'react-router-dom'
import apiClient from '../../api/client'
import { BackLink, PageHeader, WorkspacePage } from '../../components/WorkspacePage'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDateTime, toEventLocalInput } from '../../utils/eventTime'

const PAGE = '/dashboard/sponsors'
const SPONSORS = '/organizer/sponsors'
const PACKAGES = '/organizer/sponsor_packages'
const MAX_COMP_RECIPIENTS = 50
// Definitive refusals: the server issued nothing and this key is spent.
const FINAL_REFUSAL_STATUSES = [400, 403, 404, 422]
const STOCK_FIELDS = [
  ['Held', 'quantity'], ['Assigned', 'guest_quantity'], ['Unassigned', 'remaining_quantity'],
  ['Issued', 'issued_quantity'], ['Returned', 'returned_quantity'], ['Net issued', 'net_issued_quantity'],
  ['Corrected', 'corrected_quantity'], ['Released', 'released_quantity'],
]

function values(event) {
  event.preventDefault()
  return Object.fromEntries(new FormData(event.currentTarget))
}

function Field({ label, children }) {
  return <label className="block min-w-0 text-sm font-medium text-neutral-800">
    <span className="mb-1 block">{label}</span>
    {children}
  </label>
}

function StockCounts({ lines }) {
  return <dl className="grid grid-cols-2 gap-x-3 gap-y-2 sm:grid-cols-4 lg:grid-cols-7">
    {STOCK_FIELDS.map(([label, key]) => <div key={key}>
      <dt className="text-xs text-neutral-600">{label}</dt>
      <dd className="font-semibold tabular-nums">{lines.reduce((sum, line) => sum + line[key], 0)}</dd>
    </div>)}
  </dl>
}

function SponsorForm({ sponsor, busy, mutate, onDone }) {
  const fields = [
    ['name', 'Sponsor name', 160], ['contact_name', 'Contact name', 160],
    ['contact_email', 'Contact email', 255], ['contact_phone', 'Contact phone', 40],
    ['tier', 'Tier', 80], ['agreement_reference', 'Agreement reference', 160],
  ]
  return <form className="card space-y-4 p-4 sm:p-5" onSubmit={event => {
    const data = values(event)
    mutate(sponsor ? 'patch' : 'post', sponsor ? `${SPONSORS}/${sponsor.id}` : SPONSORS, data, response => onDone(response.data))
  }}>
    <h2 className="font-semibold">{sponsor ? 'Edit sponsor' : 'Add sponsor'}</h2>
    <div className="grid gap-3 sm:grid-cols-2">
      {fields.map(([name, label, maxLength]) => <Field key={name} label={label}>
        <input className="input" name={name} defaultValue={sponsor?.[name] ?? ''} maxLength={maxLength}
          type={name === 'contact_email' ? 'email' : name === 'contact_phone' ? 'tel' : 'text'} required={name === 'name'} />
      </Field>)}
    </div>
    <button type="submit" className="btn-primary" disabled={busy}>Save sponsor</button>
  </form>
}

function PackageForm({ data, busy, mutate, onDone }) {
  const [scope, setScope] = useState('')
  const [kind, id] = scope.split('/')
  const zone = data.events.find(event => kind === 'event_id' && String(event.id) === id)?.timezone || DEFAULT_EVENT_TIME_ZONE

  return <form className="card space-y-4 p-4 sm:p-5" onSubmit={event => {
    const { sponsor_id, name, claim_deadline_at, per_claim_cap } = values(event)
    mutate('post', PACKAGES, { sponsor_id, name, claim_deadline_at, per_claim_cap, [kind]: id }, response => onDone(response.data.id))
  }}>
    <h2 className="font-semibold">Create package</h2>
    <div className="grid gap-3 sm:grid-cols-2">
      <Field label="Sponsor">
        <select className="input" name="sponsor_id" required defaultValue="">
          <option value="" disabled>Select a sponsor</option>
          {data.sponsors.filter(sponsor => !sponsor.archived_at).map(sponsor =>
            <option key={sponsor.id} value={sponsor.id}>{sponsor.name}</option>)}
        </select>
      </Field>
      <Field label="Package name"><input name="name" className="input" maxLength={160} required /></Field>
      <Field label="Selling scope">
        <select className="input" value={scope} onChange={event => setScope(event.target.value)} required>
          <option value="" disabled>Select an event or series</option>
          <optgroup label="Standalone event">
            {data.events.map(event => <option key={event.id} value={`event_id/${event.id}`}>{event.name}</option>)}
          </optgroup>
          <optgroup label="Series">
            {data.series.map(series => <option key={series.id} value={`event_series_id/${series.id}`}>{series.name}</option>)}
          </optgroup>
        </select>
      </Field>
      <Field label={`Deadline (${zone})`}><input type="datetime-local" name="claim_deadline_at" className="input" required /></Field>
      <Field label="Per-claim limit (optional)"><input type="number" name="per_claim_cap" className="input" min="1" /></Field>
    </div>
    <button type="submit" className="btn-primary" disabled={busy}>Save package</button>
  </form>
}

function AssignmentEditor({ entry, available, busy, onSave, onCancel }) {
  return <form className="space-y-3 rounded-lg bg-neutral-50 p-3" onSubmit={event => onSave(values(event))}>
    <div className="grid gap-3 sm:grid-cols-2">
      <Field label="Guest name"><input name="guest_name" className="input" defaultValue={entry?.guest_name} required /></Field>
      <Field label="Guest email (optional)"><input type="email" name="guest_email" className="input" defaultValue={entry?.guest_email ?? ''} /></Field>
      <Field label="Guest phone (optional)"><input type="tel" name="guest_phone" className="input" defaultValue={entry?.guest_phone ?? ''} /></Field>
      <Field label="Tickets">
        <input type="number" name="quantity" className="input" min="1" max={Math.min(10, (entry?.quantity ?? 0) + available)}
          defaultValue={entry?.quantity ?? 1} required />
      </Field>
    </div>
    <Field label="Notes (optional)"><input name="notes" className="input" defaultValue={entry?.notes ?? ''} /></Field>
    <div className="flex flex-wrap items-center gap-2">
      <button className="btn-primary" type="submit" disabled={busy}>{entry ? 'Save assignment' : 'Assign tickets'}</button>
      {onCancel && <button className="btn-secondary text-red-700" type="button" disabled={busy}
        onClick={onCancel}>Cancel assignment</button>}
    </div>
  </form>
}

function blankRecipient() {
  return { name: '', email: '', quantity: '1' }
}

// A whole number above zero, in plain decimal or exponent form ("1e1" is 10).
// Blank, fractional, negative and non-numeric entries count as no tickets.
function ticketCount(value) {
  const trimmed = String(value ?? '').trim()
  if (!trimmed) return 0
  const count = Number(trimmed)
  return Number.isInteger(count) && count > 0 ? count : 0
}

// Any outcome that might have committed (no response, timeout, rate limit,
// 5xx or a 409 still in progress) keeps the key so a retry replays it.
function keyIsSpent(error) {
  const status = error.response?.status
  if (FINAL_REFUSAL_STATUSES.includes(status)) return true
  return status === 409 && error.response.data?.recovery_required === false
}

// `unresolved` is the { key, rows } of an earlier attempt whose outcome is
// unknown. The page keeps it per hold, so closing and reopening this form
// retries with the same key and rows instead of issuing a second time.
function CompIssuer({ line, packageData, busy, mutate, onDone, unresolved, onUnresolved }) {
  const [rows, setRowsState] = useState(unresolved?.rows ?? [blankRecipient()])
  const [retrying, setRetrying] = useState(Boolean(unresolved))
  // One key per payload: an uncertain outcome retries with it and the server
  // replays the committed issue. Editing the rows or a definitive refusal
  // starts a new key.
  const requestKey = useRef(unresolved?.key ?? null)
  const forgetAttempt = () => {
    requestKey.current = null
    setRetrying(false)
    onUnresolved(null)
  }
  const setRows = next => {
    if (busy) return
    forgetAttempt()
    setRowsState(next)
  }
  const update = (index, field, value) => setRows(rows.map((row, current) => current === index ? { ...row, [field]: value } : row))
  const total = rows.reduce((sum, row) => sum + ticketCount(row.quantity), 0)

  return <form className="space-y-3 rounded-lg bg-neutral-50 p-3" onSubmit={event => {
    event.preventDefault()
    requestKey.current ||= crypto.randomUUID()
    const sentKey = requestKey.current
    const recipients = rows.map(row => ({
      name: row.name, email: row.email, lines: [{ allocation_id: line.id, quantity: ticketCount(row.quantity) }],
    }))
    mutate('post', `${PACKAGES}/${packageData.id}/comps`, { recipients }, response => {
      forgetAttempt()
      setRowsState([blankRecipient()])
      onDone(response.data)
    }, {
      headers: { 'Idempotency-Key': sentKey },
      onError: error => {
        if (keyIsSpent(error)) return forgetAttempt()
        // Only an attempt the organizer has not edited since is still retryable.
        if (requestKey.current === sentKey) {
          setRetrying(true)
          onUnresolved({ key: sentKey, rows })
        }
      },
    })
  }}>
    <fieldset disabled={busy}>
      <p className="text-sm text-neutral-700">Each guest gets their own $0 order, tickets, waiver links and email after you issue.</p>
      {retrying && <p role="note" className="rounded bg-amber-50 p-2 text-sm text-amber-900">
        The last attempt may not have finished. Issue comps again to retry it safely: the same request is sent, so no guest
        gets a second order. Edit the guests to start a new request instead.
      </p>}
      {rows.map((row, index) => <fieldset key={index} className="grid gap-3 sm:grid-cols-[1fr_1fr_6rem_auto] sm:items-end">
        <legend className="sr-only">Guest {index + 1}</legend>
        <Field label="Guest name"><input className="input" value={row.name} maxLength={160} required
          onChange={event => update(index, 'name', event.target.value)} /></Field>
        <Field label="Guest email"><input className="input" type="email" value={row.email} maxLength={255} required
          onChange={event => update(index, 'email', event.target.value)} /></Field>
        <Field label="Tickets"><input className="input" type="number" min="1" max={Math.min(10, line.remaining_quantity)}
          value={row.quantity} required onChange={event => update(index, 'quantity', event.target.value)} /></Field>
        {rows.length > 1 && <button type="button" className="btn-secondary"
          onClick={() => setRows(rows.filter((_row, current) => current !== index))}>Remove guest {index + 1}</button>}
      </fieldset>)}
      <div className="flex flex-wrap items-center gap-2">
        {rows.length < MAX_COMP_RECIPIENTS && <button type="button" className="btn-secondary"
          onClick={() => setRows([...rows, blankRecipient()])}>Add another guest</button>}
        <button type="submit" className="btn-primary" disabled={total <= 0 || total > line.remaining_quantity}>Issue comps</button>
        <span className="text-sm text-neutral-600">{total} of {line.remaining_quantity} unassigned tickets</span>
      </div>
    </fieldset>
  </form>
}

function CompCorrector({
  ticketId, attendeeName, orderReference, packageData, busy, mutate, onDone, unresolved, onUnresolved, allowNew = true,
}) {
  const [fields, setFieldsState] = useState(unresolved?.fields ?? { name: '', email: '', phone: '' })
  const [retrying, setRetrying] = useState(Boolean(unresolved))
  const requestKey = useRef(unresolved?.key ?? null)
  const forgetAttempt = () => {
    requestKey.current = null
    setRetrying(false)
    onUnresolved(null)
  }
  const setFields = next => {
    if (busy || !allowNew) return
    forgetAttempt()
    setFieldsState(next)
  }
  const update = (field, value) => setFields({ ...fields, [field]: value })

  return <form className="space-y-3 rounded-lg bg-amber-50 p-3" onSubmit={event => {
    event.preventDefault()
    if (busy) return
    requestKey.current ||= crypto.randomUUID()
    const sentKey = requestKey.current
    const data = { name: fields.name, email: fields.email, phone: fields.phone }
    mutate('post', `${PACKAGES}/${packageData.id}/comps/${ticketId}/correct`, data, response => {
      forgetAttempt()
      setFieldsState({ name: '', email: '', phone: '' })
      onDone(response.data)
    }, {
      headers: { 'Idempotency-Key': sentKey },
      onError: error => {
        if (keyIsSpent(error)) return forgetAttempt()
        if (requestKey.current === sentKey) {
          setRetrying(true)
          onUnresolved({ key: sentKey, fields, ticketId, attendeeName, orderReference })
        }
      },
    })
  }}>
    <fieldset disabled={busy}>
      <p className="text-sm text-neutral-700">Replace this comp with a new recipient. The original tickets and links are revoked.</p>
      {retrying && <p role="note" className="rounded bg-amber-50 p-2 text-sm text-amber-900">
        The last attempt may not have finished. Submit again to retry safely.
      </p>}
      <div className="mt-2 grid gap-3 sm:grid-cols-3">
        <Field label="Replacement name"><input className="input" value={fields.name} maxLength={160} required
          readOnly={!allowNew} onChange={event => update('name', event.target.value)} /></Field>
        <Field label="Replacement email"><input className="input" type="email" value={fields.email} maxLength={255} required
          readOnly={!allowNew} onChange={event => update('email', event.target.value)} /></Field>
        <Field label="Phone (optional)"><input className="input" type="tel" value={fields.phone} maxLength={40}
          readOnly={!allowNew} onChange={event => update('phone', event.target.value)} /></Field>
      </div>
      <div className="mt-2 flex flex-wrap items-center gap-2">
        <button type="submit" className="btn-primary">Correct comp</button>
      </div>
    </fieldset>
  </form>
}

function IssuedComps({ orders }) {
  const tickets = orders.reduce((sum, order) => sum + order.ticket_count, 0)
  return <p role="status" className="text-sm text-neutral-800">
    Issued {tickets} comp {tickets === 1 ? 'ticket' : 'tickets'} to {orders.map(order => order.recipient_name).join(', ')}.
    {' '}Each guest will get an email.
  </p>
}

function StockLine({ line, packageData, busy, mutate, unresolvedComps, onUnresolvedComps }) {
  const [editing, setEditing] = useState(null)
  const [issued, setIssued] = useState(null)
  const path = `${PACKAGES}/${packageData.id}/lines/${line.id}`
  const canIssueComps = packageData.comp_issuance_enabled === true && line.can_manage_assignments && line.remaining_quantity > 0
  const available = packageData.accepts_assignments ? line.remaining_quantity : 0
  const hasReportableHistory = line.issued_quantity > 0 || line.released_quantity > 0 ||
    (line.corrected_quantity ?? 0) > 0 || line.guest_quantity > 0 || (line.assignments?.length ?? 0) > 0 ||
    (line.issued_comp_tickets?.length ?? 0) > 0
  const allowUnlink = !hasReportableHistory &&
    !(packageData.state === 'open' && packageData.lines.length === 1) &&
    !(packageData.cutoff && line.quantity > line.issued_quantity + line.released_quantity)

  return <section className="card space-y-4 break-words p-4 sm:p-5">
    <div className="flex flex-wrap items-start justify-between gap-2">
      <div className="min-w-0">
        <h3 className="font-semibold">{line.name}</h3>
        <p className="text-sm text-neutral-600">{line.event_name} · {line.ticket_type_name}</p>
      </div>
      {allowUnlink && <button className="btn-secondary" type="button" disabled={busy}
        onClick={() => mutate('delete', path)}>Unlink hold</button>}
    </div>
    <StockCounts lines={[line]} />
    {line.remaining_quantity > 0 && <form className="flex flex-wrap items-end gap-2"
      onSubmit={event => mutate('post', `${path}/release`, values(event))}>
      <Field label="Unassigned tickets to release">
        <input className="input w-28" name="quantity" type="number" min="1" max={line.remaining_quantity}
          key={line.remaining_quantity} defaultValue={line.remaining_quantity} required />
      </Field>
      <button className="btn-secondary" type="submit" disabled={busy}>Release to sale</button>
    </form>}
    {!!line.assignments?.length && <div className="space-y-2 border-t border-neutral-200 pt-3">
      <h4 className="text-sm font-semibold">Guest assignments</h4>
      <ul className="space-y-2">
        {line.assignments.map(entry => <li key={entry.id} className="space-y-2">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <p className="min-w-0 text-sm">{entry.guest_name} · {entry.quantity} {entry.quantity === 1 ? 'ticket' : 'tickets'}
              {entry.redeemed ? ' · Redeemed' : ''}</p>
            {line.can_manage_assignments && !entry.redeemed && <button type="button" className="btn-secondary"
              disabled={busy} aria-expanded={editing === entry.id}
              onClick={() => setEditing(editing === entry.id ? null : entry.id)}>Edit assignment</button>}
          </div>
          {editing === entry.id && !entry.redeemed && <AssignmentEditor entry={entry} available={available} busy={busy}
            onSave={data => mutate('patch', `${path}/assignments/${entry.id}`, data, () => setEditing(null))}
            onCancel={() => mutate('delete', `${path}/assignments/${entry.id}`, undefined, () => setEditing(null))} />}
        </li>)}
      </ul>
      {line.can_manage_assignments && line.guest_quantity > 0 && <Link
        className="inline-flex min-h-11 items-center font-medium text-brand-700 underline"
        to={`/dashboard/events/${line.event_id}/guest-list`}>Redeem from event guest list</Link>}
    </div>}
    {line.can_manage_assignments && available > 0 && <>
      <button className="btn-secondary" type="button" disabled={busy} aria-expanded={editing === 'new'}
        onClick={() => setEditing(editing === 'new' ? null : 'new')}>Add guest assignment</button>
      {editing === 'new' && <AssignmentEditor available={available} busy={busy}
        onSave={data => mutate('post', `${path}/assignments`, data, () => setEditing(null))} />}
    </>}
    {canIssueComps && <>
      <button className="btn-secondary" type="button" disabled={busy} aria-expanded={editing === 'comps'}
        onClick={() => setEditing(editing === 'comps' ? null : 'comps')}>Issue named comps</button>
      {editing === 'comps' && <CompIssuer line={line} packageData={packageData} busy={busy} mutate={mutate}
        unresolved={unresolvedComps[`${packageData.id}:${line.id}`]}
        onUnresolved={attempt => onUnresolvedComps(`${packageData.id}:${line.id}`, attempt)}
        onDone={data => { setIssued(data); setEditing(null) }} />}
    </>}
    {issued && <IssuedComps orders={issued.orders} />}
    {!!line.issued_comp_tickets?.length && <div className="space-y-2 border-t border-neutral-200 pt-3">
      <h4 className="text-sm font-semibold">Issued comp tickets</h4>
      <ul className="space-y-2">
        {line.issued_comp_tickets.map(ticket => {
          const attemptKey = `${packageData.id}:correct-${ticket.id}`
          const unresolved = unresolvedComps[attemptKey]
          const canCorrect = packageData.comp_correction_enabled === true && ticket.correctable === true
          const showCorrect = canCorrect || Boolean(unresolved)
          return <li key={ticket.id} className="flex flex-wrap items-center justify-between gap-2">
            <p className="min-w-0 text-sm">{ticket.attendee_name} · {ticket.order_reference}</p>
            {showCorrect && <button type="button" className="btn-secondary text-amber-700" disabled={busy}
              aria-expanded={editing === `correct-${ticket.id}`}
              onClick={() => setEditing(editing === `correct-${ticket.id}` ? null : `correct-${ticket.id}`)}>Correct</button>}
            {showCorrect && editing === `correct-${ticket.id}` && <CompCorrector ticketId={ticket.id}
              attendeeName={ticket.attendee_name} orderReference={ticket.order_reference}
              packageData={packageData} busy={busy} mutate={mutate} onDone={() => setEditing(null)}
              unresolved={unresolved} allowNew={canCorrect}
              onUnresolved={attempt => onUnresolvedComps(attemptKey, attempt)} />}
          </li>
        })}
      </ul>
    </div>}
  </section>
}

function ClaimLinkPanel({ item, busy, mutate }) {
  const [url, setUrl] = useState(null)
  const [expiredByClock, setExpiredByClock] = useState(false)

  const deadlineMs = item.claim_deadline_at ? Date.parse(item.claim_deadline_at) : null
  const validDeadline = Number.isFinite(deadlineMs) ? deadlineMs : null

  useEffect(() => {
    if (!item.public_claims_enabled || item.cutoff || validDeadline == null) {
      setExpiredByClock(false)
      return undefined
    }

    let timer = null
    const schedule = () => {
      const remaining = validDeadline - Date.now()
      if (remaining <= 0) {
        setExpiredByClock(true)
        setUrl(null)
        return
      }
      setExpiredByClock(false)
      const delay = Math.min(remaining, 2_147_483_647)
      timer = window.setTimeout(schedule, delay)
    }

    schedule()
    return () => {
      if (timer != null) window.clearTimeout(timer)
    }
  }, [item.public_claims_enabled, item.claim_link_active, item.cutoff, validDeadline])

  if (!item.public_claims_enabled) return null

  const path = `${PACKAGES}/${item.id}`
  const isExpired = Boolean(item.cutoff || expiredByClock || (validDeadline != null && Date.now() >= validDeadline))

  const createLink = () => mutate('post', `${path}/claim_link`, undefined, response => setUrl(response.data.claim_url))
  const rotateLink = () => mutate('post', `${path}/claim_link/rotate`, undefined, response => setUrl(response.data.claim_url))
  const revokeLink = () => { setUrl(null); mutate('delete', `${path}/claim_link`) }
  const revealLink = () => mutate('get', `${path}/claim_link`, undefined, response => setUrl(response.data.claim_url))
  const copyUrl = () => {
    if (item.cutoff || (validDeadline != null && Date.now() >= validDeadline)) {
      setExpiredByClock(true)
      setUrl(null)
      return
    }
    if (url) navigator.clipboard?.writeText(url)
  }

  const linkExpired = Boolean(item.claim_link_active && isExpired)
  const linkShareable = Boolean(item.claim_link_active && !isExpired)

  return <section className="card space-y-3 p-4 sm:p-5" aria-label="Public claim link">
    <h3 className="text-sm font-semibold">Public claim link</h3>
    {linkShareable ? <>
      <p className="text-sm text-neutral-600">An active claim link exists. Share it so recipients can claim their tickets.</p>
      {url && <div className="flex items-center gap-2">
        <input readOnly value={url} aria-label="Claim URL" className="input min-w-0 flex-1 text-xs" />
        <button type="button" className="btn-secondary" disabled={busy} onClick={copyUrl}>Copy</button>
      </div>}
      <div className="flex flex-wrap gap-2">
        {!url && <button type="button" className="btn-secondary" disabled={busy} onClick={revealLink}>Reveal link</button>}
        <button type="button" className="btn-secondary" disabled={busy} onClick={rotateLink}>Rotate link</button>
        <button type="button" className="btn-secondary text-red-700" disabled={busy} onClick={revokeLink}>Revoke link</button>
      </div>
    </> : linkExpired ? <>
      <p className="text-sm text-neutral-600">This claim link has expired. Extend the package deadline before sharing.</p>
      <div className="flex flex-wrap gap-2">
        <button type="button" className="btn-secondary text-red-700" disabled={busy} onClick={revokeLink}>Revoke link</button>
      </div>
    </> : <>
      <p className="text-sm text-neutral-600">No active claim link. Create one so recipients can claim tickets from this package.</p>
      {item.state === 'open' && !isExpired && <button type="button" className="btn-primary" disabled={busy}
        onClick={createLink}>Create claim link</button>}
      {(item.state !== 'open' || isExpired) && <p className="text-xs text-neutral-500">Open the package with a future deadline to create a claim link.</p>}
    </>}
  </section>
}

const REPORT_FIELDS = [
  ['held', 'held'], ['assigned', 'assigned'], ['claimed', 'claimed'],
  ['grossIssued', 'gross_issued'], ['corrections', 'corrections'], ['returned', 'returned'],
  ['netIssued', 'net_issued'], ['unclaimed', 'unclaimed'], ['released', 'released'],
]

function formatCents(cents) {
  if (cents == null) return '$0.00'
  return `$${(cents / 100).toFixed(2)}`
}

function sumNights(nights) {
  return (nights ?? []).reduce(
    (acc, night) => ({
      checkedIn: acc.checkedIn + (night.checked_in ?? 0),
      noShow: acc.noShow + (night.no_show ?? 0),
    }),
    { checkedIn: 0, noShow: 0 },
  )
}

function ReportCountersGrid({ data, compact = false }) {
  const { t } = useTranslation()
  const { checkedIn, noShow } = sumNights(data.nights)
  const dtClass = compact ? 'text-xs text-neutral-500' : 'text-xs text-neutral-600'
  const ddClass = compact ? 'tabular-nums' : 'font-semibold tabular-nums'

  return <dl className={compact
    ? 'mt-2 grid grid-cols-2 gap-x-3 gap-y-1 text-sm sm:grid-cols-3 lg:grid-cols-6'
    : 'grid grid-cols-2 gap-x-3 gap-y-2 sm:grid-cols-3 lg:grid-cols-6'}>
    {REPORT_FIELDS.map(([labelKey, key]) => <div key={key}>
      <dt className={dtClass}>{t(`sponsorReport.${labelKey}`)}</dt>
      <dd className={ddClass}>{data[key]}</dd>
    </div>)}
    <div>
      <dt className={dtClass}>{t('sponsorReport.checkedIn')}</dt>
      <dd className={ddClass}>{checkedIn}</dd>
    </div>
    <div>
      <dt className={dtClass}>{t('sponsorReport.noShow')}</dt>
      <dd className={ddClass}>{noShow}</dd>
    </div>
    <div>
      <dt className={dtClass}>{t('sponsorReport.faceValue')}</dt>
      <dd className={ddClass}>{formatCents(data.face_value_cents)}</dd>
    </div>
  </dl>
}

function NightsTable({ nights, compact = false }) {
  const { t } = useTranslation()
  if (!nights?.length) return null

  return <div className={compact ? 'mt-2 overflow-x-auto' : 'overflow-x-auto'}>
    <table className={compact ? 'w-full text-left text-xs' : 'w-full text-left text-sm'}>
      <thead><tr className={compact ? 'border-b text-neutral-500' : 'border-b text-xs text-neutral-600'}>
        <th className={compact ? 'py-1 pr-2' : 'py-1 pr-3'}>{t('sponsorReport.night')}</th>
        <th className={compact ? 'py-1 pr-2 text-right' : 'py-1 pr-3 text-right'}>{t('sponsorReport.scannable')}</th>
        <th className={compact ? 'py-1 pr-2 text-right' : 'py-1 pr-3 text-right'}>{t('sponsorReport.checkedIn')}</th>
        <th className="py-1 text-right">{t('sponsorReport.noShow')}</th>
      </tr></thead>
      <tbody>{nights.map(night => <tr key={night.event_id} className={compact ? 'border-b border-neutral-50' : 'border-b border-neutral-100'}>
        <td className={compact ? 'py-1 pr-2' : 'py-1 pr-3'}>{night.event_name}</td>
        <td className={compact ? 'py-1 pr-2 text-right tabular-nums' : 'py-1 pr-3 text-right tabular-nums'}>{night.scannable_count}</td>
        <td className={compact ? 'py-1 pr-2 text-right tabular-nums' : 'py-1 pr-3 text-right tabular-nums'}>{night.checked_in}</td>
        <td className="py-1 text-right tabular-nums">{night.no_show}</td>
      </tr>)}</tbody>
    </table>
  </div>
}

const REPORT_ACCESS_DENIED_STATUSES = new Set([401, 403, 404])

function ReconciliationReport({ packageId, revision, beginRequest }) {
  const { t } = useTranslation()
  const [report, setReport] = useState(null)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState('')
  const requestId = useRef(0)
  const activeController = useRef(null)
  const openedRef = useRef(false)
  const lastRevisionRef = useRef(revision)

  const loadReport = useCallback(() => {
    const request = beginRequest()
    if (!request) return
    openedRef.current = true
    activeController.current?.abort()
    activeController.current = request.controller
    const id = ++requestId.current
    setLoading(true)
    setError('')
    apiClient.get(`${PACKAGES}/${packageId}/report`, request.config)
      .then(response => { if (request.current() && requestId.current === id) setReport(response.data) })
      .catch(err => {
        if (!request.current() || requestId.current !== id) return
        if (REPORT_ACCESS_DENIED_STATUSES.has(err.response?.status)) setReport(null)
        setError(err.response?.data?.error || t('sponsorReport.loadError'))
      })
      .finally(() => {
        if (request.current() && requestId.current === id) setLoading(false)
        request.release()
      })
  }, [beginRequest, packageId, t])

  useEffect(() => {
    if (revision === lastRevisionRef.current) return
    lastRevisionRef.current = revision
    if (openedRef.current) loadReport()
  }, [revision, loadReport])

  useEffect(() => () => {
    requestId.current++
    openedRef.current = false
    activeController.current?.abort()
  }, [packageId])

  if (!report && !loading && !error) {
    return <section className="card p-4 sm:p-5">
      <button className="btn-secondary" type="button" onClick={loadReport}>{t('sponsorReport.loadButton')}</button>
    </section>
  }

  if (!report && loading) return <section className="card p-4 sm:p-5"><p role="status">{t('sponsorReport.loading')}</p></section>
  if (!report && error) return <section className="card p-4 sm:p-5">
    <p role="alert" className="text-sm text-red-700">{error}</p>
    <button className="btn-secondary mt-2" type="button" onClick={loadReport}>{t('sponsorReport.retry')}</button>
  </section>

  const { lines, totals } = report
  const hasUnreconciled = Boolean(report.has_unreconciled_lines || lines.some(line => line.unreconciled_pre_link_activity))

  return <section className="card space-y-4 p-4 sm:p-5">
    <div className="flex flex-wrap items-center justify-between gap-2">
      <h3 className="font-semibold">{t('sponsorReport.title')}</h3>
      <div className="flex flex-wrap items-center gap-2">
        {loading && <span role="status" className="text-xs text-neutral-500">{t('sponsorReport.refreshing')}</span>}
        <button className="btn-secondary" type="button" disabled={loading} onClick={loadReport}>{t('sponsorReport.refreshButton')}</button>
      </div>
    </div>
    {error && <div role="alert" className="flex flex-wrap items-center gap-2 rounded bg-red-50 p-2 text-sm text-red-700">
      <span>{error}</span>
      <button className="btn-secondary text-xs" type="button" disabled={loading} onClick={loadReport}>{t('sponsorReport.retry')}</button>
    </div>}
    {hasUnreconciled && <p role="note" className="rounded bg-amber-50 p-2 text-xs text-amber-900">
      {t('sponsorReport.unreconciledPreLinkNotice')}
    </p>}
    <ReportCountersGrid data={totals} />
    <p className="text-xs text-neutral-500">{t('sponsorReport.faceValueNote')}</p>

    {totals.nights?.length > 0 && <>
      <h4 className="text-sm font-semibold">{t('sponsorReport.admissionsByNight')}</h4>
      <NightsTable nights={totals.nights} />
    </>}

    {lines.map(line => <details key={line.allocation_id} className="rounded-lg border p-3">
      <summary className="cursor-pointer text-sm font-semibold">
        {line.event_name} · {line.ticket_type_name}
      </summary>
      {line.unreconciled_pre_link_activity && <p className="mt-2 rounded bg-amber-50 p-2 text-xs text-amber-900">
        {t('sponsorReport.unreconciledPreLinkNotice')}
      </p>}
      <ReportCountersGrid data={line} compact />
      <NightsTable nights={line.nights} compact />
      {line.can_view_recipients && line.recipients?.length > 0 && <div className="mt-2">
        <h5 className="text-xs font-semibold text-neutral-600">{t('sponsorReport.recipients')}</h5>
        <ul className="mt-1 divide-y divide-neutral-100 text-xs">
          {line.recipients.map(r => <li key={r.ticket_id} className="flex justify-between py-1">
            <span>{r.name} {r.email && <span className="text-neutral-500">({r.email})</span>}</span>
            <span className="capitalize text-neutral-500">{r.source === 'claim' ? t('sponsorReport.claim') : t('sponsorReport.namedComp')}</span>
          </li>)}
        </ul>
      </div>}
    </details>)}
  </section>
}

function SponsorReportSummary({ sponsorId, revision, beginRequest }) {
  const { t } = useTranslation()
  const [report, setReport] = useState(null)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState('')
  const requestId = useRef(0)
  const activeController = useRef(null)
  const openedRef = useRef(false)
  const lastRevisionRef = useRef(revision)

  const load = useCallback(() => {
    const request = beginRequest()
    if (!request) return
    openedRef.current = true
    activeController.current?.abort()
    activeController.current = request.controller
    const id = ++requestId.current
    setLoading(true)
    setError('')
    apiClient.get(`${SPONSORS}/${sponsorId}/report`, request.config)
      .then(response => { if (request.current() && requestId.current === id) setReport(response.data) })
      .catch(err => {
        if (!request.current() || requestId.current !== id) return
        if (REPORT_ACCESS_DENIED_STATUSES.has(err.response?.status)) setReport(null)
        setError(err.response?.data?.error || t('sponsorReport.loadError'))
      })
      .finally(() => {
        if (request.current() && requestId.current === id) setLoading(false)
        request.release()
      })
  }, [beginRequest, sponsorId, t])

  useEffect(() => {
    if (revision === lastRevisionRef.current) return
    lastRevisionRef.current = revision
    if (openedRef.current) load()
  }, [revision, load])

  useEffect(() => () => {
    requestId.current++
    openedRef.current = false
    activeController.current?.abort()
  }, [sponsorId])

  if (!report && !loading && !error) {
    return <button className="btn-secondary text-xs" type="button" onClick={load}>{t('sponsorReport.sponsorSummary')}</button>
  }
  if (!report && loading) return <p role="status" className="text-xs text-neutral-500">{t('sponsorReport.loading')}</p>
  if (!report && error) return <div className="flex flex-wrap items-center gap-2">
    <span role="alert" className="text-xs text-red-700">{error}</span>
    <button className="btn-secondary text-xs" type="button" onClick={load}>{t('sponsorReport.retry')}</button>
  </div>

  const { totals, packages = [] } = report
  const omittedCount = report.omitted_packages_count ?? 0
  const hasUnreconciled = Boolean(
    report.has_unreconciled_lines ||
    packages.some(entry => (entry.lines ?? []).some(line => line.unreconciled_pre_link_activity)),
  )

  return <section className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3" aria-label={t('sponsorReport.sponsorSummary')}>
    <div className="flex flex-wrap items-center justify-between gap-2">
      <h4 className="text-sm font-semibold">{t('sponsorReport.sponsorSummary')}</h4>
      <div className="flex flex-wrap items-center gap-2">
        {loading && <span role="status" className="text-xs text-neutral-500">{t('sponsorReport.refreshing')}</span>}
        <button className="btn-secondary text-xs" type="button" disabled={loading} onClick={load}>{t('sponsorReport.refreshButton')}</button>
      </div>
    </div>
    {error && <div role="alert" className="flex flex-wrap items-center gap-2 rounded bg-red-50 p-2 text-xs text-red-700">
      <span>{error}</span>
      <button className="btn-secondary text-xs" type="button" disabled={loading} onClick={load}>{t('sponsorReport.retry')}</button>
    </div>}
    {(report.partial || omittedCount > 0) && <p role="note" className="rounded bg-amber-50 p-2 text-xs text-amber-900">
      {t('sponsorReport.partialScopeNotice', { count: omittedCount })}
    </p>}
    {hasUnreconciled && <p role="note" className="rounded bg-amber-50 p-2 text-xs text-amber-900">
      {t('sponsorReport.unreconciledPreLinkNotice')}
    </p>}
    <ReportCountersGrid data={totals} />
    <p className="text-xs text-neutral-500">{t('sponsorReport.faceValueNote')}</p>
    {totals.nights?.length > 0 && <div className="space-y-1">
      <h5 className="text-xs font-semibold text-neutral-700">{t('sponsorReport.admissionsByNight')}</h5>
      <NightsTable nights={totals.nights} compact />
    </div>}
    {packages.length > 0 && <div className="space-y-2 border-t border-neutral-200 pt-2">
      <h5 className="text-xs font-semibold text-neutral-700">{t('sponsorReport.packagesBreakdown')}</h5>
      {packages.map(entry => <div key={entry.package.id} className="space-y-2 rounded border border-neutral-200 bg-white p-2.5">
        <p className="text-sm font-semibold">{entry.package.name}</p>
        {(entry.lines ?? []).map(line => <div key={line.allocation_id} className="border-t border-neutral-100 pt-2 first:border-t-0 first:pt-0">
          <p className="text-xs font-medium text-neutral-700">{line.event_name} · {line.ticket_type_name}</p>
          {line.unreconciled_pre_link_activity && <p className="mt-1 rounded bg-amber-50 p-1.5 text-xs text-amber-900">
            {t('sponsorReport.unreconciledPreLinkNotice')}
          </p>}
          <ReportCountersGrid data={line} compact />
          <NightsTable nights={line.nights} compact />
        </div>)}
      </div>)}
    </div>}
  </section>
}

function PackageDetails({ item, dashboard, busy, mutate, beginRequest, revision, unresolvedComps, onUnresolvedComps }) {
  const path = `${PACKAGES}/${item.id}`
  const sponsor = dashboard.sponsors.find(sponsor => sponsor.id === item.sponsor_id)
  const scope = (item.event_id ? dashboard.events : dashboard.series)
    .find(scope => scope.id === (item.event_id ?? item.event_series_id))
  const openingDisabled = !item.lines.length || (item.state === 'closed' && !item.lines.some(line => line.quantity > line.issued_quantity + line.released_quantity))
    || Date.parse(item.claim_deadline_at) <= Date.now()
  const activeTicketIds = new Set(
    item.lines.flatMap(line => (line.issued_comp_tickets ?? []).map(ticket => ticket.id))
  )
  const pendingCorrections = Object.entries(unresolvedComps)
    .filter(([key, attempt]) => key.startsWith(`${item.id}:correct-`) && attempt)
    .filter(([_key, attempt]) => !activeTicketIds.has(attempt.ticketId))

  return <div className="space-y-4">
    <section className="card space-y-4 p-4 sm:p-5">
      <div>
        <h2 className="break-words text-lg font-semibold">{item.name}</h2>
        <p className="break-words text-sm text-neutral-600">{sponsor?.name} · {scope?.name} · <span className="capitalize">{item.cutoff && item.state === 'open' ? 'Deadline passed' : item.state}</span></p>
        <p className="mt-1 text-sm">Deadline {formatEventDateTime(item.claim_deadline_at, item.timezone)}</p>
      </div>
      <StockCounts lines={item.lines} />
      {item.cutoff && <p className="text-sm text-neutral-700">Named guests can still redeem. Reducing or cancelling an assignment releases those tickets to sale.</p>}
      <div className="flex flex-wrap items-end gap-3">
        {item.state === 'open' ? <button className="btn-secondary" type="button" disabled={busy}
          onClick={() => mutate('post', `${path}/close`)}>Close package</button> :
          <button className="btn-primary" type="button" disabled={busy || openingDisabled}
            onClick={() => mutate('post', `${path}/open`)}>{item.state === 'closed' ? 'Reopen package' : 'Open package'}</button>}
        <form className="flex flex-wrap items-end gap-2" onSubmit={event => mutate('patch', `${path}/deadline`, values(event))}>
          <Field label={`New deadline (${item.timezone})`}>
            <input type="datetime-local" className="input" name="claim_deadline_at"
              min={toEventLocalInput(item.claim_deadline_at, item.timezone)} required />
          </Field>
          <button className="btn-secondary" type="submit" disabled={busy}>Extend deadline</button>
        </form>
      </div>
      {item.linking_enabled && item.eligible_holds.length > 0 && <form className="flex flex-wrap items-end gap-2"
        onSubmit={event => mutate('post', `${path}/lines`, values(event))}>
        <Field label="Sponsor hold">
          <select className="input" name="allocation_id" required defaultValue="">
            <option value="" disabled>Select an eligible hold</option>
            {item.eligible_holds.map(hold => <option key={hold.id} value={hold.id}>
              {hold.name} · {hold.event_name} · {hold.ticket_type_name}
            </option>)}
          </select>
        </Field>
        <button className="btn-secondary" type="submit" disabled={busy}>Link hold</button>
      </form>}
      {item.linking_enabled && !item.eligible_holds.length && !item.lines.length &&
        <p className="text-sm text-neutral-600">Create a sponsor hold under the selling event’s ticket types, then link it here.</p>}
      {!item.cutoff && !item.linking_enabled && <p className="text-sm text-neutral-600">New sponsor hold linking is currently unavailable.</p>}
    </section>
    <ClaimLinkPanel item={item} busy={busy} mutate={mutate} />
    {pendingCorrections.length > 0 && <section className="card space-y-3 p-4 sm:p-5" aria-label="Pending comp corrections">
      <h3 className="font-semibold">Pending comp corrections</h3>
      <p className="text-sm text-neutral-700">
        These comp corrections may have finished before the response was received. Retry to confirm the result safely using the same request.
      </p>
      <ul className="space-y-3">
        {pendingCorrections.map(([attemptKey, attempt]) => <li key={attemptKey} className="space-y-2">
          <p className="text-sm font-medium">
            {attempt.attendeeName
              ? `${attempt.attendeeName}${attempt.orderReference ? ` · ${attempt.orderReference}` : ''}`
              : `Ticket #${attempt.ticketId}`}
          </p>
          <CompCorrector
            ticketId={attempt.ticketId}
            attendeeName={attempt.attendeeName}
            orderReference={attempt.orderReference}
            packageData={item}
            busy={busy}
            mutate={mutate}
            onDone={() => {}}
            unresolved={attempt}
            allowNew={false}
            onUnresolved={next => onUnresolvedComps(attemptKey, next)}
          />
        </li>)}
      </ul>
    </section>}
    <ReconciliationReport key={item.id} packageId={item.id} revision={revision} beginRequest={beginRequest} />
    {item.lines.map(line => <StockLine key={line.id} line={line} packageData={item} busy={busy} mutate={mutate}
      unresolvedComps={unresolvedComps} onUnresolvedComps={onUnresolvedComps} />)}
  </div>
}

function SponsorsSession({ identity }) {
  const { beginRequest } = useOrganizerRequests(identity, PAGE)
  const [search, setSearch] = useSearchParams()
  const packageId = search.get('package')
  const [dashboard, setDashboard] = useState(null)
  const [detail, setDetail] = useState(null)
  const [editor, setEditor] = useState(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const [revision, setRevision] = useState(0)
  const pending = useRef(false)
  // Comp requests with an unknown outcome, by `${packageId}:${holdId}`. They live
  // here so they outlast the form, a package switch and a data refresh.
  const [unresolvedComps, setUnresolvedComps] = useState({})
  const rememberUnresolvedComps = useCallback((id, attempt) => setUnresolvedComps(current => {
    if (!attempt) {
      if (!(id in current)) return current
      const { [id]: _dropped, ...rest } = current
      return rest
    }
    return { ...current, [id]: attempt }
  }), [])

  useEffect(() => {
    const request = beginRequest()
    if (!request) return
    apiClient.get(SPONSORS, request.config)
      .then(response => { if (request.current()) setDashboard(response.data) })
      .catch(error => {
        if (request.current()) setError(error.response?.data?.error || 'Could not load sponsors.')
      }).finally(request.release)
    return () => request.controller.abort()
  }, [beginRequest, revision])

  useEffect(() => {
    if (!packageId) return
    const request = beginRequest()
    if (!request) return
    apiClient.get(`${PACKAGES}/${encodeURIComponent(packageId)}`, request.config)
      .then(response => { if (request.current()) setDetail(response.data) })
      .catch(error => {
        if (request.current()) setError(error.response?.data?.error || 'Could not load this package.')
      }).finally(request.release)
    return () => request.controller.abort()
  }, [beginRequest, packageId, revision])

  const selectPackage = id => {
    setError('')
    setEditor(null)
    setSearch(id ? { package: id } : {})
  }

  const mutate = useCallback(async (method, url, data, onDone, options = {}) => {
    if (pending.current) return
    const request = beginRequest()
    if (!request) return
    pending.current = true
    setBusy(true)
    setError('')
    try {
      const config = { ...request.config, method, url, data }
      if (options.headers) config.headers = { ...request.config.headers, ...options.headers }
      const response = await apiClient.request(config)
      if (request.current()) {
        onDone?.(response)
        setRevision(value => value + 1)
      }
    } catch (error) {
      options.onError?.(error)
      if (request.current()) setError(error.response?.data?.error || 'Could not save your changes.')
    } finally {
      if (request.current()) setBusy(false)
      pending.current = false
      request.release()
    }
  }, [beginRequest])

  const current = String(detail?.id) === packageId ? detail : null
  const selectedSponsor = editor?.sponsor
  const linkingEnabled = dashboard?.linking_enabled === true

  return <WorkspacePage width="wide">
    <PageHeader title="Sponsors" back={<BackLink />} />
    {error && <div role="alert" className="mb-4 rounded-lg bg-red-50 p-3 text-sm text-red-900">
      {error}{!dashboard && <button className="ml-2 underline" type="button"
        onClick={() => { setError(''); setRevision(value => value + 1) }}>Retry</button>}
    </div>}
    {!dashboard && !error && <p role="status">Loading sponsors…</p>}
    {dashboard && <div className="space-y-4">
      {!linkingEnabled && (
        <section className="card p-4 sm:p-5" aria-label="Sponsor packages unavailable">
          <h2 className="font-semibold text-neutral-900">Sponsor packages are currently unavailable</h2>
          <p className="mt-1 text-sm text-neutral-600">
            {dashboard.packages.length > 0
              ? 'Creating new sponsors, creating new packages, and linking new sponsor holds are currently unavailable. Existing packages remain available to manage below.'
              : 'New sponsor packages and hold linking are not enabled right now.'}
          </p>
        </section>
      )}
      {linkingEnabled && (
        <div className="flex flex-wrap gap-2">
          <button className="btn-secondary" type="button" disabled={busy}
            onClick={() => setEditor(editor?.type === 'sponsor' ? null : { type: 'sponsor' })}>Add sponsor</button>
          <button className="btn-secondary" type="button" disabled={busy || !dashboard.sponsors.some(sponsor => !sponsor.archived_at)}
            onClick={() => setEditor(editor?.type === 'package' ? null : { type: 'package' })}>Create package</button>
        </div>
      )}
      {!!dashboard.sponsors.length && <details className="card p-4">
        <summary className="cursor-pointer text-sm font-semibold">Sponsor directory</summary>
        <ul className="mt-2 divide-y divide-neutral-200">
          {dashboard.sponsors.map(sponsor => <li key={sponsor.id} className="space-y-2 py-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="min-w-0 break-words font-medium">{sponsor.name}</span>
              <span className="flex flex-wrap items-center gap-2">
                {linkingEnabled && <button className="btn-secondary" type="button" disabled={busy}
                  onClick={() => setEditor({ type: 'sponsor', sponsor })}>Edit sponsor</button>}
              </span>
            </div>
            <SponsorReportSummary key={sponsor.id} sponsorId={sponsor.id} revision={revision} beginRequest={beginRequest} />
          </li>)}
        </ul>
      </details>}
      {linkingEnabled && editor?.type === 'sponsor' && <SponsorForm key={selectedSponsor?.id ?? 'new'} sponsor={selectedSponsor}
        busy={busy} mutate={mutate} onDone={() => setEditor(null)} />}
      {linkingEnabled && editor?.type === 'package' && <PackageForm data={dashboard} busy={busy} mutate={mutate} onDone={selectPackage} />}
      {(linkingEnabled || dashboard.packages.length > 0) && (
        <Field label="Sponsor package">
          <select className="input max-w-xl" value={packageId ?? ''} disabled={busy}
            onChange={event => selectPackage(event.target.value)}>
            <option value="">{dashboard.packages.length ? 'Select a package' : 'No sponsor packages yet'}</option>
            {dashboard.packages.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
          </select>
        </Field>
      )}
      {packageId && !current && !error && <p role="status">Loading package…</p>}
      {current && <PackageDetails key={current.id} item={current} dashboard={dashboard} busy={busy} mutate={mutate}
        beginRequest={beginRequest} revision={revision} unresolvedComps={unresolvedComps} onUnresolvedComps={rememberUnresolvedComps} />}
    </div>}
  </WorkspacePage>
}

export default function SponsorsPage() {
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(PAGE)
  if (!visit.active) return null
  if (!identity.ready) return <p role="status" className="p-6">Preparing your account…</p>
  return <SponsorsSession key={`${identity.accountKey}:${identity.organizationId}:${visit.generation}`} identity={identity} />
}
