import { lazy, Suspense } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { useAuth } from '@clerk/clerk-react'
import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation, useNavigate, useOutlet } from 'react-router-dom'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { motion, AnimatePresence } from 'framer-motion'
import CheckoutPage, { PARTNER_REF_SUBMIT_WAIT_MS } from './CheckoutPage'
import en from '../locales/en.json'
import apiClient from '../api/client'
import usePartnerRefValidation from '../hooks/usePartnerRefValidation'
import { createPartnerRefCarry, promoterRefFor, resetMemoryAttribution, saveValidatedPromoterRef } from '../utils/marketplaceAttribution'
import * as orderAccess from '../utils/orderAccess'
import { useAccountRole } from '../utils/workspace'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('@clerk/clerk-react', () => ({ useAuth: vi.fn() }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/StripeProvider', () => ({ default: ({ children }) => children }))
vi.mock('../components/PaymentForm', () => ({ default: () => <p>Payment form</p> }))
vi.mock('../utils/workspace', async importOriginal => ({ ...(await importOriginal()), useAccountRole: vi.fn(() => null) }))
vi.mock('../utils/marketplaceAttribution', async importOriginal => ({ ...(await importOriginal()), anonymousId: () => 'test-anonymous', currentAttribution: () => ({}), trackFunnel: vi.fn() }))
vi.mock('../hooks/usePartnerRefValidation', async importOriginal => {
  const actual = await importOriginal()
  return { default: vi.fn((...args) => actual.default(...args)) }
})

function RetainedRoute() {
  const location = useLocation()
  const outlet = useOutlet()
  return <AnimatePresence mode="popLayout"><motion.div key={location.pathname} exit={{ opacity: 0 }} transition={{ duration: 1 }}>{outlet}</motion.div></AnimatePresence>
}

describe('checkout navigation', () => {
  beforeEach(() => { vi.clearAllMocks(); apiClient.post.mockReset(); apiClient.get.mockReset(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution() })
  afterEach(() => { vi.unstubAllEnvs(); vi.restoreAllMocks() })

  it('waits for authoritative Clerk hydration and device binding before recovering an unbound legacy attempt', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_fixture')
    useAuth.mockReturnValue({ isLoaded: false, userId: undefined })
    window.localStorage.setItem('hafapass_scanner_user_id', 'previous-buyer')
    const payload = { event_id: 37, checkout_key: 'a'.repeat(64), platform_opt_in: true, marketing_opt_in: false }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify({ payload, expiresAt: Date.now() + 300000 }))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockImplementation(url => Promise.resolve({ data: url === '/orders'
      ? { id: 929, guest_access_token: 'authorized-buyer-token' }
      : { id: 929, status: 'completed' } }))
    const tree = <MemoryRouter initialEntries={['/checkout/free-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<p>Same buyer legacy recovery</p>} />
    </Routes></MemoryRouter>
    const view = render(tree)
    expect(screen.getByRole('status')).toHaveTextContent('Preparing your account')
    expect(apiClient.post).not.toHaveBeenCalled()
    useAuth.mockReturnValue({ isLoaded: true, userId: 'buyer-a' })
    view.rerender(<MemoryRouter initialEntries={['/checkout/free-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<p>Same buyer legacy recovery</p>} />
    </Routes></MemoryRouter>)
    expect(apiClient.post).not.toHaveBeenCalled()
    window.localStorage.setItem('hafapass_scanner_user_id', 'buyer-a')
    view.rerender(<MemoryRouter initialEntries={['/checkout/free-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<p>Same buyer legacy recovery</p>} />
    </Routes></MemoryRouter>)
    expect(await screen.findByText('Same buyer legacy recovery')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenNthCalledWith(1, '/orders', payload)
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(orderAccess.getOrderAccess(929)).toBe('authorized-buyer-token')
    expect(orderAccess.getCheckoutAttempt('free-event')).toBeNull()
  })

  it('requires server authenticated ownership for automatic legacy active-order recovery', async () => {
    window.localStorage.setItem('hafapass_scanner_user_id', 'buyer-a')
    window.sessionStorage.setItem('hafapass:active-checkout:paid-event', '930')
    window.sessionStorage.setItem('hafapass:order-access:930', 'legacy-cached-token')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockRejectedValue({ response: { status: 403, data: { error: 'Current buyer does not own this order' } } })
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>)
    expect(await screen.findByText('Current buyer does not own this order')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith('/orders/930/payment_resume', {}, { headers: {} })
    expect(window.sessionStorage.getItem('hafapass:active-checkout:paid-event')).toBe('930')
    expect(window.sessionStorage.getItem('hafapass:order-access:930')).toBe('legacy-cached-token')
    expect(screen.queryByText('Payment form')).not.toBeInTheDocument()
  })

  it('shows a retryable error instead of a guessed fee, then the all-in fee from the server', async () => {
    const event = { id: 38, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', buyer_fee_percent: 100, ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 225, all_in_price_cents: 2725 }] }
    const configs = [
      { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1' },
      { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' },
    ]
    apiClient.get.mockImplementation(url => url === '/config' ? Promise.resolve({ data: configs.shift() }) : new Promise(() => {}))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 2 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)

    expect(await screen.findByText("We couldn't load the current service fee, so we can't show your total yet.")).toBeInTheDocument()
    expect(screen.queryByText("Total")).not.toBeInTheDocument()
    await userEvent.setup().click(screen.getByRole('button', { name: "Try again" }))

    expect(await screen.findByText("Includes card processing")).toBeInTheDocument()
    // 5% of $50.00 + 2 × $1.00 = $4.50, so the buyer total is $54.50.
    expect(screen.getByText('$4.50')).toBeInTheDocument()
    expect(screen.getAllByText('$54.50').length).toBeGreaterThanOrEqual(2)
  })

  it('tells non-admin buyers that paid ticket sales open soon while production is in test mode', async () => {
    const event = { id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 0, all_in_price_cents: 2500 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'test', paid_checkout_admin_only: true, buyer_terms_version: 'buyer-v1', service_fee_percent: '0', service_fee_flat_cents: 0, processing_fee_bearer: 'platform' } })
      : new Promise(() => {}))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    expect(await screen.findByText("Paid ticket sales open soon")).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Continue to payment/ })).not.toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('does not submit a paid test-mode cart through the form for a non-admin buyer', async () => {
    const event = {
      id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
      ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 0, all_in_price_cents: 2500 }],
    }
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/config' ? {
        payment_mode: 'test', paid_checkout_admin_only: true, buyer_terms_version: 'buyer-v1',
        service_fee_percent: '0', service_fee_flat_cents: 0, processing_fee_bearer: 'platform',
      } : event,
    }))
    apiClient.post.mockResolvedValue({ data: { id: 942, status: 'completed' } })
    const user = userEvent.setup()
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    const name = await screen.findByLabelText('Full name')
    await user.type(name, 'Public Buyer')
    await user.type(screen.getByLabelText('Email address'), 'buyer@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await act(async () => { fireEvent.submit(name.form) })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(screen.getByText('Paid ticket sales open soon')).toBeInTheDocument()
  })

  it('allows a platform admin to submit a paid test-mode checkout', async () => {
    useAccountRole.mockReturnValue('admin')
    try {
      const event = {
        id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
        ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 0, all_in_price_cents: 2500 }],
      }
      apiClient.get.mockImplementation(url => Promise.resolve({
        data: url === '/config' ? {
          payment_mode: 'test', paid_checkout_admin_only: true, buyer_terms_version: 'buyer-v1',
          service_fee_percent: '0', service_fee_flat_cents: 0, processing_fee_bearer: 'platform',
        } : event,
      }))
      apiClient.post.mockResolvedValue({ data: { id: 941, client_secret: 'synthetic-payment-secret' } })
      const user = userEvent.setup()
      render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
        <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
      </MemoryRouter>)
      await user.type(await screen.findByLabelText('Full name'), 'Admin Buyer')
      await user.type(screen.getByLabelText('Email address'), 'admin@example.invalid')
      await user.click(document.getElementById('termsAccepted'))
      await user.click(screen.getByRole('button', { name: /Continue to payment/i }))
      await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({ expected_total_cents: 2500 })))
    } finally {
      useAccountRole.mockReturnValue(null)
    }
  })

  it('shows the server refusal plainly when paid checkout is not open yet', async () => {
    const event = { id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 0, all_in_price_cents: 2500 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'test', buyer_terms_version: 'buyer-v1', service_fee_percent: '0', service_fee_flat_cents: 0, processing_fee_bearer: 'platform' } })
      : url === '/events/paid-event' ? Promise.resolve({ data: event }) : new Promise(() => {}))
    apiClient.post.mockRejectedValue({ response: { status: 422, data: { error: 'Paid ticket sales open soon' } } })
    const user = userEvent.setup()
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    await user.type(await screen.findByLabelText(/Full name|name/i), 'Ana Cruz')
    await user.type(screen.getByRole('textbox', { name: /^email address$/i }), 'ana@example.test')
    for (const box of screen.queryAllByRole('checkbox')) await user.click(box)
    await user.click(screen.getByRole('button', { name: /Continue to payment/ }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Paid ticket sales open soon')
  })

  it.each(['price_changed', 'sales_closed'])('recovers an authoritative %s conflict without clearing buyer information', async code => {
    const end = '2026-05-01T13:59:00Z'
    const event = { id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', ticket_types: [{
      id: 8, name: 'Admission', price_cents: 50000, current_price_cents: 40000, service_fee_cents: 2016, all_in_price_cents: 42016,
      pricing_schedule: { active_tier: { name: 'Early Bird', ends_at: end } },
    }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? {
      payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0',
      service_fee_flat_cents: 16, processing_fee_bearer: 'platform',
    } : event }))
    const quote = { current_total_cents: 52016, subtotal_cents: 50000, service_fee_cents: 2016, discount_cents: 0,
      items: [{ ticket_type_id: 8, name: 'Admission', active_tier_name: 'Regular', unit_price_cents: 50000, all_in_price_cents: 52016 }] }
    apiClient.post.mockRejectedValueOnce({ response: { status: 409, data: {
      code, error: 'Pricing conflict', server_now: end, checkout_recovery_required: false,
      ...(code === 'price_changed' ? quote : {}),
    } } }).mockResolvedValueOnce({ data: { id: 42 } })
    const user = userEvent.setup()
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<p>Confirmed</p>} />
      </Routes>
    </MemoryRouter>)

    await user.type(await screen.findByLabelText(/Full name/i), 'Ana Cruz')
    await user.type(screen.getByRole('textbox', { name: /^email address$/i }), 'ana@example.test')
    for (const box of screen.queryAllByRole('checkbox')) await user.click(box)
    await user.click(screen.getByRole('button', { name: /Place order.*420.16/i }))

    const banner = await screen.findByRole('alert')
    expect(screen.getByLabelText(/Full name/i)).toHaveValue('Ana Cruz')
    expect(screen.getByRole('textbox', { name: /^email address$/i })).toHaveValue('ana@example.test')
    expect(orderAccess.getCheckoutAttempt('paid-event')).toBeNull()
    const firstPayload = apiClient.post.mock.calls[0][1]
    expect(firstPayload.expected_total_cents).toBe(42016)
    if (code === 'sales_closed') {
      expect(banner).toHaveTextContent('These tickets are not currently on sale')
      expect(screen.getByRole('button', { name: /Place order/i })).toBeDisabled()
    } else {
      expect(banner).toHaveTextContent('Early Bird ended Fri, May 1 at 11:59 PM Guam time')
      expect(banner).toHaveTextContent('Your total is now $520.16. Review and continue.')
      expect(banner).toHaveTextContent('Regular · $520.16 each')
      await user.click(screen.getByRole('button', { name: /Place order.*520.16/i }))
      expect(await screen.findByText('Confirmed')).toBeInTheDocument()
      expect(apiClient.post.mock.calls[1][1]).toMatchObject({ buyer_name: 'Ana Cruz', buyer_email: 'ana@example.test', expected_total_cents: 52016 })
      expect(apiClient.post.mock.calls[1][1].checkout_key).not.toBe(firstPayload.checkout_key)
    }
  })

  it('keeps a conflict replacement quote when a cached refresh has an older pricing_as_of than the conflict', async () => {
    const startMs = Date.now()
    const cutoffIso = new Date(startMs + 60_000).toISOString()
    const conflictIso = new Date(startMs + 10_000).toISOString()
    const staleCachedPricingIso = new Date(startMs + 5_000).toISOString()
    const newerServerNowIso = new Date(startMs + 12_000).toISOString()
    const event = {
      id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
      server_now: new Date(startMs).toISOString(),
      pricing_as_of: new Date(startMs).toISOString(),
      ticket_types: [{
        id: 8, name: 'Admission', price_cents: 50000, current_price_cents: 40000, service_fee_cents: 2016, all_in_price_cents: 42016,
        pricing_schedule: { active_tier: { name: 'Early Bird', ends_at: cutoffIso }, next_tier: { name: 'Regular', starts_at: cutoffIso } },
      }],
    }
    const staleCachedRefresh = {
      ...event,
      title: 'Cached catalog refreshed',
      server_now: newerServerNowIso,
      pricing_as_of: staleCachedPricingIso,
    }
    const arrivalRefresh = {
      ...event,
      server_now: '2026-04-12T19:59:59.000Z',
      pricing_as_of: '2026-04-12T19:59:59.000Z',
    }
    let resolveFocusRefresh
    let eventGetCount = 0
    apiClient.get.mockImplementation(url => {
      if (url === '/config') {
        return Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      }
      if (url === '/events/paid-event') {
        eventGetCount += 1
        if (eventGetCount === 1) return Promise.resolve({ data: arrivalRefresh })
        return new Promise(resolve => { resolveFocusRefresh = resolve })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 409,
        data: {
          code: 'price_changed',
          error: 'Pricing conflict',
          server_now: conflictIso,
          checkout_recovery_required: false,
          current_total_cents: 52016,
          subtotal_cents: 50000,
          service_fee_cents: 2016,
          discount_cents: 0,
          items: [{ ticket_type_id: 8, name: 'Admission', active_tier_name: 'Regular', unit_price_cents: 50000, all_in_price_cents: 52016 }],
        },
      },
    })
    const user = userEvent.setup()
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    await user.type(await screen.findByLabelText(/Full name/i), 'Ana Cruz')
    await user.type(screen.getByRole('textbox', { name: /^email address$/i }), 'ana@example.test')
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Place order/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Your total is now $520.16. Review and continue.')

    const eventGetsAfterConflict = apiClient.get.mock.calls.filter(([url]) => url === '/events/paid-event').length
    // Trigger a refresh via tab focus/visibility; cached payload has newer server_now
    // but older pricing_as_of, so the authoritative 409 replacement quote must stay active.
    window.dispatchEvent(new Event('focus'))
    await waitFor(() => {
      expect(apiClient.get.mock.calls.filter(([url]) => url === '/events/paid-event').length).toBeGreaterThan(eventGetsAfterConflict)
    })
    resolveFocusRefresh({ data: staleCachedRefresh })
    expect(await screen.findByText('Cached catalog refreshed')).toBeInTheDocument()
    expect(screen.getByRole('alert')).toHaveTextContent('Your total is now $520.16. Review and continue.')
    expect(screen.getByRole('button', { name: /Place order.*520.16/i })).toBeInTheDocument()
  })

  it('charges the flat fee only on paid tickets in a mixed order', async () => {
    const event = { id: 40, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', buyer_fee_percent: 100, ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 225, all_in_price_cents: 2725 }, { id: 9, name: 'Child', price_cents: 0, service_fee_cents: 0, all_in_price_cents: 0 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : new Promise(() => {}))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 2 }, { ticket_type_id: 9, quantity: 2 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)

    // 5% of $50.00 + 2 paid tickets × $1.00 = $4.50, not $6.50.
    expect(await screen.findByText('$4.50')).toBeInTheDocument()
    expect(screen.getAllByText('$54.50').length).toBeGreaterThanOrEqual(2)
  })

  it('uses the server per-ticket fee and reloads an event snapshot that has none', async () => {
    const stale = { id: 41, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', buyer_fee_percent: 50, ticket_types: [{ id: 8, name: 'Admission', price_cents: 1999 }] }
    const fresh = { ...stale, ticket_types: [{ id: 8, name: 'Admission', price_cents: 1999, current_price_cents: 1999, service_fee_cents: 100, all_in_price_cents: 2099 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : url === '/events/paid-event' ? Promise.resolve({ data: fresh }) : new Promise(() => {}))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event: stale, lineItems: [{ ticket_type_id: 8, quantity: 3 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)

    expect(await screen.findByText("We couldn't load the current service fee, so we can't show your total yet.")).toBeInTheDocument()
    await userEvent.setup().click(screen.getByRole('button', { name: "Try again" }))
    // Three advertised all-in tickets at $20.99 = $62.97: $59.97 + $3.00 fee.
    expect(await screen.findByText('$3.00')).toBeInTheDocument()
    expect(screen.getAllByText('$62.97').length).toBeGreaterThanOrEqual(2)
    expect(apiClient.get).toHaveBeenCalledWith('/events/paid-event', expect.anything())
  })

  it('does not claim the fee includes card processing when the organizer bears it', async () => {
    const event = { id: 39, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', buyer_fee_percent: 100, ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, service_fee_cents: 225, all_in_price_cents: 2725 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'organizer' } })
      : new Promise(() => {}))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)

    expect(await screen.findByText('$2.25')).toBeInTheDocument()
    expect(screen.queryByText("Includes card processing")).not.toBeInTheDocument()
  })

  it('keeps a completed free order on its lazy confirmation route and stores recovery access', async () => {
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', organizer: { business_name: 'Island Nights Promotions' }, ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockResolvedValue({ data: { id: 922, status: 'completed', guest_access_token: 'guest-token' } })
    let openConfirmation
    const Confirmation = lazy(() => new Promise(resolve => { openConfirmation = () => resolve({ default: () => <h1>Confirmed order 922</h1> }) }))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}>
      <Suspense fallback={<p>Loading confirmation</p>}><Routes><Route element={<RetainedRoute />}>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<Confirmation />} />
        <Route path="/events/:slug" element={<h1>Unexpected event redirect</h1>} />
      </Route></Routes></Suspense>
    </MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Guest Buyer')
    await user.type(screen.getByLabelText("Email address"), 'guest@example.invalid')
    expect(screen.getByRole('checkbox', { name: /Send me news and offers from Island Nights Promotions/ })).not.toBeChecked()
    expect(screen.getByRole('checkbox', { name: /Email me HåfaPass/ })).not.toBeChecked()
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(openConfirmation).toBeTypeOf('function'))
    expect(orderAccess.getOrderAccess(922)).toBe('guest-token')
    expect(orderAccess.getActiveCheckout('free-event')).toBe('922')
    openConfirmation()
    expect(await screen.findByRole('heading', { name: 'Confirmed order 922' })).toBeInTheDocument()
    expect(screen.queryByText('Unexpected event redirect')).not.toBeInTheDocument()
    expect(apiClient.post.mock.calls[0][1]).toMatchObject({ event_id: 37, buyer_name: 'Guest Buyer', buyer_email: 'guest@example.invalid', marketing_opt_in: false, platform_opt_in: false, terms_accepted: true, terms_version: 'buyer-v1', line_items: [{ ticket_type_id: 7, quantity: 1 }], expected_total_cents: 0 })
  })

  it.each([[true, false], [false, true]])('keeps platform consent %s separate from organizer consent %s', async (platform, organizer) => {
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', organizer: { business_name: 'Island Nights Promotions' }, ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockResolvedValue({ data: { id: 922, status: 'completed', guest_access_token: 'guest-token' } })
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path="/checkout/:slug" element={<CheckoutPage />} />
      <Route path="/orders/:id/confirmation" element={<p>Consent order completed</p>} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Guest Buyer')
    await user.type(screen.getByLabelText('Email address'), 'guest@example.invalid')
    const platformChoice = screen.getByRole('checkbox', { name: /Email me HåfaPass/ })
    const organizerChoice = screen.getByRole('checkbox', { name: /Send me news and offers from Island Nights Promotions/ })
    expect(platformChoice).not.toBeChecked()
    expect(organizerChoice).not.toBeChecked()
    if (platform) await user.click(platformChoice)
    if (organizer) await user.click(organizerChoice)
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await screen.findByText('Consent order completed')
    expect(apiClient.post.mock.calls[0][1]).toMatchObject({ platform_opt_in: platform, marketing_opt_in: organizer })
  })

  it('sends the typed promo code with its record ID for the server to cross-check', async () => {
    const event = { id: 38, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
      ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, all_in_price_cents: 2725, service_fee_cents: 225 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : url === '/events/paid-event' ? Promise.resolve({ data: event }) : new Promise(() => {}))
    apiClient.post.mockImplementation(url => url === '/promo_codes/validate'
      ? Promise.resolve({ data: { valid: true, promo_code_id: 41, code: 'ISLAND', discount_cents: 250, description: '10% off' } })
      : Promise.reject({ response: { status: 422, data: { error: 'Stop here', checkout_recovery_required: false } } }))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Guest Buyer')
    await user.type(screen.getByLabelText('Email address'), 'guest@example.invalid')
    await user.click(screen.getByRole('button', { name: 'Have a promo code?' }))
    await user.type(screen.getByLabelText('Promo code'), 'island')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    expect(await screen.findByText('10% off')).toBeInTheDocument()
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(await screen.findByText('Stop here')).toBeInTheDocument()
    const orderPayload = apiClient.post.mock.calls.find(([url]) => url === '/orders')[1]
    expect(orderPayload).toMatchObject({ promo_code: 'ISLAND', promo_code_id: 41 })
    const validation = apiClient.post.mock.calls.find(([url]) => url === '/promo_codes/validate')[1]
    expect(validation).toMatchObject({ event_id: 38, code: 'ISLAND', subtotal_cents: 2500 })
    expect(validation.total_cents).toBe(orderPayload.expected_total_cents + 250)
  })

  it('shows the minimum charge message when a promo would leave a tiny card payment', async () => {
    const event = { id: 38, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
      ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, all_in_price_cents: 2725, service_fee_cents: 225 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : new Promise(() => {}))
    apiClient.post.mockResolvedValue({ data: { valid: false, error: 'Card payments must be at least $0.50. Remove the promo code or add tickets.' } })
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes>
    </MemoryRouter>)
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Have a promo code?' }))
    await user.type(screen.getByLabelText('Promo code'), 'almostfree')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    expect(await screen.findByText('Card payments must be at least $0.50. Remove the promo code or add tickets.')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'ALMOSTFREE' }))
  })

  it('sends the displayed total and returns the buyer to fresh prices when it changed', async () => {
    const event = { id: 38, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam',
      ticket_types: [{ id: 8, name: 'Admission', price_cents: 2500, all_in_price_cents: 2725, service_fee_cents: 225 }] }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : url === '/events/paid-event' ? Promise.resolve({ data: event }) : new Promise(() => {}))
    apiClient.post.mockRejectedValue({ response: { status: 422, data: { error: 'Ticket price changed. Review the updated total before paying.',
      code: 'price_changed', checkout_recovery_required: false } } })
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 8, quantity: 1 }] } }]}>
      <Routes><Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/events/:slug" element={<h1>Fresh event prices</h1>} /></Routes>
    </MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Guest Buyer')
    await user.type(screen.getByLabelText('Email address'), 'guest@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(await screen.findByText('Ticket price changed. Review the updated total before paying.')).toBeInTheDocument()
    expect(apiClient.post.mock.calls[0][1]).toMatchObject({ expected_total_cents: 2725 })
    await user.click(screen.getByRole('button', { name: 'Start a new checkout' }))
    expect(await screen.findByRole('heading', { name: 'Fresh event prices' })).toBeInTheDocument()
  })
  it('restores an unpaid checkout after reload using its original intent and guest access', async () => {
    window.sessionStorage.setItem('hafapass:active-checkout:paid-event', '923')
    window.sessionStorage.setItem('hafapass:order-access:923', 'saved-buyer-token')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockResolvedValue({ data: {
      id: 923, status: 'pending', client_secret: 'original-secret', stripe_publishable_key: 'pk_test',
      total_cents: 1080, expires_at: new Date(Date.now() + 300000).toISOString(),
      event: { slug: 'paid-event', title: 'Paid event', timezone: 'Pacific/Guam' },
      order_items: [{ id: 1, name: 'Admission', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000 }],
    } })
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<p>Incorrect redirect</p>} />
    </Routes></MemoryRouter>)
    expect(await screen.findByText('Payment form')).toBeInTheDocument()
    expect(screen.queryByText('Incorrect redirect')).not.toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith('/orders/923/payment_resume', {}, { headers: { 'X-Guest-Order-Token': 'saved-buyer-token' } })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it.each(['saved', 'resume'])('returns a %s payment recovery to fresh event selection after confirmed cancellation', async source => {
    if (source === 'saved') window.sessionStorage.setItem('hafapass:active-checkout:paid-event', '923')
    window.sessionStorage.setItem('hafapass:order-access:923', 'saved-buyer-token')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockResolvedValueOnce({ data: {
      id: 923, status: 'pending', client_secret: 'original-secret', stripe_publishable_key: 'pk_test',
      total_cents: 1000, event: { slug: 'paid-event', title: 'Paid event' },
      order_items: [{ id: 1, name: 'Admission', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000 }],
    } })
    let confirmCancellation
    apiClient.post.mockImplementationOnce(() => new Promise(resolve => { confirmCancellation = resolve }))
    render(<MemoryRouter initialEntries={[source === 'resume' ? '/checkout/paid-event?resume=923' : '/checkout/paid-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<h1>Choose available tickets again</h1>} />
    </Routes></MemoryRouter>)
    await screen.findByText('Payment form')
    const user = userEvent.setup()
    const edit = screen.getByRole('button', { name: "Cancel checkout and edit details" })
    await user.click(edit)
    expect(edit).toBeDisabled()
    await user.click(edit)
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(orderAccess.getActiveCheckout('paid-event')).toBe('923')
    await act(async () => confirmCancellation({ data: { status: 'cancelled' } }))
    expect(await screen.findByRole('heading', { name: 'Choose available tickets again' })).toBeInTheDocument()
    expect(orderAccess.getActiveCheckout('paid-event')).toBeNull()
    expect(orderAccess.getCheckoutAttempt('paid-event')).toBeNull()
    expect(orderAccess.getOrderAccess(923)).toBe('saved-buyer-token')
    expect(apiClient.post).toHaveBeenNthCalledWith(2, '/orders/923/cancel', {}, { headers: { 'X-Guest-Order-Token': 'saved-buyer-token' } })
    expect(apiClient.post).toHaveBeenCalledTimes(2)
  })

  it.each(['false', 'throws', 'read throws', 'partial clear'])('withdraws cancelled payment when saved-checkout cleanup %s', async outcome => {
    window.sessionStorage.setItem('hafapass:order-access:923', 'saved-buyer-token')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockResolvedValueOnce({ data: {
      id: 923, status: 'pending', client_secret: 'original-secret', stripe_publishable_key: 'pk_test',
      total_cents: 1000, event: { slug: 'paid-event', title: 'Paid event' },
      order_items: [{ id: 1, name: 'Admission', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000 }],
    } })
    apiClient.post.mockImplementationOnce(async () => {
      if (outcome === 'read throws') {
        const get = Storage.prototype.getItem
        vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function (key) {
          if (key === 'hafapass:active-checkout:paid-event') throw new Error('Synthetic read failure')
          return get.call(this, key)
        })
      }
      if (outcome === 'partial clear') {
        const remove = Storage.prototype.removeItem
        vi.spyOn(Storage.prototype, 'removeItem').mockImplementation(function (key) {
          if (key === 'hafapass:active-checkout-buyer:paid-event') throw new Error('Synthetic partial removal')
          return remove.call(this, key)
        })
      }
      return { data: { status: 'cancelled' } }
    })
    render(<MemoryRouter initialEntries={['/checkout/paid-event?resume=923']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
    </Routes></MemoryRouter>)
    await screen.findByText('Payment form')
    if (['false', 'throws'].includes(outcome)) {
      const clear = vi.spyOn(orderAccess, 'clearActiveCheckout')
      if (outcome === 'false') clear.mockReturnValueOnce(false)
      else clear.mockImplementationOnce(() => { throw new Error('Synthetic storage failure') })
    }
    await userEvent.setup().click(screen.getByRole('button', { name: "Cancel checkout and edit details" }))
    expect(await screen.findByText(/Your order was cancelled, but this page could not reset/)).toBeInTheDocument()
    expect(screen.queryByText('Payment form')).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Reload checkout' })).toBeInTheDocument()
    vi.restoreAllMocks()
    expect(orderAccess.getActiveCheckout('paid-event')).toBe(outcome === 'partial clear' ? null : '923')
    expect(orderAccess.getOrderAccess(923)).toBe('saved-buyer-token')
    expect(apiClient.post).toHaveBeenCalledTimes(2)
  })

  it.each(['rejected', 'lost response', 'unconfirmed success'])('retains the original recovered payment after %s cancellation', async outcome => {
    window.sessionStorage.setItem('hafapass:order-access:923', 'saved-buyer-token')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    const order = { id: 923, status: 'pending', client_secret: 'original-secret', stripe_publishable_key: 'pk_test',
      total_cents: 1000, event: { slug: 'paid-event', title: 'Paid event' },
      order_items: [{ id: 1, name: 'Admission', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000 }] }
    apiClient.post.mockResolvedValueOnce({ data: order })
    if (outcome === 'rejected') apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: { error: 'Payment is processing; cancellation unavailable' } } })
    else if (outcome === 'lost response') apiClient.post.mockRejectedValueOnce(new Error('Response lost'))
    else apiClient.post.mockResolvedValueOnce({ data: { status: 'pending' } })
    const tree = <MemoryRouter initialEntries={['/checkout/paid-event?resume=923']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<h1>Unsafe new selection</h1>} />
    </Routes></MemoryRouter>
    const view = render(tree)
    await screen.findByText('Payment form')
    await userEvent.setup().click(screen.getByRole('button', { name: "Cancel checkout and edit details" }))
    expect(await screen.findByRole('alert')).toHaveTextContent(outcome === 'rejected'
      ? 'Payment is processing; cancellation unavailable' : 'We could not confirm cancellation')
    expect(screen.getByText('Payment form')).toBeInTheDocument()
    expect(screen.queryByText('Unsafe new selection')).not.toBeInTheDocument()
    expect(orderAccess.getActiveCheckout('paid-event')).toBe('923')
    expect(orderAccess.getOrderAccess(923)).toBe('saved-buyer-token')
    expect(orderAccess.getCheckoutAttempt('paid-event')).toBeNull()
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    // A page reload still recovers the same reservation with the same capability.
    view.unmount()
    apiClient.post.mockResolvedValueOnce({ data: order })
    render(tree)
    expect(await screen.findByText('Payment form')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenNthCalledWith(3, '/orders/923/payment_resume', {}, { headers: { 'X-Guest-Order-Token': 'saved-buyer-token' } })
    expect(apiClient.post).toHaveBeenCalledTimes(3)
  })

  it('keeps the original selection and buyer form when cancelling a payment created in the current visit', async () => {
    const event = { id: 37, slug: 'paid-event', title: 'Paid event', ticket_types: [{ id: 7, name: 'Admission', price_cents: 1000, service_fee_cents: 30, all_in_price_cents: 1030 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'test', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockResolvedValueOnce({ data: { id: 923, client_secret: 'new-secret', stripe_publishable_key: 'pk_test', guest_access_token: 'new-buyer-token' } })
    apiClient.post.mockResolvedValueOnce({ data: { status: 'cancelled' } })
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<h1>Selection unnecessarily lost</h1>} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Guest Buyer')
    await user.type(screen.getByLabelText("Email address"), 'guest@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /Send me news and offers/ }))
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Continue to payment/ }))
    expect(apiClient.post.mock.calls[0][1].marketing_opt_in).toBe(true)
    await screen.findByText('Payment form')
    await user.click(screen.getByRole('button', { name: "Cancel checkout and edit details" }))
    expect(await screen.findByLabelText("Full name")).toHaveValue('Guest Buyer')
    expect(screen.getByLabelText("Email address")).toHaveValue('guest@example.invalid')
    expect(screen.getByText('Admission')).toBeInTheDocument()
    expect(screen.queryByText('Selection unnecessarily lost')).not.toBeInTheDocument()
    expect(orderAccess.getActiveCheckout('paid-event')).toBeNull()
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(apiClient.post).toHaveBeenNthCalledWith(2, '/orders/923/cancel', {}, { headers: { 'X-Guest-Order-Token': 'new-buyer-token' } })
  })

  it('restores the server promo code for a discounted unpaid checkout without a local promo draft', async () => {
    window.sessionStorage.setItem('hafapass:active-checkout:paid-event', '923')
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockResolvedValue({ data: {
      id: 923, status: 'pending', client_secret: 'original-secret', stripe_publishable_key: 'pk_test',
      total_cents: 900, discount_cents: 100, promo_code: { code: 'ISLAND' },
      event: { slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam' },
      order_items: [{ id: 1, name: 'Admission', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000 }],
    } })
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>)
    expect(await screen.findByText('Payment form')).toBeInTheDocument()
    expect(screen.getByText('ISLAND')).toBeInTheDocument()
    expect(screen.getByText('-$1.00')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('retries missing event details without reloading or losing the current ticket selection', async () => {
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
      : Promise.reject(new Error('Event details unavailable')))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { lineItems: [{ ticket_type_id: 7, quantity: 2 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<p>Lost ticket selection</p>} />
    </Routes></MemoryRouter>)
    await screen.findByText('Unable to load event details.')
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockResolvedValue({ data: event })
    await userEvent.setup().click(screen.getByRole('button', { name: 'Retry saved checkout' }))
    expect(await screen.findByLabelText("Full name")).toBeInTheDocument()
    expect(screen.getByText('× 2')).toBeInTheDocument()
    expect(screen.queryByText('Lost ticket selection')).not.toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('recovers a lost order response with the persisted request before resuming', async () => {
    const payload = { event_id: 1, buyer_email: 'buyer@example.invalid', checkout_key: 'a'.repeat(64) }
    window.sessionStorage.setItem('hafapass:checkout-attempt:paid-event', JSON.stringify({ payload, expiresAt: Date.now() + 300000 }))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockImplementation(url => Promise.resolve({ data: url === '/orders'
      ? { id: 924, guest_access_token: 'recovered-access' }
      : { id: 924, status: 'completed' } }))
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<h1>Recovered confirmation</h1>} />
      <Route path='/events/:slug' element={<p>Incorrect redirect</p>} />
    </Routes></MemoryRouter>)
    expect(await screen.findByText('Recovered confirmation')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenNthCalledWith(1, '/orders', payload)
    expect(apiClient.post).toHaveBeenNthCalledWith(2, '/orders/924/payment_resume', {}, { headers: { 'X-Guest-Order-Token': 'recovered-access' } })
  })

  it('clears a saved invalid attempt after definitive no-order rejection and offers a new checkout', async () => {
    const payload = { event_id: 1, terms_version: 'outdated', checkout_key: 'a'.repeat(64) }
    window.sessionStorage.setItem('hafapass:checkout-attempt:paid-event', JSON.stringify({ payload, expiresAt: Date.now() + 300000 }))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockRejectedValue({ response: { status: 422, data: { error: 'Accept current terms', checkout_recovery_required: false } } })
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<p>Select tickets again</p>} />
    </Routes></MemoryRouter>)
    await userEvent.setup().click(await screen.findByRole('button', { name: 'Start a new checkout' }))
    expect(await screen.findByText('Select tickets again')).toBeInTheDocument()
    expect(orderAccess.getCheckoutAttempt('paid-event')).toBeNull()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('does not let a stale start-new action erase an attempt created after the rejection', async () => {
    const payload = { event_id: 37, checkout_key: 'a'.repeat(64), platform_opt_in: true, marketing_opt_in: false }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify({ payload, expiresAt: Date.now() + 300000 }))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockRejectedValue({ response: { status: 422, data: { checkout_recovery_required: false } } })
    render(<MemoryRouter initialEntries={['/checkout/free-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/events/:slug' element={<p>Unexpected new checkout</p>} />
    </Routes></MemoryRouter>)
    const action = await screen.findByRole('button', { name: 'Start a new checkout' })
    const newer = { buyerId: null, payload: { event_id: 37, checkout_key: 'b'.repeat(64) }, expiresAt: Date.now() + 300000 }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify(newer))
    await userEvent.setup().click(action)
    expect(orderAccess.getCheckoutAttempt('free-event')).toEqual(newer)
    expect(screen.queryByText('Unexpected new checkout')).not.toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it.each([408, 429, 503, 422])('retains saved recovery on ambiguous status %s without offering another checkout', async status => {
    const payload = { event_id: 1, checkout_key: 'a'.repeat(64) }
    window.sessionStorage.setItem('hafapass:checkout-attempt:paid-event', JSON.stringify({ payload, expiresAt: Date.now() + 300000 }))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'test' } })
    apiClient.post.mockRejectedValue({ response: { status, data: { error: 'Checkout unconfirmed' } } })
    render(<MemoryRouter initialEntries={['/checkout/paid-event']}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>)
    expect(await screen.findByRole('button', { name: 'Retry saved checkout' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Start a new checkout' })).not.toBeInTheDocument()
    expect(orderAccess.getCheckoutAttempt('paid-event').payload).toEqual(payload)
  })

  it.each(['reject', 'resolve'])('does not let an unmounted initial submission %s replace a newer uncertain attempt', async outcome => {
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    let finish
    apiClient.post.mockImplementationOnce(() => new Promise((resolve, reject) => { finish = outcome === 'resolve' ? resolve : reject }))
    const view = render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<p>Old order exposed</p>} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Guest Buyer')
    await user.type(screen.getByLabelText("Email address"), 'guest@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(finish).toBeTypeOf('function'))
    view.unmount()
    const newer = { payload: { event_id: 37, checkout_key: 'b'.repeat(64) }, expiresAt: Date.now() + 300000 }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify(newer))
    await act(async () => finish(outcome === 'resolve'
      ? { data: { id: 927, status: 'completed', guest_access_token: 'old-token' } }
      : { response: { status: 422, data: { checkout_recovery_required: false } } }))
    expect(orderAccess.getCheckoutAttempt('free-event')).toEqual(newer)
    expect(orderAccess.getActiveCheckout('free-event')).toBeNull()
    expect(orderAccess.getOrderAccess(927)).toBeNull()
  })

  it.each(['reject', 'resolve'])('does not let a cancelled recovery %s alter a newer attempt or follow its order', async outcome => {
    const initial = { payload: { event_id: 37, checkout_key: 'a'.repeat(64) }, expiresAt: Date.now() + 300000 }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify(initial))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'simulate' } })
    let finish
    apiClient.post.mockImplementationOnce(() => new Promise((resolve, reject) => { finish = outcome === 'resolve' ? resolve : reject }))
    const view = render(<MemoryRouter initialEntries={['/checkout/free-event']}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>)
    await waitFor(() => expect(finish).toBeTypeOf('function'))
    view.unmount()
    const newer = { payload: { event_id: 37, checkout_key: 'b'.repeat(64) }, expiresAt: Date.now() + 300000 }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify(newer))
    await act(async () => finish(outcome === 'resolve'
      ? { data: { id: 927, status: 'completed', guest_access_token: 'old-token' } }
      : { response: { status: 422, data: { checkout_recovery_required: false } } }))
    expect(orderAccess.getCheckoutAttempt('free-event')).toEqual(newer)
    expect(orderAccess.getActiveCheckout('free-event')).toBeNull()
    expect(orderAccess.getOrderAccess(927)).toBeNull()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('does not expose a completed recovery response after the authenticated buyer changes', async () => {
    window.localStorage.setItem('hafapass_scanner_user_id', 'buyer-a')
    const initial = { buyerId: 'buyer-a', payload: { event_id: 37, checkout_key: 'a'.repeat(64) }, expiresAt: Date.now() + 300000 }
    window.sessionStorage.setItem('hafapass:checkout-attempt:free-event', JSON.stringify(initial))
    apiClient.get.mockResolvedValue({ data: { payment_mode: 'simulate' } })
    let finish
    apiClient.post.mockImplementationOnce(() => new Promise(resolve => { finish = resolve }))
    apiClient.post.mockResolvedValue({ data: { id: 928, status: 'completed' } })
    render(<MemoryRouter initialEntries={['/checkout/free-event']}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<p>Old account order exposed</p>} />
    </Routes></MemoryRouter>)
    await waitFor(() => expect(finish).toBeTypeOf('function'))
    window.localStorage.setItem('hafapass_scanner_user_id', 'buyer-b')
    await act(async () => finish({ data: { id: 928, status: 'completed', guest_access_token: 'buyer-a-token' } }))
    expect(screen.queryByText('Old account order exposed')).not.toBeInTheDocument()
    expect(orderAccess.getCheckoutAttempt('free-event')).toEqual(initial)
    expect(orderAccess.getOrderAccess(928)).toBeNull()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('submits corrected buyer details with a fresh identity after a definitive no-order validation error', async () => {
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: { error: 'Correct buyer details', checkout_recovery_required: false } } })
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<h1>Corrected checkout confirmed</h1>} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Guest Buyer')
    const email = screen.getByLabelText("Email address")
    await user.type(email, 'original@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await screen.findByRole('button', { name: 'Start a new checkout' })
    expect(orderAccess.getCheckoutAttempt('free-event')).toBeNull()
    const originalKey = apiClient.post.mock.calls[0][1].checkout_key
    await user.clear(email)
    await user.type(email, 'corrected@example.invalid')
    apiClient.post.mockResolvedValueOnce({ data: { id: 926, status: 'completed', guest_access_token: 'corrected-access' } })
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(await screen.findByText('Corrected checkout confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls[1][1].buyer_email).toBe('corrected@example.invalid')
    expect(apiClient.post.mock.calls[1][1].checkout_key).not.toBe(originalKey)
  })

  it('keeps the same-checkout recovery promise when order creation times out', async () => {
    const event = { id: 37, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Admission', price_cents: 1000, service_fee_cents: 30, all_in_price_cents: 1030 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'test', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockRejectedValueOnce(Object.assign(new Error('Slow'), { code: 'ECONNABORTED', isTimeout: true }))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Slow Buyer')
    await user.type(screen.getByLabelText("Email address"), 'slow@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Continue to payment/ }))
    await screen.findByRole('button', { name: 'Recover earlier checkout' })
    expect(screen.getByText(/connection is slow/i)).toHaveTextContent('Retry to recover the same checkout.')
  })

  it('shows the server buyer when a paid recovery follows local edits after a lost response', async () => {
    const event = { id: 37, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Admission', price_cents: 1000, service_fee_cents: 30, all_in_price_cents: 1030 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'test', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockRejectedValueOnce(new Error('Response lost'))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Original Buyer')
    await user.type(screen.getByLabelText("Email address"), 'original@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Continue to payment/ }))
    await screen.findByRole('button', { name: 'Recover earlier checkout' })
    const original = apiClient.post.mock.calls[0][1]
    await user.clear(screen.getByLabelText("Full name"))
    await user.type(screen.getByLabelText("Full name"), 'Edited Buyer')
    await user.clear(screen.getByLabelText("Email address"))
    await user.type(screen.getByLabelText("Email address"), 'edited@example.invalid')
    apiClient.post.mockResolvedValueOnce({ data: { id: 925, guest_access_token: 'original-access' } })
    apiClient.post.mockResolvedValueOnce({ data: { id: 925, event, buyer_name: 'Original Buyer', buyer_email: 'original@example.invalid', client_secret: 'test-original-secret', stripe_publishable_key: 'pk_test_fixture', expires_at: new Date(Date.now() + 300000).toISOString(), total_cents: 1080, order_items: [{ ticket_type_id: 7, name: 'Admission', quantity: 1, unit_price_cents: 1000 }] } })
    await user.click(screen.getByRole('button', { name: 'Recover earlier checkout' }))
    expect(await screen.findByText('Payment form')).toBeInTheDocument()
    expect(screen.getByText('Original Buyer')).toBeInTheDocument()
    expect(screen.getByText(/original@example.invalid/)).toBeInTheDocument()
    expect(screen.queryByText('Edited Buyer')).not.toBeInTheDocument()
    expect(screen.queryByText(/edited@example.invalid/)).not.toBeInTheDocument()
    expect(apiClient.post).toHaveBeenNthCalledWith(2, '/orders', original)
    expect(apiClient.post).toHaveBeenCalledTimes(3)
  })

  it('preserves buyer edits after a lost response and explicitly recovers the original order', async () => {
    const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockRejectedValueOnce(new Error('Response lost'))
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
      <Route path='/checkout/:slug' element={<CheckoutPage />} />
      <Route path='/orders/:id/confirmation' element={<h1>Original order recovered</h1>} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Guest Buyer')
    const email = screen.getByLabelText("Email address")
    await user.type(email, 'original@example.invalid')
    await user.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await screen.findByRole('button', { name: 'Recover earlier checkout' })
    const original = apiClient.post.mock.calls[0][1]
    await user.clear(email)
    await user.type(email, 'edited@example.invalid')
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(await screen.findByText(/earlier checkout is still unconfirmed/)).toBeInTheDocument()
    expect(email).toHaveValue('edited@example.invalid')
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(orderAccess.getCheckoutAttempt('free-event').payload).toEqual(original)
    apiClient.post.mockResolvedValueOnce({ data: { id: 925, guest_access_token: 'original-access' } })
    apiClient.post.mockResolvedValueOnce({ data: { id: 925, status: 'completed' } })
    await user.click(screen.getByRole('button', { name: 'Recover earlier checkout' }))
    expect(await screen.findByText('Original order recovered')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenNthCalledWith(2, '/orders', original)
    expect(apiClient.post).toHaveBeenCalledTimes(3)
  })
})


describe('registration error recovery', () => {
  const event = { id: 37, slug: 'registration', title: 'Registration', ticket_types: [{ id: 7, name: 'Entry', price_cents: 0 }],
    registration_questions: [{ id: 17, prompt: 'Meal preference', required: true, kind: 'short_text' },
      { id: 18, prompt: 'Will you attend dinner?', required: true, kind: 'checkbox' }],
    waivers: [{ id: 19, title: 'Synthetic participation rules', body: 'Test fixture only.', required: true, version: 'qa-v1' }] }
  beforeEach(() => {
    vi.clearAllMocks(); apiClient.get.mockReset(); apiClient.post.mockReset(); window.sessionStorage.clear(); window.localStorage.clear()
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    vi.stubGlobal('requestAnimationFrame', callback => callback())
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'qa-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
    apiClient.post.mockRejectedValue({ response: { status: 503, data: { checkout_recovery_required: true, error: 'Synthetic outcome unknown' } } })
  })
  afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs() })
  function mount() { render(<MemoryRouter initialEntries={[{ pathname: '/checkout/registration', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>) }
  // Submit re-syncs the event, so the served event must match the routed one.
  function serveEvent(servedEvent) {
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'qa-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : servedEvent }))
    return servedEvent
  }
  it('focuses the missing dynamic answer and links its error, then moves to the missing waiver without losing answers', async () => {
    mount(); const user = userEvent.setup()
    await user.type(await screen.findByLabelText("Full name"), 'Synthetic Buyer')
    await user.type(screen.getByLabelText("Email address"), 'buyer@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    const meal = screen.getByLabelText('Meal preference *')
    expect(meal).toHaveFocus()
    expect(meal).toHaveAttribute('aria-invalid', 'true')
    expect(meal).toHaveAttribute('aria-describedby', 'question-17-error')
    expect(screen.getByRole('link', { name: 'Meal preference: This answer is required' })).toHaveAttribute('href', '#question-17')
    expect(apiClient.post).not.toHaveBeenCalled()
    await user.type(meal, 'Vegetarian')
    // A checkbox question is an affirmative acknowledgement or opt-in, so a
    // required one must be checked; yes/no choices use a selection question
    // with the options Yes and No instead of a dropdown checkbox.
    const dinner = screen.getByRole('checkbox', { name: 'Will you attend dinner? *' })
    expect(dinner.closest('label')).toHaveClass('min-h-11')
    await user.click(dinner)
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    const signatureInput = document.getElementById('waiver-19-7-0-signed-name')
    expect(signatureInput).toHaveFocus()
    expect(signatureInput).toHaveAttribute('aria-describedby', 'waiver-19-7-0-signed-name-error')
    expect(meal).toHaveValue('Vegetarian')
    await user.type(signatureInput, 'Synthetic Buyer')
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      registration_answers: { 17: 'Vegetarian', 18: true },
      waiver_acceptances: [expect.objectContaining({
        event_waiver_id: 19,
        version: 'qa-v1',
        ticket_type_id: 7,
        index: 0,
        mode: 'sign_now',
        participant_name: 'Synthetic Buyer',
        signed_name: 'Synthetic Buyer',
        is_minor: false,
      })],
    })))
  })

  it('supports 2 participants with sign now for ticket 1 and sign later link for ticket 2', async () => {
    const waiverOnlyEvent = { ...event, registration_questions: [] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'qa-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : waiverOnlyEvent }))
    render(
      <MemoryRouter initialEntries={[{ pathname: '/checkout/registration', state: { event: waiverOnlyEvent, lineItems: [{ ticket_type_id: 7, quantity: 2 }] } }]}>
        <Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes>
      </MemoryRouter>
    )
    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Juan Cruz')
    await user.type(screen.getByLabelText('Email address'), 'juan@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await user.type(document.getElementById('waiver-19-7-0-signed-name'), 'Juan Cruz')
    await user.type(document.getElementById('waiver-19-7-1-participant-name'), 'Maria Santos')
    await user.type(document.getElementById('waiver-19-7-1-participant-email'), 'maria@example.invalid')
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      waiver_acceptances: [
        expect.objectContaining({ event_waiver_id: 19, ticket_type_id: 7, index: 0, mode: 'sign_now', participant_name: 'Juan Cruz', signed_name: 'Juan Cruz' }),
        expect.objectContaining({ event_waiver_id: 19, ticket_type_id: 7, index: 1, mode: 'sign_later', participant_name: 'Maria Santos', participant_email: 'maria@example.invalid' }),
      ],
      required_waiver_ids: [19],
    })))
  })

  it('maps typed checkout waiver error codes to localized copy on non-English locales while preserving start-new-checkout state', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            ...en,
            waivers: {
              ...en.waivers,
              errors: {
                ...en.waivers.errors,
                minorAgeInvalid: '0〜17歳の有効な年齢を入力してください。',
                minorDobInvalid: '18歳未満の有効な生年月日を入力してください。',
              },
              signPage: {
                ...en.waivers.signPage,
                versionMismatchError: '同意書が更新されました。再読み込みして最新版を確認してください。',
                submitFallbackError: '署名を保存できませんでした。入力内容を確認してください。',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    const cases = [
      {
        code: 'waiver_version_mismatch',
        error: 'You must accept the current version of Synthetic participation rules',
        expected: '同意書が更新されました。再読み込みして最新版を確認してください。',
      },
      {
        code: 'waiver_minor_age_invalid',
        error: "Enter the minor's age (0 to 17) for Synthetic participation rules",
        expected: '0〜17歳の有効な年齢を入力してください。',
      },
      {
        code: 'waiver_minor_dob_invalid',
        error: 'Date of birth must be under 18 for Synthetic participation rules',
        expected: '18歳未満の有効な生年月日を入力してください。',
      },
      {
        code: 'waiver_validation_failed',
        error: "Type the participant's full name to sign Synthetic participation rules",
        expected: '署名を保存できませんでした。入力内容を確認してください。',
      },
    ]

    for (const testCase of cases) {
      apiClient.post.mockRejectedValueOnce({
        response: {
          status: 422,
          data: { code: testCase.code, error: testCase.error, checkout_recovery_required: false },
        },
      })
    }

    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={[{ pathname: '/checkout/registration', state: { event: serveEvent({ ...event, registration_questions: [] }), lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}>
          <Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Juan Cruz')
    await user.type(screen.getByLabelText('Email address'), 'juan@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await user.type(document.getElementById('waiver-19-7-0-signed-name'), 'Juan Cruz')

    for (const testCase of cases) {
      await user.click(screen.getByRole('button', { name: /Get free tickets|Place order/ }))
      const alert = await screen.findByRole('alert')
      expect(alert).toHaveTextContent(testCase.expected)
      expect(alert).not.toHaveTextContent(testCase.error)
      expect(within(alert).getByRole('button', { name: 'Start a new checkout' })).toBeInTheDocument()
    }
  })

  it('preserves specific English validation details for coded waiver_validation_failed payloads and falls back when detail is absent', async () => {
    apiClient.post
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: {
            code: 'waiver_validation_failed',
            error: 'Participant name for Synthetic participation rules is too long',
            checkout_recovery_required: false,
          },
        },
      })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: {
            code: 'waiver_validation_failed',
            checkout_recovery_required: false,
          },
        },
      })

    render(
      <MemoryRouter initialEntries={[{ pathname: '/checkout/registration', state: { event: serveEvent({ ...event, registration_questions: [] }), lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}>
        <Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes>
      </MemoryRouter>,
    )

    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Juan Cruz')
    await user.type(screen.getByLabelText('Email address'), 'juan@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await user.type(document.getElementById('waiver-19-7-0-signed-name'), 'Juan Cruz')

    await user.click(screen.getByRole('button', { name: /Get free tickets|Place order/ }))
    const detailAlert = await screen.findByRole('alert')
    expect(detailAlert).toHaveTextContent('Participant name for Synthetic participation rules is too long')
    expect(detailAlert).not.toHaveTextContent(en.waivers.signPage.submitFallbackError)
    expect(within(detailAlert).getByRole('button', { name: 'Start a new checkout' })).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Get free tickets|Place order/ }))
    const fallbackAlert = await screen.findByRole('alert')
    expect(fallbackAlert).toHaveTextContent(en.waivers.signPage.submitFallbackError)
    expect(within(fallbackAlert).getByRole('button', { name: 'Start a new checkout' })).toBeInTheDocument()
  })

  it('localizes uncoded checkout errors and CheckoutAttemptConflict in Japanese while preserving English and same-attempt recovery', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            ...en,
            buyer: {
              ...en.buyer,
              Checkout: {
                ...en.buyer.Checkout,
                somethingWentWrongRetryToRecoverTheSame: '問題が発生しました。同じチェックアウトを復元するため再試行してください。',
                recoverEarlierCheckout: '前のチェックアウトを復元',
              },
            },
            orderAccess: {
              errors: {
                checkoutAttemptConflict: '前のチェックアウトが未確定です。注文内容を変更する前に復元してください。',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    // Uncoded 503 with recovery still required (attempt stays saved) -> localized fallback, no raw English leak
    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 503,
        data: { error: 'Raw English checkout failure', checkout_recovery_required: true },
      },
    })

    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={[{ pathname: '/checkout/registration', state: { event: serveEvent({ ...event, registration_questions: [], waivers: [] }), lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}>
          <Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    const user = userEvent.setup()
    await user.type(await screen.findByLabelText('Full name'), 'Juan Cruz')
    await user.type(screen.getByLabelText('Email address'), 'juan@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Get free tickets|Place order/ }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.objectContaining({
      required_waiver_ids: [],
    })))
    const firstAlert = await screen.findByRole('alert')
    expect(firstAlert).toHaveTextContent('問題が発生しました。同じチェックアウトを復元するため再試行してください。')
    expect(firstAlert).not.toHaveTextContent('Raw English checkout failure')
    expect(within(firstAlert).getByRole('button', { name: '前のチェックアウトを復元' })).toBeInTheDocument()

    // Editing email while an earlier attempt is unconfirmed triggers CheckoutAttemptConflict -> localized key + recovery button
    await user.clear(screen.getByLabelText('Email address'))
    await user.type(screen.getByLabelText('Email address'), 'other@example.invalid')
    await user.click(screen.getByRole('button', { name: /Get free tickets|Place order/ }))

    const conflictAlert = await screen.findByRole('alert')
    expect(conflictAlert).toHaveTextContent('前のチェックアウトが未確定です。注文内容を変更する前に復元してください。')
    expect(conflictAlert).not.toHaveTextContent('An earlier checkout is still unconfirmed')
    expect(within(conflictAlert).getByRole('button', { name: '前のチェックアウトを復元' })).toBeInTheDocument()
  })
})

