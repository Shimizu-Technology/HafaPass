import { nextSalesOpening } from './eventPrimaryAction'
import { formatEventDate } from './eventTime'
import { matchesGuamWindow } from './guamDiscoveryWindow'
import { isTicketPurchasable, isTicketSaleUnavailable, remainingTickets } from './ticketPricing'

/** What a card says about buying: { tag, tone, available }. No tag means "on sale". */
export function listingState(event, t) {
  if (event.status === 'completed') return { tag: t('events.pastEvent'), tone: 'closed', available: false }
  const saleTypes = event.ticket_types?.filter(ticket => !isTicketSaleUnavailable(ticket))
  const available = !saleTypes || saleTypes.some(isTicketPurchasable)
  if (available) return { tag: matchesGuamWindow(event.starts_at, 'tonight') ? t('buyer.Events.tonight') : null, tone: 'now', available }
  const hasInventory = saleTypes.some(ticket => {
    const remaining = remainingTickets(ticket)
    return remaining === null || remaining > 0
  })
  const opensAt = hasInventory ? nextSalesOpening(saleTypes) : null
  if (opensAt) return { tag: t('eventActions.cardOnSale', { date: formatEventDate(opensAt, event.timezone, { month: 'short', year: undefined }) }), tone: 'later', available }
  if (hasInventory || (saleTypes.length === 0 && event.ticket_types.length > 0)) return { tag: t('events.salesUnavailable'), tone: 'closed', available }
  return { tag: t('events.soldOut'), tone: 'closed', available }
}
