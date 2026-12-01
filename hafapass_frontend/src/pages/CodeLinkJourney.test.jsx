import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import Layout from '../components/Layout'
import EventDetailPage from './EventDetailPage'
import CheckoutPage from './CheckoutPage'
import apiClient from '../api/client'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() } }))
vi.mock('@clerk/clerk-react', () => ({ useAuth: () => ({ isLoaded: true, userId: null }) }))
window.matchMedia = query => ({ matches: query.includes('reduce'), addEventListener() {}, removeEventListener() {} })
vi.mock('../components/Navbar', () => ({ default: () => null }))
vi.mock('../components/Footer', () => ({ default: () => null }))
vi.mock('../components/EnvironmentBanner', () => ({ default: () => null }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/ui/ScrollReveal', () => ({ FadeUp: ({ children }) => children }))
vi.mock('../components/StripeProvider', () => ({ default: ({ children }) => children }))
vi.mock('../components/PaymentForm', () => ({ default: () => <p>Payment form</p> }))
vi.mock('../utils/marketplaceAttribution', async importOriginal => ({ ...(await importOriginal()), anonymousId: () => 'code-fixture',
  currentAttribution: () => ({}), trackFunnel: vi.fn() }))

const general = { id: 1, name: 'General', price_cents: 0, on_sale: true, quantity_remaining: 50 }
const vip = { id: 2, name: 'Sponsor VIP', price_cents: 0, on_sale: true, quantity_remaining: 5 }
const base = { id: 9, slug: 'copa', title: 'Copa de Marianas', description: 'Jiu-jitsu', status: 'published', purchasable: true,
  timezone: 'Pacific/Guam', starts_at: '2099-03-20T07:00:00Z', venue_name: 'UOG Field House', attendee_count: 0, attendees_preview: [],
  accepts_codes: true, ticket_types: [general] }
const unlocked = { ...base, ticket_types: [general, vip], applied_code: { code: 'VIP', valid: true, kind: 'access', description: null,
  unlocked_ticket_type_ids: [2], ticket_type_ids: [2] } }
const config = { payment_mode: 'simulate', buyer_terms_version: 'test-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 }

function RouteProbe() {
  const location = useLocation()
  return <p data-testid="route">{location.pathname}{location.search}</p>
}
function view(entry) {
  return <MemoryRouter initialEntries={[entry]}><RouteProbe />
    <Routes><Route element={<Layout />}>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/checkout/:slug" element={<CheckoutPage />} />
    </Route></Routes>
  </MemoryRouter>
}

describe('code links from the event page to checkout', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    window.sessionStorage.clear()
    window.localStorage.clear()
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {})
  })
  afterEach(() => { vi.restoreAllMocks(); vi.unstubAllEnvs() })

  it('opens hidden tickets from ?code= and carries the code and promoter ref to the order', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config
      : url === '/events/copa?code=VIP' ? unlocked : base }))
    apiClient.post.mockImplementation(url => url === '/promo_codes/validate'
      ? Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      : Promise.reject({ response: { status: 503, data: { checkout_recovery_required: true } } }))
    const user = userEvent.setup()
    render(view('/events/copa?code=vip&ref=JOSE10'))

    expect(await screen.findByText('Code VIP applied')).toBeInTheDocument()
    expect(screen.getByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledWith('/events/copa?code=VIP')
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=JOSE10')

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({
      event_id: 9, code: 'VIP', line_items: [{ ticket_type_id: 2, quantity: 1 }],
    })))
    expect(await screen.findByText('Access code')).toBeInTheDocument()
    expect(screen.getByText('Needed for Sponsor VIP')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Remove promo code' })).not.toBeInTheDocument()

    await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      promo_code: 'VIP', referral_code: 'JOSE10', line_items: [{ ticket_type_id: 2, quantity: 1 }],
    })))
  })

  it('explains a used-up code, keeps the public tickets and lets the buyer try another code', async () => {
    const usedUp = { ...base, applied_code: { code: 'VIP', valid: false, error_code: 'used_up', error: 'This code has reached its usage limit' } }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config
      : url === '/events/copa?code=VIP' ? usedUp : url === '/events/copa?code=SPONSOR2' ? unlocked : base }))
    const user = userEvent.setup()
    render(view('/events/copa?code=VIP'))

    expect(await screen.findByRole('alert')).toHaveTextContent('Code VIP has reached its limit. No more tickets are available with it.')
    expect(screen.getByRole('button', { name: 'Increase quantity for General' })).toBeInTheDocument()
    expect(screen.queryByText('Sponsor VIP')).not.toBeInTheDocument()

    await user.type(screen.getByLabelText('Ticket code'), 'sponsor2')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa?code=SPONSOR2')
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
  })
  it('shows the public page and a clear message when code lookups are rate limited, then retries the same code', async () => {
    let throttle = true
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa?code=VIP') {
        return throttle
          ? Promise.reject({ response: { status: 429, data: { code: 'code_rate_limited', error: 'Too many code attempts. Wait a minute and try again.' } } })
          : Promise.resolve({ data: unlocked })
      }
      return Promise.resolve({ data: base })
    })
    const user = userEvent.setup()
    render(view('/events/copa?code=VIP'))

    expect(await screen.findByRole('alert')).toHaveTextContent('Too many code attempts from your network. Wait a minute, then try the code again.')
    expect(screen.getByRole('button', { name: 'Increase quantity for General' })).toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledWith('/events/copa')

    throttle = false
    await user.type(screen.getByLabelText('Ticket code'), 'vip')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })
})