describe('per-ticket attendee details and scoped questions', () => {
  const event = { id: 40, slug: 'alumni', title: 'FD Alumni Night', timezone: 'Pacific/Guam', ticket_types: [
    { id: 1, name: 'Adult GA', price_cents: 1500, service_fee_cents: 0, all_in_price_cents: 1500, attendee_info_mode: 'none' },
    { id: 2, name: 'Free Alumni', price_cents: 0, service_fee_cents: 0, all_in_price_cents: 0, attendee_info_mode: 'name_only' },
    { id: 3, name: 'Team Entry', price_cents: 5000, service_fee_cents: 0, all_in_price_cents: 5000, attendee_info_mode: 'name_and_email' }],
  registration_questions: [
    { id: 30, prompt: 'Graduation Year', kind: 'number', required: true, scope: 'ticket', ticket_type_ids: [2], help_text: '4-digit year, for example 1998', validation_rules: { min: 1950, max: 2035, integer: true } },
    { id: 31, prompt: 'Class Name', kind: 'short_text', required: true, scope: 'order', ticket_type_ids: [3] },
    { id: 32, prompt: 'Shirt sizes', kind: 'multi_select', required: true, scope: 'order', ticket_type_ids: [], options: ['S', 'M', 'L'] },
    { id: 33, prompt: 'Join the mailing list?', kind: 'checkbox', required: false, scope: 'order', ticket_type_ids: [] }] }
  let activeEvent = event
  beforeEach(() => {
    vi.clearAllMocks(); apiClient.get.mockReset(); apiClient.post.mockReset(); window.sessionStorage.clear(); window.localStorage.clear()
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '')
    vi.stubGlobal('requestAnimationFrame', callback => callback())
    activeEvent = event
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'simulate', buyer_terms_version: 'qa-v1', service_fee_percent: '0', service_fee_flat_cents: 0, processing_fee_bearer: 'platform' } : activeEvent }))
    apiClient.post.mockRejectedValue({ response: { status: 503, data: { checkout_recovery_required: true, error: 'Synthetic outcome unknown' } } })
  })
  afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs() })
  function mount(lineItems, selectedEvent = event) {
    activeEvent = selectedEvent
    render(<MemoryRouter initialEntries={[{ pathname: '/checkout/alumni', state: { event: selectedEvent, lineItems } }]}><Routes><Route path='/checkout/:slug' element={<CheckoutPage />} /></Routes></MemoryRouter>)
  }
  async function fillBuyer(user) {
    await user.type(await screen.findByLabelText('Full name', { selector: '#buyerName' }), 'Pat Buyer')
    await user.type(screen.getByLabelText('Email address', { selector: '#buyerEmail' }), 'pat@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
  }

  it('keeps a regular GA cart free of ticket cards and hides questions for other ticket types', async () => {
    mount([{ ticket_type_id: 1, quantity: 2 }]); const user = userEvent.setup()
    await fillBuyer(user)
    expect(screen.queryByText('Ticket details')).not.toBeInTheDocument()
    expect(screen.queryByLabelText(/Graduation Year/)).not.toBeInTheDocument()
    expect(screen.queryByLabelText(/Class Name/)).not.toBeInTheDocument()
    expect(screen.getByRole('group', { name: 'Shirt sizes *' })).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(screen.getByRole('link', { name: 'Shirt sizes: Choose at least one' })).toBeInTheDocument()
    await user.click(screen.getByRole('checkbox', { name: 'S' }))
    await user.click(screen.getByRole('checkbox', { name: 'L' }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalled())
    const payload = apiClient.post.mock.calls[0][1]
    expect(payload.registration_answers).toEqual({ 32: ['S', 'L'], 33: false })
    expect(payload).not.toHaveProperty('attendee_assignments')
  })

  it('collects numbered alumni cards in a mixed cart, with Use my info and range validation', async () => {
    mount([{ ticket_type_id: 1, quantity: 2 }, { ticket_type_id: 2, quantity: 2 }]); const user = userEvent.setup()
    await fillBuyer(user)
    const first = screen.getByRole('region', { name: 'Free Alumni Ticket #1' })
    const second = screen.getByRole('region', { name: 'Free Alumni Ticket #2' })
    expect(screen.queryByRole('region', { name: /Adult GA Ticket/ })).not.toBeInTheDocument()
    expect(within(second).queryByRole('button', { name: /Use my info/ })).not.toBeInTheDocument()
    const year = within(first).getByLabelText('Graduation Year *')
    expect(year).toHaveAttribute('inputmode', 'numeric')
    expect(year).toHaveAttribute('min', '1950')
    expect(year).toHaveAttribute('max', '2035')
    expect(year).toHaveAccessibleDescription('4-digit year, for example 1998')

    await user.click(within(first).getByRole('button', { name: 'Use my info for Free Alumni Ticket #1' }))
    expect(within(first).getByLabelText('Full name *')).toHaveValue('Pat Buyer')
    await user.type(year, '1998')
    await user.type(within(second).getByLabelText('Graduation Year *'), '1949')
    await user.click(screen.getByRole('checkbox', { name: 'M' }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))

    const secondName = within(second).getByLabelText('Full name *')
    expect(secondName).toHaveFocus()
    expect(screen.getByRole('link', { name: "Free Alumni Ticket #2 · Full name: Enter this attendee's full name" })).toHaveAttribute('href', '#attendee-2-1-name')
    expect(screen.getByRole('link', { name: 'Free Alumni Ticket #2 · Graduation Year: Enter a number from 1950 to 2035' })).toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()

    await user.type(secondName, 'Jesse Perez')
    const secondYear = within(second).getByLabelText('Graduation Year *')
    await user.clear(secondYear)
    await user.type(secondYear, '2004')
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalled())
    expect(apiClient.post.mock.calls[0][1]).toMatchObject({
      registration_answers: { 32: ['M'], 33: false },
      attendee_assignments: [
        { ticket_type_id: 2, index: 0, admissions_per_night: 1, attendee_name: 'Pat Buyer', registration_answers: { 30: 1998 } },
        { ticket_type_id: 2, index: 1, admissions_per_night: 1, attendee_name: 'Jesse Perez', registration_answers: { 30: 2004 } },
      ],
    })
  })

  it('requires the first admission and lets the remaining family admissions be blank', async () => {
    const family = { ...event.ticket_types[2], admissions_per_night: 3 }
    mount([{ ticket_type_id: 3, quantity: 1 }], { ...event, ticket_types: [family], registration_questions: [] })
    const user = userEvent.setup()
    await fillBuyer(user)

    const first = screen.getByRole('region', { name: 'Team Entry · Pass 1, admission 1' })
    const second = screen.getByRole('region', { name: 'Team Entry · Pass 1, admission 2' })
    expect(within(first).getByLabelText('Email address *')).toBeInTheDocument()
    expect(within(second).getByLabelText('Email address (optional)')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(apiClient.post).not.toHaveBeenCalled()
    await user.click(within(first).getByRole('button', { name: /Use my info/ }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(1))
    expect(apiClient.post.mock.calls[0][1].attendee_assignments[0]).toMatchObject({
      index: 0, attendee_name: 'Pat Buyer', attendee_email: 'pat@example.invalid',
    })
  })

  it('clears stale attendee values and reloads the current grouping after checkout rejects it', async () => {
    const family = { ...event.ticket_types[2], admissions_per_night: 3 }
    const oldEvent = { ...event, ticket_types: [family], registration_questions: [] }
    const refreshedEvent = { ...oldEvent, ticket_types: [{ ...family, admissions_per_night: 2 }] }
    const getConfig = apiClient.get.getMockImplementation()
    let alumniCalls = 0
    apiClient.get.mockImplementation((url, ...args) => url === '/events/alumni'
      ? Promise.resolve({ data: (++alumniCalls === 1 ? oldEvent : refreshedEvent) }) : getConfig(url, ...args))
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: {
      code: 'attendee_grouping_changed', checkout_recovery_required: false,
      error: 'Pass details changed. Review your attendees and try again.',
    } } })
    mount([{ ticket_type_id: 3, quantity: 2 }], oldEvent)
    const user = userEvent.setup()
    await fillBuyer(user)
    for (const number of [1, 2]) {
      const card = screen.getByRole('region', { name: `Team Entry · Pass ${number}, admission 1` })
      await user.type(within(card).getByLabelText('Full name *'), `Guest ${number}`)
      await user.type(within(card).getByLabelText('Email address *'), `guest${number}@example.com`)
    }
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    expect(await screen.findByText('Pass details changed. Review your attendees and try again.')).toBeVisible()
    expect(apiClient.post.mock.calls[0][1].attendee_assignments[3]).toMatchObject({ admissions_per_night: 3, attendee_name: 'Guest 2' })
    const current = await screen.findByRole('region', { name: 'Team Entry · Pass 2, admission 1' })
    expect(within(current).getByLabelText('Full name *')).toHaveValue('')
    expect(screen.queryByRole('region', { name: 'Team Entry · Pass 1, admission 3' })).not.toBeInTheDocument()
  })

  it('asks for each attendee email and shows team-only order questions for the team ticket', async () => {
    mount([{ ticket_type_id: 3, quantity: 1 }]); const user = userEvent.setup()
    await fillBuyer(user)
    const card = screen.getByRole('region', { name: 'Team Entry Ticket #1' })
    await user.click(within(card).getByRole('button', { name: /Use my info/ }))
    expect(within(card).getByLabelText('Email address *')).toHaveValue('pat@example.invalid')
    await user.type(screen.getByLabelText('Class Name *'), 'Class of 1998')
    await user.click(screen.getByRole('checkbox', { name: 'S' }))
    await user.click(screen.getByRole('checkbox', { name: 'Join the mailing list?' }))
    await user.click(screen.getByRole('button', { name: /Place order/ }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalled())
    expect(apiClient.post.mock.calls[0][1]).toMatchObject({
      registration_answers: { 31: 'Class of 1998', 32: ['S'], 33: true },
      attendee_assignments: [{ ticket_type_id: 3, index: 0, admissions_per_night: 1, attendee_name: 'Pat Buyer', attendee_email: 'pat@example.invalid', registration_answers: {} }],
    })
  })
})

