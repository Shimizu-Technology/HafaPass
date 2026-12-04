import { ShieldAlert } from 'lucide-react'
import { useTranslation } from 'react-i18next'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDate } from '../../utils/eventTime'
import { ageCheckboxLabel } from '../../utils/ageDisclosure'

export default function AgeDisclosureSection({
  disclosure,
  entries,
  checked,
  onChange,
  error,
  disabled = false,
  refreshNotice = null,
}) {
  const { t } = useTranslation()
  if (!disclosure || !Array.isArray(entries) || entries.length === 0) return null

  const copy = disclosure.copy || {}
  const checkboxLabel = ageCheckboxLabel(disclosure, entries)
  const hasPassNights = entries.some(entry => entry.is_pass_night)
  const showNoRefund = disclosure.no_refund_disclosed === true && Boolean(copy.no_refund_notice)

  return (
    <section
      aria-labelledby="age-disclosure-heading"
      data-testid="checkout-age-disclosure"
      className="rounded-xl border border-amber-300 bg-amber-50/70 p-4 text-sm text-amber-950"
    >
      <div className="flex items-start gap-2.5">
        <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-800" />
        <div className="min-w-0 flex-1">
          <h3 id="age-disclosure-heading" className="font-semibold text-amber-950">
            {copy.heading || t('ageDisclosure.heading')}
          </h3>
          {refreshNotice && (
            <p role="status" className="mt-1.5 rounded-lg border border-amber-400 bg-white px-3 py-2 text-xs font-medium text-amber-950">
              {refreshNotice}
            </p>
          )}
          <ul className="mt-2 space-y-1.5">
            {entries.map(entry => {
              const dateLabel = entry.admission_starts_at
                ? formatEventDate(entry.admission_starts_at, entry.timezone || DEFAULT_EVENT_TIME_ZONE, { weekday: 'short', year: undefined })
                : null
              return (
                <li
                  key={`${entry.selling_ticket_type_id}-${entry.admission_event_id}`}
                  className="flex flex-col items-start gap-1.5 rounded-lg bg-white/80 px-3 py-2 text-xs sm:flex-row sm:items-baseline sm:justify-between sm:gap-x-2 sm:text-sm"
                >
                  <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
                    <span className="font-semibold text-neutral-950">{entry.selling_ticket_type_name}</span>
                    {entry.is_pass_night && entry.admission_event_title && (
                      <span className="text-neutral-700">
                        {' — '}
                        {entry.admission_event_title}
                        {dateLabel ? ` (${dateLabel})` : ''}
                      </span>
                    )}
                  </div>
                  <span className="shrink-0 rounded-full border border-amber-300 bg-amber-100 px-2.5 py-0.5 text-xs font-semibold text-amber-950">
                    {entry.badge}
                  </span>
                </li>
              )
            })}
          </ul>
          {hasPassNights && (
            <p className="mt-2 text-xs text-amber-900">
              {t('ageDisclosure.passNightsApplyNotice')}
            </p>
          )}
          {copy.photo_id_notice && (
            <p className="mt-2 text-xs text-amber-900">{copy.photo_id_notice}</p>
          )}
          {showNoRefund && (
            <p data-testid="checkout-age-no-refund-notice" className="mt-1.5 text-xs font-medium text-amber-950">
              {copy.no_refund_notice}
            </p>
          )}
        </div>
      </div>

      <div className="mt-3">
        {checkboxLabel ? (
          <label
            htmlFor="ageAcknowledged"
            className={`flex min-h-11 items-start gap-3 rounded-xl border bg-white p-3 text-sm text-neutral-800 ${error ? 'border-danger-600' : 'border-amber-300'}`}
          >
            <input
              id="ageAcknowledged"
              type="checkbox"
              checked={checked}
              disabled={disabled}
              aria-required="true"
              aria-invalid={Boolean(error)}
              aria-describedby={error ? 'age-acknowledgement-error' : undefined}
              onChange={(event) => onChange(event.target.checked)}
              className="mt-0.5 h-4 w-4 shrink-0 rounded border-neutral-300 text-brand-600 focus:ring-brand-500"
            />
            <span className="min-w-0 break-words">{checkboxLabel}</span>
          </label>
        ) : (
          <p id="age-acknowledgement-error" role="alert" className="rounded-xl border border-danger-300 bg-white p-3 text-sm text-danger-700">
            {error || t('ageDisclosure.refreshCheckFailed')}
          </p>
        )}
        {checkboxLabel && error && (
          <p id="age-acknowledgement-error" role="alert" className="mt-1 text-sm text-danger-700">
            {error}
          </p>
        )}
      </div>
    </section>
  )
}
