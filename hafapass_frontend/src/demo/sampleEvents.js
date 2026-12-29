// Twenty fictional events for judging the public pages with a full calendar,
// one big event, or none (`?sample=20|1|0`, or the links in the demo banner).
// `?sample=classic` lists the five longer demo events from demoFixtures.js.
// Dates move with today so "Tonight" and "This weekend" always have something.
import { demoSampleSize } from '../utils/demoMode'
import { DEMO_ORGANIZERS, DEMO_VENUES } from './demoFixtures'
import lanternMarket from './art/lantern-market.webp'
import villageHoops from './art/village-hoops.webp'
import reefRun from './art/reef-run.webp'
import lowTide from './art/low-tide.webp'
import grillOff from './art/grill-off.webp'
import weaveClass from './art/weave-class.webp'
import bigLaughs from './art/big-laughs.webp'
import lighthouse from './art/lighthouse.webp'
import ukeCircle from './art/uke-circle.webp'
import coralGala from './art/coral-gala.webp'
import paddleDay from './art/paddle-day.webp'
import yardFilms from './art/yard-films.webp'

export const SAMPLE_EVENTS_SENTINEL = 'HAFAPASS_DEMO_SAMPLE_EVENTS_SENTINEL'

const TIMEZONE = 'Pacific/Guam'
const pad = value => String(value).padStart(2, '0')
const at = (days, time) => {
  const guam = new Date(Date.now() + 10 * 3600_000 + days * 86_400_000)
  return `${guam.getUTCFullYear()}-${pad(guam.getUTCMonth() + 1)}-${pad(guam.getUTCDate())}T${time}:00+10:00`
}
// Tonight's sample, until tonight is over: then it is tomorrow's. Dates are set
// once per page load, because an event never changes its date under a buyer.
const tonight = until => (new Date(Date.now() + 10 * 3600_000).toISOString().slice(11, 16) >= until ? 1 : 0)
// Days until the next given weekday (0 = Sunday), never today.
const next = (weekday, weeks = 0) => {
  const today = new Date(Date.now() + 10 * 3600_000).getUTCDay()
  return ((weekday - today + 7) % 7 || 7) + weeks * 7
}
const fee = cents => (cents ? Math.round(cents * 0.05) + 100 : 0)

const studio = DEMO_ORGANIZERS['coral-lantern-studio-demo']
const alumni = DEMO_ORGANIZERS['island-alumni-sports-demo']
const pavilion = DEMO_VENUES['starfruit-lane-pavilion-demo']
const plaza = DEMO_VENUES['pelican-row-plaza-demo']
const gym = DEMO_VENUES['breadfruit-road-gym-demo']

let ticketId = 30000
function type(name, cents, { left = 80, sold = 120, onSale = true, opensAt, description = /family|four/i.test(name) ? 'Entry for four people.' : 'One person, one entry.' } = {}) {
  ticketId += 1
  return {
    id: ticketId, name, description, price_cents: cents, current_price_cents: cents,
    service_fee_cents: fee(cents), all_in_price_cents: cents + fee(cents), regular_all_in_price_cents: cents + fee(cents),
    quantity_available: left + sold, quantity_sold: sold, quantity_remaining: left, max_per_order: 8, on_sale: onSale,
    ...(opensAt ? { pricing_schedule: { timezone: TIMEZONE, active_tier: null, next_tier: { name: 'Advance', tier_type: 'time_based', starts_at: opensAt, price_cents: cents, all_in_price_cents: cents + fee(cents) } } } : {}),
  }
}

