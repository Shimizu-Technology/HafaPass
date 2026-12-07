import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import EventDetailPage from './EventDetailPage'
import apiClient from '../api/client'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() } }))
vi.mock('@clerk/clerk-react', () => ({ useAuth: () => ({ isLoaded: true, userId: null }) }))
const seo = vi.hoisted(() => ({ props: null }))
vi.mock('../components/SEO', () => ({ default: props => { seo.props = props; return null } }))
vi.mock('../components/ui/ScrollReveal', () => ({ FadeUp: ({ children }) => children }))
vi.mock('../utils/marketplaceAttribution', async importOriginal => ({ ...(await importOriginal()), captureQueryAttribution: vi.fn(), trackFunnel: vi.fn() }))

const baseEvent = {
  id: 7, slug: 'reef-night', title: 'Reef Night', description: 'Snorkel social', status: 'published', purchasable: true,
  category: 'nightlife', category_label: 'Nightlife', timezone: 'Pacific/Guam', starts_at: '2099-10-20T08:00:00Z',
  venue_name: 'Tumon Bay Pavilion', venue_address: '123 Pale San Vitores Rd, Tumon', attendee_count: 0, attendees_preview: [],
  ticket_types: [
    { id: 1, name: 'VIP', price_cents: 4500, on_sale: true, quantity_remaining: 5 },
    { id: 2, name: 'General', price_cents: 1500, on_sale: true, quantity_remaining: 20 },
  ],
}

// Lets each test decide which observed elements (hero button, ticket panel, page end) are in view.
let observers = []
class FakeIntersectionObserver {
  constructor(callback) { this.callback = callback; this.elements = []; observers.push(this) }
  observe(element) { this.elements.push(element) }
  disconnect() {}
}
const reportAllOutOfView = (top = 900) => act(() => observers.forEach(observer =>
  observer.callback(observer.elements.map(target => ({ target, isIntersecting: false, boundingClientRect: { top } })))))

function mount(event) {
  apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate' } : event }))
  return render(<MemoryRouter initialEntries={[`/events/${event.slug}`]}><Routes>
    <Route path="/events/:slug" element={<EventDetailPage />} />
  </Routes></MemoryRouter>)
}

function CheckoutHandoff() {
  const { state } = useLocation()
  return <output data-testid="checkout-handoff">{JSON.stringify(state)}</output>
}

it('loads fragment previews with a header and no query token', async () => {
  vi.clearAllMocks()
  apiClient.get.mockResolvedValue({ data: { ...baseEvent, private_preview: true, purchasable: false } })
  render(<MemoryRouter initialEntries={['/events/reef-night/preview#t=private-secret']}><Routes>
    <Route path="/events/:slug/preview" element={<EventDetailPage />} />
  </Routes></MemoryRouter>)
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(apiClient.get).toHaveBeenCalledWith('/events/reef-night/private_preview', {
    headers: { 'X-Preview-Token': 'private-secret' },
  })
  expect(seo.props).toMatchObject({ noIndex: true, noSocial: true })
})

