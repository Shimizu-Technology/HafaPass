import { created, json, notFound, unprocessable } from './respond'
import { recordBoxOfficeSale } from '../staff/responses'

const fictionalEmail = 'player@example.invalid'
// The demo keeps its data in memory, which a reload wipes. Keep completed
// box-office receipts for this tab so a reload can show them again, as the
// real API does. Preview-only convenience; storage failures are ignored.
const STORAGE_KEY = 'hafapass-demo:box-office-receipts'
const MAX_STORED = 20

function loadStoredReceipts() {
  try {
    const stored = JSON.parse(window.sessionStorage.getItem(STORAGE_KEY) || '[]')
    return new Map(Array.isArray(stored) ? stored.filter(entry => Array.isArray(entry) && entry.length === 2) : [])
  } catch {
    return new Map()
  }
}

function saveStoredReceipts(orders) {
  try {
    window.sessionStorage.setItem(STORAGE_KEY, JSON.stringify([...orders].slice(-MAX_STORED)))
  } catch {
    // Storage can be unavailable (private mode, quota); the demo still works in memory.
  }
}

export async function handle({ method, path, body, state, config }) {
  const match = path.match(/^\/organizer\/events\/(\d+)\/box_office(?:\/(orders|recover|drawer_report)(?:\/(\d+)(\/email)?)?)?$/)
  if (!match) return undefined

  const [, eventId, section, orderId, emailAction] = match
  const event = state.staff.events.find(item => String(item.id) === eventId)
  if (!event) return undefined
  const fixtures = state.boxOfficePrint ||= { orders: loadStoredReceipts(), attempts: new Map() }

  if (method === 'post' && !section && body.payment_method === 'door_cash') {
    const key = config.headers?.get?.('Idempotency-Key')
    if (key && fixtures.attempts.has(key)) return json(fixtures.attempts.get(key))
    const buyer = {
      ...body,
      buyer_name: body.buyer_name ? 'Player 1' : '',
      buyer_email: body.buyer_email ? fictionalEmail : '',
    }
    const order = recordBoxOfficeSale(state.staff, event, buyer)
    const admitted = body.admit_now === true
    const salesLocation = body.sales_location || 'Door'
    const receipt = {
      id: order.id,
      event_id: event.id,
      reference: `DEMO-BOX-OFFICE-PRINT-${order.id}`,
      status: order.status,
      total_cents: order.total_cents,
      payment_method: 'door_cash',
      sales_location: salesLocation,
      seller_name: 'Demo Staff',
      admitted,
      admitted_count: admitted ? order.tickets.length : 0,
      event_title: event.title,
      email: buyer.buyer_email || null,
      email_available: true,
      email_status: buyer.buyer_email ? 'queued' : null,
      admissions: order.tickets.map((ticket, index) => ({
        id: order.id * 1000 + index,
        scan_credential: `fictional-print-ticket-${order.id}-${index}`,
        tier: ticket.ticket_type_name,
        status: admitted ? 'checked_in' : 'issued',
        admitted,
        attendee_name: buyer.buyer_name || null,
        event: { title: event.title, starts_at: event.starts_at, timezone: event.timezone, venue_name: event.venue_name },
      })),
    }
    const result = { ...order, sales_location: salesLocation, admitted, admitted_count: receipt.admitted_count, receipt }
    fixtures.orders.delete(order.id)
    fixtures.orders.set(order.id, receipt)
    saveStoredReceipts(fixtures.orders)
    if (key) fixtures.attempts.set(key, result)
    return created(result)
  }

  if (method === 'get' && section === 'orders' && !orderId) {
    const list = [...fixtures.orders.values()]
      .filter(r => String(r.event_id) === eventId)
      .reverse()
      .map(r => ({
        id: r.id,
        reference: r.reference,
        seller_name: r.seller_name || 'Demo Staff',
        sales_location: r.sales_location || 'Door',
        total_cents: r.total_cents,
        status: r.status,
        admitted: Boolean(r.admitted),
        admitted_count: r.admitted_count || 0,
        ticket_count: r.admissions?.length || 0,
      }))
    return json({ orders: list })
  }

  if (method === 'get' && section === 'recover') {
    const key = config.headers?.get?.('Idempotency-Key')
    const found = key ? fixtures.attempts.get(key) : null
    if (!found) {
      return json({
        found: false,
        state: 'not_found',
        order_id: null,
        reference: null,
        status: null,
        payment_method: null,
        sales_location: null,
        card_sale_accessible: false,
        card_present_payment: null,
        receipt: null,
      })
    }
    return json({
      found: true,
      state: 'completed',
      order_id: found.id,
      reference: found.receipt?.reference || null,
      status: found.status || 'completed',
      payment_method: found.payment_method || 'door_cash',
      sales_location: found.sales_location || 'Door',
      card_sale_accessible: false,
      card_present_payment: null,
      receipt: found.receipt || null,
    })
  }

  if (method === 'get' && section === 'drawer_report') {
    const list = [...fixtures.orders.values()].filter(r => String(r.event_id) === eventId)
    const totalCash = list.reduce((sum, r) => sum + (r.total_cents || 0), 0)
    const totalTickets = list.reduce((sum, r) => sum + (r.admissions?.length || 0), 0)
    const byLocationMap = new Map()
    for (const r of list) {
      const loc = r.sales_location || 'Door'
      const cur = byLocationMap.get(loc) || { location: loc, orders_count: 0, tickets_count: 0, cash_cents: 0, cash_refunded_cents: 0, card_cents: 0, total_cents: 0 }
      cur.orders_count += 1
      cur.tickets_count += r.admissions?.length || 0
      cur.cash_cents += r.total_cents || 0
      cur.total_cents += r.total_cents || 0
      byLocationMap.set(loc, cur)
    }
    return json({
      event_id: event.id,
      currency: 'USD',
      scope: 'all',
      totals: {
        orders_count: list.length,
        tickets_count: totalTickets,
        cash_cents: totalCash,
        cash_refunded_cents: 0,
        card_cents: 0,
        card_refunded_cents: 0,
        total_cents: totalCash,
      },
      by_seller: list.length ? [{
        seller_id: 1,
        seller_name: 'Demo Staff',
        orders_count: list.length,
        tickets_count: totalTickets,
        cash_cents: totalCash,
        cash_refunded_cents: 0,
        card_cents: 0,
        total_cents: totalCash,
      }] : [],
      by_location: [...byLocationMap.values()],
    })
  }

  if (section !== 'orders' || !orderId) return undefined
  const receipt = fixtures.orders.get(Number(orderId))
  if (!receipt || String(receipt.event_id) !== eventId) return notFound()
  if (method === 'get' && !emailAction) return json(receipt)
  if (method === 'post' && emailAction) {
    if (!body.email) return unprocessable('Enter a fictional buyer email.')
    receipt.email = fictionalEmail
    receipt.email_status = 'queued'
    saveStoredReceipts(fixtures.orders)
    return json({ email: receipt.email, email_status: receipt.email_status }, 202)
  }
  return undefined
}
