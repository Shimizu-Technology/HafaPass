import { Link } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import EventTicket from './EventTicket'
import TicketStamp from './TicketStamp'
import PendingTransfer from './PendingTransfer'
import useTranslatedContent from '../hooks/useTranslatedContent'
import MachineTranslationNotice from './MachineTranslationNotice'
import GetDirections from './GetDirections'
import { hasDirections } from '../utils/directions'
import { eventTimeZone, formatEventDate, formatEventTime } from '../utils/eventTime'
import { TicketAgeNotice } from './AgeDisclosureBadge'

// `orderId` opens the ticket inside its order, with the previous/next switcher.
export default function BuyerTicketPass({ event, ticket, isPast, status, canTransfer, onTransfer, onCancelTransfer, onTransferSettled, orderId }) {
  const { t } = useTranslation()
  const content = useTranslatedContent(event)
  const timeZone = eventTimeZone(event.timezone)
  const href = `/tickets/${encodeURIComponent(ticket.display_credential)}${orderId ? `?order=${encodeURIComponent(orderId)}` : ''}`
  const stamped = isPast || ticket.status === 'checked_in'
  const openName = `${t('pass.buyer.openTicket')}: ${ticket.ticket_type.name}, #${ticket.id}`
  return <div className="mt">
    <EventTicket event={event} title={content.title} className="tp" stub={<Link to={href} aria-label={openName} data-quiet={stamped ? '' : undefined} className="tk-stub">
      <b className="font-display">{t('pass.buyer.openTicket')}</b>{status}
    </Link>}>
      <h2 data-long={content.title?.length > 30 || undefined} className="tk-title font-display"><Link to={`/events/${event.slug}`}>{content.title}</Link></h2>
      <MachineTranslationNotice {...content.notice} />
      <p className="tp-when">{formatEventDate(event.starts_at, timeZone, { weekday: 'short' })} · {formatEventTime(event.starts_at, timeZone)}
        {event.venue_name && <><br />{event.venue_name}</>}</p>
      <div className="mt-who">
        <p className="text-lg font-bold leading-snug">{ticket.ticket_type.name}</p>
        {ticket.seat && <p className="font-semibold">{ticket.seat.display_label}</p>}
        {ticket.attendee_name && <p>{ticket.attendee_name}</p>}
        {ticket.age_disclosure && <div className="mt-2 rounded-lg bg-white/90 p-2 text-ink"><TicketAgeNotice disclosure={ticket.age_disclosure} /></div>}
        {ticket.admission_allowed !== true && ticket.admission_block_reason && ticket.status !== 'checked_in' && <p className="mt-2 rounded-lg bg-white/90 p-2 font-semibold text-amber-900">{ticket.admission_block_reason}</p>}
        <TicketStamp event={event} ticket={ticket} />
      </div>
    </EventTicket>
    {!stamped && <div className="mt-more">
      {hasDirections(event) && <GetDirections event={event} compact />}
      {canTransfer && <button type="button" onClick={onTransfer} className="pp-link text-ink">{t('buyerAccount.myTicketsPage.transfer')}</button>}
    </div>}
    {ticket.status === 'issued' && ticket.pending_transfer && <PendingTransfer portalDialog transfer={ticket.pending_transfer} timeZone={timeZone} onCancel={onCancelTransfer} onSettled={onTransferSettled} />}
  </div>
}
