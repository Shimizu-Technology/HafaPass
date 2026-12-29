import { useTranslation } from 'react-i18next'
import { stockStyle, ticketTier } from '../utils/ticketStock'
import EventCover from './EventCover'
import { TicketPaper } from './EventTicket'

const SHOWN = 8

/** The tickets being picked, held like a hand of cards. A drawing of the
 *  selection below it, never a ticket: no code, and it says so. */
export default function TicketFan({ event, types, quantities, prices }) {
  const { t } = useTranslation()
  const picked = types.flatMap(type => Array.from({ length: quantities[type.id] || 0 }, (_, index) => ({ key: `${type.id}-${index}`, type })))
  const cards = picked.slice(0, SHOWN)
  const middle = (cards.length - 1) / 2
  const turn = Math.min(9, 18 / Math.max(cards.length - 1, 1))
  const step = Math.min(66, 116 / Math.max(cards.length - 1, 1))
  return (
    <div data-testid="ticket-fan" className="tf" data-count={picked.length}>
      <div aria-hidden="true" className="tf-hand">
        {(cards.length ? cards : [{ key: 'blank' }]).map(({ key, type }, index) => {
          const offset = type ? index - middle : 0
          return <div key={key} className="tf-card" data-tier={type ? ticketTier(type, types) : 'blank'}
            style={{ transform: `translate(${offset * step}px, ${middle ? (offset / middle) ** 2 * 7 : 0}px) rotate(${offset * turn}deg)` }}>
            <div className="tf-in" style={type && ticketTier(type, types) !== 'base' ? undefined : stockStyle(event)}>
              <TicketPaper event={event} />
              <div className="tf-art"><EventCover bare event={event} /></div>
              <p className="tf-name font-display">{type ? type.name : event.title}</p>
              <p className="tf-price tabular-nums">{type ? prices(type) : t('public.ticket.pick')}</p>
            </div>
          </div>
        })}
      </div>
      <p className="tf-note">{picked.length ? t('public.ticket.picked', { count: picked.length }) : t('public.ticket.none')}</p>
    </div>
  )
}
