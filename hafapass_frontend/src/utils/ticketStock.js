import { approvedImageUrl } from './eventPageDesign'

// Printed stock for events without artwork: ground, three shapes, and the ink
// or paper that reads on the ground (all 4.5:1 or better). No red ground: the
// stub is red, and it has to stand out from every ticket.
export const STOCKS = [
  ['#ffb12e', '#c9362e', '#032827', '#fff4dc', '#032827'],
  ['#0b6563', '#ffb12e', '#f5f1e8', '#032827', '#ffffff'],
  ['#f3e2bd', '#c9362e', '#0b6563', '#ffb12e', '#032827'],
  ['#2a1746', '#ff7a59', '#ffb12e', '#8b5fbf', '#ffffff'],
  ['#9fd8ea', '#0b6563', '#fff8e8', '#c9362e', '#032827'],
  ['#f4b8a0', '#7c2a2a', '#fff4dc', '#0b6563', '#032827'],
]

export function stockSeed(event) {
  let value = 7
  for (const letter of String(event?.slug || event?.id || '')) value = (value * 31 + letter.charCodeAt(0)) >>> 0
  return value
}

/**
 * Every event prints its own ticket, and the same one everywhere: on the event
 * page, the confirmation and the ticket itself. Those APIs share only the
 * slug and the artwork, so the stock is chosen from those two and nothing else.
 */
export function ticketStock(event) {
  const seed = stockSeed(event)
  const palette = STOCKS[seed % STOCKS.length]
  const art = approvedImageUrl(event?.cover_image_url, event?.image_asset_host) ? event.cover_image_url : null
  return { seed, palette, art }
}

/** Style variables for a solid stock; dyed stock uses the defaults. */
export function stockStyle(event) {
  const { art, palette } = ticketStock(event)
  return art ? undefined : { '--tk-ground': palette[0], '--tk-ink': palette[4], '--tk-line': `color-mix(in srgb, ${palette[4]} 32%, transparent)` }
}

/** Dearer tickets come on dark foil stock and free ones on plain white. */
export function ticketTier(type, types = []) {
  const price = item => item.all_in_price_cents ?? item.current_price_cents ?? item.price_cents ?? 0
  const paid = types.map(price).filter(cents => cents > 0)
  if (price(type) === 0) return 'free'
  return paid.length > 1 && price(type) === Math.max(...paid) && price(type) >= Math.min(...paid) * 1.5 ? 'top' : 'base'
}
