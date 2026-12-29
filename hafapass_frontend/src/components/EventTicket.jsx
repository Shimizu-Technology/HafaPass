import { stockStyle, ticketStock } from '../utils/ticketStock'
import EventCover from './EventCover'

/** The paper a ticket is printed on: dyed by the event's own poster, or a
 *  solid stock when it has none, with a little grain. Purely decorative. */
export function TicketPaper({ event, eager = false }) {
  const { art } = ticketStock(event)
  return <span aria-hidden="true" className="tk-paper">{art && <img src={art} alt="" loading={eager ? 'eager' : 'lazy'} decoding="async" />}</span>
}

/**
 * One event's ticket, face up: its poster, then whatever is printed on it
 * (`children`). `stub` hangs from the perforation and must be a `.tk-stub`;
 * `torn` leaves the ragged edge where it was.
 */
export default function EventTicket({ event, title, stub, stamp, torn = false, tearing = false, count = 1, eager = false, children, className = '', ...rest }) {
  return (
    <div {...rest} className={`tk ${className}`} data-stock={ticketStock(event).art ? 'dyed' : 'solid'}
      data-stub={stub ? '' : undefined} data-torn={torn ? '' : undefined} data-tearing={tearing ? '' : undefined} style={stockStyle(event)}>
      {Array.from({ length: Math.max(0, Math.min(count, 3) - 1) }, (_, index) => <span key={index} aria-hidden="true" className="tk-behind" style={{ '--n': index + 1 }}><TicketPaper event={event} /></span>)}
      <div className="tk-body" data-stub={stub ? '' : undefined}>
        <div className="tk-main">
          <TicketPaper event={event} eager={eager} />
          <div className="tk-art"><EventCover bare event={event} eager={eager} alt={title || event.title} /></div>
          {stamp}
          <div className="tk-print">{children}</div>
        </div>
        {stub}
      </div>
    </div>
  )
}
