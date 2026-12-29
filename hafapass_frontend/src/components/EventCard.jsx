import { useTranslation } from 'react-i18next'
import { Link, useLocation } from 'react-router-dom'
import useTranslatedContent from '../hooks/useTranslatedContent'
import { listingState } from '../utils/eventListing'
import { DEFAULT_EVENT_TIME_ZONE, eventTimeZone, formatEventDate, formatEventTime } from '../utils/eventTime'
import { formatTicketPrice, priceSummary, ticketServiceFeeCents } from '../utils/ticketPricing'
import EventCover from './EventCover'
import MachineTranslationNotice from './MachineTranslationNotice'

// One <time> carries the full date as its accessible name.
export function EventDay({ event }) {
  const zone = eventTimeZone(event.timezone)
  const date = formatEventDate(event.starts_at, zone, { weekday: 'long' })
  if (!date) return <span />
  const part = options => formatEventDate(event.starts_at, zone, { year: undefined, month: undefined, day: undefined, ...options })
  return <time dateTime={event.starts_at} aria-label={date} className="ev-date">
    <span aria-hidden="true">{part({ weekday: 'short' })}</span>
    <b aria-hidden="true" className="font-display tabular-nums">{part({ day: 'numeric' })}</b>
    <span aria-hidden="true">{part({ month: 'short' })}</span>
  </time>
}

/** The one event card: poster, day, name, place and the price you pay.
 *  size="feature" gives a single event the whole row on wide screens. */
export default function EventCard({ event, size, eager = false }) {
  const { t } = useTranslation()
  const location = useLocation()
  const content = useTranslatedContent(event)
  const summary = priceSummary(event.ticket_types)
  const zone = eventTimeZone(event.timezone)
  const state = listingState(event, t)
  const feeCents = summary?.ticket ? ticketServiceFeeCents(summary.ticket) : 0

  return (
    <Link to={`/events/${event.slug || event.id}`} state={{ browseFrom: `${location.pathname}${location.search}` }} className="ev-card pass-public" data-size={size}>
      <div className="ev-art">
        <EventCover event={event} eager={eager} />
        {state.tag && <span className="ev-tag" data-tone={state.tone}>{state.tag}</span>}
      </div>
      <div className="ev-body">
        <EventDay event={event} />
        <div className="min-w-0">
          <h3 className="ev-title font-display">{content.title}</h3>
          {content.notice && <MachineTranslationNotice {...content.notice} labelOnly className="mt-1" />}
          <p className="ev-meta">
            {event.starts_at && <>{formatEventTime(event.starts_at, zone, { includeZone: zone !== DEFAULT_EVENT_TIME_ZONE })}<br /></>}
            {event.venue_name}
          </p>
          {summary && <p className="ev-price tabular-nums">
            {summary.kind === 'free' ? t('events.free') : t('events.fromPrice', { price: formatTicketPrice(summary.cents) })}
            {feeCents > 0 && <small> {t('public.feeIncluded')}</small>}
            {summary.kind === 'from' && summary.hasFree && <small className="block">{t('events.freeTicketsAvailable')}</small>}
          </p>}
        </div>
      </div>
    </Link>
  )
}
