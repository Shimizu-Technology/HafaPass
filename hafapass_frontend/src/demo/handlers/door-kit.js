import { json, unprocessable } from './respond'

// Door kit screens in the demo preview: the walk-up sign, the end-of-night
// summary and the box office "Undo last sale" offer. Fictional data only.
const PUBLIC_SITE = 'https://hafapass.example'

const findEvent = (state, eventId) => state.staff?.events?.find(item => String(item.id) === eventId)
const allIn = cents => (cents > 0 ? cents + Math.round(cents * 0.06) + 50 : 0)

function typeJson(type, visibility = 'public') {
  return {
    id: type.id, name: type.name, visibility, is_pass: Boolean(type.is_pass), price_cents: type.price_cents,
    all_in_price_cents: allIn(type.price_cents), sold_out: false,
  }
}

function doorKit(event) {
  const types = (event.ticket_types || []).filter(type => type.on_sale !== false)
  return {
    event: { id: event.id, title: event.title, slug: event.slug, status: event.status, starts_at: event.starts_at,
      ends_at: event.ends_at, timezone: event.timezone || 'Pacific/Guam', venue_name: event.venue_name },
    public_url: `${PUBLIC_SITE}/events/${event.slug}`,
    sales_status: event.status === 'published'
      ? { on_sale: true, reason: null, message: 'On sale.' }
      : { on_sale: false, reason: 'not_published', message: 'Not on sale yet: this event is not published.' },
    ticket_types: types.map(type => typeJson(type)),
    access_codes: [{
      code: 'DEMODOOR', discounts: false, discount_label: null, remaining_uses: null, expires_at: null,
      ticket_types: [typeJson({ id: 990001, name: 'Adult — door price (demo)', price_cents: 1500 }, 'hidden')],
    }],
    can_manage_codes: true,
  }
}

function sellerRow(extra, cash) {
  return { orders_count: 2, tickets_count: 5, cash_orders_count: 2, cash_gross_cents: cash, cash_refunded_cents: 0, cash_cents: cash,
    cash_proceeds_cents: cash, card_orders_count: 0, card_cents: 0, total_cents: cash, ...extra }
}

function nightSummary(event) {
  return {
    event: { id: event.id, title: event.title, slug: event.slug, timezone: event.timezone || 'Pacific/Guam', venue_name: event.venue_name },
    generated_at: new Date().toISOString(), currency: 'USD', includes_amounts: true, includes_counts: true,
    channels: [
      { key: 'online', orders_count: 6, tickets_count: 11, gross_cents: 20350, refunded_cents: 0, net_cents: 20350 },
      { key: 'online_free', orders_count: 1, tickets_count: 2, gross_cents: 0, refunded_cents: 0, net_cents: 0 },
      { key: 'door_card', orders_count: 2, tickets_count: 3, gross_cents: 4600, refunded_cents: 0, net_cents: 4600 },
      { key: 'door_cash', orders_count: 4, tickets_count: 10, gross_cents: 13300, refunded_cents: 1200, net_cents: 12100 },
      { key: 'comps', orders_count: 1, tickets_count: 2, gross_cents: 0, refunded_cents: 0, net_cents: 0 },
    ],
    channel_totals: { orders_count: 14, tickets_count: 28, gross_cents: 38250, refunded_cents: 1200, net_cents: 37050 },
    ticket_types: [
      { name: 'Adult (demo)', sold_count: 18, active_count: 18, free: false, pass: false, gross_cents: 30600 },
      { name: 'Child (demo)', sold_count: 6, active_count: 5, free: false, pass: false, gross_cents: 7200 },
      { name: 'Under 5 (demo)', sold_count: 5, active_count: 5, free: true, pass: false, gross_cents: 0 },
    ],
    refunds: { refunds_count: 0, voids_count: 1, refunded_cents: 0, voided_cents: 1200 },
    check_ins: { admitted_count: 21, door_sold_admitted_count: 13, online_admitted_count: 6, guest_list_admitted_count: 2, re_entry_count: 3 },
    drawer: {
      by_seller: [sellerRow({ seller_name: 'Demo Staff' }, 7300), sellerRow({ seller_name: 'Volunteer Seller (demo)' }, 4800)],
      by_location: [sellerRow({ location: 'Door' }, 12100)],
      totals: sellerRow({ orders_count: 4 }, 12100),
    },
    payout: { status: 'sales_open', status_label: 'Sales open', statement_reconciles: true, door_cash_cents: 12100,
      organizer_terminal_cents: 4370, hafapass_holds_cents: 18900, net_proceeds_cents: 23270, transferred_cents: 0,
      in_progress_cents: 0, reserve_held_cents: 0, still_to_come_label: 'Still to come', still_to_come_cents: 23270 },
    reconciliation: {},
    reconciles: true,
  }
}

const csv = rows => new Blob([rows.map(row => row.map(value => `"${String(value ?? '').replaceAll('"', '""')}"`).join(',')).join('\n')],
  { type: 'text/csv;charset=utf-8' })

export async function handle({ method, path, state }) {
  const match = path.match(/^\/organizer\/events\/(\d+)\/(door_kit|night_summary|night_summary\/export|box_office_undo)$/)
  if (!match) return undefined
  const [, eventId, section] = match
  const event = findEvent(state, eventId)
  if (!event) return undefined

  if (section === 'box_office_undo') {
    if (method === 'get') return json({ sale: null, checked_at: new Date().toISOString(), timezone: event.timezone || 'Pacific/Guam' })
    return unprocessable('Undo last sale is not available in the demo preview.')
  }
  if (method !== 'get') return undefined
  if (section === 'door_kit') return json(doorKit(event))
  const summary = nightSummary(event)
  if (section === 'night_summary') return json(summary)
  return json(csv([['section', 'line', 'count', 'amount', 'note'],
    ...summary.channels.map(row => ['Tickets by channel', row.key, row.tickets_count, (row.net_cents / 100).toFixed(2), 'demo'])]))
}