let eventId = 300
function event({ slug, title, short, category, label, days, from, to, venue, organizer = studio, art, featured = false, types, sections = [], purchasable = true, attendees = 0 }) {
  eventId += 1
  return {
    id: eventId, slug, title, short_description: short,
    description: `${short}\n\nThis is a sample event made up for this preview. The organizer, venue, people and prices are fictional.`,
    category, category_label: label, status: 'published', purchasable, is_featured: featured, assigned_seating: false,
    transfers_enabled: true, service_fee_includes_processing: true, buyer_fee_percent: 100, age_restriction: 'all_ages',
    timezone: TIMEZONE, starts_at: at(days, from), ends_at: at(days, to), doors_open_at: null,
    venue_name: venue.name, venue_address: venue.address, venue_city: venue.village, venue: { slug: venue.slug, name: venue.name },
    organizer, seller: { seller_name: organizer.business_name, ticketing_service: 'HåfaPass', operator_name: null },
    image_asset_host: 'demo-local', cover_image_url: art || null, show_attendees: attendees > 0, attendee_count: attendees,
    attendees_preview: attendees ? ['Avery Lindqvist', 'Bram Okafor', 'Calla Yorke', 'Dashiell Pruitt'] : [],
    favorited: false, reminder: null, page_customization: { sections }, ticket_types: types,
  }
}

const SPORT = ['sports', 'Sports & Fitness']
const MUSIC = ['concert', 'Music & Concerts']
const FEST = ['festival', 'Festivals & Culture']
const NIGHT = ['nightlife', 'Nightlife']
const FOOD = ['dining', 'Food & Drink']
const CLASS = ['workshop', 'Classes & Workshops']
const make = ([category, label], details) => event({ category, label, ...details })

