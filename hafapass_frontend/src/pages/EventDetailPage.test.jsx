import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import EventDetailPage from './EventDetailPage'
import { readPicks } from '../utils/ticketPicks'
import apiClient from '../api/client'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() }, subscribeApiAuthContext: () => () => {}, getApiAuthContext: () => null }))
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

function mount(event) {
  apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate' } : event }))
  return render(<MemoryRouter initialEntries={[`/events/${event.slug}`]}><Routes>
    <Route path="/events/:slug" element={<EventDetailPage />} />
  </Routes></MemoryRouter>)
}

function CheckoutHandoff() {
  const { state, pathname } = useLocation()
  return <><output data-testid="checkout-handoff">{JSON.stringify(state)}</output><output data-testid="checkout-path">{pathname}</output></>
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
  })
  afterEach(() => { vi.unstubAllGlobals(); sessionStorage.clear() })

  it('advertises all-in prices in the closing action and structured data and names the seller', async () => {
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
    expect(within(screen.getByTestId('event-closing-cta')).getByText('From $16.75')).toBeInTheDocument()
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
  })
  afterEach(() => { vi.unstubAllGlobals(); sessionStorage.clear() })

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

  it('keeps the latest picks for Back, whichever way into checkout was used', async () => {
    apiClient.get.mockResolvedValue({ data: baseEvent })
    const routes = <Routes>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/checkout/:slug" element={<CheckoutHandoff />} />
    </Routes>
    // The button under the tickets, the ticket's own stub, the bar at the end.
    const ways = [
      () => screen.getByRole('button', { name: /^Checkout/ }),
      () => document.querySelector('a.tk-stub'),
      () => within(screen.getByTestId('event-closing-cta')).getByRole('link', { name: 'Checkout' }),
    ]
    for (const [index, way] of ways.entries()) {
      const view = render(<MemoryRouter initialEntries={['/events/reef-night']}>{routes}</MemoryRouter>)
      fireEvent.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
      fireEvent.click(way())
      const handoff = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
      expect(handoff.lineItems).toEqual([{ ticket_type_id: 2, quantity: index + 1 }])
      expect(readPicks(baseEvent)).toEqual({ 2: index + 1 })
      view.unmount()
    }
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

  it.each([[true, 10, '10 people going'], [false, 10, null], [true, 0, null]])(
    'shows only a public positive attendance count (visible %s, count %i)', async (show_attendees, attendee_count, label) => {
      mount({ ...baseEvent, show_attendees, attendee_count, attendees_preview: ['Private guest'] })
      await screen.findByRole('heading', { name: 'Reef Night' })
      expect(screen.queryByText(/Private guest/)).not.toBeInTheDocument()
      if (label) expect(screen.getByText(label)).toBeVisible()
      else expect(screen.queryByText(/people going/)).not.toBeInTheDocument()
    },
  )

  it('keeps the back link on its own row above the category label', async () => {
    mount(baseEvent)
    const back = await screen.findByRole('link', { name: 'All events' })
    expect(back).toHaveClass('flex', 'mb-1')
    expect(screen.getByText('Nightlife')).toHaveClass('tk-kind')
  })

  it('shows the phone closing action with the lowest price below the event', async () => {
    mount(baseEvent)
    await screen.findByRole('heading', { name: 'Reef Night' })
    const bar = screen.getByTestId('event-closing-cta')
    expect(bar).toHaveClass('lg:hidden')
    expect(bar).not.toHaveAttribute('inert')
    expect(within(bar).getByText('From $15.00')).toBeInTheDocument()
    const link = within(bar).getByRole('link', { name: /Get tickets/ })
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

  it('does not render the closing action when no ticket type is on sale and seating is not assigned', async () => {
    mount({ ...baseEvent, purchasable: true, assigned_seating: false,
      ticket_types: baseEvent.ticket_types.map(ticket => ({ ...ticket, on_sale: false })) })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(screen.queryByTestId('event-closing-cta')).not.toBeInTheDocument()
  })

  it('labels free events and hides the closing action while tickets are not on sale', async () => {
    const free = { ...baseEvent, ticket_types: [{ id: 3, name: 'Free entry', price_cents: 0, on_sale: true, quantity_remaining: 3 }] }
    const { unmount } = mount(free)
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(within(screen.getByTestId('event-closing-cta')).getByText('Free')).toBeInTheDocument()
    unmount()

    mount({ ...baseEvent, purchasable: false })
    await screen.findByRole('heading', { name: 'Reef Night' })
    expect(screen.queryByTestId('event-closing-cta')).not.toBeInTheDocument()
  })

  it('shows the venue as an address row with a Get directions chooser and getting-there notes instead of a map placeholder', async () => {
    const user = userEvent.setup()
    mount({ ...baseEvent, latitude: 13.514321, longitude: 144.806543, getting_there_notes: 'Park free in the north lot.' })
    await screen.findByRole('heading', { name: 'Reef Night' })
    const location = document.querySelector('.evp-head')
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
    const location = document.querySelector('.evp-head')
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
    const location = document.querySelector('.evp-head')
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
    expect(document.querySelector(`.tk-art img[src="${cover}"]`)).toHaveStyle({ objectPosition: '25% 70%' })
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
  mount({ ...baseEvent, status, purchasable: false, ticket_types: baseEvent.ticket_types.map(ticket => ({ ...ticket, on_sale: false })) })
  await screen.findByRole('heading', { name: 'Reef Night' })
  expect(screen.getByRole('status')).toHaveTextContent(banner)
  expect(screen.getByText('Ticket sales are closed for this event.')).toBeVisible()
  expect(screen.getAllByText(status === 'cancelled' ? 'Cancelled' : 'Postponed').length).toBeGreaterThan(0)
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

describe('EventDetailPage while it stays open', () => {
  const general = { id: 2, name: 'General', price_cents: 1500, all_in_price_cents: 1675, on_sale: true, quantity_remaining: 20 }
  const free = { id: 3, name: 'Under 5', price_cents: 0, all_in_price_cents: 0, on_sale: true, quantity_remaining: 20 }
  const event = { ...baseEvent, starts_at: '2099-10-20T08:00:00Z', ends_at: '2099-10-20T12:00:00Z', server_now: '2099-10-01T00:00:00Z',
    ticket_types: [{ ...general, pricing_schedule: { timezone: 'Pacific/Guam', sales_end_at: '2099-10-20T08:00:00Z' } }, free] }
  let live
  let config
  const page = path => render(<MemoryRouter initialEntries={[path || '/events/reef-night']}><Routes>
    <Route path="/events/:slug" element={<EventDetailPage />} />
    <Route path="/checkout/:slug" element={<CheckoutHandoff />} />
  </Routes></MemoryRouter>)
  const add = name => userEvent.click(screen.getByRole('button', { name: `Increase quantity for ${name}` }))
  const eventCalls = () => apiClient.get.mock.calls.filter(([url]) => url === '/events/reef-night').length
  const stub = () => document.querySelector('a.tk-stub')
  const closing = () => within(screen.getByTestId('event-closing-cta')).getByRole('link')

  beforeEach(() => {
    vi.clearAllMocks()
    sessionStorage.clear()
    live = event
    config = { payment_mode: 'simulate' }
    Element.prototype.scrollIntoView = vi.fn()
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : url.startsWith('/waitlist_offers/')
      ? { event_slug: 'reef-night', ticket_type_id: 2, ticket_type_name: 'General', quantity: 1, all_in_price_cents: 1675, expires_at: '2099-10-02T00:00:00Z' } : live }))
  })
  afterEach(() => { delete Element.prototype.scrollIntoView; vi.useRealTimers(); sessionStorage.clear() })

  it('clears picks and says so when a refresh brings a new date', async () => {
    page()
    await screen.findByRole('heading', { name: 'Reef Night' })
    await add('General')
    await add('General')
    expect(closing()).toHaveTextContent('Checkout')
    expect(screen.queryByText('The date changed.')).toBeNull()
    live = { ...event, starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }
    act(() => { window.dispatchEvent(new Event('focus')) })
    const notice = (await screen.findByText('The date changed.')).closest('[role="status"]')
    expect(notice).toHaveTextContent('This event is now Tuesday, October 27, 2099 at 6:00 PM Guam time. Please pick again.')
    expect(screen.getByRole('button', { name: 'Decrease quantity for General' })).toBeDisabled()
    expect(stub()).toHaveTextContent('Get tickets')
    expect(closing()).toHaveTextContent('Get tickets')
    await userEvent.click(closing())
    expect(screen.queryByTestId('checkout-handoff')).toBeNull()
    expect(sessionStorage.getItem('hafapass:picks:reef-night')).toBeNull()

    await add('Under 5')
    await userEvent.click(closing())
    expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).toMatchObject({ lineItems: [{ ticket_type_id: 3, quantity: 1 }], event: { starts_at: '2099-10-27T08:00:00Z' } })
  })

  it('keeps picks through a refresh that leaves the date alone', async () => {
    page()
    await screen.findByRole('heading', { name: 'Reef Night' })
    await add('General')
    live = { ...event, starts_at: '2099-10-20T08:00:00.000Z', short_description: 'Bring a towel' }
    const before = eventCalls()
    act(() => { window.dispatchEvent(new Event('focus')) })
    await waitFor(() => expect(eventCalls()).toBe(before + 1))
    expect(closing()).toHaveTextContent('Checkout')
    expect(screen.queryByText('The date changed.')).toBeNull()
  })

  it('clears extras with the tickets when the date moves', async () => {
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    page()
    await userEvent.click(await screen.findByRole('button', { name: '$25.00' }))
    await add('Under 5')
    expect(screen.getByRole('button', { name: 'Donate $25.00' })).toBeEnabled()
    live = { ...live, starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }
    act(() => { window.dispatchEvent(new Event('focus')) })
    await screen.findByText('The date changed.')
    expect(screen.queryByRole('button', { name: 'Donate $25.00' })).toBeNull()
    await add('Under 5')
    await userEvent.click(closing())
    expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).not.toHaveProperty('catalogSelections')
  })

  it('says why picks are gone when Back finds the event on another date', async () => {
    sessionStorage.setItem('hafapass:picks:reef-night', JSON.stringify({ at: Date.now(), starts_at: '2099-10-20T07:00:00Z', picks: [[2, 2]] }))
    page()
    expect(await screen.findByText('The start time changed.')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Decrease quantity for General' })).toBeDisabled()
  })

  it('stops at the door of checkout when the event ended with the page asleep', async () => {
    page()
    await screen.findByRole('heading', { name: 'Reef Night' })
    await add('General')
    const before = eventCalls()
    vi.useFakeTimers({ toFake: ['Date'], now: Date.parse(event.ends_at) + 1000 })
    fireEvent.click(closing())
    expect(screen.queryByTestId('checkout-handoff')).toBeNull()
    const panel = document.getElementById('tickets')
    expect(within(panel).getByRole('status')).toHaveTextContent('Event ended')
    expect(within(panel).getByRole('link', { name: 'Already bought a ticket? Find your order' })).toHaveAttribute('href', '/orders/recover')
    expect(panel).toHaveFocus()
    expect(screen.queryByTestId('event-closing-cta')).toBeNull()
    await waitFor(() => expect(eventCalls()).toBe(before + 1))
  })

  it('turns to "Event ended" by itself, and back when the server says the end has moved', async () => {
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'], now: Date.parse('2099-10-20T11:59:00Z') })
    page()
    await act(async () => {})
    expect(screen.getByRole('button', { name: 'Increase quantity for General' })).toBeInTheDocument()
    await act(async () => { await vi.advanceTimersByTimeAsync(61_000) })
    expect(within(document.getElementById('tickets')).getByRole('status')).toHaveTextContent('Event ended')
    live = { ...event, ends_at: '2099-10-20T14:00:00Z' }
    await act(async () => { await vi.advanceTimersByTimeAsync(20_000) })
    expect(screen.getByRole('button', { name: 'Increase quantity for General' })).toBeInTheDocument()
  })

  it('clears tickets and a donation together when the page expires and the end moves later', async () => {
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'], now: Date.parse('2099-10-20T11:59:00Z') })
    page()
    await act(async () => {})
    fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
    fireEvent.click(screen.getByRole('button', { name: 'Increase quantity for Under 5' }))
    expect(screen.getByRole('button', { name: 'Donate $25.00' })).toBeEnabled()
    // Saved by an earlier trip to checkout: these don't come back either.
    sessionStorage.setItem('hafapass:picks:reef-night', JSON.stringify({ at: Date.now(), starts_at: event.starts_at, picks: [[3, 2]] }))
    await act(async () => { await vi.advanceTimersByTimeAsync(61_000) })
    expect(screen.queryByText('This event is open again.')).toBeNull()
    live = { ...live, ends_at: '2099-10-20T14:00:00Z' }
    await act(async () => { await vi.advanceTimersByTimeAsync(20_000) })
    expect(screen.getByText('This event is open again.').closest('[role="status"]')).toHaveTextContent('This event is open again. Please pick again.')
    expect(screen.queryByRole('button', { name: 'Donate $25.00' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Decrease quantity for Under 5' })).toBeDisabled()
    expect(sessionStorage.getItem('hafapass:picks:reef-night')).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: 'Increase quantity for Under 5' }))
    fireEvent.click(closing())
    await act(async () => { await vi.advanceTimersByTimeAsync(10) })
    const sent = JSON.parse(screen.getByTestId('checkout-handoff').textContent)
    expect(sent.lineItems).toEqual([{ ticket_type_id: 3, quantity: 1 }])
    expect(sent).not.toHaveProperty('catalogSelections')
  })

  it('clears a donation by name when it is switched off, and keeps the tickets', async () => {
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    page()
    await userEvent.click(await screen.findByRole('button', { name: '$25.00' }))
    await add('Under 5')
    live = { ...live, catalog_purchasable: false }
    act(() => { window.dispatchEvent(new Event('focus')) })
    expect((await screen.findByText('What\'s on sale changed.')).closest('[role="status"]'))
      .toHaveTextContent("Scholarship fund can't be bought right now, so we took it off. The rest of what you picked is still here.")
    expect(stub()).toHaveTextContent('Checkout')
    await userEvent.click(closing())
    const sent = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    expect(sent.lineItems).toEqual([{ ticket_type_id: 3, quantity: 1 }])
    expect(sent).not.toHaveProperty('catalogSelections')
  })

  it('sends only the extras still on the page after a refresh', async () => {
    const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 2000, quantity_remaining: 9 }
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }, shirt] }
    page()
    await userEvent.click(await screen.findByRole('button', { name: '$25.00' }))
    await add('Under 5')
    live = { ...live, catalog_items: [shirt] }
    act(() => { window.dispatchEvent(new Event('focus')) })
    await waitFor(() => expect(screen.queryByRole('button', { name: '$25.00' })).toBeNull())
    await userEvent.click(closing())
    const sent = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    expect(sent.lineItems).toEqual([{ ticket_type_id: 3, quantity: 1 }])
    expect(sent).not.toHaveProperty('catalogSelections')
  })

  describe('on the way to checkout', () => {
    const gift = { catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    // One flat price and no sale dates: nothing else tells this page about a move.
    const flat = { ...event, ...gift, ticket_types: [general, free] }
    const moved = { starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }

    it.each([
      ['tickets', async () => { await add('General'); await add('General') }, () => closing()],
      ['a donation alone', () => userEvent.click(screen.getByRole('button', { name: '$25.00' })), () => screen.getByRole('button', { name: 'Donate $25.00' })],
    ])('finds out that the event has moved, and clears %s', async (_name, pick, go) => {
      live = flat
      page()
      await screen.findByRole('heading', { name: 'Reef Night' })
      await pick()
      live = { ...flat, ...moved }
      await userEvent.click(go())
      expect((await screen.findByText('The date changed.')).closest('[role="status"]')).toHaveTextContent('Please pick again.')
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(screen.getByRole('button', { name: 'Decrease quantity for General' })).toBeDisabled()
      expect(screen.queryByRole('button', { name: 'Donate $25.00' })).toBeNull()
      await add('Under 5')
      await userEvent.click(closing())
      expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).toMatchObject({ event: moved, lineItems: [{ ticket_type_id: 3, quantity: 1 }] })
    })

    it('stops when the event has been cancelled', async () => {
      live = flat
      page()
      await screen.findByRole('heading', { name: 'Reef Night' })
      await add('General')
      live = { ...flat, status: 'cancelled', purchasable: false }
      await userEvent.click(closing())
      expect(await screen.findByText("Cancelled — refunds are automatic for online card payments.")).toBeInTheDocument()
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
    })

    it('counts a donation with a free ticket as a paid sale, and lets the free ticket go without it', async () => {
      config = { payment_mode: 'test', paid_checkout_admin_only: true }
      live = flat
      page()
      await screen.findByRole('heading', { name: 'Reef Night' })
      await add('Under 5')
      await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
      expect(await screen.findByText('Remove the donation or extras to get your free tickets now.')).toBeInTheDocument()
      await userEvent.click(closing())
      await act(async () => {})
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(document.getElementById('tickets')).toHaveFocus()
      await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
      expect(screen.queryByText('Remove the donation or extras to get your free tickets now.')).toBeNull()
      await userEvent.click(closing())
      const sent = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
      expect(sent.lineItems).toEqual([{ ticket_type_id: 3, quantity: 1 }])
      expect(sent).not.toHaveProperty('catalogSelections')
    })
  })

  describe('with assigned seats', () => {
    const seatName = /A1/
    const map = { sections: [{ id: 1, name: 'Floor', rows: [{ id: 1, label: 'A', seats: [
      { id: 11, label: 'A1', display_label: 'Floor A1', status: 'available', accessibility_kind: 'standard', ticket_type_id: 2, ticket_type_name: 'General', price_cents: 1500, all_in_price_cents: 1675, service_fee_cents: 175 }] }] }] }
    const seated = { ...event, assigned_seating: true }
    const reserve = () => screen.getByRole('button', { name: /^Reserve/ })
    beforeEach(() => {
      live = seated
      apiClient.delete.mockResolvedValue({ data: {} })
      apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : url.endsWith('/seating') ? map : live }))
    })
    const move = async () => {
      live = { ...seated, starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }
      act(() => { window.dispatchEvent(new Event('focus')) })
      expect((await screen.findByText('The date changed.')).closest('[role="status"]')).toHaveTextContent('Please pick again.')
    }

    it('lets go of a picked seat when the date moves', async () => {
      page()
      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      expect(reserve()).toBeEnabled()
      await move()
      expect(await screen.findByRole('button', { name: seatName })).toHaveAttribute('aria-pressed', 'false')
      expect(screen.queryByRole('button', { name: /^Reserve/ })).toBeNull()
    })

    it('holds nothing when the event turns out to have moved', async () => {
      apiClient.post.mockClear()
      page()
      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      live = { ...seated, starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }
      await userEvent.click(reserve())
      await screen.findByText('The date changed.')
      expect(await screen.findByRole('button', { name: seatName })).toHaveAttribute('aria-pressed', 'false')
      expect(apiClient.post.mock.calls.filter(([url]) => url.endsWith('/seat_holds'))).toEqual([])
    })

    it('takes off a donation that closes while the seats are being held, and keeps the seats', async () => {
      let answer
      apiClient.post.mockImplementation(() => new Promise(resolve => { answer = resolve }))
      const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 2000, quantity_remaining: 9 }
      live = { ...seated, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }, shirt] }
      page()
      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
      await userEvent.click(screen.getByRole('button', { name: 'Add one Shirt' }))
      await userEvent.click(reserve())
      await waitFor(() => expect(answer).toBeTypeOf('function'))
      live = { ...live, catalog_items: [shirt] }
      act(() => { window.dispatchEvent(new Event('focus')) })
      expect(await screen.findByText(/Scholarship fund can't be bought right now, so we took it off\./)).toHaveTextContent('The rest of what you picked is still here.')
      await act(async () => { answer({ data: { token: 'hold-1', expires_at: '2099-10-01T00:10:00Z' } }) })
      expect(await screen.findByText('Your seats are held until 10:10 AM Guam time.')).toBeInTheDocument()
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(screen.getByText(/Scholarship fund can't be bought right now/)).toBeInTheDocument()
      await userEvent.click(screen.getByRole('button', { name: 'Continue to checkout' }))
      const sent = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
      expect(sent).toMatchObject({ seatHoldToken: 'hold-1', lineItems: [{ ticket_type_id: 2, quantity: 1 }], selectedSeats: [{ id: 11 }] })
      expect(sent.catalogSelections).toEqual({ 102: { quantity: 1, amount_cents: 2000 } })
    })

    // None of these get a focus refresh: only the check after the hold can find out.
    describe('when something changes while the seats are being held', () => {
      const gift = { catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
      const seatsNow = change => ({ sections: [{ id: 1, name: 'Floor', rows: [{ id: 1, label: 'A', seats: [{ ...map.sections[0].rows[0].seats[0], ...change }] }] }] })
      const holds = () => apiClient.post.mock.calls.filter(([url]) => url.endsWith('/seat_holds')).length
      let seating
      let silent
      let expires
      // Presses Reserve with a $25 donation, makes the change, then lets the hold come back.
      const reserveThen = async change => {
        let answer
        apiClient.post.mockImplementation(() => new Promise(resolve => { answer = resolve }))
        live = { ...seated, ...gift }
        page()
        await userEvent.click(await screen.findByRole('button', { name: seatName }))
        await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
        await userEvent.click(reserve())
        await waitFor(() => expect(answer).toBeTypeOf('function'))
        change()
        await act(async () => { answer({ data: { token: 'hold-1', expires_at: expires } }) })
      }
      const sent = async () => JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
      beforeEach(() => {
        seating = map
        silent = false
        expires = '2099-10-01T00:10:00Z'
        apiClient.get.mockImplementation(url => (url.endsWith('/seating') ? (seating ? Promise.resolve({ data: seating }) : Promise.reject({ response: { status: 404 } }))
          : silent ? new Promise(() => {}) : Promise.resolve({ data: url === '/config' ? config : live })))
      })

      it('goes straight on when nothing did', async () => {
        await reserveThen(() => {})
        expect(await sent()).toMatchObject({ seatHoldToken: 'hold-1', selectedSeats: [{ id: 11, price_cents: 1500 }], catalogSelections: { 101: { quantity: 1, amount_cents: 2500 } } })
        expect(holds()).toBe(1)
        expect(apiClient.delete).not.toHaveBeenCalled()
      })

      it('takes off a donation that was switched off, and keeps the seats', async () => {
        await reserveThen(() => { live = { ...live, catalog_purchasable: false } })
        expect(await screen.findByText(/Scholarship fund can't be bought right now, so we took it off\./)).toHaveTextContent('The rest of what you picked is still here.')
        expect(screen.getByText('Your seats are held until 10:10 AM Guam time.')).toBeInTheDocument()
        expect(screen.queryByTestId('checkout-handoff')).toBeNull()
        await userEvent.click(screen.getByRole('button', { name: 'Continue to checkout' }))
        const state = await sent()
        expect(state).toMatchObject({ seatHoldToken: 'hold-1', selectedSeats: [{ id: 11 }] })
        expect(state).not.toHaveProperty('catalogSelections')
        expect(holds()).toBe(1)
      })

      it('never settles for the copy of the event the API repeats for 15 seconds', async () => {
        await reserveThen(() => {})
        await sent()
        const checks = apiClient.get.mock.calls.filter(([url]) => url === '/events/reef-night').slice(1)
        expect(checks).toEqual([['/events/reef-night', { params: { series: '.' } }], ['/events/reef-night', { params: { series: '.' } }]])
      })

      // Taking the last early seat raises the price on the map for the next buyer.
      it('keeps the price the hold fixed, whatever the map asks now', async () => {
        config = { paid_checkout_admin_only: true }
        seating = seatsNow({ price_cents: 0, all_in_price_cents: 0, service_fee_cents: 0 })
        let answer
        apiClient.post.mockImplementation(() => new Promise(resolve => { answer = resolve }))
        page()
        await userEvent.click(await screen.findByRole('button', { name: seatName }))
        await userEvent.click(reserve())
        await waitFor(() => expect(answer).toBeTypeOf('function'))
        seating = seatsNow({ status: 'held', price_cents: 2000, all_in_price_cents: 2000 })
        await act(async () => { answer({ data: { token: 'hold-1', expires_at: expires } }) })
        expect(await sent()).toMatchObject({ seatHoldToken: 'hold-1', selectedSeats: [{ id: 11, price_cents: 0, all_in_price_cents: 0 }] })
      })

      it('gives the seats back when the date moves while the buyer reads what changed', async () => {
        await reserveThen(() => { live = { ...live, catalog_purchasable: false } })
        expect(await screen.findByRole('button', { name: 'Continue to checkout' })).toBeEnabled()
        await move()
        expect(screen.queryByRole('button', { name: 'Continue to checkout' })).toBeNull()
        await waitFor(() => expect(apiClient.delete.mock.calls).toEqual([['/events/reef-night/seat_holds', { data: { token: 'hold-1' } }]]))
        expect(await screen.findByRole('button', { name: seatName })).toHaveAttribute('aria-pressed', 'false')
      })

      it('gives the seats back when they can no longer be sold, and says so', async () => {
        await reserveThen(() => { live = { ...live, ticket_types: [{ ...general, on_sale: false }, free] } })
        expect(await screen.findByText("Floor A1 can't be bought right now, so we took it off.")).toBeInTheDocument()
        expect(screen.getByText('Your seats are no longer held. Please pick again.')).toBeInTheDocument()
        expect(screen.queryByTestId('checkout-handoff')).toBeNull()
        expect(apiClient.delete).toHaveBeenCalledWith('/events/reef-night/seat_holds', { data: { token: 'hold-1' } })
        seating = map
        await userEvent.click(screen.getByRole('button', { name: 'Choose your seats' }))
        expect(await screen.findByRole('button', { name: seatName })).toHaveAttribute('aria-pressed', 'false')
      })

      // Seats of a hidden type, held with an access code that is gone by the next check.
      it('gives the seats back when their code is gone, instead of leaving without them', async () => {
        const hidden = { ...general, id: 9, name: 'Crew' }
        const applied = { code: 'CREW', valid: true, kind: 'access', unlocked_ticket_type_ids: [9], ticket_type_ids: [9] }
        seating = seatsNow({ ticket_type_id: 9, ticket_type_name: 'Crew' })
        let answer
        let quiet = false
        apiClient.post.mockImplementation(() => new Promise(resolve => { answer = resolve }))
        apiClient.get.mockImplementation((url, options) => (url.endsWith('/seating') ? Promise.resolve({ data: seating })
          : url === '/config' ? Promise.resolve({ data: config })
            : quiet ? Promise.reject({ response: { status: 503 } })
              : Promise.resolve({ data: /code=CREW/.test(url) || options?.params?.code === 'CREW'
                ? { ...seated, accepts_codes: true, ticket_types: [...seated.ticket_types, hidden], applied_code: applied } : { ...seated, accepts_codes: true } })))
        page('/events/reef-night?code=CREW')
        await userEvent.click(await screen.findByRole('button', { name: seatName }))
        await userEvent.click(reserve())
        await waitFor(() => expect(answer).toBeTypeOf('function'))
        quiet = true
        vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
        await act(async () => { answer({ data: { token: 'hold-1', expires_at: expires } }) })
        await act(async () => { await vi.advanceTimersByTimeAsync(8_100) })
        vi.useRealTimers()
        expect(screen.getByRole('button', { name: 'Try again' })).toBeEnabled()
        quiet = false
        await userEvent.click(screen.getByRole('button', { name: /Remove/ }))
        await waitFor(() => expect(screen.queryByRole('button', { name: /Remove/ })).toBeNull())
        await userEvent.click(screen.getByRole('button', { name: /Try again|Continue to checkout/ }))
        await waitFor(() => expect(screen.queryByRole('button', { name: /Try again|Continue to checkout|Checking/ })).toBeNull())
        expect(screen.queryByTestId('checkout-handoff')).toBeNull()
        expect(screen.getByText("Floor A1 can't be bought right now, so we took it off.")).toBeInTheDocument()
        expect(screen.getByRole('button', { name: 'Choose your seats' })).toBeEnabled()
        expect(apiClient.delete.mock.calls).toEqual([['/events/reef-night/seat_holds', { data: { token: 'hold-1' } }]])
      })

      it('stays here when the hold runs out during the last check', async () => {
        expires = new Date(Date.now() + 10 * 60_000).toISOString()
        await reserveThen(() => { live = { ...live, catalog_purchasable: false } })
        const answered = apiClient.get.getMockImplementation()
        let late
        apiClient.get.mockImplementation(url => (url === '/events/reef-night' ? new Promise(resolve => { late = () => resolve({ data: live }) }) : answered(url)))
        await userEvent.click(await screen.findByRole('button', { name: 'Continue to checkout' }))
        await waitFor(() => expect(late).toBeTypeOf('function'))
        const clock = vi.spyOn(Date, 'now').mockReturnValue(Date.now() + 11 * 60_000)
        try {
          await act(async () => { late() })
          expect(screen.queryByTestId('checkout-handoff')).toBeNull()
          expect(await screen.findByText('Your seats are no longer held. Please pick again.')).toBeInTheDocument()
          expect(screen.getByRole('button', { name: 'Choose your seats' })).toBeEnabled()
        } finally { clock.mockRestore() }
      })

      it('gives the seats back when the date moved, and shows the new one', async () => {
        await reserveThen(() => { live = { ...live, starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' } })
        expect((await screen.findByText('The date changed.')).closest('[role="status"]')).toHaveTextContent('Please pick again.')
        expect(screen.queryByTestId('checkout-handoff')).toBeNull()
        expect(apiClient.delete).toHaveBeenCalledWith('/events/reef-night/seat_holds', { data: { token: 'hold-1' } })
        expect(await screen.findByRole('button', { name: seatName })).toHaveAttribute('aria-pressed', 'false')
      })

      it('keeps the seats held when there is no answer, and tries again', async () => {
        await reserveThen(() => { silent = true; vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] }) })
        expect(screen.getByRole('button', { name: 'Checking the event…' })).toBeDisabled()
        await act(async () => { await vi.advanceTimersByTimeAsync(8_100) })
        vi.useRealTimers()
        expect(screen.getByRole('alert')).toHaveTextContent("We couldn't check this event just now. Your seats are still held.")
        expect(screen.queryByTestId('checkout-handoff')).toBeNull()
        silent = false
        await userEvent.click(screen.getByRole('button', { name: 'Try again' }))
        expect(await sent()).toMatchObject({ seatHoldToken: 'hold-1', catalogSelections: { 101: { amount_cents: 2500 } } })
        expect(holds()).toBe(1)
      })

      it('says so when the hold runs out before going on', async () => {
        expires = '2020-01-01T00:00:00Z'
        await reserveThen(() => { live = { ...live, catalog_purchasable: false } })
        expect(await screen.findByText('Your seats are no longer held. Please pick again.')).toBeInTheDocument()
        expect(screen.queryByRole('button', { name: 'Continue to checkout' })).toBeNull()
      })
    })

    it('says the event was cancelled, though its seat map is gone', async () => {
      const working = apiClient.get.getMockImplementation()
      page()
      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      live = { ...seated, status: 'cancelled', purchasable: false }
      apiClient.get.mockImplementation(url => (url.endsWith('/seating') ? Promise.reject({ response: { status: 404 } }) : working(url)))
      apiClient.post.mockClear()
      await userEvent.click(reserve())
      expect(await screen.findByText('Ticket sales are closed for this event.')).toBeInTheDocument()
      expect(apiClient.post).not.toHaveBeenCalled()
    })

    it('ignores a hold that comes back after the date moved', async () => {
      let answer
      apiClient.post.mockImplementation(() => new Promise(resolve => { answer = resolve }))
      page()
      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      await userEvent.click(reserve())
      await move()
      await act(async () => { answer({ data: { token: 'hold-1', expires_at: '2099-10-01T00:10:00Z' } }) })
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(apiClient.delete).toHaveBeenCalledWith('/events/reef-night/seat_holds', { data: { token: 'hold-1' } })

      await userEvent.click(await screen.findByRole('button', { name: seatName }))
      await userEvent.click(reserve())
      await act(async () => { answer({ data: { token: 'hold-2', expires_at: '2099-10-01T00:10:00Z' } }) })
      expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).toMatchObject({ seatHoldToken: 'hold-2', event: { starts_at: '2099-10-27T08:00:00Z' } })
    })
  })

  // Each rule for the last look before a hold or checkout, on both kinds of event.
  describe.each(['without seats', 'with seats'])('the check before checkout, %s', kind => {
    const seated = kind === 'with seats'
    const vip = { id: 1, name: 'VIP', price_cents: 4500, all_in_price_cents: 4500, on_sale: true, quantity_remaining: 5 }
    const plain = { ...general, all_in_price_cents: 1500 }
    const gift = { catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    const base = { ...event, ...gift, assigned_seating: seated, accepts_codes: true, ticket_types: [vip, plain, free] }
    const moved = { starts_at: '2099-10-27T08:00:00Z', ends_at: '2099-10-27T12:00:00Z' }
    const seat = (id, label, type, extra) => ({ id, label, display_label: `Floor ${label}`, status: 'available', accessibility_kind: 'standard',
      ticket_type_id: type.id, ticket_type_name: type.name, price_cents: type.price_cents, all_in_price_cents: type.all_in_price_cents, service_fee_cents: 0, ...extra })
    let seats
    let configRequest
    let discount
    const holds = () => apiClient.post.mock.calls.filter(([url]) => url.endsWith('/seat_holds'))
    const configCalls = () => apiClient.get.mock.calls.filter(([url]) => url === '/config').length
    // The same pick on either page: a seat of that type, or one ticket of it.
    const seatOf = { VIP: 'A1', General: 'A2', 'Under 5': 'A3' }
    const control = name => screen.getByRole('button', { name: seated ? new RegExp(`seat ${seatOf[name]},`) : `Increase quantity for ${name}` })
    const pick = async name => { await screen.findByRole('button', { name: /seat A1,|Increase quantity for VIP/ }); fireEvent.click(control(name)) }
    const isPicked = name => (seated ? control(name).getAttribute('aria-pressed') === 'true' : !screen.getByRole('button', { name: `Decrease quantity for ${name}` }).disabled)
    const press = () => fireEvent.click(screen.getByRole('button', { name: seated ? /^(Reserve selected|Try again)/ : /^(Checkout ·|Checkout \$|Reserve \d|Try again)/ }))
    const sent = async () => JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    const nothingSent = () => {
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(holds()).toEqual([])
    }
    const lines = pairs => pairs.map(([ticket_type_id, quantity]) => ({ ticket_type_id, quantity }))
    const open = async path => { page(path); await screen.findByRole('heading', { name: 'Reef Night' }) }
    const settle = ms => act(async () => { await vi.advanceTimersByTimeAsync(ms) })

    beforeEach(() => {
      live = base
      discount = null
      configRequest = () => Promise.resolve({ data: config })
      seats = [seat(11, 'A1', vip), seat(12, 'A2', plain), seat(13, 'A3', free), seat(14, 'W1', plain, { accessibility_kind: 'wheelchair', requires_accessibility_attestation: true })]
      apiClient.get.mockImplementation(url => {
        if (url === '/config') return configRequest()
        if (url.endsWith('/seating')) return Promise.resolve({ data: { sections: [{ id: 1, name: 'Floor', rows: [{ id: 1, label: 'A', seats }] }] } })
        return Promise.resolve({ data: live })
      })
      apiClient.post.mockImplementation(url => Promise.resolve({ data: url === '/promo_codes/validate' ? { valid: true, discount_cents: discount }
        : { token: 'hold-1', expires_at: '2099-10-01T00:10:00Z' } }))
    })

    it('stops when there is no answer, keeps the picks, and tries again', async () => {
      await open()
      await pick('General')
      const asked = eventCalls()
      const working = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation(url => (url === '/config' ? working(url) : new Promise(() => {})))
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      press()
      await settle(7_900)
      expect(screen.getAllByText('Checking the event…').length).toBeGreaterThan(0)
      expect(eventCalls()).toBe(asked + 1)
      await settle(200)
      expect(screen.getByRole('alert')).toHaveTextContent("We couldn't check this event just now, so nothing has been reserved. What you picked is still here.")
      nothingSent()
      expect(isPicked('General')).toBe(true)
      expect(screen.queryByText('Please pick again.')).toBeNull()
      apiClient.get.mockImplementation(working)
      press()
      await settle(10)
      vi.useRealTimers()
      expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
    })

    it('asks again by itself when the connection drops for a moment', async () => {
      await open()
      await pick('General')
      apiClient.get.mockImplementationOnce(() => Promise.reject(new Error('Network Error'))).mockImplementationOnce(() => Promise.reject(new Error('Network Error')))
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      press()
      await settle(500)
      nothingSent()
      await settle(3_000)
      vi.useRealTimers()
      expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
    })

    it('carries on at the new link when only the link changed', async () => {
      await open()
      await pick('General')
      live = { ...base, slug: 'reef-night-2', redirected_from: 'reef-night', previous_slugs: ['reef-night'] }
      press()
      expect(await sent()).toMatchObject({ lineItems: lines([[2, 1]]), event: { slug: 'reef-night-2', starts_at: event.starts_at } })
      expect(screen.getByTestId('checkout-path')).toHaveTextContent('/checkout/reef-night-2')
      expect(screen.queryByText('The date changed.')).toBeNull()
    })

    it('clears the picks and shows the new date when the link and the date both changed', async () => {
      await open()
      await pick('General')
      live = { ...base, ...moved, slug: 'reef-night-2', redirected_from: 'reef-night', previous_slugs: ['reef-night'] }
      press()
      expect((await screen.findByText('The date changed.')).closest('[role="status"]')).toHaveTextContent('This event is now Tuesday, October 27, 2099 at 6:00 PM Guam time. Please pick again.')
      nothingSent()
      await waitFor(() => expect(document.getElementById('tickets')).toHaveFocus())
      await screen.findByRole('button', { name: /seat A1,|Increase quantity for VIP/ })
      expect(isPicked('General')).toBe(false)
      await pick('General')
      press()
      expect(await sent()).toMatchObject({ lineItems: lines([[2, 1]]), event: { slug: 'reef-night-2', ...moved } })
    })

    it('clears what is closed by name, keeps the rest, and sends nothing', async () => {
      await open()
      await pick('VIP')
      await pick('General')
      live = { ...base, ticket_types: [{ ...vip, on_sale: false }, plain, free] }
      press()
      const gone = seated ? 'Floor A1' : 'VIP'
      expect(await screen.findByText(new RegExp(`${gone} can't be bought right now, so we took it off\\.`))).toHaveTextContent('The rest of what you picked is still here.')
      nothingSent()
      expect(isPicked('General')).toBe(true)
      press()
      expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
    })

    it('clears every pick by name when all sales are paused', async () => {
      await open()
      await pick('VIP')
      await pick('General')
      live = { ...base, purchasable: false, catalog_purchasable: false, ticket_types: base.ticket_types.map(type => ({ ...type, on_sale: false })) }
      press()
      expect(await screen.findByText(new RegExp(`${seated ? 'Floor A1, Floor A2' : 'VIP, General'} can't be bought right now, so we took them off\\.`))).toBeInTheDocument()
      nothingSent()
      expect(screen.queryByRole('button', { name: /^(Reserve selected|Checkout)/ })).toBeNull()
    })

    it('lets a donation through when every ticket was hidden', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      live = { ...base, purchasable: false, ticket_types: [] }
      fireEvent.click(screen.getByRole('button', { name: 'Donate $25.00' }))
      expect(await sent()).toMatchObject({ lineItems: [], catalogSelections: { 101: { quantity: 1, amount_cents: 2500 } } })
    })

    it('keeps a donation on the page when a refresh finds every ticket hidden', async () => {
      live = { ...base, ticket_types: event.ticket_types }
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      live = { ...base, purchasable: false, ticket_types: [] }
      const before = eventCalls()
      act(() => { window.dispatchEvent(new Event('focus')) })
      await waitFor(() => expect(eventCalls()).toBe(before + 1))
      await act(async () => {})
      expect(screen.getByRole('button', { name: 'Donate $25.00' })).toBeEnabled()
    })

    it('sends a donation along with what was picked beside it', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      await pick('General')
      press()
      expect(await sent()).toMatchObject({ lineItems: lines([[2, 1]]), catalogSelections: { 101: { quantity: 1, amount_cents: 2500 } } })
    })

    it('takes off a donation that was switched off, by name, and keeps the picks beside it', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      await pick('General')
      live = { ...base, catalog_purchasable: false }
      press()
      expect(await screen.findByText(/Scholarship fund can't be bought right now, so we took it off\./)).toHaveTextContent('The rest of what you picked is still here.')
      nothingSent()
      expect(isPicked('General')).toBe(true)
      press()
      expect(await sent()).not.toHaveProperty('catalogSelections')
    })

    it('stops a donation that was switched off, by name', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      live = { ...base, catalog_purchasable: false }
      fireEvent.click(screen.getByRole('button', { name: 'Donate $25.00' }))
      expect(await screen.findByText(/Scholarship fund can't be bought right now, so we took it off\./)).toBeInTheDocument()
      nothingSent()
    })

    it('locks everything that could change the order while it checks', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: 'Have a code?' }))
      await pick('General')
      if (seated) {
        fireEvent.click(screen.getByRole('button', { name: /seat W1,/ }))
        fireEvent.click(screen.getByRole('checkbox'))
      }
      let answer
      const working = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation(url => (url === '/events/reef-night' ? new Promise(resolve => { answer = () => resolve({ data: live }) }) : working(url)))
      press()
      await waitFor(() => expect(control('VIP')).toBeDisabled())
      expect(control('General')).toBeDisabled()
      expect(screen.getByRole('button', { name: '$25.00' })).toBeDisabled()
      expect(screen.getByRole('textbox', { name: 'Ticket code' })).toBeDisabled()
      if (seated) expect(screen.getByRole('checkbox')).toBeDisabled()
      await userEvent.click(control('VIP'))
      apiClient.get.mockImplementation(working)
      await act(async () => { answer() })
      expect((await sent()).lineItems).toEqual(lines([[2, seated ? 2 : 1]]))
      if (seated) expect(holds()).toEqual([['/events/reef-night/seat_holds', expect.objectContaining({ event_seat_ids: [12, 14], accessibility_attested: true })]])
    })

    it('locks the donation while it checks a donation alone, and sends the amount that was pressed', async () => {
      await open()
      fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
      let answer
      const working = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation(url => (url === '/events/reef-night' ? new Promise(resolve => { answer = () => resolve({ data: live }) }) : working(url)))
      const amount = screen.getByRole('spinbutton', { name: /Scholarship fund/ })
      fireEvent.click(screen.getByRole('button', { name: 'Donate $25.00' }))
      await waitFor(() => expect(amount).toBeDisabled())
      await userEvent.type(amount, '{backspace}{backspace}0.01')
      expect(amount).toHaveValue(25)
      await act(async () => { answer() })
      expect((await sent()).catalogSelections).toEqual({ 101: { quantity: 1, amount_cents: 2500 } })
    })

    it('stops when the code no longer works, says why, and lets the buyer go on without it', async () => {
      const applied = { code: 'GUEST', valid: true, kind: 'promo', discount_type: 'percentage', discount_value: 100, discount_scope: 'order' }
      live = { ...base, applied_code: applied }
      await open('/events/reef-night?code=GUEST')
      await pick('General')
      live = { ...base, applied_code: { code: 'GUEST', valid: false, error_code: 'expired' } }
      press()
      expect(await screen.findByText(/Code GUEST has expired\. What you picked is still here\./)).toBeInTheDocument()
      nothingSent()
      await waitFor(() => expect(isPicked('General')).toBe(true))
      press()
      expect(await sent()).toMatchObject({ lineItems: lines([[2, 1]]), event: { applied_code: { valid: false } } })
    })

    it('stops when the code takes off something else now', async () => {
      const applied = { code: 'GUEST', valid: true, kind: 'promo', discount_type: 'percentage', discount_value: 50, discount_scope: 'order' }
      live = { ...base, applied_code: applied }
      await open('/events/reef-night?code=GUEST')
      await pick('General')
      live = { ...base, applied_code: { ...applied, discount_value: 10 } }
      press()
      expect(await screen.findByText(/Code GUEST now takes off a different amount\. What you picked is still here\./)).toBeInTheDocument()
      nothingSent()
      press()
      expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
    })

    const priced = cents => {
      const type = { ...free, price_cents: cents, all_in_price_cents: cents }
      seats = seats.map(one => (one.id === 13 ? { ...one, price_cents: cents, all_in_price_cents: cents } : one))
      live = { ...base, ticket_types: [vip, plain, type] }
    }

    it('stops when the price changed, shows the new one, and goes on with it', async () => {
      await open()
      await pick('Under 5')
      priced(2000)
      press()
      expect(await screen.findByText(new RegExp(`The price changed: ${seated ? 'Floor A3' : 'Under 5'} \\$20\\.00\\. What you picked is still here\\.`))).toBeInTheDocument()
      nothingSent()
      expect(isPicked('Under 5')).toBe(true)
      expect(screen.getAllByText(/\$20\.00/).length).toBeGreaterThan(1)
      press()
      expect((await sent()).lineItems).toEqual(lines([[3, 1]]))
    })

    describe('with paid sales limited to admins', () => {
      it('shows the new price of a free pick that has one now, and why it stops', async () => {
        await open()
        await pick('Under 5')
        priced(2000)
        press()
        expect(await screen.findByText(new RegExp(`The price changed: ${seated ? 'Floor A3' : 'Under 5'} \\$20\\.00`))).toBeInTheDocument()
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        if (seated) expect(control('Under 5')).toHaveAccessibleName(/\$20\.00/)
        expect(screen.queryByRole('button', { name: /^(Reserve selected|Checkout)/ })).toBeNull()
        nothingSent()
      })

      const applied = { code: 'GUEST', valid: true, kind: 'promo', discount_type: 'percentage', discount_value: 100, discount_scope: 'order' }
      beforeEach(() => { config = { paid_checkout_admin_only: true } })

      it('lets an order through that a code makes free', async () => {
        discount = 1500
        live = { ...base, applied_code: applied }
        await open('/events/reef-night?code=GUEST')
        await pick('General')
        await act(async () => { await new Promise(resolve => { setTimeout(resolve, 350) }) })
        expect(screen.queryByText('Paid ticket sales open soon')).toBeNull()
        press()
        expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
      })

      it('holds an order back when the code leaves something to pay', async () => {
        discount = 1000
        live = { ...base, applied_code: applied }
        await open('/events/reef-night?code=GUEST')
        await pick('General')
        press()
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        nothingSent()
      })

      it('lets an order through that rounds down to nothing', async () => {
        const cheap = { ...plain, price_cents: 50, all_in_price_cents: 50 }
        seats = [seat(11, 'A1', vip), seat(12, 'A2', cheap)]
        discount = 50
        live = { ...base, ticket_types: [vip, cheap, free], applied_code: { ...applied, discount_value: 99 } }
        await open('/events/reef-night?code=GUEST')
        await pick('General')
        await act(async () => { await new Promise(resolve => { setTimeout(resolve, 350) }) })
        expect(screen.queryByText('Paid ticket sales open soon')).toBeNull()
        press()
        expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
      })

      it('never asks what a code takes off when it can only leave something to pay', async () => {
        live = { ...base, applied_code: { ...applied, discount_value: 99 } }
        await open('/events/reef-night?code=GUEST')
        await pick('General')
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        expect(apiClient.post).not.toHaveBeenCalled()
      })

      it('opens again when a refresh finds that the same code now covers everything', async () => {
        // Its sales end is what makes the page read the event again on focus.
        const timed = { ...base, ticket_types: event.ticket_types.map(type => ({ ...type, all_in_price_cents: type.price_cents })) }
        discount = 500
        live = { ...timed, applied_code: { ...applied, discount_type: 'fixed', discount_value: 500 } }
        await open('/events/reef-night?code=GUEST')
        fireEvent.click(await screen.findByRole('button', { name: seated ? /seat A2,/ : 'Increase quantity for General' }))
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(1))
        await act(async () => { await new Promise(resolve => { setTimeout(resolve, 350) }) })
        expect(screen.getByText('Paid ticket sales open soon')).toBeInTheDocument()
        discount = 1500
        live = { ...timed, applied_code: { ...applied, discount_type: 'fixed', discount_value: 1500 } }
        act(() => { window.dispatchEvent(new Event('focus')) })
        await waitFor(() => expect(screen.queryByText('Paid ticket sales open soon')).toBeNull())
        await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(2))
        await act(async () => {})
        press()
        expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
      })

      it('promises free tickets only once the code is known to cover them', async () => {
        let answer
        apiClient.post.mockImplementation(() => new Promise(resolve => { answer = cents => resolve({ data: { valid: true, discount_cents: cents } }) }))
        live = { ...base, applied_code: applied }
        await open('/events/reef-night?code=GUEST')
        await pick('General')
        fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
        expect((await screen.findAllByText('Paid ticket sales open soon')).length).toBeGreaterThan(0)
        await waitFor(() => expect(answer).toBeTypeOf('function'))
        expect(screen.queryByText('Remove the donation or extras to get your free tickets now.')).toBeNull()
        await act(async () => { answer(1500) })
        expect(await screen.findByText('Remove the donation or extras to get your free tickets now.')).toBeInTheDocument()
      })

      it('judges extras at the price they have now', async () => {
        const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 0, quantity_remaining: 9 }
        live = { ...base, catalog_items: [shirt] }
        await open()
        await pick('Under 5')
        fireEvent.click(screen.getByRole('button', { name: 'Add one Shirt' }))
        live = { ...base, catalog_items: [{ ...shirt, price_cents: 2500 }] }
        press()
        expect((await screen.findAllByText('Paid ticket sales open soon')).length).toBeGreaterThan(0)
        nothingSent()
      })

      it('lets an extra go that became free', async () => {
        const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 2500, quantity_remaining: 9 }
        config = { paid_checkout_admin_only: false }
        live = { ...base, catalog_items: [shirt] }
        await open()
        await pick('Under 5')
        fireEvent.click(screen.getByRole('button', { name: 'Add one Shirt' }))
        await waitFor(() => expect(configCalls()).toBeGreaterThan(0))
        config = { paid_checkout_admin_only: true }
        live = { ...base, catalog_items: [{ ...shirt, price_cents: 0 }] }
        press()
        expect(await screen.findByText(/The price changed: Shirt Free\. What you picked is still here\./)).toBeInTheDocument()
        nothingSent()
        await act(async () => {})
        press()
        expect(await sent()).toMatchObject({ lineItems: lines([[3, 1]]), catalogSelections: { 102: { quantity: 1 } } })
      })

      it('counts a donation beside a free pick as a paid order, and says how to go now', async () => {
        await open()
        await pick('Under 5')
        fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
        expect(await screen.findByText('Remove the donation or extras to get your free tickets now.')).toBeInTheDocument()
        fireEvent.click(screen.getByRole('button', { name: '$25.00' }))
        await waitFor(() => expect(screen.queryByText('Remove the donation or extras to get your free tickets now.')).toBeNull())
        press()
        expect(await sent()).not.toHaveProperty('catalogSelections')
      })

      it('waits for the answer about paid sales, and sends nothing when they are closed', async () => {
        const waiting = []
        configRequest = () => new Promise(resolve => { waiting.push(resolve) })
        await open()
        await pick('General')
        press()
        await act(async () => {})
        nothingSent()
        await act(async () => { waiting.forEach(resolve => resolve({ data: config })) })
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        nothingSent()
        expect(isPicked('General')).toBe(true)
      })

      it('asks about paid sales again at the press, in case they closed since', async () => {
        config = { paid_checkout_admin_only: false }
        await open()
        await pick('General')
        await waitFor(() => expect(configCalls()).toBeGreaterThan(0))
        config = { paid_checkout_admin_only: true }
        press()
        expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
        nothingSent()
      })
    })

    it('never takes a missing answer about paid sales for a yes, and retries it', async () => {
      configRequest = () => Promise.reject(new Error('Network Error'))
      await open()
      await pick('General')
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const before = configCalls()
      press()
      await settle(8_100)
      nothingSent()
      expect(configCalls()).toBeGreaterThan(before + 2)
      expect(screen.getByRole('alert')).toHaveTextContent('nothing has been reserved')
      expect(isPicked('General')).toBe(true)
      configRequest = () => Promise.resolve({ data: config })
      press()
      await settle(10)
      vi.useRealTimers()
      expect((await sent()).lineItems).toEqual(lines([[2, 1]]))
    })

    it('never makes a free order wait for the paid sales answer', async () => {
      configRequest = () => new Promise(() => {})
      await open()
      await pick('Under 5')
      press()
      expect((await sent()).lineItems).toEqual(lines([[3, 1]]))
      expect(configCalls()).toBe(0)
    })
  })

  it('takes tickets and extras down to what is left, and says so', async () => {
    const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 2000, quantity_remaining: 9 }
    live = { ...event, catalog_purchasable: true, catalog_items: [shirt] }
    page()
    await screen.findByRole('button', { name: 'Increase quantity for General' })
    for (let count = 0; count < 3; count += 1) {
      await add('General')
      await userEvent.click(screen.getByRole('button', { name: 'Add one Shirt' }))
    }
    live = { ...live, ticket_types: [{ ...live.ticket_types[0], quantity_remaining: 2 }, free], catalog_items: [{ ...shirt, quantity_remaining: 1 }] }
    await userEvent.click(closing())
    expect(await screen.findByText(/Fewer are left, so you now have General × 2, Shirt × 1\. What you picked is still here\./)).toBeInTheDocument()
    expect(screen.queryByTestId('checkout-handoff')).toBeNull()
    await userEvent.click(closing())
    expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).toMatchObject({
      lineItems: [{ ticket_type_id: 2, quantity: 2 }], catalogSelections: { 102: { quantity: 1 } } })
  })

  describe('a count taken down to what is left', () => {
    const shirt = { id: 102, name: 'Shirt', kind: 'merchandise', price_cents: 2000, quantity_remaining: 9 }
    const refreshed = async next => { live = next; await act(async () => { window.dispatchEvent(new Event('focus')) }) }
    const kinds = {
      tickets: { name: 'General', more: 'Increase quantity for General', less: 'Decrease quantity for General',
        left: count => ({ ...event, ticket_types: [{ ...event.ticket_types[0], quantity_remaining: count }, free] }),
        send: () => userEvent.click(closing()), count: state => state.lineItems[0].quantity },
      extras: { name: 'Shirt', more: 'Add one Shirt', less: 'Remove one Shirt',
        left: count => ({ ...event, catalog_purchasable: true, catalog_items: [{ ...shirt, quantity_remaining: count }] }),
        send: () => userEvent.click(screen.getByRole('button', { name: /^Continue to checkout ·/ })), count: state => state.catalogSelections[102].quantity },
    }
    const shown = more => screen.getByRole('button', { name: more }).previousElementSibling
    const named = name => screen.queryByText(new RegExp(`you now have ${name} × 1`))
    const lowered = async ({ name, more, left }) => {
      live = left(3)
      page()
      await screen.findByRole('button', { name: more })
      for (let count = 0; count < 3; count += 1) await userEvent.click(screen.getByRole('button', { name: more }))
      expect(shown(more)).toHaveTextContent('3')
      await refreshed(left(1))
      await waitFor(() => expect(named(name)).toBeInTheDocument())
      const asked = eventCalls()
      await refreshed(left(3))
      await waitFor(() => expect(eventCalls()).toBe(asked + 1))
      expect(shown(more)).toHaveTextContent('1')
    }

    it.each(['tickets', 'extras'])('stays down when more %s come back, and goes on like that', async kind => {
      await lowered(kinds[kind])
      expect(named(kinds[kind].name)).toBeInTheDocument()
      await kinds[kind].send()
      expect(kinds[kind].count(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent))).toBe(1)
    })

    it.each(['tickets', 'extras'])('goes up again only by the buyer, and then the old count of %s is gone', async kind => {
      const { name, more, less } = kinds[kind]
      await lowered(kinds[kind])
      await userEvent.click(screen.getByRole('button', { name: more }))
      expect(shown(more)).toHaveTextContent('2')
      expect(named(name)).toBeNull()
      await userEvent.click(screen.getByRole('button', { name: more }))
      expect(shown(more)).toHaveTextContent('3')
      await userEvent.click(screen.getByRole('button', { name: less }))
      expect(named(name)).toBeNull()
      await kinds[kind].send()
      expect(kinds[kind].count(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent))).toBe(2)
    })

    it.each(['tickets', 'extras'])('stops when a refresh takes %s down while the check still waits for the paid sales answer', async kind => {
      const { name, more, left, send } = kinds[kind]
      live = left(3)
      page()
      await screen.findByRole('button', { name: more })
      for (let count = 0; count < 3; count += 1) await userEvent.click(screen.getByRole('button', { name: more }))
      const answered = apiClient.get.getMockImplementation()
      let paidSales
      apiClient.get.mockImplementation(url => (url === '/config' ? new Promise(resolve => { paidSales = () => resolve({ data: config }) }) : answered(url)))
      const asked = eventCalls()
      await send()
      await waitFor(() => expect(eventCalls()).toBe(asked + 1))
      await waitFor(() => expect(paidSales).toBeTypeOf('function'))
      await refreshed(left(1))
      await waitFor(() => expect(named(name)).toBeInTheDocument())
      await act(async () => { paidSales() })
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(named(name)).toBeInTheDocument()
      apiClient.get.mockImplementation(answered)
      await send()
      expect(kinds[kind].count(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent))).toBe(1)
    })

    it('keeps what a notice says about another pick', async () => {
      const both = (tickets, shirts) => ({ ...kinds.extras.left(shirts), ticket_types: kinds.tickets.left(tickets).ticket_types })
      live = both(3, 3)
      page()
      await screen.findByRole('button', { name: 'Add one Shirt' })
      for (let count = 0; count < 3; count += 1) { await add('General'); await userEvent.click(screen.getByRole('button', { name: 'Add one Shirt' })) }
      await refreshed(both(2, 1))
      expect(await screen.findByText(/you now have General × 2, Shirt × 1\./)).toBeInTheDocument()
      await userEvent.click(screen.getByRole('button', { name: 'Remove one Shirt' }))
      expect(screen.getByText(/you now have General × 2\./)).toBeInTheDocument()
    })
  })

  it('stops a waitlist offer when the code no longer works', async () => {
    const applied = { code: 'GUEST', valid: true, kind: 'promo', discount_type: 'fixed', discount_value: 500, discount_scope: 'order' }
    live = { ...event, applied_code: applied }
    page('/events/reef-night?waitlist_offer=signed-offer&code=GUEST')
    const claim = await screen.findByRole('button', { name: 'Claim waitlist offer' })
    live = { ...event, applied_code: { code: 'GUEST', valid: false, error_code: 'used_up' } }
    await userEvent.click(claim)
    expect(await screen.findAllByText(/Code GUEST has reached its limit/)).not.toHaveLength(0)
    expect(screen.queryByTestId('checkout-handoff')).toBeNull()
    await userEvent.click(screen.getByRole('button', { name: 'Claim waitlist offer' }))
    expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)).toMatchObject({ waitlistOfferToken: 'signed-offer' })
  })

  it('counts a donation with a free waitlist offer as a paid sale, and says how to claim it now', async () => {
    config = { paid_checkout_admin_only: true }
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    const working = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation(url => (url.startsWith('/waitlist_offers/')
      ? Promise.resolve({ data: { event_slug: 'reef-night', ticket_type_id: 3, ticket_type_name: 'Under 5', quantity: 1, all_in_price_cents: 0, expires_at: '2099-10-02T00:00:00Z' } }) : working(url)))
    page('/events/reef-night?waitlist_offer=signed-offer')
    expect(await screen.findByRole('button', { name: 'Claim waitlist offer' })).toBeEnabled()
    await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
    expect(await screen.findByText('Remove the donation or extras to get your free tickets now.')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Claim waitlist offer' })).toBeNull()
    await userEvent.click(screen.getByRole('button', { name: '$25.00' }))
    await userEvent.click(await screen.findByRole('button', { name: 'Claim waitlist offer' }))
    const sent = JSON.parse((await screen.findByTestId('checkout-handoff')).textContent)
    expect(sent).toMatchObject({ lineItems: [{ ticket_type_id: 3, quantity: 1 }], waitlistOfferToken: 'signed-offer' })
    expect(sent).not.toHaveProperty('catalogSelections')
  })

  it('leads a visitor who can’t buy paid tickets yet back to the picker from every shortcut, and lets free ones through', async () => {
    config = { payment_mode: 'test', paid_checkout_admin_only: true }
    page()
    await screen.findByRole('heading', { name: 'Reef Night' })
    await add('General')
    expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
    for (const shortcut of [stub, closing]) {
      await waitFor(() => expect(shortcut()).toHaveTextContent('Get tickets'))
      Element.prototype.scrollIntoView.mockClear()
      await userEvent.click(shortcut())
      expect(screen.queryByTestId('checkout-handoff')).toBeNull()
      expect(Element.prototype.scrollIntoView).toHaveBeenCalledOnce()
      expect(document.getElementById('tickets')).toHaveFocus()
    }
    await userEvent.click(screen.getByRole('button', { name: 'Decrease quantity for General' }))
    await add('Under 5')
    await userEvent.click(closing())
    expect(JSON.parse((await screen.findByTestId('checkout-handoff')).textContent).lineItems).toEqual([{ ticket_type_id: 3, quantity: 1 }])
  })

  it('holds paid extras to the same rule', async () => {
    config = { payment_mode: 'test', paid_checkout_admin_only: true }
    live = { ...event, catalog_purchasable: true, catalog_items: [{ id: 101, name: 'Scholarship fund', kind: 'donation', price_cents: 2500, minimum_price_cents: 100, quantity_remaining: null }] }
    page()
    await userEvent.click(await screen.findByRole('button', { name: '$25.00' }))
    expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Donate $25.00' })).toBeNull()
  })

  it('holds a paid waitlist offer to the same rule', async () => {
    config = { payment_mode: 'test', paid_checkout_admin_only: true }
    page('/events/reef-night?waitlist_offer=signed-offer')
    expect(await screen.findByText('Your tickets are reserved')).toBeInTheDocument()
    expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Claim waitlist offer' })).toBeNull()
  })
})