it('hides the waitlist in a sold-out private preview', async () => {
  vi.clearAllMocks()
  apiClient.get.mockResolvedValue({ data: { ...baseEvent, private_preview: true, purchasable: false,
    ticket_types: baseEvent.ticket_types.map(ticket => ({ ...ticket, quantity_remaining: 0, quantity_available: 10, quantity_sold: 10 })) } })
  render(<MemoryRouter initialEntries={['/events/reef-night/preview#t=private-secret']}><Routes>
    <Route path="/events/:slug/preview" element={<EventDetailPage />} />
  </Routes></MemoryRouter>)
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(screen.queryByText('Join the waitlist')).not.toBeInTheDocument()
  expect(screen.queryByText('Already on the waitlist?')).not.toBeInTheDocument()
  expect(screen.getAllByText(/Tickets aren't available in this private preview/)).toHaveLength(1)
})

it('replaces a legacy query preview with a fragment before requesting event data', async () => {
  vi.clearAllMocks()
  apiClient.get.mockResolvedValue({ data: { ...baseEvent, private_preview: true, purchasable: false } })
  render(<MemoryRouter initialEntries={['/events/reef-night?preview_token=old-secret']}><Routes>
    <Route path="/events/:slug" element={<EventDetailPage />} />
    <Route path="/events/:slug/preview" element={<><EventDetailPage /><span data-testid="preview-route">Preview route</span></>} />
  </Routes></MemoryRouter>)
  await screen.findByTestId('preview-route')
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(apiClient.get).toHaveBeenCalledWith('/events/reef-night/private_preview', {
    headers: { 'X-Preview-Token': 'old-secret' },
  })
  expect(apiClient.get.mock.calls.some(([url]) => url.includes('old-secret'))).toBe(false)
})

describe('EventDetailPage all-in pricing and seller identity', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    observers = []
    vi.stubGlobal('IntersectionObserver', FakeIntersectionObserver)
  })
  afterEach(() => vi.unstubAllGlobals())

  it('advertises all-in prices in the buy bar and structured data and names the seller', async () => {
    mount({
      ...baseEvent,
      service_fee_includes_processing: true,
      seller: { seller_name: 'Island Nights', ticketing_service: 'HåfaPass', line: 'Sold by Island Nights · Tickets by HåfaPass' },
      ticket_types: [
        { id: 1, name: 'VIP', price_cents: 4500, current_price_cents: 4500, all_in_price_cents: 4825, service_fee_cents: 325, on_sale: true, quantity_remaining: 5 },
        { id: 2, name: 'General', price_cents: 1500, current_price_cents: 1500, all_in_price_cents: 1675, service_fee_cents: 175, on_sale: true, quantity_remaining: 20 },
      ],
    })
    await screen.findByRole('heading', { name: 'Reef Night' })
    await waitFor(() => {
      reportAllOutOfView()
      expect(screen.getByTestId('mobile-buy-bar')).toHaveAttribute('data-visible', 'true')
    })
    expect(within(screen.getByTestId('mobile-buy-bar')).getByText('From $16.75')).toBeInTheDocument()
    expect(screen.getByText('$48.25')).toBeInTheDocument()
    expect(screen.getByTestId('seller-line')).toHaveTextContent('Tickets by')
    expect(screen.getByTestId('all-in-note')).toHaveTextContent('Prices include all mandatory fees.')
    expect(seo.props.jsonLd.offers).toMatchObject({ lowPrice: '16.75', highPrice: '48.25', priceCurrency: 'USD' })
    expect(seo.props.description).toContain('From $16.75. Prices include all mandatory fees.')
  })
})

