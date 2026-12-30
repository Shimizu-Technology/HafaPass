import { formatTicketPrice, isTicketPurchasable, isTicketSaleUnavailable, remainingTickets, ticketAllInCents, ticketPriceCents } from './ticketPricing'

// One rule for the event page: before it moves someone on, what they picked is
// compared with the event as it is now. Whatever differs is named, and nothing
// is dropped or priced again without a word.

export const typeOf = (event, id) => event.ticket_types?.find(type => type.id === id)
/** Still sold on this event. Each seat has its own status besides this. */
export const typeOnSale = type => Boolean(type) && type.on_sale !== false && !isTicketSaleUnavailable(type)
/** How many of a ticket one order can have. */
export const maxTickets = type => (!isTicketPurchasable(type) || ticketPriceCents(type) === null ? 0
  : Math.max(0, Math.min(type.max_per_order || 10, type.max_per_buyer || Infinity, remainingTickets(type) ?? 0)))
export const maxExtras = item => Math.max(0, Math.min(item.quantity_remaining ?? 10, 10))
/** A count above what is left comes down to it, and only the buyer brings it up again. */
export function lowerCounts(counts, items, most) {
  const over = items.filter(item => counts[item.id] > most(item))
  return over.length ? { ...counts, ...Object.fromEntries(over.map(item => [item.id, most(item)])) } : counts
}
export const extrasOnSale = event => event.catalog_purchasable === true && event.catalog_items?.length > 0
const extraOf = (event, id) => event.catalog_items?.find(item => String(item.id) === String(id))

export const CODE_REASONS = {
  not_found: 'eventCodes.notFound',
  inactive: 'eventCodes.inactive',
  not_started: 'eventCodes.notStarted',
  expired: 'eventCodes.expired',
  used_up: 'eventCodes.usedUp',
}
const codeTerms = code => JSON.stringify([code.kind, code.discount_type, code.discount_value, code.discount_scope, [...(code.ticket_type_ids || [])].sort()])
// Only a code that worked can stop working. Another code, or none, is the buyer's own doing.
function codeChange(was, is) {
  if (!was?.valid || is?.code !== was.code) return null
  if (!is.valid) return { code: is.code, reason: is.error_code }
  return codeTerms(was) === codeTerms(is) ? null : { code: is.code }
}

export const NO_CHANGES = { gone: [], short: [], priced: [], code: null }
export const anyChange = ({ gone, short, priced, code }) => gone.length + short.length + priced.length > 0 || Boolean(code)

/** What differs for these picks between two readings of the same event.
 *  Donations and extras stand on their own setting, never on the tickets'. */
export function orderChanges(before, now, { lineItems = [], extras = {}, code = true }) {
  const shut = before.purchasable !== false && now.purchasable === false
  const picks = [
    ...lineItems.map(({ ticket_type_id: id, quantity }) => {
      const is = typeOf(now, id)
      return { id, quantity, was: typeOf(before, id), is, open: !shut && Boolean(is) && isTicketPurchasable(is), most: maxTickets, price: ticketAllInCents }
    }),
    ...Object.entries(extras).map(([id, { quantity }]) => {
      const is = extraOf(now, id)
      return { id, extra: true, quantity, was: extraOf(before, id), is, open: extrasOnSale(now) && Boolean(is) && maxExtras(is) > 0,
        most: maxExtras, price: item => (item.kind === 'donation' ? null : item.price_cents) }
    }),
  ]
  const closed = picks.filter(pick => !pick.open)
  const left = picks.filter(pick => pick.open && pick.was)
  return {
    closedTickets: closed.filter(pick => !pick.extra).map(pick => pick.id),
    closedExtras: closed.filter(pick => pick.extra).map(pick => pick.id),
    gone: closed.map(({ is, was }) => (is || was)?.name).filter(Boolean),
    short: left.filter(({ quantity, was, is, most }) => most(was) >= quantity && most(is) < quantity).map(({ id, extra = false, is, most }) => ({ id, extra, name: is.name, count: most(is) })),
    priced: left.filter(({ was, is, price }) => price(was) !== price(is)).map(({ is, price }) => ({ name: is.name, cents: price(is) })),
    code: code ? codeChange(before.applied_code, now.applied_code) : null,
  }
}

const seatCents = seat => seat.all_in_price_cents ?? seat.price_cents

/** The same for seats, against a newer map. Seats already held come without a
 *  map: it says they are taken, and shows the next buyer's price, not theirs. */
export function seatChanges(seats, map, typeClosed = () => false) {
  const now = new Map(map?.sections.flatMap(section => section.rows.flatMap(row => row.seats)).map(seat => [seat.id, seat]))
  const open = seat => !typeClosed(seat.ticket_type_id) && (!map || (!map.suspended
    && now.get(seat.id)?.ticket_type_id === seat.ticket_type_id && now.get(seat.id).status === 'available'))
  const closed = seats.filter(seat => !open(seat))
  const priced = map ? seats.filter(seat => open(seat) && seatCents(now.get(seat.id)) !== seatCents(seat)) : []
  return {
    ...NO_CHANGES,
    closedIds: closed.map(seat => seat.id),
    gone: closed.map(seat => seat.display_label),
    priced: priced.map(seat => ({ name: seat.display_label, cents: seatCents(now.get(seat.id)) })),
  }
}

/** The changes in words. */
export function changeText(t, { gone, short, priced, code }) {
  return [
    gone.length > 0 && t('public.event.takenOff', { count: gone.length, names: gone.join(', ') }),
    short.length > 0 && t('public.event.fewerLeft', { items: short.map(({ name, count }) => `${name} × ${count}`).join(', ') }),
    priced.length > 0 && t('public.event.priceChanged', { items: priced.map(({ name, cents }) => `${name} ${formatTicketPrice(cents, t('events.free'))}`).join(', ') }),
    code && (code.reason ? t(CODE_REASONS[code.reason] || CODE_REASONS.not_found, { code: code.code }) : t('public.event.codeChanged', { code: code.code })),
  ].filter(Boolean).join(' ')
}