it('offers free tickets in live mode and creates the free order without a payment step', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear()
  const event = { id: 37, slug: 'free-event', title: 'Free Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 7, name: 'Free admission', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } : event }))
  apiClient.post.mockResolvedValue({ data: { id: 922, status: 'completed', guest_access_token: 'guest-token' } })
  render(<MemoryRouter initialEntries={[{ pathname: '/checkout/free-event', state: { event, lineItems: [{ ticket_type_id: 7, quantity: 1 }] } }]}><Routes>
    <Route path="/checkout/:slug" element={<CheckoutPage />} /><Route path="/orders/:id/confirmation" element={<h1>Free order confirmed</h1>} />
  </Routes></MemoryRouter>)
  await userEvent.type(await screen.findByLabelText('Full name'), 'Free Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'free@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  expect(screen.queryByText('By completing this purchase you agree to the HåfaPass terms of service.')).not.toBeInTheDocument()
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
  expect(await screen.findByRole('heading', { name: 'Free order confirmed' })).toBeInTheDocument()
  expect(apiClient.post.mock.calls[0][1]).toMatchObject({ expected_total_cents: 0 })
})

function catalogOnlyCopaEvent() {
  return {
    id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam',
    ticket_types: [{ id: 1, name: 'General', price_cents: 0 }],
    catalog_items: [{ id: 90, name: 'Free sticker', kind: 'merchandise', price_cents: 0, quantity_remaining: 10 }],
  }
}

it('captures validated direct checkout ?ref= partner attribution keyed by event ID and submits referral_code', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/direct-ref-event'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.resolve({ data: { valid: true, event_id: 39, event_slug: 'direct-ref-event', referral_code: 'PARTNER10', recorded: true } })
    }
    return Promise.resolve({ data: { id: 923, status: 'completed', guest_access_token: 'guest-token' } })
  })
  render(
    <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=PARTNER10', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }] } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Ref order confirmed</h1>} />
      </Routes>
    </MemoryRouter>
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 39, referral_code: 'PARTNER10' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Ref Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'ref@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
  expect(await screen.findByRole('heading', { name: 'Ref order confirmed' })).toBeInTheDocument()
  expect(promoterRefFor('direct-ref-event', 39)).toBe('PARTNER10')
  expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))).toHaveProperty('event:39')
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: 'PARTNER10' })
})

