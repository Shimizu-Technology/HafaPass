import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import Layout from '../components/Layout'
import EventDetailPage from './EventDetailPage'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import CheckoutPage from './CheckoutPage'
import apiClient from '../api/client'
import { clearWaitingRoomAdmission, clearWaitingRoomBestPosition } from '../utils/checkoutWaitingRoom'
import { resetMemoryAttribution } from '../utils/marketplaceAttribution'

// Unlike CodeLinkJourney.test.jsx, this file keeps the real apiClient and its
// request interceptor; only the axios transport adapter is replaced.
vi.mock('@clerk/clerk-react', () => ({ useAuth: () => ({ isLoaded: true, userId: null }) }))
window.matchMedia = query => ({ matches: query.includes('reduce'), addEventListener() {}, removeEventListener() {} })
vi.mock('../components/Navbar', () => ({ default: () => null }))
vi.mock('../components/Footer', () => ({ default: () => null }))
vi.mock('../components/EnvironmentBanner', () => ({ default: () => null }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/ui/ScrollReveal', () => ({ FadeUp: ({ children }) => children }))
vi.mock('../components/StripeProvider', () => ({ default: ({ children }) => children }))
vi.mock('../components/PaymentForm', () => ({ default: () => <p>Payment form</p> }))
vi.mock('../utils/marketplaceAttribution', async importOriginal => ({ ...(await importOriginal()), anonymousId: () => 'storage-fixture',
  currentAttribution: () => ({}), trackFunnel: vi.fn() }))

const general = { id: 1, name: 'General', price_cents: 0, on_sale: true, quantity_remaining: 50 }
const base = { id: 9, slug: 'copa', title: 'Copa de Marianas', description: 'Jiu-jitsu', status: 'published', purchasable: true,
  timezone: 'Pacific/Guam', starts_at: '2099-03-20T07:00:00Z', venue_name: 'UOG Field House', attendee_count: 0, attendees_preview: [],
  accepts_codes: true, ticket_types: [general] }
const config = { payment_mode: 'simulate', buyer_terms_version: 'test-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 }

function RouteProbe() {
  const location = useLocation()
  return <p data-testid="route">{location.pathname}{location.search}</p>
}
function view(entry) {
  return <HelmetProvider><MemoryRouter initialEntries={[entry]}><RouteProbe />
    <Routes><Route element={<Layout />}>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
      <Route path="/checkout/:slug" element={<CheckoutPage />} />
      <Route path="/orders/:id/confirmation" element={<h1>Order confirmed</h1>} />
    </Route></Routes>
  </MemoryRouter></HelmetProvider>
}

describe('partner link journey with browser storage denied', () => {
  const originalAdapter = apiClient.defaults.adapter

  beforeEach(() => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    window.sessionStorage.clear()
    window.localStorage.clear()
    resetMemoryAttribution()
    clearWaitingRoomAdmission('copa')
    clearWaitingRoomBestPosition('copa')
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {})
  })
  afterEach(() => {
    apiClient.defaults.adapter = originalAdapter
    vi.restoreAllMocks()
    vi.unstubAllEnvs()
  })

  it('loads the public event, records one partner landing and credits the order when every localStorage key is denied', async () => {
    for (const method of ['getItem', 'setItem', 'removeItem']) {
      const original = Storage.prototype[method]
      vi.spyOn(Storage.prototype, method).mockImplementation(function (...args) {
        if (this === window.localStorage) throw new DOMException('Blocked', 'SecurityError')
        return original.apply(this, args)
      })
    }

    const adapter = vi.fn(async requestConfig => {
      const method = requestConfig.method.toLowerCase()
      const body = requestConfig.data ? JSON.parse(requestConfig.data) : null
      const respond = data => ({ config: requestConfig, status: 200, statusText: 'OK', headers: {}, data })
      if (method === 'get' && requestConfig.url === '/config') return respond(config)
      if (method === 'get' && requestConfig.url === '/events/copa') return respond(base)
      if (method === 'post' && requestConfig.url === '/partner_landings') {
        return respond({ valid: true, event_id: 9, event_slug: 'copa', referral_code: body.referral_code, recorded: true })
      }
      if (method === 'post' && requestConfig.url === '/orders') {
        return respond({ id: 896, status: 'completed', guest_access_token: 'tok-896' })
      }
      return respond({})
    })
    apiClient.defaults.adapter = adapter
    const requests = (method, url) => adapter.mock.calls
      .map(([requestConfig]) => requestConfig)
      .filter(requestConfig => requestConfig.method.toLowerCase() === method && requestConfig.url === url)

    const user = userEvent.setup()
    render(view('/events/copa?ref=TUMON10'))

    await waitFor(() => expect(requests('post', '/partner_landings')).toHaveLength(1))
    const [eventRequest] = requests('get', '/events/copa')
    expect(eventRequest).toBeDefined()
    expect(eventRequest.headers['X-Organization-Id']).toBeUndefined()
    expect(JSON.parse(requests('post', '/partner_landings')[0].data)).toMatchObject({ event_id: 9, referral_code: 'TUMON10' })

    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve|Get tickets|Get free tickets/ }))
    expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?ref=TUMON10')

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(requests('post', '/partner_landings')).toHaveLength(1)
    const [orderRequest] = requests('post', '/orders')
    expect(orderRequest.headers['X-Organization-Id']).toBeUndefined()
    expect(JSON.parse(orderRequest.data)).toMatchObject({ referral_code: 'TUMON10', line_items: [{ ticket_type_id: 1, quantity: 1 }] })
  })
})
