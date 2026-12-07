import { ShieldAlert } from 'lucide-react'
import { useTranslation } from 'react-i18next'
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

export function TicketAgeNotice({ disclosure, className = '', align = 'left' }) {
  const badge = disclosure?.badge || disclosure?.summary_badge
  if (!badge) return null
  const showNoRefund = disclosure?.no_refund_disclosed === true && Boolean(disclosure?.no_refund_notice)

  if (!showNoRefund) {
    return <AgeBadge disclosure={disclosure} className={className} />
  }

  return (
    <div
      data-testid="ticket-age-disclosure"
      className={`flex flex-col gap-1.5 ${align === 'center' ? 'items-center text-center' : 'items-start text-left'} ${className}`.trim()}
    >
      <AgeBadge disclosure={disclosure} />
      <p data-testid="ticket-age-no-refund-notice" className="text-xs font-medium text-amber-950">
        {disclosure.no_refund_notice}
      </p>
    </div>
  )
}

export function PassAgeNotice({ disclosure, className = '' }) {
  const { t } = useTranslation()
  if (!disclosure) return null
  const entries = Array.isArray(disclosure.entries) ? disclosure.entries : []
  const showTopNoRefund = disclosure.no_refund_disclosed === true && Boolean(disclosure.no_refund_notice)
  const hasEntryNoRefund = !showTopNoRefund && entries.some(entry => entry.no_refund_disclosed === true && Boolean(entry.no_refund_notice))

  if (disclosure.summary_badge && !hasEntryNoRefund) {
    if (!showTopNoRefund) {
      return <AgeBadge disclosure={disclosure} className={className} />
    }
    return (
      <div
        data-testid="pass-age-disclosure"
        className={`rounded-lg border border-amber-200 bg-amber-50/80 px-3 py-2 text-xs text-amber-950 ${className}`.trim()}
      >
        <AgeBadge disclosure={disclosure} />
        <p data-testid="pass-age-no-refund-notice" className="mt-1.5 font-medium text-amber-950">
          {disclosure.no_refund_notice}
        </p>
      </div>
    )
  }
  if (entries.length === 0) return null

  return (
    <div
      data-testid="pass-age-disclosure"
      className={`rounded-lg border border-amber-200 bg-amber-50/80 px-3 py-2 text-xs text-amber-950 ${className}`.trim()}
    >
      <p className="flex items-center gap-1.5 font-semibold">
        <ShieldAlert aria-hidden="true" className="h-3.5 w-3.5 shrink-0 text-amber-800" />
        <span>{t('ageDisclosure.restrictedPassNights', { count: entries.length })}</span>
      </p>
      <ul className="mt-1 space-y-1">
        {entries.map(entry => {
          const showEntryNoRefund = !showTopNoRefund && entry.no_refund_disclosed === true && Boolean(entry.no_refund_notice)
          return (
            <li
              key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
              data-testid={`pass-age-entry-${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
              className="break-words [overflow-wrap:anywhere]"
            >
              <div>
                {entry.admission_event_title && (
                  <>
                    <span className="font-medium">{entry.admission_event_title}</span>
                    {' · '}
                  </>
                )}
                <span className="font-semibold">{entry.badge}</span>
              </div>
              {showEntryNoRefund && (
                <p
                  data-testid={`pass-age-entry-no-refund-${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  className="mt-0.5 font-medium text-amber-950"
                >
                  {entry.no_refund_notice}
                </p>
              )}
            </li>
          )
        })}
      </ul>
      {showTopNoRefund && (
        <p data-testid="pass-age-no-refund-notice" className="mt-1.5 font-medium text-amber-950">
          {disclosure.no_refund_notice}
        </p>
      )}
    </div>
  )
}

function formatHistoricalSummary(entry) {
  const parts = []
  if (entry.min_age) parts.push(`${entry.min_age}+`)
  if (entry.rule_version) parts.push(`v${entry.rule_version}`)
  if (entry.disclosure_version) parts.push(entry.disclosure_version)
  return parts.join(' · ')
}