it('preserves prior accepted partner attribution when direct checkout receives an invalid ?ref=', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  saveValidatedPromoterRef({ eventId: 39, slug: 'direct-ref-event', code: 'VALID_PARTNER' })
  const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/direct-ref-event'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.reject({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
    }
    return Promise.resolve({ data: { id: 924, status: 'completed', guest_access_token: 'guest-token' } })
  })
  render(
    <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=INVALID_CODE', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }] } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Ref order confirmed</h1>} />
      </Routes>
    </MemoryRouter>
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 39, referral_code: 'INVALID_CODE' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Ref Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'ref2@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
  expect(await screen.findByRole('heading', { name: 'Ref order confirmed' })).toBeInTheDocument()
  expect(promoterRefFor('direct-ref-event', 39)).toBe('VALID_PARTNER')
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: 'VALID_PARTNER' })
})

it('carries URL ref and code through direct checkout when partner-attribution storage is unavailable', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const originalGetItem = Storage.prototype.getItem
  const originalSetItem = Storage.prototype.setItem
  const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function (key) {
    if (this === window.localStorage && key === 'hafapass_promoter_ref') {
      throw new DOMException('Blocked', 'SecurityError')
    }
    return originalGetItem.call(this, key)
  })
  const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (key, value) {
    if (this === window.localStorage && key === 'hafapass_promoter_ref') {
      throw new DOMException('Blocked', 'QuotaExceededError')
    }
    return originalSetItem.call(this, key, value)
  })
  try {
    const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url.startsWith('/events/')
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 39, event_slug: 'direct-ref-event', referral_code: 'PARTNER10', recorded: true } })
      }
      if (path === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [9] } })
      }
      return Promise.resolve({ data: { id: 925, status: 'completed', guest_access_token: 'guest-token' } })
    })
    render(
      <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?code=VIP&ref=PARTNER10', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }] } }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Ref order confirmed</h1>} />
        </Routes>
      </MemoryRouter>
    )
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'VIP' })))
    await userEvent.type(await screen.findByLabelText('Full name'), 'Storage Fault Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'nofs@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Ref order confirmed' })).toBeInTheDocument()
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ promo_code: 'VIP', referral_code: 'PARTNER10' })
  } finally {
    getItemSpy.mockRestore()
    setItemSpy.mockRestore()
  }
})