const SAMPLED = [
  make(FEST, { slug: 'lantern-market', title: 'Lantern Market', short: 'Food stalls, makers and live music under the lights.', days: next(6), from: '17:00', to: '22:00', venue: plaza, art: lanternMarket, featured: true, attendees: 290,
    types: [type('General admission', 1200, { left: 186, sold: 214 }), type('Family of four', 4000, { left: 24, sold: 36 }), type('Under 5', 0, { left: 90, sold: 40 })],
    sections: [{ type: 'schedule', enabled: true, items: [{ time: '5:00 PM', title: 'Gates and food stalls open', note: '' }, { time: '7:00 PM', title: 'Lanterns lit', note: '' }, { time: '7:30 PM', title: 'Live music', note: '' }] }] }),
  make(NIGHT, { slug: 'open-mic-night', title: 'Open Mic Night', short: 'Five minutes each. Sign up at the door.', days: tonight('23:30'), from: '19:00', to: '23:30', venue: pavilion, types: [type('Entry', 500)] }),
  make(NIGHT, { slug: 'low-tide', title: 'Low Tide: All Night', short: 'House, disco and island edits until late.', days: next(5), from: '21:00', to: '23:59', venue: pavilion, art: lowTide, types: [type('Advance', 2000, { left: 9, sold: 191 }), type('Table for six', 18000, { left: 2, sold: 6, description: 'Entry for six people.' })] }),
  make(SPORT, { slug: 'reef-run-5k', title: 'Reef Run 5K', short: 'A sunrise 5K along the water, with a kids’ mile after.', days: next(0), from: '06:00', to: '09:00', venue: plaza, organizer: alumni, art: reefRun, types: [type('5K runner', 2500), type('Kids’ mile', 0)] }),
  make(MUSIC, { slug: 'uke-circle', title: 'Uke Circle', short: 'Bring a ukulele or borrow one. Beginners welcome.', days: next(3), from: '18:00', to: '19:30', venue: pavilion, art: ukeCircle, types: [type('Free seat', 0)] }),
  make(SPORT, { slug: 'village-hoops-classic', title: 'Village Hoops Classic', short: 'Eight village teams, one night, one court.', days: next(6, 1), from: '17:30', to: '22:00', venue: gym, organizer: alumni, art: villageHoops, attendees: 92, types: [type('Bleacher seat', 1000), type('Student', 500)] }),
  make(FOOD, { slug: 'grill-off', title: 'Grill Off', short: 'Twelve teams cook. You taste and vote.', days: next(0, 1), from: '11:00', to: '15:00', venue: plaza, art: grillOff, types: [type('Tasting pass', 1800, { left: 0, sold: 300 })], purchasable: false }),
  make(CLASS, { slug: 'weave-a-basket', title: 'Weave a Basket', short: 'A beginner’s morning. Leaves and tools included.', days: next(6, 1), from: '09:00', to: '12:00', venue: plaza, art: weaveClass, types: [type('One seat', 3500, { left: 6, sold: 14 })] }),
  make(['business', 'Business & Networking'], { slug: 'small-business-breakfast', title: 'Small Business Breakfast', short: 'Coffee, three short talks and time to meet people.', days: next(4, 1), from: '07:30', to: '09:00', venue: pavilion, types: [type('Breakfast included', 1500)] }),
  make(['other', 'Other'], { slug: 'big-laughs', title: 'Big Laughs', short: 'Five comics. No refunds for groaning.', days: next(5, 1), from: '20:00', to: '22:00', venue: pavilion, art: bigLaughs, types: [type('General admission', 2200)] }),
  make(['family', 'Family'], { slug: 'lighthouse-keeper', title: 'The Lighthouse Keeper', short: 'A new play for ages six and up, by a cast of twelve.', days: next(5, 2), from: '18:30', to: '20:30', venue: gym, art: lighthouse, types: [type('Adult', 1500), type('Child', 800)] }),
  make(['fundraiser', 'Fundraisers & Nonprofits'], { slug: 'coral-gala', title: 'The Coral Gala', short: 'Dinner, dancing and a silent auction for the reef nursery.', days: next(6, 2), from: '18:00', to: '23:00', venue: pavilion, art: coralGala, types: [type('One seat', 12500), type('Table of ten', 110000, { left: 4, sold: 16, description: 'Entry for ten people.' })] }),
  make(SPORT, { slug: 'paddle-day', title: 'Paddle Day', short: 'Try an outrigger with a crew that knows what it’s doing.', days: next(0, 2), from: '08:00', to: '12:00', venue: plaza, organizer: alumni, art: paddleDay, types: [type('Paddler', 1000, { onSale: false, opensAt: at(6, '10:00') })], purchasable: false }),
  make(['family', 'Family'], { slug: 'yard-films', title: 'Yard Films', short: 'A big screen, a big lawn and a film the whole family can watch.', days: next(5, 3), from: '19:00', to: '21:30', venue: plaza, art: yardFilms, types: [type('Free entry', 0)] }),
  make(CLASS, { slug: 'first-photos', title: 'Your First Good Photo: A Two-Hour Phone Camera Workshop for Absolute Beginners and Their Parents', short: 'Bring the phone you already have.', days: next(6, 3), from: '10:00', to: '12:00', venue: pavilion, types: [type('One seat', 2000)] }),
  make(FEST, { slug: 'plant-swap', title: 'Plant Swap', short: 'Bring a cutting, leave with another.', days: next(0, 3), from: '09:00', to: '11:30', venue: plaza, types: [type('Free entry', 0)] }),
  make(SPORT, { slug: 'sand-court-open', title: 'Sand Court Open', short: 'Four-person beach volleyball, all levels.', days: next(6, 4), from: '08:00', to: '16:00', venue: pavilion, organizer: alumni, types: [type('Team of four', 8000), type('Spectator', 0)] }),
  make(MUSIC, { slug: 'choir-night', title: 'Choir Night', short: 'Three choirs share one stage.', days: next(5, 4), from: '19:00', to: '21:00', venue: gym, types: [type('General admission', 1000)] }),
  make(FOOD, { slug: 'long-table-supper', title: 'Long Table Supper', short: 'One table, sixty seats, six courses.', days: next(6, 5), from: '18:30', to: '21:30', venue: plaza, types: [type('One seat', 7500, { left: 12, sold: 48 })] }),
  make(CLASS, { slug: 'sunrise-stretch', title: 'Sunrise Stretch', short: 'An easy hour by the water.', days: next(0, 5), from: '06:15', to: '07:15', venue: pavilion, types: [type('One mat', 800)] }),
]