export function OrderAgeNotice({ disclosure, className = '' }) {
  const { t } = useTranslation()
  const entries = Array.isArray(disclosure?.entries) ? disclosure.entries : []
  const historical = disclosure?.historical_acknowledgement
  const historicalEntries = Array.isArray(historical?.entries) ? historical.entries : []
  const showCurrent = entries.length > 0
  const showHistorical = historicalEntries.length > 0
    && (!showCurrent || disclosure?.show_historical_acknowledgement === true)

  if (!showCurrent && !showHistorical) return null

  const showNoRefund = disclosure.no_refund_disclosed === true && Boolean(disclosure.no_refund_notice)
  const showHistoricalNoRefund = historical?.no_refund_disclosed === true && Boolean(historical?.no_refund_notice)

  const currentSection = showCurrent ? (
    <section
      aria-labelledby="order-age-disclosure-title"
      data-testid="order-age-disclosure"
      className={`rounded-2xl border border-amber-200 bg-amber-50 p-5 text-sm text-amber-950 ${!showHistorical ? className : ''}`.trim()}
    >
      <div className="flex items-start gap-2.5">
        <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-800" />
        <div className="min-w-0 flex-1">
          <h2 id="order-age-disclosure-title" className="font-semibold text-amber-950">
            {t('ageDisclosure.heading')}
          </h2>
          <ul className="mt-2 space-y-1.5">
            {entries.map(entry => {
              const dateLabel = entry.admission_starts_at
                ? formatEventDate(entry.admission_starts_at, entry.timezone || DEFAULT_EVENT_TIME_ZONE, { weekday: 'short', year: undefined })
                : null
              const showEntryNoRefund = !showNoRefund && entry.no_refund_disclosed === true && Boolean(entry.no_refund_notice)
              return (
                <li
                  key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  data-testid={`order-age-entry-${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  className="rounded-lg bg-white/80 px-3 py-2 text-xs sm:text-sm"
                >
                  <div className="flex flex-col items-start gap-1 sm:flex-row sm:items-baseline sm:justify-between sm:gap-x-2">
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
                  </div>
                  {showEntryNoRefund && (
                    <p
                      data-testid={`order-age-entry-no-refund-${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                      className="mt-1 text-xs font-medium text-amber-950"
                    >
                      {entry.no_refund_notice}
                    </p>
                  )}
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
  ) : null

  const historicalSection = showHistorical ? (
    <section
      aria-labelledby="order-age-historical-disclosure-title"
      data-testid="order-age-historical-disclosure"
      className={`rounded-2xl border border-neutral-200 bg-neutral-50 p-5 text-sm text-neutral-800 ${!showCurrent ? className : ''}`.trim()}
    >
      <div className="flex items-start gap-2.5">
        <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-neutral-600" />
        <div className="min-w-0 flex-1">
          <h2 id="order-age-historical-disclosure-title" className="font-semibold text-neutral-900">
            {t('ageDisclosure.historicalHeading')}
          </h2>
          <ul className="mt-2 space-y-1.5">
            {historicalEntries.map(entry => {
              const summary = formatHistoricalSummary(entry)
              const subject = [entry.selling_ticket_type_name, entry.is_pass_night ? entry.admission_event_title : null]
                .filter(Boolean)
                .join(' — ')
              return (
                <li
                  key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  className="flex flex-col items-start gap-1 rounded-lg bg-white px-3 py-2 text-xs sm:flex-row sm:items-baseline sm:justify-between sm:gap-x-2 sm:text-sm"
                >
                  <span className="min-w-0 flex-1 break-words [overflow-wrap:anywhere] font-medium text-neutral-900">
                    {subject || summary}
                  </span>
                  {subject && summary && (
                    <span className="shrink-0 text-xs font-medium text-neutral-700">{summary}</span>
                  )}
                </li>
              )
            })}
          </ul>
          {showHistoricalNoRefund ? (
            <p data-testid="order-age-historical-no-refund-notice" className="mt-2 text-xs text-neutral-700">
              {t('ageDisclosure.historicalNoRefundPrefix', { notice: historical.no_refund_notice })}
            </p>
          ) : historical.photo_id_notice ? (
            <p className="mt-2 text-xs text-neutral-700">
              {t('ageDisclosure.historicalPhotoIdPrefix', { notice: historical.photo_id_notice })}
            </p>
          ) : null}
        </div>
      </div>
    </section>
  ) : null

  if (currentSection && historicalSection) {
    return (
      <div className={`space-y-3 ${className}`.trim()}>
        {currentSection}
        {historicalSection}
      </div>
    )
  }

  return currentSection || historicalSection
}