it('waits for pending URL referral validation before constructing /orders payload and preserves prior credit on explicit valid:false', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  saveValidatedPromoterRef({ eventId: 39, slug: 'direct-ref-event', code: 'ORIGINAL_PARTNER' })
  const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
  let rejectLanding
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/direct-ref-event'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return new Promise((_resolve, reject) => { rejectLanding = reject })
    }
    return Promise.resolve({ data: { id: 926, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=WRONG_PENDING', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }] } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Pending order confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 39, referral_code: 'WRONG_PENDING' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Pending Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'pending@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  // /orders waits while /partner_landings is pending
  expect(apiClient.post.mock.calls.some(([path]) => path === '/orders')).toBe(false)

  // Explicit valid:false resolves -> /orders sends ORIGINAL_PARTNER
  rejectLanding({ response: { status: 422, data: { valid: false } } })
  expect(await screen.findByRole('heading', { name: 'Pending order confirmed' })).toBeInTheDocument()
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: 'ORIGINAL_PARTNER' })
})

it('uses in-memory passive carry without reposting /partner_landings when attribution storage is blocked, and rejects forged or wrong-event router state', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
  const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
  // The validated referral remains in memory when attribution storage is blocked.
  const originalGetItem = Storage.prototype.getItem
  const originalSetItem = Storage.prototype.setItem
  const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function (key) {
    if (this === window.localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'SecurityError')
    return originalGetItem.call(this, key)
  })
  const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (key, value) {
    if (this === window.localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'QuotaExceededError')
    return originalSetItem.call(this, key, value)
  })
  try {
    saveValidatedPromoterRef({ eventId: 39, slug: 'direct-ref-event', code: 'CARRIED10', capturedAt: day29 })
    const validCarry = createPartnerRefCarry({ eventId: 39, slug: 'direct-ref-event', ref: 'CARRIED10', capturedAt: day29, validated: true })

    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/events/direct-ref-event'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockResolvedValue({ data: { id: 927, status: 'completed', guest_access_token: 'guest-token' } })

    const first = render(
      <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=CARRIED10', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }], partnerRefCarry: validCarry } }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Carried order confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )
    await userEvent.type(await screen.findByLabelText('Full name'), 'Carried Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'carried@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Carried order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
    expect(apiClient.post.mock.calls.find(([path]) => path === '/orders')[1]).toMatchObject({ referral_code: 'CARRIED10' })
    first.unmount()
  } finally {
    getItemSpy.mockRestore()
    setItemSpy.mockRestore()
  }

  // Forged same-origin router state marked validated paired with explicit invalid must NOT replace PRIOR or skip validation
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  saveValidatedPromoterRef({ eventId: 39, slug: 'direct-ref-event', code: 'PRIOR_OLDER', capturedAt: day29 })
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/direct-ref-event'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.reject({ response: { status: 422, data: { valid: false } } })
    }
    return Promise.resolve({ data: { id: 928, status: 'completed', guest_access_token: 'guest-token' } })
  })
  const forgedCarry = createPartnerRefCarry({ eventId: 39, slug: 'direct-ref-event', ref: 'FORGED_REF', validated: true })
  const second = render(
    <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=FORGED_REF', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }], partnerRefCarry: forgedCarry } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Forged rejected confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 39, referral_code: 'FORGED_REF' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Forged Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'forged@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
  expect(await screen.findByRole('heading', { name: 'Forged rejected confirmed' })).toBeInTheDocument()
  expect(apiClient.post.mock.calls.find(([path]) => path === '/orders')[1]).toMatchObject({ referral_code: 'PRIOR_OLDER' })
  expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:39'].captured_at).toBe(day29)
  second.unmount()

  // Wrong-event carry must NOT be trusted and must validate against /partner_landings
  vi.clearAllMocks(); window.sessionStorage.clear()
  const wrongEventCarry = createPartnerRefCarry({ eventId: 999, slug: 'other-event', ref: 'STOLEN10', capturedAt: day29, validated: true })
  render(
    <MemoryRouter initialEntries={[{ pathname: '/checkout/direct-ref-event', search: '?ref=STOLEN10', state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }], partnerRefCarry: wrongEventCarry } }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Rejected carry confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 39, referral_code: 'STOLEN10' })))
})

