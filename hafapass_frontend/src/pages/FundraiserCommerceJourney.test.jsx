import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import Layout from '../components/Layout'
import EventDetailPage from './EventDetailPage'
import CheckoutPage from './CheckoutPage'
import OrderConfirmationPage from './OrderConfirmationPage'
import apiClient from '../api/client'
import { resetMemoryAttribution } from '../utils/marketplaceAttribution'

vi.mock('../api/client', async importOriginal => ({
  ...(await importOriginal()),
  default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
}))
vi.mock('@clerk/clerk-react', () => ({ useAuth: () => ({ isLoaded: true, userId: null }) }))
window.matchMedia = query => ({ matches: query.includes('reduce'), addEventListener() {}, removeEventListener() {} })
vi.mock('../components/Navbar', () => ({ default: () => null }))
vi.mock('../components/Footer', () => ({ default: () => null }))
vi.mock('../components/EnvironmentBanner', () => ({ default: () => null }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/ui/ScrollReveal', () => ({ FadeUp: ({ children }) => children }))
vi.mock('../components/StripeProvider', () => ({ default: ({ children }) => children }))
vi.mock('../components/PaymentForm', () => ({ default: () => <p>Payment form</p> }))
vi.mock('../utils/marketplaceAttribution', async importOriginal => ({
  ...(await importOriginal()),
  anonymousId: () => 'fundraiser-fixture',
  currentAttribution: () => ({}),
  trackFunnel: vi.fn(),
}))

const fundraiserEvent = {
  id: 42,
  slug: 'alumni-fundraiser',
  title: 'Alumni Scholarship Fundraiser',
  description: 'Annual alumni giving night.',
  status: 'published',
  purchasable: true,
  catalog_purchasable: true,
  timezone: 'Pacific/Guam',
  starts_at: '2099-03-06T08:00:00Z',
  venue_name: 'FD Alumni Hall',
  attendee_count: 0,
  attendees_preview: [],
  fee_policy: 'buyer_pays',
  buyer_fee_percent: 100,
  ticket_types: [
    { id: 10, name: 'Gala Ticket', price_cents: 5000, current_price_cents: 5000, service_fee_cents: 350, all_in_price_cents: 5350, on_sale: true, quantity_remaining: 20 },
  ],
  catalog_items: [
    {
      id: 101,
      name: 'Scholarship Fund Donation',
      description: 'Donations are tax-deductible under 501(c)(3) EIN 66-0123456.',
      kind: 'donation',
      price_cents: 2500,
      minimum_price_cents: 100,
      maximum_price_cents: 50000,
      quantity_remaining: null,
    },
    {
      id: 102,
      name: 'Alumni Polo Shirt',
      description: 'Pickup at the alumni check-in desk.',
      kind: 'merchandise',
      price_cents: 3500,
      minimum_price_cents: null,
      maximum_price_cents: null,
      quantity_remaining: 5,
    },
  ],
}

const config = {
  payment_mode: 'simulate',
  buyer_terms_version: 'test-v1',
  service_fee_percent: '5.0',
  service_fee_flat_cents: 100,
}

function RouteProbe() {
  const location = useLocation()
  return <p data-testid="route">{location.pathname}{location.search}</p>
}

function renderApp(entry) {
  return render(
    <MemoryRouter initialEntries={[entry]}>
      <RouteProbe />
      <Routes>
        <Route element={<Layout />}>
          <Route path="/events/:slug" element={<EventDetailPage />} />
          <Route path="/events/:slug/waiting-room" element={<p data-testid="waiting-room">Waiting room</p>} />
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<OrderConfirmationPage />} />
        </Route>
      </Routes>
    </MemoryRouter>,
  )
}

describe('fundraiser catalog-only checkout and promoter ref journey', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    window.sessionStorage.clear()
    window.localStorage.clear()
    resetMemoryAttribution()
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {})
  })

  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllEnvs()
  })

  it('completes a donation-only purchase with ?ref= carried through checkout to order confirmation without tickets or waivers', async () => {
    const eventWithWaiver = {
      ...fundraiserEvent,
      waivers: [{ id: 55, title: 'Attendance Liability Waiver', body: 'Attendees assume risk.', version: '1.0', required: true }],
    }
    const confirmedOrder = {
      id: 777,
      reference: 'HP-FUND-777',
      status: 'completed',
      payment_environment: 'simulated',
      subtotal_cents: 2500,
      service_fee_cents: 0,
      discount_cents: 0,
      total_cents: 2500,
      refunded_cents: 0,
      buyer_name: 'Maria Santos',
      buyer_email: 'maria@example.com',
      completed_at: '2099-03-01T10:00:00Z',
      event: eventWithWaiver,
      order_items: [
        {
          id: 901,
          name: 'Scholarship Fund Donation',
          description: 'Donations are tax-deductible under 501(c)(3) EIN 66-0123456.',
          item_kind: 'donation',
          quantity: 1,
          unit_price_cents: 2500,
          subtotal_cents: 2500,
          fee_cents: 0,
        },
      ],
      tickets: [],
      confirmation_delivery: { status: 'delivered', simulated: true },
    }

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url.startsWith('/events/alumni-fundraiser')) return Promise.resolve({ data: eventWithWaiver })
      if (url === '/orders/777') return Promise.resolve({ data: confirmedOrder })
      return Promise.resolve({ data: {} })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/orders') return Promise.resolve({ data: confirmedOrder })
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    renderApp('/events/alumni-fundraiser?ref=CLASS98')

    // Event page displays donation item and tax-deductibility wording without requiring a ticket.
    expect(await screen.findByText('Scholarship Fund Donation')).toBeInTheDocument()
    expect(screen.getByText('Donations are tax-deductible under 501(c)(3) EIN 66-0123456.')).toBeInTheDocument()

    // Select $25 preset donation and proceed straight to checkout (0 tickets selected).
    await user.click(screen.getByRole('button', { name: '$25.00' }))
    await user.click(screen.getByRole('button', { name: 'Donate $25.00' }))

    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/alumni-fundraiser?ref=CLASS98'))

    // Checkout shows $0.00 service fee, hides promo code box and event waivers, and lists the donation.
    expect(await screen.findByText('No HåfaPass buyer fee on donations or extras.')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /promo code/i })).not.toBeInTheDocument()
    expect(screen.queryByText('Attendance Liability Waiver')).not.toBeInTheDocument()

    await user.type(screen.getByLabelText('Full name'), 'Maria Santos')
    await user.type(screen.getByLabelText('Email address'), 'maria@example.com')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$25\.00/i }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      event_id: 42,
      line_items: [],
      referral_code: 'CLASS98',
      waiver_acceptances: [],
      catalog_items: [{ catalog_item_id: 101, quantity: 1, amount_cents: 2500 }],
    })))

    // Order confirmation lists donation + wording, shows Order confirmation email + Resend, no tickets heading.
    expect(await screen.findByRole('heading', { name: 'Your order is confirmed' })).toBeInTheDocument()
    expect(screen.getByText('Order confirmation email')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Resend/i })).toBeInTheDocument()
    expect(screen.getByText('Donations are tax-deductible under 501(c)(3) EIN 66-0123456.')).toBeInTheDocument()
    expect(screen.queryByText(/Save your tickets/i)).not.toBeInTheDocument()
  })

  it('validates minimum donation amount on the event page', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : fundraiserEvent }))
    const user = userEvent.setup()
    renderApp('/events/alumni-fundraiser')

    const input = await screen.findByLabelText('Donation amount for Scholarship Fund Donation')
    await user.type(input, '0.25')

    expect(await screen.findByRole('alert')).toHaveTextContent('Enter at least $1.00.')
    expect(screen.getByRole('button', { name: /Donate/i })).toBeDisabled()
  })

  it('skips waiting room for unlimited donations while routing limited-stock merch through the waiting room', async () => {
    const waitingRoomEvent = { ...fundraiserEvent, checkout_waiting_room_enabled: true }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : waitingRoomEvent }))
    const user = userEvent.setup()

    // 1. Merch-only routes to waiting room
    const first = renderApp('/events/alumni-fundraiser?ref=CLASS98')
    await user.click(await screen.findByRole('button', { name: 'Add one Alumni Polo Shirt' }))
    await user.click(screen.getByRole('button', { name: /Continue to checkout.*\$35\.00/ }))
    expect(await screen.findByTestId('waiting-room')).toBeInTheDocument()
    first.unmount()

    // 2. Unlimited donation-only goes straight to checkout
    renderApp('/events/alumni-fundraiser?ref=CLASS98')
    await user.click(await screen.findByRole('button', { name: '$25.00' }))
    await user.click(screen.getByRole('button', { name: 'Donate $25.00' }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/alumni-fundraiser?ref=CLASS98'))
  })

  it('hides the donation and catalog section when catalog_purchasable is false', async () => {
    const closedCatalogEvent = { ...fundraiserEvent, catalog_purchasable: false }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : closedCatalogEvent }))
    renderApp('/events/alumni-fundraiser')

    expect(await screen.findByRole('heading', { level: 1, name: 'Alumni Scholarship Fundraiser' })).toBeInTheDocument()
    expect(screen.queryByText('Scholarship Fund Donation')).not.toBeInTheDocument()
  })

  it.each([
    ['old-API 404', 'CLASS98', 404, {}, 'CLASS98'],
    ['explicit invalid ref', 'BOGUS98', 422, { valid: false }, null],
  ])('submits the expected donation referral after %s', async (_scenario, ref, status, responseData, expectedRef) => {
    const order = {
      id: 778,
      reference: 'HP-FUND-778',
      status: 'completed',
      event: fundraiserEvent,
      order_items: [],
      tickets: [],
      confirmation_delivery: { status: 'delivered', simulated: true },
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/orders/778') return Promise.resolve({ data: order })
      return Promise.resolve({ data: fundraiserEvent })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return Promise.reject({ response: { status, data: responseData } })
      if (url === '/orders') return Promise.resolve({ data: order })
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    renderApp(`/events/alumni-fundraiser?ref=${ref}`)
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ referral_code: ref })))
    await user.click(await screen.findByRole('button', { name: '$25.00' }))
    await user.click(screen.getByRole('button', { name: 'Donate $25.00' }))
    const destination = '/checkout/alumni-fundraiser'
    await waitFor(() => expect(screen.getByTestId('route').textContent).toBe(expectedRef ? `${destination}?ref=${expectedRef}` : destination))

    await user.type(await screen.findByLabelText('Full name'), 'Demo Donor')
    await user.type(screen.getByLabelText('Email address'), 'demo@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$25\.00/i }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      referral_code: expectedRef,
      catalog_items: [{ catalog_item_id: 101, quantity: 1, amount_cents: 2500 }],
    })))
  })
})