describe('EventDetailPage buyer polish', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    observers = []
    vi.stubGlobal('IntersectionObserver', FakeIntersectionObserver)
  })
  afterEach(() => vi.unstubAllGlobals())

  it('explains a withdrawn offer link and does not offer its claim button', async () => {
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? Promise.reject({ response: { status: 410, data: { code: 'offer_withdrawn', event_slug: 'reef-night' } } })
      : Promise.resolve({ data: baseEvent }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
    </Routes></MemoryRouter>)

    expect(await screen.findByText("This ticket offer was withdrawn — you're still on the waitlist and we'll email you if tickets become available")).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Claim waitlist offer' })).not.toBeInTheDocument()
  })

  it('hides the claim button for an offer on a paused pass', async () => {
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? Promise.resolve({ data: { event_slug: 'reef-night', ticket_type_id: 9, quantity: 1, sale_unavailable_reason: 'ticket_selection_unavailable' } })
      : Promise.resolve({ data: baseEvent }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
    </Routes></MemoryRouter>)

    expect(await screen.findByText('A selected ticket option is currently unavailable.')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Claim waitlist offer' })).not.toBeInTheDocument()
  })

  it('refetches the offer when a refresh republishes its paused night so the claim button returns', async () => {
    const paused = { id: 9, name: 'Weekend Pass', price_cents: 0, on_sale: false, quantity_remaining: 3,
      sale_unavailable_reason: 'ticket_selection_unavailable', pricing_schedule: { sales_end_at: '2099-10-19T08:00:00Z' } }
    let liveEvent = { ...baseEvent, server_now: '2026-10-01T00:00:00Z', ticket_types: [paused] }
    let offer = { event_slug: 'reef-night', ticket_type_id: 9, ticket_type_name: 'Weekend Pass', quantity: 1,
      expires_at: '2099-10-01T09:00:00Z', sale_unavailable_reason: 'ticket_selection_unavailable' }
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? Promise.resolve({ data: offer })
      : Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate' } : liveEvent }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
    </Routes></MemoryRouter>)

    expect(await screen.findByText('A selected ticket option is currently unavailable.')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Claim waitlist offer' })).not.toBeInTheDocument()
    const offerFetches = () => apiClient.get.mock.calls.filter(([url]) => url === '/waitlist_offers/signed-offer').length
    expect(offerFetches()).toBe(1)

    // The night is republished: the next refresh returns the type without its pause and the offer without its reason.
    liveEvent = { ...liveEvent, ticket_types: [{ ...paused, on_sale: true, sale_unavailable_reason: undefined }] }
    offer = { ...offer, sale_unavailable_reason: undefined }
    act(() => { window.dispatchEvent(new Event('focus')) })

    expect(await screen.findByRole('button', { name: 'Claim waitlist offer' })).toBeInTheDocument()
    expect(screen.queryByText('A selected ticket option is currently unavailable.')).not.toBeInTheDocument()
    expect(offerFetches()).toBe(2)
  })

  it.each([{ status: 'cancelled' }, { private_preview: true }])('omits the paused offer notice when %j', async (eventState) => {
    const offer = { event_slug: 'reef-night', ticket_type_id: 9, quantity: 1, sale_unavailable_reason: 'ticket_selection_unavailable' }
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? Promise.resolve({ data: offer })
      : Promise.resolve({ data: { ...baseEvent, ...eventState } }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
    </Routes></MemoryRouter>)

    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(apiClient.get).toHaveBeenCalledWith('/waitlist_offers/signed-offer')
    expect(screen.queryByText('A selected ticket option is currently unavailable.')).not.toBeInTheDocument()
  })

  it('checks out another ticket while the waitlist offer is still loading', async () => {
    const offerRequest = new Promise(() => {})
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? offerRequest
      : Promise.resolve({ data: baseEvent }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/checkout/:slug" element={<CheckoutHandoff />} />
    </Routes></MemoryRouter>)

    fireEvent.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    fireEvent.click(screen.getByRole('button', { name: /checkout/i }))
    const handoff = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    expect(handoff).toMatchObject({ lineItems: [{ ticket_type_id: 2, quantity: 1 }], waitlistOfferToken: null, waitlistOffer: null })
  })

  it('carries the current offer through its own claim button', async () => {
    const offer = { event_slug: 'reef-night', ticket_type_id: 1, ticket_type_name: 'VIP', quantity: 1, expires_at: '2099-10-01T09:00:00Z' }
    apiClient.get.mockImplementation(url => url.startsWith('/waitlist_offers/')
      ? Promise.resolve({ data: offer })
      : Promise.resolve({ data: baseEvent }))
    render(<MemoryRouter initialEntries={['/events/reef-night?waitlist_offer=signed-offer']}><Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/checkout/:slug" element={<CheckoutHandoff />} />
    </Routes></MemoryRouter>)

    fireEvent.click(await screen.findByRole('button', { name: 'Claim waitlist offer' }))
    const handoff = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    expect(handoff).toMatchObject({ lineItems: [{ ticket_type_id: 1, quantity: 1 }], waitlistOfferToken: 'signed-offer', waitlistOffer: offer })
  })

  it('keeps the back link on its own row above the category label', async () => {
    mount(baseEvent)
    const back = await screen.findByRole('link', { name: 'All events' })
    expect(back).toHaveClass('flex', 'mb-3')
    expect(screen.getByText('Nightlife')).toHaveClass('block')
  })

  it('shows the phone buy bar with the lowest price once the ticket panel scrolls away', async () => {
    mount(baseEvent)
    await screen.findByRole('heading', { name: 'Reef Night' })
    const bar = screen.getByTestId('mobile-buy-bar')
    expect(bar).toHaveAttribute('data-visible', 'false')
    expect(bar).toHaveAttribute('inert')
    expect(bar).toHaveClass('lg:hidden')
    // Late page data can re-render the bar on a slow runner; report again and
    // re-query until the settled bar reacts, instead of holding a stale node.
    await waitFor(() => {
      reportAllOutOfView()
      expect(screen.getByTestId('mobile-buy-bar')).toHaveAttribute('data-visible', 'true')
    })
    const shownBar = screen.getByTestId('mobile-buy-bar')
    expect(shownBar).not.toHaveAttribute('inert')
    expect(within(shownBar).getByText('From $15.00')).toBeInTheDocument()
    const link = within(shownBar).getByRole('link', { name: /Get tickets/ })
    expect(link).toHaveAttribute('href', '#tickets')
    const panel = document.getElementById('tickets')
    panel.scrollIntoView = vi.fn()
    link.click()
    expect(panel.scrollIntoView).toHaveBeenCalled()
    expect(panel).toHaveFocus()
    // Programmatic focus after keyboard activation keeps a visible indicator.
    expect(panel).not.toHaveClass('focus-visible:outline-none')
    expect(panel).toHaveClass('focus-visible:outline', 'focus-visible:outline-2', 'focus-visible:outline-focus')
  })

  it('keeps the buy bar hidden while only the ticket panel is in view', async () => {
    mount(baseEvent)
    await screen.findByRole('heading', { name: 'Reef Night' })
    const panel = document.getElementById('tickets')
    act(() => observers.forEach(observer => observer.callback(observer.elements.map(target =>
      ({ target, isIntersecting: target === panel, boundingClientRect: { top: target === panel ? 100 : 900 } })))))
    expect(screen.getByTestId('mobile-buy-bar')).toHaveAttribute('data-visible', 'false')
  })

  it('does not render the buy bar when no ticket type is on sale and seating is not assigned', async () => {
    mount({ ...baseEvent, purchasable: true, assigned_seating: false,
      ticket_types: baseEvent.ticket_types.map(ticket => ({ ...ticket, on_sale: false })) })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(screen.queryByTestId('mobile-buy-bar')).not.toBeInTheDocument()
  })

  it('hides the buy bar after the visitor scrolls past the end of the event content', async () => {
    mount(baseEvent)
    await screen.findByRole('heading', { name: 'Reef Night' })
    reportAllOutOfView(-200)
    expect(screen.getByTestId('mobile-buy-bar')).toHaveAttribute('data-visible', 'false')
  })

  it('labels free events and hides the buy bar while tickets are not on sale', async () => {
    const free = { ...baseEvent, ticket_types: [{ id: 3, name: 'Free entry', price_cents: 0, on_sale: true, quantity_remaining: 3 }] }
    const { unmount } = mount(free)
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(within(screen.getByTestId('mobile-buy-bar')).getByText('Free')).toBeInTheDocument()
    unmount()

    mount({ ...baseEvent, purchasable: false })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(screen.queryByTestId('mobile-buy-bar')).not.toBeInTheDocument()
  })

  it('shows the venue as an address row with a Get directions chooser and getting-there notes instead of a map placeholder', async () => {
    const user = userEvent.setup()
    mount({ ...baseEvent, latitude: 13.514321, longitude: 144.806543, getting_there_notes: 'Park free in the north lot.' })
    await screen.findByRole('heading', { name: 'Reef Night' })
    const location = document.querySelector('.event-bento')
    expect(within(location).getByText('Tumon Bay Pavilion')).toBeInTheDocument()
    expect(within(location).getByText('123 Pale San Vitores Rd, Tumon')).toBeInTheDocument()
    expect(within(location).getByText(/Park free in the north lot\./)).toBeInTheDocument()
    await user.click(within(location).getByRole('button', { name: 'Get directions' }))
    const dialog = screen.getByRole('dialog', { name: 'Get directions' })
    const google = within(dialog).getByRole('link', { name: /Google Maps/ })
    expect(google).toHaveAttribute('href', 'https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=en')
    expect(google).toHaveAttribute('target', '_blank')
    expect(google).toHaveAttribute('rel', 'noopener noreferrer')
  })

  it('shows a static venue map preview when provided, opens Get directions when tapped, and falls back focus if the preview unmounts', async () => {
    const user = userEvent.setup()
    mount({
      ...baseEvent,
      latitude: 13.514321,
      longitude: 144.806543,
      map_preview: {
        url: '/api/v1/events/reef-night/map_preview?v=0123456789abcdef',
        width: 1200,
        height: 600,
      },
    })
    await screen.findByRole('heading', { name: 'Reef Night' })
    const location = document.querySelector('.event-bento')
    const mapImage = within(location).getByAltText('Map of Tumon Bay Pavilion. Get directions')
    expect(mapImage).toHaveAttribute('width', '1200')
    expect(mapImage).toHaveAttribute('height', '600')
    expect(mapImage).toHaveAttribute('loading', 'lazy')
    expect(mapImage.getAttribute('src')).toMatch(/\/api\/v1\/events\/reef-night\/map_preview\?v=0123456789abcdef$/)
    expect(within(location).getByText('© OpenStreetMap contributors · Powered by Geoapify')).toBeInTheDocument()

    const previewButton = within(location).getByRole('button', { name: /Map of Tumon Bay Pavilion\. Get directions/ })
    const directionsButton = within(location).getByRole('button', { name: 'Get directions' })

    // Opening via the Get directions button keeps aria-expanded=false on the map preview button.
    await user.click(directionsButton)
    expect(previewButton).toHaveAttribute('aria-expanded', 'false')
    await user.click(within(screen.getByRole('dialog', { name: 'Get directions' })).getByRole('button', { name: 'Close' }))
    expect(directionsButton).toHaveFocus()

    // Opening via the map preview button sets aria-expanded=true and restores focus to it on close.
    await user.click(previewButton)
    expect(previewButton).toHaveAttribute('aria-expanded', 'true')
    const dialog = screen.getByRole('dialog', { name: 'Get directions' })
    expect(within(dialog).getByRole('link', { name: /Google Maps/ })).toHaveAttribute(
      'href',
      'https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=en',
    )

    await user.click(within(dialog).getByRole('button', { name: 'Close' }))
    expect(screen.queryByRole('dialog', { name: 'Get directions' })).not.toBeInTheDocument()
    expect(previewButton).toHaveFocus()

    // If the image errors while the dialog is open (unmounting the map button into its reserved placeholder),
    // closing falls back focus to the Get directions button instead of document.body.
    await user.click(previewButton)
    fireEvent.error(mapImage)
    expect(within(location).queryByAltText(/Tumon Bay Pavilion/)).not.toBeInTheDocument()
    expect(within(location).getByTestId('venue-map-preview-placeholder')).toBeInTheDocument()
    await user.click(within(screen.getByRole('dialog', { name: 'Get directions' })).getByRole('button', { name: 'Close' }))
    expect(directionsButton).toHaveFocus()
  })

  it('links the venue name to its venue page when the venue has one', async () => {
    const user = userEvent.setup()
    mount({ ...baseEvent, venue: { slug: 'tumon-bay-pavilion' } })
    await screen.findByRole('heading', { name: 'Reef Night' })
    const location = document.querySelector('.event-bento')
    expect(within(location).getByRole('link', { name: 'Tumon Bay Pavilion' })).toHaveAttribute('href', '/venues/tumon-bay-pavilion')
    await user.click(within(location).getByRole('button', { name: 'Get directions' }))
    const dialog = screen.getByRole('dialog', { name: 'Get directions' })
    expect(within(dialog).getByRole('link', { name: /Google Maps/ })).toHaveAttribute('href', expect.stringContaining('google.com/maps/dir/'))
  })
  it('renders design around the fixed ticket box and includes lineup in structured data', async () => {
    const cover = 'https://storage.invalid/uploads/cover.webp'
    mount({ ...baseEvent, image_asset_host: 'storage.invalid', cover_image_url: cover, description: 'Plain first line\nPlain second line',
      organizer: { business_name: 'Island Studio', slug: 'island-studio', logo_url: 'https://storage.invalid/uploads/logo.webp' },
      seller: { seller_name: 'Island Studio', ticketing_service: 'HåfaPass' },
      page_customization: { accent: '#123456', focal_point: { x: 25, y: 70 },
        sections: [{ type: 'lineup', enabled: true, items: [{ name: 'Mia Cruz', role: 'Singer' }] },
          { type: 'faq', enabled: true, items: [{ question: 'When?', answer: 'Tonight' }] }] } })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(document.querySelector(`img[src="${cover}"]`)).toHaveStyle({ objectPosition: '25% 70%' })
    expect(screen.getByText(/Plain first line/)).toHaveClass('whitespace-pre-wrap')
    expect(screen.getByRole('heading', { name: 'Lineup' })).toBeInTheDocument()
    expect(screen.getByText('Mia Cruz')).toBeInTheDocument()
    expect(screen.getByText('When?')).toBeInTheDocument()
    expect(screen.getByTestId('seller-line')).toBeInTheDocument()
    expect(document.querySelector('img[src="https://storage.invalid/uploads/logo.webp"]')).toBeInTheDocument()
    expect(seo.props.jsonLd.performer).toEqual([{ '@type': 'Person', name: 'Mia Cruz' }])
  })

  it('does not load previously stored off-host cover or organizer logo', async () => {
    mount({ ...baseEvent, image_asset_host: 'storage.invalid',
      cover_image_url: 'https://evil.test/pixel.webp',
      organizer: { business_name: 'Island Studio', slug: 'island-studio', logo_url: 'https://evil.test/logo.webp' } })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(document.querySelector('img[src^="https://evil.test/"]')).toBeNull()
    expect(seo.props.image).toBeUndefined()
  })

  it('does not apply custom button styles for an invalid stored accent', async () => {
    const { container } = mount({ ...baseEvent, page_customization: { accent: '#12' } })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(container.querySelector('.event-customized')).toBeNull()
  })

})