it('does not turn an expired day-31 carried history entry on direct checkout into a new landing or order attribution', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
  const dateSpy = vi.spyOn(Date, 'now').mockReturnValue(nowMs)
  try {
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:39': { code: 'EXPIRED_PARTNER', event_id: 39, captured_at: day31 },
    }))
    const event = { id: 39, slug: 'direct-ref-event', title: 'Direct Ref Event', timezone: 'Pacific/Guam', ticket_types: [{ id: 9, name: 'General', price_cents: 0 }] }
    const oldCarry = { eventId: 39, slug: 'direct-ref-event', ref: 'EXPIRED_PARTNER', capturedAt: day31, validated: true }
    apiClient.get.mockImplementation(url => {
      if (url.startsWith('/events/direct-ref-event')) return Promise.resolve({ data: event })
      return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
    })
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 39, event_slug: 'direct-ref-event', referral_code: 'EXPIRED_PARTNER', recorded: true } })
      }
      if (path === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [9] } })
      }
      return Promise.resolve({ data: { id: 929, status: 'completed', guest_access_token: 'guest-token' } })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/direct-ref-event',
        search: '?code=VIP&ref=EXPIRED_PARTNER',
        state: { event, lineItems: [{ ticket_type_id: 9, quantity: 1 }], partnerRefCarry: oldCarry },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Day 31 order confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'VIP' })))
    await userEvent.type(await screen.findByLabelText('Full name'), 'Back Button Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'day31@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Day 31 order confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ promo_code: 'VIP', referral_code: null })
  } finally {
    dateSpy.mockRestore()
  }
})

it('uses only API-confirmed event identity and exact-case aliases on direct checkout with staged line items so forged selection metadata cannot displace verified event-ID credit', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const day20 = new Date(Date.now() - 20 * 24 * 60 * 60 * 1000).toISOString()
  const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
  window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
    'event:39': { code: 'VERIFIED_PRIOR', event_id: 39, captured_at: day20 },
    'event:999': { code: 'WRONG_EVENT_CREDIT', event_id: 999, captured_at: day29 },
    'forged-alias': { code: 'HIJACKED_ALIAS', captured_at: day29 },
    'real-old': { code: 'WRONG_CASE_ALIAS', captured_at: day29 },
  }))

  const apiEvent = {
    id: 39,
    slug: 'direct-ref-event',
    title: 'Direct Ref Event',
    timezone: 'Pacific/Guam',
    previous_slugs: ['Real-Old'],
    ticket_types: [{ id: 9, name: 'General', price_cents: 0 }],
  }
  const forgedSelectionEvent = {
    id: 39,
    slug: 'direct-ref-event',
    title: 'Direct Ref Event',
    timezone: 'Pacific/Guam',
    previous_slugs: ['forged-alias', 'real-old'],
    redirected_from: 'forged-alias',
    ticket_types: [{ id: 9, name: 'General', price_cents: 0 }],
  }

  apiClient.get.mockImplementation(url => {
    if (url === '/events/direct-ref-event') return Promise.resolve({ data: apiEvent })
    return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
  })
  apiClient.post.mockResolvedValue({ data: { id: 930, status: 'completed', guest_access_token: 'guest-token' } })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/direct-ref-event',
      state: { event: forgedSelectionEvent, lineItems: [{ ticket_type_id: 9, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Identity verified confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Verified Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'verified@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  expect(await screen.findByRole('heading', { name: 'Identity verified confirmed' })).toBeInTheDocument()
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: 'VERIFIED_PRIOR' })
})

it('migrates legacy attribution on direct checkout only via exact-case API-confirmed previous_slugs', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const day15 = new Date(Date.now() - 15 * 24 * 60 * 60 * 1000).toISOString()
  const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
  window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
    'Real-Old': { code: 'EXACT_MIGRATED', captured_at: day15 },
    'real-old': { code: 'WRONG_CASE', captured_at: day29 },
    'forged-alias': { code: 'FORGED_CREDIT', captured_at: day29 },
  }))

  const apiEvent = {
    id: 39,
    slug: 'direct-ref-event',
    title: 'Direct Ref Event',
    timezone: 'Pacific/Guam',
    previous_slugs: ['Real-Old'],
    ticket_types: [{ id: 9, name: 'General', price_cents: 0 }],
  }
  const stagedEvent = {
    id: 39,
    slug: 'direct-ref-event',
    title: 'Direct Ref Event',
    timezone: 'Pacific/Guam',
    previous_slugs: ['forged-alias', 'real-old'],
    ticket_types: [{ id: 9, name: 'General', price_cents: 0 }],
  }

  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/direct-ref-event'
      ? apiEvent
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockResolvedValue({ data: { id: 931, status: 'completed', guest_access_token: 'guest-token' } })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/direct-ref-event',
      state: { event: stagedEvent, lineItems: [{ ticket_type_id: 9, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Exact alias confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Alias Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'alias@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  expect(await screen.findByRole('heading', { name: 'Exact alias confirmed' })).toBeInTheDocument()
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: 'EXACT_MIGRATED' })
})

it('blocks checkout ensureValidation from turning a day-31 carried ref into a fresh landing when API event identity is unresolved', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
  const dateSpy = vi.spyOn(Date, 'now').mockReturnValue(nowMs)
  try {
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'OLD', event_id: 9, captured_at: day31 },
    }))
    const event = catalogOnlyCopaEvent()
    const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD', capturedAt: day31, validated: true }
    // Every read of the event fails, so identity can never be confirmed. A catalog-only
    // cart has no ticket sync gate, which leaves the order itself to prove fail-closed credit.
    apiClient.get.mockImplementation(url => {
      if (url.startsWith('/events/copa')) return Promise.reject({ response: { status: 503 } })
      return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
    })
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      }
      return Promise.resolve({ data: { id: 932, status: 'completed', guest_access_token: 'guest-token' } })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?ref=OLD',
        state: { event, lineItems: [], catalogSelections: { 90: { quantity: 1 } }, partnerRefCarry: oldCarry },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Unresolved carry confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await userEvent.type(await screen.findByLabelText('Full name'), 'Unresolved Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'unresolved@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Place order/ }))

    expect(await screen.findByRole('heading', { name: 'Unresolved carry confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ referral_code: null })
  } finally {
    dateSpy.mockRestore()
  }
})

