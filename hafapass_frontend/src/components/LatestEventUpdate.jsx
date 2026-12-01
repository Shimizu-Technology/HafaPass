import { useId } from 'react'
import { useTranslation } from 'react-i18next'

export default function LatestEventUpdate({ update }) {
  const { t } = useTranslation()
  const headingId = useId()
  if (!update) return null

  return <section aria-labelledby={headingId} className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
    <h2 id={headingId} className="font-semibold">{t('eventUpdates.buyerHeading', { event: update.event_title })}</h2>
    <p className="mt-1">{t('eventUpdates.from', { organizer: update.organizer_name })}</p>
    <p className="mt-2 whitespace-pre-wrap break-words">{update.body}</p>
  </section>
}
