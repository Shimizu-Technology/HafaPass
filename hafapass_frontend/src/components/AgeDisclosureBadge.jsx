import { ShieldAlert } from 'lucide-react'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDate } from '../utils/eventTime'

export function AgeBadge({ disclosure, className = '' }) {
  const badge = disclosure?.badge || disclosure?.summary_badge
  if (!badge) return null

  return (
    <span
      data-testid="age-disclosure-badge"
      className={`inline-flex items-center gap-1 rounded-full border border-amber-300 bg-amber-50 px-2.5 py-0.5 text-xs font-semibold text-amber-950 ${className}`.trim()}
    >
      <ShieldAlert aria-hidden="true" className="h-3.5 w-3.5 shrink-0 text-amber-800" />
      <span>{badge}</span>
    </span>
  )
}

export function PassAgeNotice({ disclosure, className = '' }) {
  if (!disclosure) return null
  if (disclosure.summary_badge) {
    return <AgeBadge disclosure={disclosure} className={className} />
  }
  const entries = Array.isArray(disclosure.entries) ? disclosure.entries : []
  if (entries.length === 0) return null

  return (
    <div
      data-testid="pass-age-disclosure"
      className={`rounded-lg border border-amber-200 bg-amber-50/80 px-3 py-2 text-xs text-amber-950 ${className}`.trim()}
    >
      <p className="flex items-center gap-1.5 font-semibold">
        <ShieldAlert aria-hidden="true" className="h-3.5 w-3.5 shrink-0 text-amber-800" />
        <span>Restricted {entries.length === 1 ? 'night' : 'nights'} on this pass:</span>
      </p>
      <ul className="mt-1 space-y-0.5">
        {entries.map(entry => (
          <li key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`} className="break-words [overflow-wrap:anywhere]">
            <span className="font-medium">{entry.admission_event_title}</span>
            {' · '}
            <span className="font-semibold">{entry.badge}</span>
          </li>
        ))}
      </ul>
    </div>
  )
}

export function OrderAgeNotice({ disclosure, className = '' }) {
  const entries = Array.isArray(disclosure?.entries) ? disclosure.entries : []
  if (entries.length === 0) return null

  const showNoRefund = disclosure.no_refund_disclosed === true && Boolean(disclosure.no_refund_notice)

  return (
    <section
      aria-labelledby="order-age-disclosure-title"
      data-testid="order-age-disclosure"
      className={`rounded-2xl border border-amber-200 bg-amber-50 p-5 text-sm text-amber-950 ${className}`.trim()}
    >
      <div className="flex items-start gap-2.5">
        <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-800" />
        <div className="min-w-0 flex-1">
          <h2 id="order-age-disclosure-title" className="font-semibold text-amber-950">
            Age requirement &amp; photo ID
          </h2>
          <ul className="mt-2 space-y-1.5">
            {entries.map(entry => {
              const dateLabel = entry.admission_starts_at
                ? formatEventDate(entry.admission_starts_at, entry.timezone || DEFAULT_EVENT_TIME_ZONE, { weekday: 'short', year: undefined })
                : null
              return (
                <li
                  key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  className="flex flex-col items-start gap-1 rounded-lg bg-white/80 px-3 py-2 text-xs sm:flex-row sm:items-baseline sm:justify-between sm:gap-x-2 sm:text-sm"
                >
                  <span className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
                    <span className="font-semibold text-neutral-950">{entry.selling_ticket_type_name}</span>
                    {entry.is_pass_night && entry.admission_event_title && (
                      <span className="text-neutral-700">
                        {' — '}
                        {entry.admission_event_title}
                        {dateLabel ? ` (${dateLabel})` : ''}
                      </span>
                    )}
                  </span>
                  <span className="shrink-0 font-semibold text-amber-950">{entry.badge}</span>
                </li>
              )
            })}
          </ul>
          {disclosure.photo_id_notice && (
            <p className="mt-2 text-xs text-amber-900">{disclosure.photo_id_notice}</p>
          )}
          {showNoRefund && (
            <p data-testid="order-age-no-refund-notice" className="mt-1.5 text-xs font-medium text-amber-950">
              {disclosure.no_refund_notice}
            </p>
          )}
        </div>
      </div>
    </section>
  )
}
