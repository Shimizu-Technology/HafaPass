import { isTicketSaleUnavailable } from './ticketPricing'

// The last look before a seat hold or checkout. Everything asked for one press
// shares one deadline: phones on Guam can be slow, but nobody waits forever.
export const CHECK_MS = 8_000
const RETRY_MS = 1_000

// Asking again can only help with a lost connection or a busy server.
const mayClear = error => {
  const status = error?.response?.status
  return !(status >= 400 && status < 500) || [408, 425].includes(status)
}

/** `ask(request)` repeats a failed request until it answers, and gives its
 *  data, or null when there is no answer in time. Call `end` when done. */
export function startCheck(limit = CHECK_MS) {
  let over = false
  let stop
  const ended = new Promise(resolve => { stop = () => { over = true; resolve(null) } })
  const deadline = setTimeout(stop, limit)
  const answer = async request => {
    while (!over) {
      try {
        const { data } = await request()
        if (data && typeof data === 'object') return data
      } catch (error) {
        if (!mayClear(error)) return null
      }
      if (!over) await new Promise(resolve => { setTimeout(resolve, RETRY_MS) })
    }
    return null
  }
  return {
    ask: request => Promise.race([ended, answer(request)]),
    end: () => { clearTimeout(deadline); stop() },
  }
}

/** A code that could bring these tickets all the way down to $0. The server
 *  rounds to whole cents, so 99% off a 50¢ ticket is free too: at most half a
 *  cent may be left on each ticket. */
export const mayCoverAll = (code, lineItems, subtotalCents) => Boolean(code?.valid) && code.discount_value > 0
  && !(code.discount_type === 'percentage'
    && subtotalCents * (100 - code.discount_value) > 50 * lineItems.reduce((sum, item) => sum + item.quantity, 0))

/** What the server takes off these tickets for the event's applied code. */
export const discountRequest = (apiClient, event, lineItems, { subtotalCents, totalCents }) => apiClient.post('/promo_codes/validate', {
  event_id: event.id,
  code: event.applied_code.code,
  line_items: lineItems.map(({ ticket_type_id, quantity }) => ({ ticket_type_id, quantity })),
  subtotal_cents: subtotalCents,
  total_cents: totalCents,
})

export const discountOf = answer => (answer?.valid && Number.isSafeInteger(answer.discount_cents) ? answer.discount_cents : 0)

// Still sold on this event. Each seat has its own status besides this.
export const typeOnSale = type => Boolean(type) && type.on_sale !== false && !isTicketSaleUnavailable(type)