it('stops checkout before /orders and redirects for buyer reselection when API-confirmed event ID 9 mismatches same-slug local selection event ID 88', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const day20 = new Date(Date.now() - 20 * 24 * 60 * 60 * 1000).toISOString()
  const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
  window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
    'event:9': { code: 'EVENT9_PRIOR', event_id: 9, captured_at: day20 },
    'event:88': { code: 'EVENT88_WRONG', event_id: 88, captured_at: day29 },
  }))

  let resolveIdentity
  const apiEvent = {
    id: 9,
    slug: 'copa',
    title: 'Real Copa Event 9',
    timezone: 'Pacific/Guam',
    ticket_types: [{ id: 101, name: 'Real GA', price_cents: 0 }],
  }
  const forgedSelectionEvent = {
    id: 88,
    slug: 'copa',
    title: 'Forged Copa Event 88',
    timezone: 'Pacific/Guam',
    ticket_types: [{ id: 881, name: 'Forged GA', price_cents: 0 }],
    catalog_items: [{ id: 90, name: 'Free sticker', kind: 'merchandise', price_cents: 0, quantity_remaining: 10 }],
  }
  const ReselectProbe = () => {
    const loc = useLocation()
    return <p data-testid="reselect-dest">{loc.pathname}{loc.search}</p>
  }

  let identityRequested = false
  apiClient.get.mockImplementation(url => {
    if (url.startsWith('/events/copa')) {
      identityRequested = true
      return new Promise(resolve => { resolveIdentity = resolve })
    }
    return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
  })
  apiClient.post.mockResolvedValue({ data: { id: 933, status: 'completed', guest_access_token: 'guest-token' } })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?code=VIP',
      state: { event: forgedSelectionEvent, lineItems: [], catalogSelections: { 90: { quantity: 1 } } },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/events/:slug" element={<ReselectProbe />} />
        <Route path="/orders/:id/confirmation" element={<h1>Must not confirm mismatched event</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Mismatch Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'mismatch@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Place order/ }))

  // Submit is now awaiting the identity lookup; resolve it to real event 9.
  await waitFor(() => expect(identityRequested).toBe(true))
  resolveIdentity({ data: apiEvent })

  expect(await screen.findByTestId('reselect-dest')).toHaveTextContent('/events/copa?code=VIP')
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
  expect(screen.queryByRole('heading', { name: 'Must not confirm mismatched event' })).not.toBeInTheDocument()
  expect(promoterRefFor({ slug: 'copa', eventId: 9 })).toBe('EVENT9_PRIOR')

  // Also verify immediate redirect before submit when GET /events/copa confirms event 9 ahead of buyer submission
  apiClient.post.mockClear()
  apiClient.get.mockImplementation(url => {
    if (url.startsWith('/events/copa')) return Promise.resolve({ data: apiEvent })
    return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
  })
  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?code=VIP',
      state: { event: forgedSelectionEvent, lineItems: [{ ticket_type_id: 881, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/events/:slug" element={<p data-testid="reselect-immediate">Reselect event 9</p>} />
        <Route path="/orders/:id/confirmation" element={<h1>Must not confirm immediate mismatch</h1>} />
      </Routes>
    </MemoryRouter>,
  )
  expect(await screen.findByTestId('reselect-immediate')).toHaveTextContent('Reselect event 9')
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
})

it('does not post a stale /partner_landings or /orders when route ref changes from OLD to NEW while checkout submit awaits OLD', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  let resolveOld
  let resolveNew
  let navigateFn
  const NavHelper = () => {
    navigateFn = useNavigate()
    return null
  }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation((path, body) => {
    if (path === '/partner_landings') {
      if (body.referral_code === 'OLD') return new Promise(resolve => { resolveOld = resolve })
      if (body.referral_code === 'NEW') return new Promise(resolve => { resolveNew = resolve })
    }
    return Promise.resolve({ data: { id: 934, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <NavHelper />
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Order confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'OLD' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Race Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'race@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  // Change route to ?ref=NEW while OLD submit is awaiting validation
  navigateFn('/checkout/copa?ref=NEW', { state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] } })
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'NEW' })))

  // Resolve OLD first, then NEW
  resolveOld({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
  await new Promise(resolve => setTimeout(resolve, 20))
  resolveNew({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'NEW', recorded: true } })
  await new Promise(resolve => setTimeout(resolve, 20))

  const landingCalls = apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')
  expect(landingCalls.filter(([, body]) => body.referral_code === 'OLD')).toHaveLength(1)
  expect(landingCalls.filter(([, body]) => body.referral_code === 'NEW')).toHaveLength(1)
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
})

it('does not revalidate a fresh tagged internal carry by slug after a failed identity lookup on checkout', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
  window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
    'event:9': { code: 'CARRIED10', event_id: 9, captured_at: day10 },
  }))
  const event = catalogOnlyCopaEvent()
  const freshCarry = { eventId: 9, slug: 'copa', ref: 'CARRIED10', capturedAt: day10, validated: true }
  // Every read of the event fails, so identity can never be confirmed (see the day-31 test above).
  apiClient.get.mockImplementation(url => {
    if (url.startsWith('/events/copa')) return Promise.reject({ response: { status: 503 } })
    return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
  })
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'CARRIED10', recorded: true } })
    }
    return Promise.resolve({ data: { id: 935, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=CARRIED10',
      state: { event, lineItems: [], catalogSelections: { 90: { quantity: 1 } }, partnerRefCarry: freshCarry },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Failed identity lookup confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Failed Lookup Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'failed-lookup@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Place order/ }))

  expect(await screen.findByRole('heading', { name: 'Failed identity lookup confirmed' })).toBeInTheDocument()
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ referral_code: null })
  expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9'].captured_at).toBe(day10)
})

it('blocks a ticket checkout from creating an order while every event read fails', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => {
    if (url.startsWith('/events/copa')) return Promise.reject({ response: { status: 503 } })
    return Promise.resolve({ data: { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 } })
  })
  apiClient.post.mockResolvedValue({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'P10', recorded: true } })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=P10',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Should not confirm</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Outage Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'outage@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  expect(await screen.findByRole('alert')).toBeInTheDocument()
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
  expect(screen.queryByRole('heading', { name: 'Should not confirm' })).not.toBeInTheDocument()
})

it('confirms event identity from the event read when checkout starts with line items and no seeded event', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 39, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url.startsWith('/events/copa')
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.resolve({ data: { valid: true, event_id: 39, event_slug: 'copa', referral_code: 'P10', recorded: true } })
    }
    return Promise.resolve({ data: { id: 940, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=P10',
      state: { lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Event read confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ referral_code: 'P10' })))
  const landing = apiClient.post.mock.calls.find(([path]) => path === '/partner_landings')[1]
  expect(landing).toMatchObject({ event_id: 39, referral_code: 'P10' })
  expect(landing).not.toHaveProperty('event_slug')
  // The event read that loaded the page is the identity read: no second GET for it.
  expect(apiClient.get.mock.calls.filter(([url]) => url.startsWith('/events/copa'))).toHaveLength(1)
})

it('keeps existing prior same-event credit in /orders when /partner_landings fails with 5xx/transport error while preserving old-API 404/bare 422 fallback', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const day10 = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString()
  saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR_SAFE', capturedAt: day10 })
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.reject({ response: { status: 503, data: { error: 'Service Unavailable' } } })
    }
    return Promise.resolve({ data: { id: 936, status: 'completed', guest_access_token: 'guest-token' } })
  })

  const first = render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=FAILED_CANDIDATE',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>5xx preserved prior</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'FAILED_CANDIDATE' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Resilient Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'resilient@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  expect(await screen.findByRole('heading', { name: '5xx preserved prior' })).toBeInTheDocument()
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'PRIOR_SAFE' })
  first.unmount()

  // Old-API 404 fallback still carries the URL candidate
  vi.clearAllMocks(); window.sessionStorage.clear()
  apiClient.post.mockImplementation(path => {
    if (path === '/partner_landings') {
      return Promise.reject({ response: { status: 404, data: { error: 'Not Found' } } })
    }
    return Promise.resolve({ data: { id: 937, status: 'completed', guest_access_token: 'guest-token' } })
  })
  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=LEGACY_404',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>404 fallback confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'LEGACY_404' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Legacy Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'legacy@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  expect(await screen.findByRole('heading', { name: '404 fallback confirmed' })).toBeInTheDocument()
  const legacyOrderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(legacyOrderCall[1]).toMatchObject({ event_id: 9, referral_code: 'LEGACY_404' })
})

it('uses newer cross-tab validated credit on checkout submit while an older validated carried ref is open, while preserving original attempt recovery payload/key', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const t0 = new Date(Date.now() - 10 * 60 * 1000).toISOString()
  const t5 = new Date(Date.now() - 5 * 60 * 1000).toISOString()
  saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'TAB1_OLD', capturedAt: t0 })
  const tab1Carry = createPartnerRefCarry({ eventId: 9, slug: 'copa', ref: 'TAB1_OLD', capturedAt: t0, validated: true })
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }

  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockResolvedValue({ data: { id: 938, status: 'completed', guest_access_token: 'guest-token' } })

  const first = render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=TAB1_OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }], partnerRefCarry: tab1Carry },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Cross-tab newer credit confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await userEvent.type(await screen.findByLabelText('Full name'), 'Tab1 Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'tab1@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))

  // Another tab validates a newer partner for the same event before Tab 1 submits
  window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
    'event:9': { code: 'TAB2_NEWER', event_id: 9, captured_at: t5 },
  }))

  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
  expect(await screen.findByRole('heading', { name: 'Cross-tab newer credit confirmed' })).toBeInTheDocument()
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
  const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'TAB2_NEWER' })
  first.unmount()

  // Original saved attempt recovery still replays its exact original payload & checkout_key with zero landings
  vi.clearAllMocks(); window.sessionStorage.clear()
  const originalPayload = {
    event_id: 9,
    buyer_name: 'Recovery Buyer',
    buyer_email: 'recover@example.invalid',
    line_items: [{ ticket_type_id: 1, quantity: 1 }],
    expected_total_cents: 0,
    referral_code: 'TAB1_OLD',
    terms_accepted: true,
    terms_version: 'buyer-v1',
  }
  const savedAttempt = orderAccess.prepareCheckoutAttempt('copa', originalPayload)
  apiClient.post.mockImplementation(path => {
    if (path === '/orders') return Promise.resolve({ data: { id: 939, status: 'pending', guest_access_token: 'tok-939' } })
    if (path === '/orders/939/payment_resume') return Promise.resolve({ data: { id: 939, status: 'completed', client_secret: null } })
    return Promise.resolve({ data: {} })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=TAB1_OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }], partnerRefCarry: tab1Carry },
    }]}>
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Recovered original attempt</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  expect(await screen.findByRole('heading', { name: 'Recovered original attempt' })).toBeInTheDocument()
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(0)
  const recoveredOrderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
  expect(recoveredOrderCall[1]).toEqual(savedAttempt.payload)
  expect(recoveredOrderCall[1].checkout_key).toBe(savedAttempt.payload.checkout_key)
  expect(recoveredOrderCall[1].referral_code).toBe('TAB1_OLD')
})

it('isolates stale OLD checkout submit across OLD -> NEW -> back history navigation and lets active buyer submit independently', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  const oldLandingRequests = []
  let resolveNewLanding
  let navigateFn
  const NavHelper = () => {
    navigateFn = useNavigate()
    return null
  }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation((path, body) => {
    if (path === '/partner_landings') {
      if (body.referral_code === 'OLD') {
        return new Promise((resolve, reject) => { oldLandingRequests.push({ resolve, reject }) })
      }
      if (body.referral_code === 'NEW') {
        return new Promise(resolve => { resolveNewLanding = resolve })
      }
    }
    return Promise.resolve({ data: { id: 940, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <NavHelper />
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Back navigation confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(oldLandingRequests).toHaveLength(1))
  await userEvent.type(await screen.findByLabelText('Full name'), 'History Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'history@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  // Navigate to ?ref=NEW, then back via browser history (reusing entry key) while OLD #1 is still pending
  await act(async () => {
    navigateFn('/checkout/copa?ref=NEW', { state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] } })
  })
  await waitFor(() => expect(resolveNewLanding).toBeTypeOf('function'))

  await act(async () => {
    navigateFn(-1)
  })
  await waitFor(() => expect(oldLandingRequests).toHaveLength(2))

  // Original OLD #1 returns explicit valid:false while the new OLD #2 visit is pending
  await act(async () => {
    oldLandingRequests[0].reject({ response: { status: 422, data: { valid: false, error: 'Invalid partner' } } })
    await Promise.resolve()
  })
  await new Promise(resolve => setTimeout(resolve, 20))

  // Stale submit must NOT post /orders with OLD while the new visit is pending, and button must be enabled
  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
  const submitButton = screen.getByRole('button', { name: /Get free tickets/ })
  expect(submitButton).toBeEnabled()

  // Active buyer submits independently on the current visit; OLD #2 rejects with explicit valid:false
  await userEvent.click(submitButton)
  await act(async () => {
    oldLandingRequests[1].reject({ response: { status: 422, data: { valid: false, error: 'Invalid partner' } } })
    await Promise.resolve()
  })

  expect(await screen.findByRole('heading', { name: 'Back navigation confirmed' })).toBeInTheDocument()
  const orderCalls = apiClient.post.mock.calls.filter(([path]) => path === '/orders')
  expect(orderCalls).toHaveLength(1)
  expect(orderCalls[0][1]).toMatchObject({ event_id: 9, referral_code: null })
})

it('re-enables checkout submit when remaining on ref=NEW after navigating away from a pending ref=OLD submit', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  let rejectOld
  let resolveNew
  let navigateFn
  const NavHelper = () => {
    navigateFn = useNavigate()
    return null
  }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation((path, body) => {
    if (path === '/partner_landings') {
      if (body.referral_code === 'OLD') return new Promise((_resolve, reject) => { rejectOld = reject })
      if (body.referral_code === 'NEW') return new Promise(resolve => { resolveNew = resolve })
    }
    return Promise.resolve({ data: { id: 941, status: 'completed', guest_access_token: 'guest-token' } })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?ref=OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <NavHelper />
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Remaining on NEW confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(rejectOld).toBeTypeOf('function'))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Stay New Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'staynew@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

  // Navigate to ?ref=NEW and remain there while both settlements finish
  await act(async () => {
    navigateFn('/checkout/copa?ref=NEW', { state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] } })
  })
  await waitFor(() => expect(resolveNew).toBeTypeOf('function'))

  await act(async () => {
    rejectOld({ response: { status: 422, data: { valid: false } } })
    resolveNew({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'NEW', recorded: true } })
    await Promise.resolve()
  })

  expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)
  const submitButton = screen.getByRole('button', { name: /Get free tickets/ })
  expect(submitButton).toBeEnabled()

  await userEvent.click(submitButton)
  expect(await screen.findByRole('heading', { name: 'Remaining on NEW confirmed' })).toBeInTheDocument()
  const orderCalls = apiClient.post.mock.calls.filter(([path]) => path === '/orders')
  expect(orderCalls).toHaveLength(1)
  expect(orderCalls[0][1]).toMatchObject({ event_id: 9, referral_code: 'NEW' })
})

