import { useTranslation } from 'react-i18next'
import { DEFAULT_EVENT_TIME_ZONE, eventTimeZone, formatEventDate, formatEventTime } from '../utils/eventTime'
import { getServerNow } from '../utils/serverClock'

/** The rubber stamp a ticket gets once it has been scanned at the door, or
 *  once its event is over. Nothing until then. */
export default function TicketStamp({ event, ticket }) {
  const { t } = useTranslation()
  const zone = eventTimeZone(event.timezone)
  if (ticket.status === 'checked_in') {
    return <p className="tk-stamp font-display">{t('public.ticket.admitted')}{ticket.checked_in_at && <small>{formatEventDate(ticket.checked_in_at, zone, { year: undefined })} · {formatEventTime(ticket.checked_in_at, zone, { includeZone: zone !== DEFAULT_EVENT_TIME_ZONE })}</small>}</p>
  }
  const end = Date.parse(event.ends_at || event.starts_at)
  if (ticket.status !== 'issued' || !(end < getServerNow())) return null
  return <p className="tk-stamp font-display">{t('buyerAccount.myTicketsPage.past')}</p>
}
