import { useTranslation } from 'react-i18next'
import { ArrowRight } from 'lucide-react'
import MachineTranslationNotice from './MachineTranslationNotice'
import { WhosGoingBadge } from './WhosGoing'
import { focalPosition } from '../utils/eventPageDesign'
import { eventTimeZone, formatEventDate, formatEventTimeRange } from '../utils/eventTime'
import { formatTicketPrice, ticketServiceFeeCents } from '../utils/ticketPricing'

// The date half of the stub: weekday, day and month in the display face.
// One <time> per row carries the full date as its accessible name.
function StubDate({ event }) {
  const timeZone = eventTimeZone(event.timezone)
  const date = formatEventDate(event.starts_at, timeZone, { weekday: 'long' })
  if (!date) return <span className="stub-row-date" aria-hidden="true" />
  const part = options => formatEventDate(event.starts_at, timeZone, { year: undefined, month: undefined, day: undefined, ...options })
  return (
    <time dateTime={event.starts_at} aria-label={date} className="stub-row-date font-display tabular-nums">
      <span aria-hidden="true" className="stub-row-weekday">{part({ weekday: 'short' })}</span>
      <span aria-hidden="true" className="stub-row-day">{part({ day: 'numeric' })}</span>
      <span aria-hidden="true" className="stub-row-month">{part({ month: 'short' })}</span>
    </time>
  )
}

export default function EventStubRow({ event, content, hasArtwork, onArtworkError, summary, priceLabel, availabilityLabel, hasAvailability }) {
  const { t } = useTranslation()
  const lowestTicket = summary?.ticket
  const completed = event.status === 'completed'
  const category = event.category && event.category !== 'other'
    ? t(`buyer.categories.${event.category}`, { defaultValue: event.category_label || event.category })
    : null

  return (
    <div className="stub-row-ticket" data-has-art={hasArtwork}>
      <StubDate event={event} />
      <div className="stub-row-face">
        {hasArtwork && (
          <div className="stub-row-art aspect-video">
            <img
              src={event.cover_image_url}
              alt={content.title}
              width="1600"
              height="900"
              loading="lazy"
              onError={onArtworkError}
              className="h-full w-full object-cover"
              style={{ objectPosition: focalPosition(event.page_customization) }}
            />
          </div>
        )}
        <div className="stub-row-main min-w-0">
          {category && <p className="pass-label stub-row-category">{category}</p>}
          <h3 className="stub-row-title font-display">{content.title}</h3>
          {content.notice && <MachineTranslationNotice {...content.notice} labelOnly className="mt-1" />}
          <p className="stub-row-meta">
            {event.starts_at && <span>{formatEventTimeRange(event.starts_at, event.ends_at, eventTimeZone(event.timezone))}</span>}
            {event.venue_name && <span className="stub-row-venue">{event.venue_name}</span>}
          </p>
          {event.attendee_count > 0 && <div className="mt-2"><WhosGoingBadge attendeeCount={event.attendee_count} /></div>}
        </div>
        <div className="stub-row-buy">
          <div className="min-w-0">
            {priceLabel && <p className="stub-row-price font-display tabular-nums">{priceLabel}</p>}
            {((summary?.kind === 'from' && summary.hasFree) || (lowestTicket && ticketServiceFeeCents(lowestTicket) > 0)) && (
              <p className="stub-row-note">
                {lowestTicket && ticketServiceFeeCents(lowestTicket) > 0 && <span>{t('buyer.SeatSelector.feeIncluded', { fee: formatTicketPrice(ticketServiceFeeCents(lowestTicket)) })}</span>}
                {summary?.kind === 'from' && summary.hasFree && <span>{t('events.freeTicketsAvailable')}</span>}
              </p>
            )}
            <p className={`stub-row-status ${!completed && hasAvailability ? 'text-emerald-800' : 'text-ink-muted'}`}>{completed ? t('events.completed') : availabilityLabel}</p>
          </div>
          <span aria-hidden="true" className="stub-row-go">
            <ArrowRight className="h-4 w-4" />
          </span>
        </div>
      </div>
    </div>
  )
}
