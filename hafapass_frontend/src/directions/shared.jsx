import { useEffect, useState } from 'react'
import apiClient from '../api/client'
import { formatEventDate, formatEventTime, eventTimeZone } from '../utils/eventTime'
import { formatTicketPrice, priceSummary } from '../utils/ticketPricing'
import { nextSalesOpening } from '../utils/eventPrimaryAction'

export function useListing() {
  const [state, set] = useState({ loading: true, events: [], fee: null })
  useEffect(() => {
    Promise.all([apiClient.get('/events', { params: { per_page: 40 } }), apiClient.get('/config')]).then(([events, config]) => {
      const list = events.data.events || []
      set({ loading: false, events: list, featured: list.find(item => item.is_featured) || list[0], config: config.data })
    })
  }, [])
  return state
}
export const day = (event, options) => formatEventDate(event.starts_at, eventTimeZone(event.timezone), { year: undefined, ...options })
export const part = (event, options) => formatEventDate(event.starts_at, eventTimeZone(event.timezone), { year: undefined, month: undefined, day: undefined, ...options })
export const clock = event => formatEventTime(event.starts_at, eventTimeZone(event.timezone)).replace(' Guam time', '').replace(' ChST', '')
export function price(event) {
  const summary = priceSummary(event.ticket_types)
  if (summary) return summary.kind === 'free' ? 'Free' : `From ${formatTicketPrice(summary.cents)}`
  const opens = nextSalesOpening(event.ticket_types)
  if (opens) return `On sale ${formatEventDate(opens, eventTimeZone(event.timezone), { month: 'short', year: undefined })}`
  return 'Sold out'
}
export const SITE = 'https://hafapass.shimizu-technology.com/events'
export const COLORS = { sports: ['#ffb12e', '#032827'], concert: ['#c9362e', '#fff'], festival: ['#0b6563', '#fff'], nightlife: ['#2a1746', '#fff'], dining: ['#ffd9a0', '#032827'], workshop: ['#b9d99a', '#032827'], fundraiser: ['#104342', '#fff'], family: ['#9fd8ea', '#032827'], business: ['#e7dfcf', '#032827'], other: ['#f4a48b', '#032827'] }
