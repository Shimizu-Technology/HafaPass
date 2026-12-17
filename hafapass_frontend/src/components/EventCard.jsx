import { nextSalesOpening } from '../utils/eventPrimaryAction'
import { focalPosition, approvedImageUrl } from '../utils/eventPageDesign'
import useTranslatedContent from '../hooks/useTranslatedContent'
import MachineTranslationNotice from './MachineTranslationNotice'
import EventDateTile from './EventDateTile'
import EventStubRow from './EventStubRow'
import { useState } from 'react'
import { TicketTop, TicketStub } from './Ticket'
import { Link, useLocation } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import { Calendar, MapPin, Clock, ArrowRight } from 'lucide-react'
import { WhosGoingBadge } from './WhosGoing'
import { formatEventDate, formatEventTimeRange } from '../utils/eventTime'
import { formatTicketPrice, priceSummary, isTicketPurchasable, isTicketSaleUnavailable, remainingTickets, ticketServiceFeeCents } from '../utils/ticketPricing'

export default function EventCard({ event, variant }) {
  const { t } = useTranslation()
  const location = useLocation()
  const content = useTranslatedContent(event)
  const [failedArtwork, setFailedArtwork] = useState(null)
  const hasArtwork = approvedImageUrl(event.cover_image_url, event.image_asset_host) && failedArtwork !== event.cover_image_url
  const summary = priceSummary(event.ticket_types)
  const lowestTicket = summary?.ticket || null
  const priceLabel = !summary ? ''
    : summary.kind === 'free' ? t('events.free')
    : t('events.fromPrice', { price: formatTicketPrice(summary.cents) })
  const saleTypes = event.ticket_types?.filter(ticket => !isTicketSaleUnavailable(ticket))
  const hasAvailability = !saleTypes || saleTypes.some(isTicketPurchasable)
  const hasInventory = saleTypes?.some(ticket => {
    const remaining = remainingTickets(ticket)
    return remaining === null || remaining > 0
  })
  const allSalesPaused = saleTypes?.length === 0 && event.ticket_types.length > 0
  const opensAt = !hasAvailability && hasInventory ? nextSalesOpening(saleTypes) : null
  let availabilityLabel = t('events.soldOut')
  if (hasAvailability) availabilityLabel = t('events.ticketsAvailable')
  else if (opensAt) availabilityLabel = t('eventActions.cardOnSale', {
    date: formatEventDate(opensAt, event.timezone, { month: 'short', year: undefined }),
  })
  else if (hasInventory || allSalesPaused) availabilityLabel = t('events.salesUnavailable')

  const stub = variant === 'stub'

  return (
    <Link
      to={`/events/${event.slug || event.id}`}
      state={{ browseFrom: `${location.pathname}${location.search}` }}
      className={`event-card group${stub ? ' stub-row' : ''}`}
    >
      {stub ? (
        <EventStubRow
          event={event}
          content={content}
          hasArtwork={hasArtwork}
          onArtworkError={() => setFailedArtwork(event.cover_image_url)}
          summary={summary}
          priceLabel={priceLabel}
          availabilityLabel={availabilityLabel}
          hasAvailability={hasAvailability}
        />
      ) : <div className="ticket event-ticket">
      <TicketTop>
      {/* Image */}
      <div className={hasArtwork ? 'relative aspect-video overflow-hidden bg-neutral-100' : 'relative h-44 bg-brand-800'}>
        {hasArtwork ? (
          <img
            src={event.cover_image_url}
            alt={content.title}
            width="1600" height="900" loading="lazy"
            onError={() => setFailedArtwork(event.cover_image_url)}
            className="w-full h-full object-cover"
            style={{ objectPosition: focalPosition(event.page_customization) }}
          />
        ) : (
          <EventDateTile event={event} artwork />
        )}
        {/* Completed overlay */}
        {event.status === 'completed' && (
          <div className="absolute inset-0 bg-black/40 flex items-center justify-center">
            <span className="bg-neutral-900/80 text-white text-sm font-bold px-4 py-1.5 rounded-full ">
              {t('events.pastEvent')}
            </span>
          </div>
        )}


      </div>

      </TicketTop>
      <TicketStub className="p-5 flex flex-col">
        {/* Category badge */}
        {event.category && event.category !== 'other' && (
          <span className="inline-block text-sm font-semibold text-brand-800 mb-2">
            {t(`buyer.categories.${event.category}`, { defaultValue: event.category_label || event.category })}
          </span>
        )}

        <h3 className="font-display text-lg font-bold leading-snug text-neutral-950 mb-3 break-words line-clamp-2">
          {content.title}
        </h3>
        {/* Cards link to the event, so the "Show original" switch lives on the event page. */}
        {content.notice && <MachineTranslationNotice {...content.notice} labelOnly className="-mt-2 mb-3" />}

        <div className="space-y-1.5 mb-4">
          {event.starts_at && (
            <>
              <div className="flex items-start gap-2 text-sm text-content-muted">
                <Calendar aria-hidden="true" className="mt-[3px] h-3.5 w-3.5 shrink-0 text-neutral-500" />
                <span className="min-w-0">{formatEventDate(event.starts_at, event.timezone)}</span>
              </div>
              <div className="flex items-start gap-2 text-sm text-content-muted">
                <Clock aria-hidden="true" className="mt-[3px] h-3.5 w-3.5 shrink-0 text-neutral-500" />
                <span className="min-w-0">{formatEventTimeRange(event.starts_at, event.ends_at, event.timezone)}</span>
              </div>
            </>
          )}
          {event.venue_name && (
            <div className="flex items-start gap-2 text-sm text-content-muted">
              <MapPin aria-hidden="true" className="mt-[3px] h-3.5 w-3.5 shrink-0 text-neutral-500" />
              <span className="min-w-0 truncate">{event.venue_name}</span>
            </div>
          )}
        </div>

        {priceLabel && <div className="mt-auto mb-4 text-neutral-900">
          <p className="text-base font-semibold tabular-nums">{priceLabel}</p>
          {summary?.kind === 'from' && summary.hasFree && <p className="mt-0.5 text-xs text-content-muted">{t('events.freeTicketsAvailable')}</p>}
          {lowestTicket && ticketServiceFeeCents(lowestTicket) > 0 && <p className="mt-1 text-xs text-content-muted">{t('buyer.SeatSelector.feeIncluded', { fee: formatTicketPrice(ticketServiceFeeCents(lowestTicket)) })}</p>}
        </div>}

        {event.attendee_count > 0 && (
          <div className={`${priceLabel ? '' : 'mt-auto '}mb-3`}>
            <WhosGoingBadge attendeeCount={event.attendee_count} />
          </div>
        )}

        <div className={`${priceLabel || event.attendee_count > 0 ? '' : 'mt-auto '}flex items-center justify-between pt-3 border-t border-neutral-100`}>
          {/* Availability indicator */}
          <div className="flex items-center gap-1.5">
            {event.status === 'completed' ? (
              <>
                <span className="w-1.5 h-1.5 rounded-full bg-neutral-300" />
                <span className="text-xs font-medium text-content-muted">{t('events.completed')}</span>
              </>
            ) : (
              <>
                <span className={`w-1.5 h-1.5 rounded-full ${hasAvailability ? 'bg-emerald-400' : 'bg-neutral-300'}`} />
                <span className={`text-xs font-medium ${hasAvailability ? 'text-emerald-700' : 'text-neutral-600'}`}>
                  {availabilityLabel}
                </span>
              </>
            )}
          </div>
          <span className="inline-flex items-center gap-1 text-sm font-medium text-brand-800">
            {t('common.view')}
            <ArrowRight className="w-3.5 h-3.5" />
          </span>
        </div>
      </TicketStub>
      </div>}
    </Link>
  )
}
