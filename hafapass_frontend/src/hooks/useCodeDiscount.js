import { useEffect, useState } from 'react'
import apiClient from '../api/client'
import { discountOf, discountRequest, mayCoverAll } from '../utils/checkoutCheck'

// What the applied code takes off, for deciding whether an order is a paid one.
// Asked only while that matters (`enabled`) and only for a code that could make
// the order free. Null until the server has answered.
export default function useCodeDiscount(event, lineItems, { subtotalCents, totalCents }, enabled) {
  const [answer, setAnswer] = useState(null)
  const needed = enabled && lineItems.length > 0 && mayCoverAll(event?.applied_code, lineItems, subtotalCents)
  // The whole code, not just its name: an organizer can change what it takes off.
  const order = needed ? JSON.stringify([event.id, event.applied_code, lineItems, subtotalCents, totalCents]) : null
  useEffect(() => {
    if (!order) return undefined
    const [id, applied_code, items, subtotal, total] = JSON.parse(order)
    let active = true
    // Someone tapping plus five times is asked about once.
    const timer = setTimeout(() => {
      Promise.resolve()
        .then(() => discountRequest(apiClient, { id, applied_code }, items, { subtotalCents: subtotal, totalCents: total }))
        .then(response => { if (active) setAnswer({ order, cents: discountOf(response?.data) }) })
        .catch(() => { /* Unknown: the check before checkout asks again. */ })
    }, 300)
    return () => { active = false; clearTimeout(timer) }
  }, [order])
  if (!order) return 0
  return answer?.order === order ? answer.cents : null
}

/** Whether something is left to pay: extras always are, tickets once the code is taken off. */
export const leftToPay = (ticketCents, discountCents, extrasCents = 0) => (
  extrasCents > 0 || (discountCents !== null && ticketCents - discountCents > 0)
)

/** Whether the tickets are known to cost nothing. A discount still being asked about is not a yes. */
export const knownFree = (ticketCents, discountCents) => ticketCents <= 0 || (discountCents !== null && ticketCents - discountCents <= 0)