it('preserves original saved attempt key/ref/code and recovery behavior without clearing in-flight attempt across OLD -> NEW -> back history navigation', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 1000, service_fee_cents: 0, all_in_price_cents: 1000 }] }
  const orderRequests = []
  let navigateFn
  const NavHelper = () => {
    navigateFn = useNavigate()
    return null
  }
  apiClient.get.mockImplementation(url => Promise.resolve({
    data: url.split('?')[0] === '/events/copa'
      ? event
      : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '0', service_fee_flat_cents: 0 },
  }))
  apiClient.post.mockImplementation((path, body) => {
    if (path === '/partner_landings') {
      return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: body.referral_code, recorded: true } })
    }
    if (path === '/promo_codes/validate') {
      return Promise.resolve({ data: { valid: true, code: 'VIP', promo_code_id: 77, kind: 'promo', discount_cents: 200, description: null, ticket_type_ids: [1] } })
    }
    if (path === '/orders') {
      return new Promise((resolve, reject) => { orderRequests.push({ body, resolve, reject }) })
    }
    if (path === '/orders/942/payment_resume') {
      return Promise.resolve({
        data: {
          id: 942,
          status: 'pending',
          client_secret: 'cs_942',
          stripe_publishable_key: 'pk_test_942',
          buyer_name: 'Persisted Buyer',
          buyer_email: 'persisted@example.invalid',
          total_cents: 800,
          subtotal_cents: 1000,
          service_fee_cents: 0,
          discount_cents: 200,
          event,
          order_items: [{ id: 1, ticket_type_id: 1, name: 'General', quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000, fee_cents: 0 }],
        },
      })
    }
    return Promise.resolve({ data: {} })
  })

  render(
    <MemoryRouter initialEntries={[{
      pathname: '/checkout/copa',
      search: '?code=VIP&ref=OLD',
      state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
    }]}>
      <NavHelper />
      <Routes>
        <Route path="/checkout/:slug" element={<CheckoutPage />} />
        <Route path="/orders/:id/confirmation" element={<h1>Recovered paid confirmed</h1>} />
      </Routes>
    </MemoryRouter>,
  )

  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'OLD' })))
  await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'VIP' })))
  await userEvent.type(await screen.findByLabelText('Full name'), 'Persisted Buyer')
  await userEvent.type(screen.getByLabelText('Email address'), 'persisted@example.invalid')
  await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
  await userEvent.click(screen.getByRole('button', { name: /Continue to payment/ }))

  await waitFor(() => expect(orderRequests).toHaveLength(1))
  const persistedAttempt = orderAccess.getCheckoutAttempt('copa')
  expect(persistedAttempt).toBeTruthy()
  const originalKey = persistedAttempt.payload.checkout_key
  expect(persistedAttempt.payload).toMatchObject({ referral_code: 'OLD', promo_code: 'VIP', promo_code_id: 77 })

  // Navigate to ?ref=NEW and back via browser history while original /orders POST #1 is still in-flight
  await act(async () => {
    navigateFn('/checkout/copa?code=VIP&ref=NEW', { state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] } })
  })
  await waitFor(() => expect(orderRequests).toHaveLength(2))

  await act(async () => {
    navigateFn(-1)
  })
  await waitFor(() => expect(orderRequests).toHaveLength(3))

  // Stale POST #1 returns a definitive rejection: must NOT clear the active persisted attempt!
  await act(async () => {
    orderRequests[0].reject({ response: { status: 422, data: { checkout_recovery_required: false, error: 'Stale reject' } } })
    await Promise.resolve()
  })
  expect(orderAccess.getCheckoutAttempt('copa')?.payload?.checkout_key).toBe(originalKey)

  // Active recovery POST #3 succeeds with the exact same checkout_key/ref/code -> transitions to payment with controls enabled
  await act(async () => {
    orderRequests[2].resolve({ data: { id: 942, status: 'pending', guest_access_token: 'tok-942' } })
    await Promise.resolve()
  })

  expect(await screen.findByText('Payment form')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Cancel checkout and edit details' })).toBeEnabled()
  for (const req of orderRequests) {
    expect(req.body.checkout_key).toBe(originalKey)
    expect(req.body.referral_code).toBe('OLD')
    expect(req.body.promo_code).toBe('VIP')
  }
})

it('does not let an older in-flight TAB1_OLD landing overwrite newer cross-tab TAB2_NEWER credit on mounted checkout submit', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  let nowMs = Date.parse('2026-12-04T10:00:00.000Z')
  const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
  try {
    const t5Ms = nowMs + 5_000
    const t5 = new Date(t5Ms).toISOString()
    const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
    let resolveTab1Old

    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/events/copa'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation((path, body) => {
      if (path === '/partner_landings' && body.referral_code === 'TAB1_OLD') {
        return new Promise(resolve => { resolveTab1Old = resolve })
      }
      return Promise.resolve({ data: { id: 943, status: 'completed', guest_access_token: 'guest-token' } })
    })

    const view = render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?ref=TAB1_OLD',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Cross-tab in-flight confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await waitFor(() => expect(resolveTab1Old).toBeTypeOf('function'))
    await userEvent.type(await screen.findByLabelText('Full name'), 'CrossTab Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'crosstab@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))

    // Another tab validates TAB2_NEWER at T5 > T1 and persists it to shared attribution storage
    nowMs = t5Ms
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'TAB2_NEWER', event_id: 9, captured_at: t5 },
    }))

    // Older in-flight TAB1_OLD settles after TAB2_NEWER was persisted
    nowMs = t5Ms + 1_000
    await act(async () => {
      resolveTab1Old({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TAB1_OLD', recorded: true } })
      await Promise.resolve()
    })

    // Persisted credit must remain TAB2_NEWER with its exact original timestamp
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
      code: 'TAB2_NEWER',
      event_id: 9,
      captured_at: t5,
    })

    // Immediate /orders submit must send TAB2_NEWER without re-posting /partner_landings
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Cross-tab in-flight confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(1)
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'TAB2_NEWER' })
    view.unmount()

    // Original saved attempt recovery payload & key still replay untouched even when TAB2_NEWER is in attribution storage
    vi.clearAllMocks(); window.sessionStorage.clear()
    const originalPayload = {
      event_id: 9,
      buyer_name: 'Recovery Buyer',
      buyer_email: 'recover@example.invalid',
      line_items: [{ ticket_type_id: 1, quantity: 1 }],
      expected_total_cents: 0,
      referral_code: 'TAB1_OLD',
      promo_code: 'VIP',
      terms_accepted: true,
      terms_version: 'buyer-v1',
    }
    const savedAttempt = orderAccess.prepareCheckoutAttempt('copa', originalPayload)
    apiClient.post.mockImplementation(path => {
      if (path === '/orders') return Promise.resolve({ data: { id: 944, status: 'pending', guest_access_token: 'tok-944' } })
      if (path === '/orders/944/payment_resume') return Promise.resolve({ data: { id: 944, status: 'completed', client_secret: null } })
      return Promise.resolve({ data: {} })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?code=VIP&ref=TAB1_OLD',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Cross-tab recovery intact</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByRole('heading', { name: 'Cross-tab recovery intact' })).toBeInTheDocument()
    const recoveredOrderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(recoveredOrderCall[1]).toEqual(savedAttempt.payload)
    expect(recoveredOrderCall[1].checkout_key).toBe(savedAttempt.payload.checkout_key)
    expect(recoveredOrderCall[1].referral_code).toBe('TAB1_OLD')
    expect(recoveredOrderCall[1].promo_code).toBe('VIP')
  } finally {
    dateSpy.mockRestore()
  }
})

it('preserves a same-millisecond cross-tab NEWER winner on direct checkout while allowing genuine fresh valid same-event refs', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const fixedMs = Date.parse('2026-12-04T16:00:00.000Z')
  const fixedIso = new Date(fixedMs).toISOString()
  const dateSpy = vi.spyOn(Date, 'now').mockReturnValue(fixedMs)
  try {
    const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
    let resolveOld

    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url.split('?')[0] === '/events/copa'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation((path, body) => {
      if (path === '/partner_landings' && body.referral_code === 'OLD') {
        return new Promise(resolve => { resolveOld = resolve })
      }
      if (path === '/promo_codes/validate') {
        return Promise.resolve({ data: { valid: true, code: 'VIP', promo_code_id: 77, kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [1] } })
      }
      return Promise.resolve({ data: { id: 945, status: 'completed', guest_access_token: 'guest-token' } })
    })

    const first = render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?code=VIP&ref=OLD',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Same-ms tie confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await waitFor(() => expect(resolveOld).toBeTypeOf('function'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/promo_codes/validate', expect.objectContaining({ code: 'VIP' })))
    await userEvent.type(await screen.findByLabelText('Full name'), 'Tie Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'tie@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))

    // Second tab persists NEWER for event 9 after OLD started, with the exact same captured timestamp.
    window.localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'NEWER', event_id: 9, captured_at: fixedIso },
    }))

    await act(async () => {
      resolveOld({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      await Promise.resolve()
    })

    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
      code: 'NEWER',
      event_id: 9,
      captured_at: fixedIso,
    })

    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))
    expect(await screen.findByRole('heading', { name: 'Same-ms tie confirmed' })).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/partner_landings')).toHaveLength(1)
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'NEWER', promo_code: 'VIP' })
    first.unmount()

    // Genuine fresh valid same-event reference arriving after PRIOR was already persisted at the same ms still wins.
    vi.clearAllMocks(); window.sessionStorage.clear(); resetMemoryAttribution()
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/events/copa'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') {
        return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'FRESH_NEXT', recorded: true } })
      }
      return Promise.resolve({ data: { id: 946, status: 'completed', guest_access_token: 'guest-token' } })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?ref=FRESH_NEXT',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Same-ms fresh confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({
      event_id: 9,
      referral_code: 'FRESH_NEXT',
    })))
    await userEvent.type(await screen.findByLabelText('Full name'), 'Fresh Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'fresh@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Same-ms fresh confirmed' })).toBeInTheDocument()
    expect(JSON.parse(window.localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
      code: 'FRESH_NEXT',
      event_id: 9,
      captured_at: fixedIso,
    })
    expect(apiClient.post.mock.calls.find(([path]) => path === '/orders')[1]).toMatchObject({
      event_id: 9,
      referral_code: 'FRESH_NEXT',
    })
  } finally {
    dateSpy.mockRestore()
  }
})

it('bounds hung /partner_landings on checkout submit and falls through to resolvePromoterRef without stalling', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR_GOOD' })

  const scheduledWaitTimers = []
  const originalSetTimeout = window.setTimeout.bind(window)
  const setTimeoutSpy = vi.spyOn(window, 'setTimeout').mockImplementation((fn, delay, ...args) => {
    if (delay === PARTNER_REF_SUBMIT_WAIT_MS) {
      let fired = false
      const handle = {
        trigger: () => {
          if (fired) return
          fired = true
          fn(...args)
        },
        cancelled: false,
      }
      scheduledWaitTimers.push(handle)
      return handle
    }
    return originalSetTimeout(fn, delay, ...args)
  })
  const originalClearTimeout = window.clearTimeout.bind(window)
  const clearTimeoutSpy = vi.spyOn(window, 'clearTimeout').mockImplementation(handle => {
    if (handle && typeof handle === 'object' && 'cancelled' in handle) {
      handle.cancelled = true
      return
    }
    originalClearTimeout(handle)
  })

  try {
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/events/copa'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') return new Promise(() => {})
      return Promise.resolve({ data: { id: 947, status: 'completed', guest_access_token: 'guest-token' } })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?ref=SLOW_CANDIDATE',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Timed-out ref confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({
      event_id: 9,
      referral_code: 'SLOW_CANDIDATE',
    })))
    await userEvent.type(await screen.findByLabelText('Full name'), 'Slow Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'slow@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

    await waitFor(() => expect(scheduledWaitTimers).toHaveLength(1))
    expect(apiClient.post.mock.calls.filter(([path]) => path === '/orders')).toHaveLength(0)

    await act(async () => {
      scheduledWaitTimers[0].trigger()
    })

    expect(await screen.findByRole('heading', { name: 'Timed-out ref confirmed' })).toBeInTheDocument()
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'PRIOR_GOOD' })
  } finally {
    setTimeoutSpy.mockRestore()
    clearTimeoutSpy.mockRestore()
  }
})

it('does not silently no-op when ensureRefValidation returns null on a live checkout submit', async () => {
  vi.clearAllMocks(); window.sessionStorage.clear(); window.localStorage.clear(); resetMemoryAttribution()
  const actualHookModule = await vi.importActual('../hooks/usePartnerRefValidation')
  const event = { id: 9, slug: 'copa', title: 'Copa', timezone: 'Pacific/Guam', ticket_types: [{ id: 1, name: 'General', price_cents: 0 }] }
  const ensureValidationNull = vi.fn().mockResolvedValue(null)
  usePartnerRefValidation.mockImplementation((...args) => {
    const result = actualHookModule.default(...args)
    return {
      ...result,
      getLatestValidation: () => null,
      ensureValidation: ensureValidationNull,
    }
  })

  try {
    apiClient.get.mockImplementation(url => Promise.resolve({
      data: url === '/events/copa'
        ? event
        : { payment_mode: 'live', buyer_terms_version: 'buyer-v1', service_fee_percent: '3.0', service_fee_flat_cents: 0 },
    }))
    apiClient.post.mockImplementation(path => {
      if (path === '/partner_landings') return new Promise(() => {})
      return Promise.resolve({ data: { id: 948, status: 'completed', guest_access_token: 'guest-token' } })
    })

    render(
      <MemoryRouter initialEntries={[{
        pathname: '/checkout/copa',
        search: '?ref=LIVE_NULL_REF',
        state: { event, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
      }]}>
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<h1>Live null fallback confirmed</h1>} />
        </Routes>
      </MemoryRouter>,
    )

    await userEvent.type(await screen.findByLabelText('Full name'), 'Live Buyer')
    await userEvent.type(screen.getByLabelText('Email address'), 'live@example.invalid')
    await userEvent.click(screen.getByRole('checkbox', { name: /I agree to/ }))
    await userEvent.click(screen.getByRole('button', { name: /Get free tickets/ }))

    expect(await screen.findByRole('heading', { name: 'Live null fallback confirmed' })).toBeInTheDocument()
    expect(ensureValidationNull).toHaveBeenCalledTimes(1)
    const orderCall = apiClient.post.mock.calls.find(([path]) => path === '/orders')
    expect(orderCall[1]).toMatchObject({ event_id: 9, referral_code: 'LIVE_NULL_REF' })
  } finally {
    usePartnerRefValidation.mockImplementation((...args) => actualHookModule.default(...args))
  }
})