it.each([[0, false], [100, false], [100, true]])('uses the visible fee policy for SEO and event sharing (fee %s, processing %s)', async (fee, processing) => {
  const share = vi.fn().mockResolvedValue(undefined)
  Object.defineProperty(navigator, 'share', { configurable: true, value: share })
  const event = { ...baseEvent, service_fee_includes_processing: processing, ticket_types: [{ id: 1, name: 'Admission', price_cents: 1500, service_fee_cents: fee, all_in_price_cents: 1500 + fee, on_sale: true, quantity_remaining: 5 }] }
  mount(event)
  await screen.findByRole('heading', { name: 'Reef Night' })
  const disclosure = screen.getByTestId('all-in-note').textContent
  expect(seo.props.description).toContain(disclosure)
  if (!processing) expect(disclosure).not.toMatch(/card processing/)
  await act(async () => screen.getByRole('button', { name: 'Share' }).click())
  expect(share).toHaveBeenCalledWith(expect.objectContaining({ text: expect.stringContaining(disclosure) }))
  delete navigator.share
})

it.each([
  ['postponed', 'Postponed — your tickets stay valid. Check your email for updates.', 'https://schema.org/EventPostponed'],
  ['cancelled', 'Cancelled — refunds are automatic for online card payments.', 'https://schema.org/EventCancelled'],
])('shows a %s event status with no way to buy', async (status, banner, schemaStatus) => {
  vi.clearAllMocks()
  window.IntersectionObserver = FakeIntersectionObserver
  mount({ ...baseEvent, status, purchasable: false, ticket_types: baseEvent.ticket_types.map(ticket => ({ ...ticket, on_sale: false })) })
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(screen.getByRole('status')).toHaveTextContent(banner)
  expect(screen.getByText('Ticket sales are closed for this event.')).toBeInTheDocument()
  expect(screen.getByRole('link', { name: 'Already bought a ticket? Find your order' })).toHaveAttribute('href', '/orders/recover')
  expect(screen.queryByRole('link', { name: 'Choose tickets' })).not.toBeInTheDocument()
  expect(screen.queryByText('VIP')).not.toBeInTheDocument()
  expect(screen.queryByRole('link', { name: /Add to Calendar/ })).not.toBeInTheDocument()
  expect(screen.queryByRole('button', { name: /Remind me/i })).not.toBeInTheDocument()
  expect(seo.props.jsonLd).toMatchObject({ eventStatus: schemaStatus })
  expect(seo.props.jsonLd).not.toHaveProperty('offers')
})

it('shows Multi-Night Pass tier badge and included nights schedule on EventDetailPage', async () => {
  vi.clearAllMocks()
  window.IntersectionObserver = FakeIntersectionObserver
  mount({
    ...baseEvent,
    ticket_types: [
      {
        id: 50,
        name: 'Season Pass',
        price_cents: 6000,
        all_in_price_cents: 6000,
        service_fee_cents: 0,
        on_sale: true,
        quantity_remaining: 15,
        is_pass: true,
        included_events: [
          { id: 101, title: 'Opening Night', starts_at: '2099-11-21T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
          { id: 102, title: 'Semifinals', starts_at: '2099-11-27T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
        ],
      },
    ],
  })
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(screen.getByText('Multi-Night Pass · 2 nights')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'View included nights (2)' })).toBeInTheDocument()
})
