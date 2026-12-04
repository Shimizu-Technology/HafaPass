import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import Layout from '../components/Layout'
import EventDetailPage from './EventDetailPage'
import CheckoutPage from './CheckoutPage'
import apiClient from '../api/client'
import { resetMemoryAttribution } from '../utils/marketplaceAttribution'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() } }))

const deferred = () => {
  let resolve, reject
  const promise = new Promise((res, rej) => { resolve = res; reject = rej })
  return { promise, resolve, reject }
}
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
    resetMemoryAttribution()
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {})
  })
  afterEach(() => { vi.restoreAllMocks(); vi.unstubAllEnvs() })

  it('opens hidden tickets from ?code= and carries the code and validated partner ref to the order', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config
      : url === '/events/copa?code=VIP' ? unlocked : base }))
    apiClient.post.mockImplementation(url => url === '/partner_landings'
      ? Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'JOSE10', recorded: true } })
      : url === '/promo_codes/validate'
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

  it('keeps the order button off until a carried code is checked, so its discount is never lost', async () => {
    const discounted = { ...base, applied_code: { code: 'SAVE5', valid: true, kind: 'promo', description: '$5.00 off', unlocked_ticket_type_ids: [] }, buyer_fee_percent: 0, ticket_types: [{ ...general, price_cents: 2_000, service_fee_cents: 0, all_in_price_cents: 2_000 }] }
    let check = deferred()
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : discounted }))
    apiClient.post.mockImplementation(url => url === '/promo_codes/validate' ? check.promise
      : Promise.reject({ response: { status: 503, data: { checkout_recovery_required: true } } }))
    const user = userEvent.setup()
    render(view('/events/copa?code=SAVE5'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve|Get tickets|Buy|Checkout/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'SAVE5' })))

    await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    expect(screen.getByText('Checking code SAVE5…')).toBeInTheDocument()
    const placeOrder = screen.getByRole('button', { name: /Reserve tickets|Place order|Pay|Continue to payment/ })
    expect(placeOrder).toBeDisabled()
    placeOrder.closest('form').requestSubmit()
    expect(apiClient.post).not.toHaveBeenCalledWith('/orders', expect.anything())

    // A failed check offers a retry or going on without the code.
    check.reject(new Error('timeout'))
    expect(await screen.findByText("We couldn't check code SAVE5. Try again, or continue without it.")).toBeInTheDocument()
    expect(placeOrder).toBeDisabled()
    check = deferred()
    await user.click(screen.getByRole('button', { name: 'Try the code again' }))
    check.resolve({ data: { valid: true, code: 'SAVE5', kind: 'promo', discount_cents: 500, description: '$5.00 off', ticket_type_ids: [] } })
    expect(await screen.findByText('$5.00 off')).toBeInTheDocument()
    expect(placeOrder).toBeEnabled()
    await user.click(placeOrder)
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({ promo_code: 'SAVE5' })))
  })

  it('lets the buyer continue without a carried code whose check failed', async () => {
    const discounted = { ...base, applied_code: { code: 'SAVE5', valid: true, kind: 'promo', description: '$5.00 off', unlocked_ticket_type_ids: [] }, buyer_fee_percent: 0, ticket_types: [{ ...general, price_cents: 2_000, service_fee_cents: 0, all_in_price_cents: 2_000 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : discounted }))
    apiClient.post.mockImplementation(url => url === '/promo_codes/validate' ? Promise.reject({ response: { status: 503 } })
      : Promise.reject({ response: { status: 503, data: { checkout_recovery_required: true } } }))
    const user = userEvent.setup()
    render(view('/events/copa?code=SAVE5'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve|Get tickets|Buy|Checkout/ }))
    await user.click(await screen.findByRole('button', { name: 'Continue without the code' }))
    expect(screen.queryByText(/couldn't check code SAVE5/)).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Reserve tickets|Place order|Pay|Continue to payment/ })).toBeEnabled()
  })

  it('applies a code lookup that was pending while the event was replaced (a favorite toggle)', async () => {
    const lookup = deferred()
    let first = true
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa?code=VIP') {
        if (first) { first = false; return lookup.promise }
        return Promise.resolve({ data: unlocked })
      }
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockResolvedValue({ data: {} })
    const user = userEvent.setup()
    render(view('/events/copa'))
    await user.click(await screen.findByRole('button', { name: 'Have a code?' }))
    await user.type(screen.getByLabelText('Ticket code'), 'vip')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    await waitFor(() => expect(apiClient.get).toHaveBeenCalledWith('/events/copa?code=VIP'))

    await user.click(screen.getByRole('button', { name: 'Save', pressed: false }))
    await waitFor(() => expect(screen.getByRole('button', { name: 'Saved', pressed: true })).toBeInTheDocument())
    expect(apiClient.post).toHaveBeenCalledWith('/me/event_favorites', { event_id: 9 })
    lookup.resolve({ data: unlocked })
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
  })

  it('keeps the public tickets and offers a retry when a code lookup fails', async () => {
    let fail = true
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa?code=VIP') {
        return fail ? Promise.reject({ response: { status: 503, data: {} } }) : Promise.resolve({ data: unlocked })
      }
      return Promise.resolve({ data: base })
    })
    const user = userEvent.setup()
    render(view('/events/copa?code=VIP'))

    expect(await screen.findByRole('alert')).toHaveTextContent("We couldn't check code VIP just now. The tickets shown are still available.")
    expect(screen.getByRole('button', { name: 'Increase quantity for General' })).toBeInTheDocument()

    fail = false
    await user.click(screen.getByRole('button', { name: 'Check code again' }))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('preserves prior valid partner attribution across an invalid ref and untagged URL-only code visit through checkout', async () => {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config
      : url === '/events/copa?code=VIP' ? unlocked : base }))
    apiClient.post.mockImplementation((url, body) => {
      if (url === '/partner_landings') {
        if (body.referral_code === 'TUMON10') {
          return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true } })
        }
        return Promise.reject({ response: { status: 422, data: { valid: false } } })
      }
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      return Promise.reject({ response: { status: 503, data: { checkout_recovery_required: true } } })
    })

    // 1. Valid partner link landing
    const first = render(view('/events/copa?ref=TUMON10'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'TUMON10' })))
    first.unmount()

    // 2. Invalid partner link visit must not overwrite TUMON10
    const second = render(view('/events/copa?ref=WRONG'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'WRONG' })))
    second.unmount()

    // 3. Untagged URL-only code visit preserves TUMON10 and carries both code and ref independently to checkout
    const user = userEvent.setup()
    render(view('/events/copa?code=VIP'))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=TUMON10')

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      promo_code: 'VIP', referral_code: 'TUMON10',
    })))
  })

  it('carries passive legacy attribution across retired slug redirect and untagged checkout with zero new landing posts and unchanged capture date', async () => {
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      code: 'LEGACY_FLYER',
      event_slug: 'copa-old',
      captured_at: day29,
    }))
    const renamedEvent = { ...base, slug: 'copa', redirected_from: 'copa-old', previous_slugs: ['copa-old'] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : renamedEvent }))
    apiClient.post.mockImplementation(url => (url === '/orders'
      ? Promise.resolve({ data: { id: 888, status: 'completed' } })
      : Promise.resolve({ data: {} })))

    const user = userEvent.setup()
    render(view('/events/copa-old'))

    // Redirects to canonical slug and preserves legacy attribution without posting /partner_landings
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/events/copa'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?ref=LEGACY_FLYER')

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      referral_code: 'LEGACY_FLYER',
    })))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref')).captured_at).toBe(day29)
  })

  it('preserves a valid partner code over 40 characters from event page through checkout', async () => {
    const longPartnerCode = `QR_FLYER_${'X'.repeat(42)}`
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config
      : url === '/events/copa?code=VIP' ? unlocked : base }))
    apiClient.post.mockImplementation(url => url === '/partner_landings'
      ? Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: longPartnerCode, recorded: true } })
      : url === '/promo_codes/validate'
        ? Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
        : Promise.resolve({ data: { id: 889, status: 'completed' } }))

    const user = userEvent.setup()
    render(view(`/events/copa?code=VIP&ref=${longPartnerCode}`))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(screen.getByTestId('route')).toHaveTextContent(`/checkout/copa?code=VIP&ref=${longPartnerCode}`)

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      promo_code: 'VIP', referral_code: longPartnerCode,
    })))
    // Passive carry to checkout avoids a duplicate /partner_landings post
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
  })
})
