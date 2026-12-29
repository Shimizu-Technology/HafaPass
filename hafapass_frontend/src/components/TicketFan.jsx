import { useTranslation } from 'react-i18next'
import { stockStyle, ticketTier } from '../utils/ticketStock'
import EventCover from './EventCover'
import { TicketPaper } from './EventTicket'

const SHOWN = 8

// Cards of one type sit close together; the last of them, face out, carries
// the name and how many. Types are spread so every name can be read.
function deal(groups) {
  const each = Math.max(1, Math.floor(SHOWN / groups.length))
  const hands = groups.map(group => ({ ...group, drawn: Math.min(group.count, each) }))
  const cards = hands.flatMap(({ type, name, count, drawn }) => Array.from({ length: drawn }, (_, index) => ({ type, name, count, top: index === drawn - 1, key: `${type.id}-${index}` })))
  const inner = groups.length > 1 ? Math.min(12, 34 / Math.max(1, cards.length - groups.length)) : Math.min(40, 116 / Math.max(1, cards.length - 1))
  const outer = groups.length > 1 ? Math.min(80, (146 - inner * (cards.length - groups.length)) / (groups.length - 1)) : 0
  let x = 0
  const placed = cards.map((card, index) => {
    if (index) x += cards[index - 1].top ? outer : inner
    return { ...card, x }
  })
  return placed.map(card => ({ ...card, x: card.x - x / 2, turn: (card.x - x / 2) / 9, room: card.top && card !== placed.at(-1) && groups.length > 1 ? outer : null }))
}

// A name shows on a covered card only when its words fit there. Otherwise the
// cards carry counts and the names go in full underneath.
const twoLines = (name, letters) => {
  let line = 0
  let lines = 1
  for (const word of name.trim().split(/\s+/)) {
    if (word.length > letters) return false
    if (line && line + 1 + word.length > letters) { lines += 1; line = word.length } else line += (line ? 1 : 0) + word.length
  }
  return lines <= 2
}
// Letters a line: about 7px each on a covered card, 9px of 125px on the last.
const namesFit = cards => cards.every(({ name, top, room }) => !top || twoLines(name, Math.floor(room ? (room - 3) / 7 : 14)))

/** The tickets being picked, held like a hand of cards. A drawing of the
 *  selection above it, never a ticket: no code, and it says so. Its names
 *  follow the picker's own "Show original" switch. */
export default function TicketFan({ event, types, quantities, showOriginal = false }) {
  const { t } = useTranslation()
  const groups = types.flatMap(type => (quantities[type.id] ? [{ type, count: quantities[type.id], name: (showOriginal && type.original_name) || type.name }] : []))
  const total = groups.reduce((sum, group) => sum + group.count, 0)
  if (!total) return <p className="tf-note" data-empty="">{t('public.ticket.none')}</p>
  const cards = deal(groups)
  const onCards = namesFit(cards)
  return (
    <div data-testid="ticket-fan" className="tf" data-count={total}>
      <div aria-hidden="true" className="tf-hand">
        {cards.map(({ key, type, name, count, top, x, turn, room }) => <div key={key} className="tf-card" data-tier={ticketTier(type, types)}
          style={{ transform: `translate(${x}px, ${(x / 60) ** 2 * 5}px) rotate(${turn}deg)` }}>
          <div className="tf-in" style={ticketTier(type, types) !== 'base' ? undefined : stockStyle(event)}>
            <TicketPaper event={event} />
            <div className="tf-art"><EventCover bare event={event} /></div>
            {top && (onCards || !room) && <p className="tf-name font-display" data-covered={room ? '' : undefined} style={room ? { maxWidth: room - 3 } : undefined}>{name}</p>}
            <p className="tf-count font-display tabular-nums">{top && `×${count}`}</p>
          </div>
        </div>)}
      </div>
      {!onCards && <ul className="tf-list">{groups.map(({ type, name, count }) => <li key={type.id}>{name} <span className="whitespace-nowrap">×{count}</span></li>)}</ul>}
      <p className="tf-note">{t('public.ticket.picked', { count: total })}</p>
    </div>
  )
}