// Hard cases, reachable by link only and never listed: odd posters, long
// words, many ticket types, several days. /events/test-<name>
const poster = (width, height, ground, ink, bottom = 'DOORS AT SIX · BRING A CHAIR') => `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}"><rect width="100%" height="100%" fill="${ground}"/><g fill="${ink}" font-family="Arial,sans-serif" font-weight="700" text-anchor="middle"><text x="50%" y="${height * .3}" font-size="${width * .13}">TEST</text><circle cx="${width / 2}" cy="${height * .55}" r="${width * .12}"/><text x="50%" y="${height - 14}" font-size="${width * .045}">${bottom}</text></g></svg>`)}`
const edge = (slug, title, art, more = {}) => ({ ...make(FEST, { slug: `test-${slug}`, title, short: 'A test event for awkward content.', days: 9, from: '18:00', to: '21:00', venue: plaza, art, types: [type('General admission', 1200), type('Front row', 4000)] }), ...more })
const EDGE_EVENTS = [
  edge('tall', 'Tall Poster', poster(800, 1000, '#7a1f3d', '#ffe1b0')),
  edge('square', 'Square Poster', poster(900, 900, '#1d4f91', '#ffffff')),
  edge('bottom', 'Words at the Bottom', poster(1600, 900, '#0f5132', '#fff3c4', 'EVERY WORD DOWN HERE HAS TO SHOW')),
  edge('black', 'Near Black', poster(1600, 900, '#050505', '#3a3a3a')),
  edge('white', 'Near White', poster(1600, 900, '#fdfdfd', '#e2e2e2')),
  edge('neon', 'Neon', poster(1600, 900, '#39ff14', '#ff00e6')),
  edge('grey', 'Grey', poster(1600, 900, '#7b7b7b', '#5c5c5c')),
  edge('past', 'Over and Done', null, { starts_at: at(-3, '18:00'), ends_at: at(-3, '21:00'), purchasable: false }),
  edge('cancelled', 'Called Off', poster(1600, 900, '#3b2a6b', '#ffd2f0'), { status: 'cancelled', purchasable: false }),
  edge('postponed', 'Moved to Later', null, { status: 'postponed', purchasable: false }),
  edge('long', 'The Forty-Third Annual Island-Wide Celebration of Weaving, Song, Food and Outrigger Paddling', null, {
    venue_name: 'Governor Joseph Flores Memorial Beach Park Upper Pavilion and Overflow Lawn', venue: null,
    starts_at: at(next(5, 1), '18:00'), ends_at: at(next(5, 1) + 2, '22:00'), doors_open_at: at(next(5, 1), '17:15'),
    ticket_types: [type('Three-day pass', 6000), type('Friday only', 2500), type('Saturday only, with the long table lunch included', 4800), type('Sunday only', 2500), type('Early entry', 3000, { left: 0, sold: 200 }), type('Under 5', 0)],
  }),
]

export const SAMPLE_EVENTS = [...SAMPLED, ...EDGE_EVENTS]
const pick = (...slugs) => slugs.map(slug => SAMPLED.find(item => item.slug === slug))
export const SAMPLE_COLLECTIONS = [
  { id: 811, slug: 'after-dark-demo', title: 'After dark', description: 'Lights, comics and late sets.', events: pick('low-tide', 'lantern-market', 'big-laughs', 'yard-films') },
  { id: 812, slug: 'out-in-the-sun-demo', title: 'Out in the sun', description: 'Mornings on the water and on the grass.', events: pick('reef-run-5k', 'paddle-day', 'plant-swap') },
  { id: 813, slug: 'learn-something-demo', title: 'Learn something', description: 'Small classes with everything included.', events: pick('weave-a-basket', 'first-photos') },
]
export function listedSampleEvents(classic) {
  // Like the live API, a listing leaves out what has ended since the page loaded.
  const all = SAMPLED.filter(event => Date.parse(event.ends_at) > Date.now()).sort((a, b) => a.starts_at.localeCompare(b.starts_at))
  const size = demoSampleSize()
  if (size === '0') return []
  if (size === '3') return all.slice(0, 3)
  if (size === '1') return all.filter(item => item.slug === 'lantern-market')
  return size === 'classic' ? classic : all
}

// The one sample that runs through the product pictures: pick Lantern Market,
// get its ticket, get scanned at its door.
const lantern = SAMPLED.find(item => item.slug === 'lantern-market')
const lanternTicket = (number, name) => ({
  id: 9499 + number, display_credential: `demo-ticket-lantern-market-${number}`, scan_credential: `HP-DEMO-QR-V1-LANTERN-000${number}-FICTIONAL`,
  status: 'issued', admission_allowed: true, admission_block_reason: null, attendee_name: name, attendee_email: `guest${number}@example.invalid`,
  refundable_cents: 0, ticket_type: { id: lantern.ticket_types[0].id, name: lantern.ticket_types[0].name }, event: lantern, seller: lantern.seller,
  wallet_availability: { apple: false, google: false },
})
const lanternTickets = [lanternTicket(1, 'Avery Lindqvist'), lanternTicket(2, 'Bram Okafor')]
// A stub worth keeping: scanned at the door of an event that is over.
const mic = SAMPLED.find(item => item.slug === 'open-mic-night')
const usedTicket = {
  ...lanternTickets[0], id: 93011, display_credential: 'demo-ticket-open-mic-used', scan_credential: null, status: 'checked_in', admission_allowed: false,
  checked_in_at: at(-7, '18:48'), ticket_type: { id: mic.ticket_types[0].id, name: mic.ticket_types[0].name },
  event: { ...mic, starts_at: at(-7, '19:00'), ends_at: at(-7, '23:30') }, seller: mic.seller,
}
// As on the live API, a ticket has no entry code once its event is off.
const noEntry = event => (event.status === 'published' ? {} : { admission_allowed: false, scan_credential: null })
export const SAMPLE_TICKETS = Object.fromEntries([...lanternTickets, usedTicket, ...EDGE_EVENTS.map((item, index) => ({
  ...lanternTickets[0], id: 93100 + index, display_credential: `demo-ticket-${item.slug}`, ticket_type: { id: item.ticket_types[0].id, name: item.ticket_types[0].name }, event: item, seller: item.seller, ...noEntry(item),
}))].map(ticket => [ticket.display_credential, ticket]))
export const SAMPLE_ORDERS = {
  'demo-lantern-market': {
    id: 'demo-lantern-market', reference: 'HP-DEMO-LANTERN', status: 'completed', buyer_name: 'Avery Lindqvist', buyer_email: 'guest1@example.invalid',
    buyer_phone: null, payment_environment: 'simulated', receipt_available: false, created_at: new Date().toISOString(), completed_at: new Date().toISOString(),
    subtotal_cents: 2400, service_fee_cents: 320, processing_fee_bearer: 'platform', discount_cents: 0, total_cents: 2720, refunded_cents: 0, refundable_cents: 0,
    payment_method: { type: 'card', card_brand: 'Visa', last4: '4242' },
    confirmation_delivery: { status: 'delivered', simulated: true, reconciliation_required: false }, event: lantern, seller: lantern.seller,
    order_items: [{ id: 71001, ticket_type_id: lantern.ticket_types[0].id, name: lantern.ticket_types[0].name, quantity: 2, unit_price_cents: 1200, fee_cents: 320, subtotal_cents: 2400 }],
    tickets: lanternTickets, refund_history: [],
  },
}
