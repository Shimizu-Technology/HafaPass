import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes, useLocation, useNavigate } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import Layout from '../components/Layout'
import EventDetailPage from './EventDetailPage'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import CheckoutPage from './CheckoutPage'
import apiClient from '../api/client'
import { clearWaitingRoomAdmission, clearWaitingRoomBestPosition } from '../utils/checkoutWaitingRoom'
import { resetMemoryAttribution, saveValidatedPromoterRef } from '../utils/marketplaceAttribution'

vi.mock('../api/client', async importOriginal => ({
  ...(await importOriginal()),
  default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
}))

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
function view(entry, extra = null) {
  return <HelmetProvider><MemoryRouter initialEntries={[entry]}><RouteProbe />{extra}
    <Routes><Route element={<Layout />}>
      <Route path="/events/:slug" element={<EventDetailPage />} />
      <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
      <Route path="/checkout/:slug" element={<CheckoutPage />} />
      <Route path="/orders/:id/confirmation" element={<h1>Order confirmed</h1>} />
    </Route></Routes>
  </MemoryRouter></HelmetProvider>
}

describe('code links from the event page to checkout', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    window.sessionStorage.clear()
    window.localStorage.clear()
    resetMemoryAttribution()
    clearWaitingRoomAdmission('copa')
    clearWaitingRoomBestPosition('copa')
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
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=JOSE10'))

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

    // 3. Untagged URL-only code visit preserves TUMON10 without synthesizing ?ref= into the URL
    const user = userEvent.setup()
    render(view('/events/copa?code=VIP'))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP'))
    expect(screen.getByTestId('route').textContent).not.toContain('ref=')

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

    // Redirects to canonical slug and preserves legacy attribution without synthesizing ?ref= or posting /partner_landings
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/events/copa'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa'))
    expect(screen.getByTestId('route').textContent).not.toContain('ref=')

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
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent(`/checkout/copa?code=VIP&ref=${longPartnerCode}`))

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

  it('reconciles in-flight waiting-room invalid ref after poll event_id resolution through redirect and /orders preserving PRIOR and VIP', async () => {
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })
    const landing = deferred()
    let roomState = { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa de Marianas', position: 2, poll_after: 60 }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return landing.promise
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 890, status: 'completed', guest_access_token: 'tok-890' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view('/events/copa/waiting-room?code=VIP&ref=INVALID'))
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    // Explicit valid:false arrives after poll 1 learned event_id=9, before admission
    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false } } })
      await Promise.resolve()
    })

    roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-vip', expires_at: '2099-01-01T00:00:00Z' }
    fireEvent(window, new Event('focus'))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('INVALID')

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP'))

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'PRIOR',
    })
  })

  it.each([404, 422])('preserves an explicit ref through the waiting room and /orders after an old-API %i', async status => {
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })
    let roomState = { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa de Marianas', position: 2, poll_after: 60 }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return Promise.reject({ response: { status, data: {} } })
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 891, status: 'completed', guest_access_token: 'tok-891' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view('/events/copa/waiting-room?code=VIP&ref=LEGACY_EXPLICIT'))
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    await act(async () => { await Promise.resolve() })

    roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-old', expires_at: '2099-01-01T00:00:00Z' }
    fireEvent(window, new Event('focus'))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa?code=VIP&ref=LEGACY_EXPLICIT')

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=LEGACY_EXPLICIT'))

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'LEGACY_EXPLICIT',
    })
  })

  it('expires an untagged passive referral across waiting room, subsequent checkout, and browser navigation without reposting partner_landings', async () => {
    let nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    const capturedAt = new Date(nowMs - (30 * 24 * 60 * 60 * 1000 - 10_000)).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'PRIOR', event_id: 9, captured_at: capturedAt },
    }))
    const wrEvent = { ...base, checkout_waiting_room_enabled: true }
    let roomState = { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa de Marianas', position: 2, poll_after: 60 }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      return Promise.resolve({ data: wrEvent })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'PRIOR' } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 892, status: 'completed', guest_access_token: 'tok-892' } })
      }
      return Promise.resolve({ data: {} })
    })

    // 1. Expires while in waiting room (10s before expiry -> admitted 11s later)
    const user = userEvent.setup()
    let nav
    const NavGrabber = () => { nav = useNavigate(); return null }
    const first = render(view('/events/copa', <NavGrabber />))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa/waiting-room')
    expect(screen.getByTestId('route').textContent).not.toContain('PRIOR')

    nowMs += 11_000
    roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-exp1', expires_at: '2099-01-01T00:00:00Z' }
    fireEvent(window, new Event('focus'))
    expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
    // Browser Back/Forward after expiry must never synthesize or repost a tagged landing
    await act(async () => { nav(-1) })
    expect(await screen.findByTestId('route')).toHaveTextContent('/events/copa')
    expect(screen.getByTestId('route').textContent).not.toContain('PRIOR')
    await act(async () => { nav(1) })
    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].referral_code).toBeNull()
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9'].captured_at).toBe(capturedAt)
    first.unmount()

    // 2. Admitted while still fresh (5s before expiry), then expires 6s later on CheckoutPage before /orders
    vi.clearAllMocks()
    window.sessionStorage.clear()
    clearWaitingRoomAdmission('copa')
    clearWaitingRoomBestPosition('copa')
    resetMemoryAttribution()
    nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'PRIOR', event_id: 9, captured_at: capturedAt },
    }))
    roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-exp2', expires_at: '2099-01-01T00:00:00Z' }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      return Promise.resolve({ data: wrEvent })
    })
    apiClient.post.mockImplementation(url => (url === '/orders'
      ? Promise.resolve({ data: { id: 893, status: 'completed', guest_access_token: 'tok-893' } })
      : Promise.resolve({ data: {} })))

    const second = render(view('/events/copa'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    nowMs += 11_000
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].referral_code).toBeNull()
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9'].captured_at).toBe(capturedAt)
    second.unmount()

    // 3. Passive fresh carry through waiting room and checkout succeeds with zero landing POSTs and unchanged captured_at
    vi.clearAllMocks()
    window.sessionStorage.clear()
    clearWaitingRoomAdmission('copa')
    clearWaitingRoomBestPosition('copa')
    resetMemoryAttribution()
    nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    const day29 = new Date(nowMs - 29 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'PRIOR', event_id: 9, captured_at: day29 },
    }))
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      return Promise.resolve({ data: wrEvent })
    })
    apiClient.post.mockImplementation(url => (url === '/orders'
      ? Promise.resolve({ data: { id: 894, status: 'completed', guest_access_token: 'tok-894' } })
      : Promise.resolve({ data: {} })))

    render(view('/events/copa'))
    await user.click(await screen.findByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].referral_code).toBe('PRIOR')
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9'].captured_at).toBe(day29)
  })

  it('retains validated carry through waiting room and checkout without partner-attribution storage while keeping code and ref independent', async () => {
    const originalGetItem = Storage.prototype.getItem
    const originalSetItem = Storage.prototype.setItem
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function (key) {
      if (this === window.localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'SecurityError')
      return originalGetItem.call(this, key)
    })
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (key, value) {
      if (this === window.localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'QuotaExceededError')
      return originalSetItem.call(this, key, value)
    })

    const wrBase = { ...base, checkout_waiting_room_enabled: true }
    const wrUnlocked = { ...unlocked, checkout_waiting_room_enabled: true }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') {
        return Promise.resolve({ data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-mem', expires_at: '2099-01-01T00:00:00Z' } })
      }
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: wrUnlocked })
      return Promise.resolve({ data: wrBase })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true } })
      }
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 895, status: 'completed', guest_access_token: 'tok-895' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view('/events/copa?ref=TUMON10'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'TUMON10' })))

    // Applying a code updates ?code= independently without re-posting /partner_landings
    await user.click(await screen.findByRole('button', { name: 'Have a code?' }))
    await user.type(screen.getByLabelText('Ticket code'), 'vip')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'TUMON10',
    })
  })

  it('removes invalid URL ref on retired-slug waiting-room admission when valid:false lacks event_id while keeping code=VIP and prior selling-event credit', async () => {
    const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'Copa-Old': { code: 'PRIOR_RETIRED', captured_at: day10 },
    }))
    const renamedBase = { ...base, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const renamedUnlocked = { ...unlocked, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const landing = deferred()
    let roomState = {
      status: 'waiting',
      event_id: 9,
      slug: 'copa-2027',
      redirected_from: 'Copa-Old',
      title: 'Copa de Marianas',
      position: 2,
      poll_after: 60,
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/Copa-Old/waiting_room') return Promise.resolve({ data: roomState })
      if (url === '/events/Copa-Old?code=VIP') return Promise.resolve({ data: { ...renamedUnlocked, redirected_from: 'Copa-Old' } })
      if (url === '/events/copa-2027?code=VIP') return Promise.resolve({ data: renamedUnlocked })
      return Promise.resolve({ data: renamedBase })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return landing.promise
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 896, status: 'completed', guest_access_token: 'tok-896' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view('/events/Copa-Old/waiting-room?code=VIP&ref=INVALID'))
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
      await Promise.resolve()
    })

    roomState = {
      status: 'admitted',
      event_id: 9,
      slug: 'copa-2027',
      redirected_from: 'Copa-Old',
      previous_slugs: ['Copa-Old'],
      admission_token: 'adm-retired-vip',
      expires_at: '2099-01-01T00:00:00Z',
    }
    fireEvent(window, new Event('focus'))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa-2027?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('INVALID')

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa-2027?code=VIP'))

    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'PRIOR_RETIRED',
    })
  })

  it('prevents a day-31 browser back to an internal carried checkout entry from posting a new landing or attributing the expired ref while genuine external links still validate', async () => {
    let nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    const day0 = new Date(nowMs - 29 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'TUMON10', event_id: 9, captured_at: day0 },
    }))

    const wrUnlocked = { ...unlocked, checkout_waiting_room_enabled: true }
    let roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-day29', expires_at: '2099-01-01T00:00:00Z' }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: wrUnlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true } })
      }
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 897, status: 'completed', guest_access_token: 'tok-897' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    let nav
    const NavGrabber = () => { nav = useNavigate(); return null }
    const first = render(view({
      pathname: '/events/copa',
      search: '?code=VIP&ref=TUMON10',
      state: { partnerRefCarry: { eventId: 9, slug: 'copa', ref: 'TUMON10', capturedAt: day0, validated: true } },
    }, <NavGrabber />))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=TUMON10'))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)

    // Navigate back to event page, then advance clock to day 31 (past 30-day window) and go forward to the old carried checkout history entry.
    await act(async () => { nav(-1) })
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    nowMs += 2 * 24 * 60 * 60 * 1000
    await act(async () => { nav(1) })
    expect(await screen.findByLabelText('Full name')).toBeInTheDocument()

    await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: null,
    })
    first.unmount()

    // Genuine new external URL landing on day 31 still validates and posts /partner_landings.
    vi.clearAllMocks()
    resetMemoryAttribution()
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : base }))
    apiClient.post.mockImplementation(url => (url === '/partner_landings'
      ? Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true } })
      : Promise.resolve({ data: { id: 898, status: 'completed', guest_access_token: 'tok-898' } })))

    render(view('/events/copa?ref=TUMON10'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({
      event_id: 9, referral_code: 'TUMON10',
    })))
  })

  it('drops day-31 expired internal carry on waiting-room outgoing disabled response without event_id and completes checkout with zero landings and VIP retained', async () => {
    const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockReturnValue(nowMs)
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'OLD', event_id: 9, captured_at: day31 },
    }))
    const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD', capturedAt: day31, validated: true }

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa/waiting_room') {
        // Outgoing API disabled response omits event_id
        return Promise.resolve({ data: { status: 'disabled', slug: 'copa' } })
      }
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      }
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 899, status: 'completed', guest_access_token: 'tok-899' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view({
      pathname: '/events/copa/waiting-room',
      search: '?code=VIP&ref=OLD',
      state: { partnerRefCarry: oldCarry },
    }))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('OLD')

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
    await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: null,
    })
  })

  it('uses the single pending /partner_landings verdict on immediate retired-slug Copa-Old admission/disabled and preserves code=VIP and prior credit with one request', async () => {
    const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'Copa-Old': { code: 'PRIOR_RETIRED', captured_at: day10 },
    }))
    const renamedBase = { ...base, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const renamedUnlocked = { ...unlocked, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const landing = deferred()

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/Copa-Old/waiting_room') {
        return Promise.resolve({
          data: {
            status: 'admitted',
            event_id: 9,
            slug: 'copa-2027',
            redirected_from: 'Copa-Old',
            previous_slugs: ['Copa-Old'],
            admission_token: 'adm-immediate',
            expires_at: '2099-01-01T00:00:00Z',
          },
        })
      }
      if (url === '/events/copa-2027?code=VIP') return Promise.resolve({ data: renamedUnlocked })
      return Promise.resolve({ data: renamedBase })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return landing.promise
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 900, status: 'completed', guest_access_token: 'tok-900' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(view('/events/Copa-Old/waiting-room?code=VIP&ref=INVALID'))
    await waitFor(() => {
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    })
    // Still on waiting room until pending landing verdict arrives
    await act(async () => { await Promise.resolve() })
    expect(screen.getByTestId('route')).toHaveTextContent('/events/Copa-Old/waiting-room?code=VIP&ref=INVALID')

    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
      await Promise.resolve()
    })

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa-2027?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('INVALID')

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'PRIOR_RETIRED',
    })
  })

  it('keeps StrictMode effect cleanup/replay attached to the same /partner_landings request through explicit invalid settlement and checkout navigation without duplicate calls', async () => {
    const { StrictMode } = await import('react')
    const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'PRIOR_STRICT', event_id: 9, captured_at: day10 },
    }))
    const landing = deferred()
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return landing.promise
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 901, status: 'completed', guest_access_token: 'tok-901' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(<StrictMode>{view('/events/copa?code=VIP&ref=INVALID')}</StrictMode>)
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
      await Promise.resolve()
    })

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))

    expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
    await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP'))
    expect(screen.getByTestId('route').textContent).not.toContain('INVALID')

    await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: 'PRIOR_STRICT',
    })
  })

  it('keeps StrictMode effect cleanup/replay attached to the pending /partner_landings on immediate waiting-room mount through explicit invalid settlement and back/admit navigation without duplicate calls', async () => {
    const { StrictMode } = await import('react')
    const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'Copa-Old': { code: 'PRIOR_STRICT_WR', captured_at: day10 },
    }))
    const renamedBase = { ...base, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const renamedUnlocked = { ...unlocked, slug: 'copa-2027', previous_slugs: ['Copa-Old'] }
    const landing = deferred()
    let roomState = {
      status: 'waiting',
      event_id: 9,
      slug: 'copa-2027',
      redirected_from: 'Copa-Old',
      previous_slugs: ['Copa-Old'],
      title: 'Copa de Marianas',
      position: 2,
      poll_after: 60,
    }
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/Copa-Old/waiting_room') return Promise.resolve({ data: roomState })
      if (url === '/events/Copa-Old?code=VIP') return Promise.resolve({ data: { ...renamedUnlocked, redirected_from: 'Copa-Old' } })
      if (url === '/events/copa-2027?code=VIP') return Promise.resolve({ data: renamedUnlocked })
      return Promise.resolve({ data: renamedBase })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') return landing.promise
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 902, status: 'completed', guest_access_token: 'tok-902' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    render(<StrictMode>{view('/events/Copa-Old/waiting-room?code=VIP&ref=INVALID')}</StrictMode>)
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    // StrictMode mounts/cleans/replays effect immediately on waiting room; still only 1 POST
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false, error: 'Invalid partner' } } })
      await Promise.resolve()
    })

    // Click "Back to event" after explicit invalid settled under StrictMode: must strip INVALID without a 2nd POST
    await user.click(screen.getByRole('link', { name: /Back to event/i }))
    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa-2027?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('INVALID')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
  })

  it('drops day-31 expired internal carry when entering checkout with no selection before event ID is known so redirect keeps code=VIP and posts zero landings', async () => {
    const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockReturnValue(nowMs)
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'OLD', event_id: 9, captured_at: day31 },
    }))
    const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD', capturedAt: day31, validated: true }

    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: config })
      if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
      return Promise.resolve({ data: base })
    })
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      }
      if (url === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
      }
      if (url === '/orders') {
        return Promise.resolve({ data: { id: 903, status: 'completed', guest_access_token: 'tok-903' } })
      }
      return Promise.resolve({ data: {} })
    })

    const user = userEvent.setup()
    // Direct entry to /checkout/copa with no lineItems/selection and expired internal carry
    render(view({
      pathname: '/checkout/copa',
      search: '?code=VIP&ref=OLD',
      state: { partnerRefCarry: oldCarry },
    }))

    expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
    expect(screen.getByTestId('route')).toHaveTextContent('/events/copa?code=VIP')
    expect(screen.getByTestId('route').textContent).not.toContain('OLD')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)

    await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    await user.type(await screen.findByLabelText('Full name'), 'Ana Cruz')
    await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
      promo_code: 'VIP', referral_code: null,
    })
  })

  it('reuses a single pending event landing across Reserve to direct checkout so a cross-tab NEWER credit is not overwritten by a newly timestamped OLD request', async () => {
    let nowMs = Date.parse('2026-12-04T10:00:00.000Z')
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    try {
      const t5Ms = nowMs + 5_000
      const t5 = new Date(t5Ms).toISOString()
      const landing = deferred()

      apiClient.get.mockImplementation(url => {
        if (url === '/config') return Promise.resolve({ data: config })
        if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
        return Promise.resolve({ data: base })
      })
      apiClient.post.mockImplementation(url => {
        if (url === '/partner_landings') return landing.promise
        if (url === '/promo_codes/validate') {
          return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
        }
        if (url === '/orders') {
          return Promise.resolve({ data: { id: 904, status: 'completed', guest_access_token: 'tok-904' } })
        }
        return Promise.resolve({ data: {} })
      })

      const user = userEvent.setup()
      render(view('/events/copa?code=VIP&ref=OLD'))

      expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
      await waitFor(() => {
        expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
      })

      // Second tab validates and persists NEWER at T5 > T1 while OLD landing A is still pending.
      nowMs = t5Ms
      window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'NEWER', event_id: 9, captured_at: t5 },
      }))

      // At T6 > T5, before landing A settles, buyer selects tickets and clicks Reserve on EventDetailPage.
      nowMs = t5Ms + 2_000
      await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
      await user.click(screen.getByRole('button', { name: /Reserve/ }))

      expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
      await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP&ref=OLD'))
      // Destination must reuse the single pending operation without posting a second freshly timestamped landing.
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

      // Landing A settles at T7 with valid:true; original T1 start time loses to cross-tab NEWER (T5).
      nowMs = t5Ms + 4_000
      await act(async () => {
        landing.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
        await Promise.resolve()
      })

      expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
        code: 'NEWER',
        event_id: 9,
        captured_at: t5,
      })

      await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
      await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
      await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
      await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

      expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
      expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
        event_id: 9,
        promo_code: 'VIP',
        referral_code: 'NEWER',
      })
    } finally {
      dateSpy.mockRestore()
    }
  })

  it('carries a pending event landing through waiting-room transition and preserves cross-tab NEWER, invalid fallback, old-API carry, and genuine fresh external visits', async () => {
    let nowMs = Date.parse('2026-12-04T11:00:00.000Z')
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    try {
      // 1. Event -> Reserve -> Waiting Room -> Admitted -> Checkout while landing A is pending & Tab 2 commits NEWER
      const t5Ms = nowMs + 5_000
      const t5 = new Date(t5Ms).toISOString()
      const wrUnlocked = { ...unlocked, checkout_waiting_room_enabled: true }
      const landingA = deferred()
      let roomState = { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa de Marianas', position: 2, poll_after: 60 }

      apiClient.get.mockImplementation(url => {
        if (url === '/config') return Promise.resolve({ data: config })
        if (url === '/events/copa/waiting_room') return Promise.resolve({ data: roomState })
        if (url === '/events/copa?code=VIP') return Promise.resolve({ data: wrUnlocked })
        return Promise.resolve({ data: { ...base, checkout_waiting_room_enabled: true } })
      })
      apiClient.post.mockImplementation(url => {
        if (url === '/partner_landings') return landingA.promise
        if (url === '/promo_codes/validate') {
          return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
        }
        if (url === '/orders') {
          return Promise.resolve({ data: { id: 905, status: 'completed', guest_access_token: 'tok-905' } })
        }
        return Promise.resolve({ data: {} })
      })

      const user = userEvent.setup()
      const first = render(view('/events/copa?code=VIP&ref=OLD'))
      expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
      await waitFor(() => expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1))

      nowMs = t5Ms
      window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'NEWER', event_id: 9, captured_at: t5 },
      }))

      nowMs = t5Ms + 1_000
      await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
      await user.click(screen.getByRole('button', { name: /Reserve/ }))
      expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

      // Admitted while landing A is still pending; waiting room awaits A, settles stale, and strips OLD
      roomState = { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-handoff', expires_at: '2099-01-01T00:00:00Z' }
      fireEvent(window, new Event('focus'))
      nowMs = t5Ms + 3_000
      await act(async () => {
        landingA.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
        await Promise.resolve()
      })

      expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
      await waitFor(() => expect(screen.getByTestId('route')).toHaveTextContent('/checkout/copa?code=VIP'))
      expect(screen.getByTestId('route').textContent).not.toContain('OLD')
      await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
      await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
      await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
      await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
      expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
      expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
        promo_code: 'VIP',
        referral_code: 'NEWER',
      })
      first.unmount()

      // 2. Event -> Reserve -> Checkout while pending, then explicit invalid settles while checkout submit is waiting
      vi.clearAllMocks()
      window.sessionStorage.clear()
      window.localStorage.clear()
      clearWaitingRoomAdmission('copa')
      clearWaitingRoomBestPosition('copa')
      resetMemoryAttribution()
      saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR_GOOD', capturedAt: t5 })
      const landingInvalid = deferred()
      apiClient.get.mockImplementation(url => {
        if (url === '/config') return Promise.resolve({ data: config })
        if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
        return Promise.resolve({ data: base })
      })
      apiClient.post.mockImplementation(url => {
        if (url === '/partner_landings') return landingInvalid.promise
        if (url === '/promo_codes/validate') {
          return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
        }
        if (url === '/orders') {
          return Promise.resolve({ data: { id: 906, status: 'completed', guest_access_token: 'tok-906' } })
        }
        return Promise.resolve({ data: {} })
      })

      const second = render(view('/events/copa?code=VIP&ref=BAD_PENDING'))
      expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
      await waitFor(() => expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1))
      await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
      await user.click(screen.getByRole('button', { name: /Reserve/ }))
      expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
      await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
      await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
      await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
      await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))

      await act(async () => {
        landingInvalid.reject({ response: { status: 422, data: { valid: false, error: 'Invalid partner' } } })
        await Promise.resolve()
      })
      expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
      expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
        promo_code: 'VIP',
        referral_code: 'PRIOR_GOOD',
      })
      second.unmount()

      // 3. Event -> Reserve -> Checkout while pending with old-API 404 preserves explicit URL ref with single request
      vi.clearAllMocks()
      window.sessionStorage.clear()
      window.localStorage.clear()
      resetMemoryAttribution()
      const landingOldApi = deferred()
      apiClient.get.mockImplementation(url => {
        if (url === '/config') return Promise.resolve({ data: config })
        if (url === '/events/copa?code=VIP') return Promise.resolve({ data: unlocked })
        return Promise.resolve({ data: base })
      })
      apiClient.post.mockImplementation(url => {
        if (url === '/partner_landings') return landingOldApi.promise
        if (url === '/promo_codes/validate') {
          return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [2] } })
        }
        if (url === '/orders') {
          return Promise.resolve({ data: { id: 907, status: 'completed', guest_access_token: 'tok-907' } })
        }
        return Promise.resolve({ data: {} })
      })

      const third = render(view('/events/copa?code=VIP&ref=OLD_API_REF'))
      expect(await screen.findByText('Unlocked: Sponsor VIP')).toBeInTheDocument()
      await waitFor(() => expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1))
      await user.click(screen.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }))
      await user.click(screen.getByRole('button', { name: /Reserve/ }))
      expect(await screen.findByLabelText('Full name')).toBeInTheDocument()
      await act(async () => {
        landingOldApi.reject({ response: { status: 404, data: { error: 'Not Found' } } })
        await Promise.resolve()
      })
      await user.type(screen.getByLabelText('Full name'), 'Ana Cruz')
      await user.type(screen.getByLabelText('Email address'), 'ana@example.invalid')
      await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
      await user.click(screen.getByRole('button', { name: /Reserve tickets|Place order|Get free tickets/ }))
      expect(await screen.findByRole('heading', { name: 'Order confirmed' })).toBeInTheDocument()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
      expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]).toMatchObject({
        promo_code: 'VIP',
        referral_code: 'OLD_API_REF',
      })
      third.unmount()

      // 4. Separate genuine external visit (no handoff) still runs a fresh landing validation
      vi.clearAllMocks()
      window.sessionStorage.clear()
      apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? config : base }))
      apiClient.post.mockImplementation(url => (url === '/partner_landings'
        ? Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'FRESH_VISIT', recorded: true } })
        : Promise.resolve({ data: {} })))

      render(view('/events/copa?ref=FRESH_VISIT'))
      await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({
        event_id: 9,
        referral_code: 'FRESH_VISIT',
      })))
    } finally {
      dateSpy.mockRestore()
    }
  })
})
