import { useTranslation } from 'react-i18next'
import { Link, useLocation } from 'react-router-dom'
import useTranslatedContent from '../hooks/useTranslatedContent'
import { listingState } from '../utils/eventListing'
import { DEFAULT_EVENT_TIME_ZONE, eventTimeZone, formatEventDate, formatEventTime } from '../utils/eventTime'
import { formatTicketPrice, isTicketPurchasable, priceSummary, ticketAllInCents, ticketServiceFeeCents } from '../utils/ticketPricing'
import { stockStyle, ticketStock } from '../utils/ticketStock'
import EventCover from './EventCover'
import { TicketPaper } from './EventTicket'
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

/** An event in a list: its own ticket, with the day and the price on the stub.
 *  size="feature" lays a single event out as one long ticket on wide screens. */
export default function EventCard({ event, size, eager = false }) {
  const { t } = useTranslation()
  const location = useLocation()
  const content = useTranslatedContent(event)
  const summary = priceSummary(event.ticket_types)
  const zone = eventTimeZone(event.timezone)
  const state = listingState(event, t)
  const feeCents = summary?.ticket ? ticketServiceFeeCents(summary.ticket) : 0

  // A paid event with a free ticket type says so, and says which one.
  const free = summary?.kind === 'from' && summary.hasFree ? event.ticket_types.filter(type => isTicketPurchasable(type) && ticketAllInCents(type) === 0) : []
  const freeNote = free.length === 1 && free[0].name ? t('public.freeType', { name: free[0].name }) : free.length ? t('events.freeTicketsAvailable') : null

  return (
    <Link to={`/events/${event.slug || event.id}`} state={{ browseFrom: `${location.pathname}${location.search}` }} className="et pass-public"
      data-size={size} data-stock={ticketStock(event).art ? 'dyed' : 'solid'} style={stockStyle(event)}>
      <div className="et-main">
        <TicketPaper event={event} eager={eager} />
        <div className="et-art"><EventCover bare event={event} eager={eager} /></div>
        <div className="et-say">
          <h3 className="et-title font-display">{content.title}</h3>
          <div className="et-meta">
            {state.tag && <span className="et-tag" data-tone={state.tone}>{state.tag}</span>}
            <p>
              {event.starts_at && <>{formatEventTime(event.starts_at, zone, { includeZone: zone !== DEFAULT_EVENT_TIME_ZONE })}<br /></>}
              {event.venue_name}
            </p>
            {freeNote && <p className="et-free">{freeNote}</p>}
            {content.notice && <MachineTranslationNotice {...content.notice} labelOnly className="mt-1" />}
          </div>
        </div>
      </div>
      <div className="et-stub">
        <TicketPaper event={event} eager={eager} />
        <EventDay event={event} />
        {summary && <p className="et-price tabular-nums">
          {summary.kind === 'free' ? t('events.free') : t('events.fromPrice', { price: formatTicketPrice(summary.cents) })}
          {feeCents > 0 && <small>{t('buyer.SeatSelector.feeIncluded', { fee: formatTicketPrice(feeCents) })}</small>}
        </p>}
      </div>
    </Link>
  )
}
