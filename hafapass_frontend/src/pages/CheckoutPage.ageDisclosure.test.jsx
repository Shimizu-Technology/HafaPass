import { StrictMode } from 'react'
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { act, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation, useNavigate } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import i18next from 'i18next'
import { I18nextProvider } from 'react-i18next'
import en from '../locales/en.json'
import { configureEnabledLanguages, setActiveLanguage } from '../utils/locale'
import CheckoutPage from './CheckoutPage'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import { resetMemoryAttribution } from '../utils/marketplaceAttribution'
import apiClient from '../api/client'
import { getCheckoutAttempt } from '../utils/orderAccess'

vi.mock('../api/client', async importOriginal => ({
  ...(await importOriginal()),
  default: { get: vi.fn(), post: vi.fn() },
}))

vi.mock('../utils/demoMode', () => ({
  isClerkEnabled: () => false,
}))

vi.mock('../utils/supportContact', () => ({
  useSupportContact: () => ({
    email: 'support@shimizu-technology.com',
    mailto: () => 'mailto:support@shimizu-technology.com',
    phone: null,
    tel: null,
  }),
}))

function buildMixedPassEvent({
  minAge = 21,
  ruleVersion = 1,
  disclosureVersion = 'age-photo-id-v1',
  noRefund = false,
} = {}) {
  const badge = `${minAge}+ · photo ID required`
  return {
    id: 50,
    slug: 'guam-music-weekend',
    title: 'Guam Music Weekend',
    timezone: 'Pacific/Guam',
    starts_at: '2026-12-12T08:00:00Z',
    venue_name: 'Ypao Beach',
    age_restriction: 'all_ages',
    fee_policy: 'buyer_pays',
    buyer_fee_percent: 100,
    seller: { seller_name: 'Island Events', ticketing_service: 'HåfaPass' },
    age_disclosure: {
      disclosure_version: disclosureVersion,
      no_refund_disclosed: noRefund,
      event_rule: null,
      copy: {
        heading: 'Age requirement & photo ID',
        photo_id_notice: 'Valid government-issued photo ID is required at the door.',
        no_refund_notice: noRefund
          ? 'Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.'
          : null,
        checkbox_label_18: noRefund
          ? 'I confirm everyone on this order meets the 18+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.'
          : 'I confirm everyone on this order meets the 18+ age rule and must bring valid photo ID.',
        checkbox_label_21: noRefund
          ? 'I confirm everyone on this order meets the 21+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.'
          : 'I confirm everyone on this order meets the 21+ age rule and must bring valid photo ID.',
        checkbox_label_mixed: 'I confirm everyone meets each listed age requirement.',
      },
      entries: [
        {
          selling_ticket_type_id: 77,
          selling_ticket_type_name: '2-Night Mixed Pass',
          admission_event_id: 52,
          admission_event_title: 'Night 2: Late Lounge',
          admission_starts_at: '2026-12-13T10:00:00Z',
          is_pass_night: true,
          min_age: minAge,
          rule_version: ruleVersion,
          timezone: 'Pacific/Guam',
          disclosure_version: disclosureVersion,
          no_refund_disclosed: noRefund,
          badge,
        },
      ],
    },
    ticket_types: [
      {
        id: 77,
        name: '2-Night Mixed Pass',
        price_cents: 0,
        current_price_cents: 0,
        all_in_price_cents: 0,
        service_fee_cents: 0,
        quantity_remaining: 20,
        on_sale: true,
        is_pass: true,
        admissions_per_night: 1,
        included_events: [
          { id: 51, title: 'Night 1: Family Opening', starts_at: '2026-12-12T08:00:00Z', timezone: 'Pacific/Guam', age_disclosure: null },
          { id: 52, title: 'Night 2: Late Lounge', starts_at: '2026-12-13T10:00:00Z', timezone: 'Pacific/Guam', age_disclosure: { min_age: minAge, badge } },
        ],
      },
      {
        id: 78,
        name: 'Night 1 All-Ages Only',
        price_cents: 0,
        current_price_cents: 0,
        all_in_price_cents: 0,
        service_fee_cents: 0,
        quantity_remaining: 20,
        on_sale: true,
        is_pass: false,
      },
    ],
    catalog_items: [
      { id: 90, name: 'Event T-Shirt', kind: 'merchandise', price_cents: 2500, quantity_remaining: 10 },
    ],
  }
}

function buildEventWithPausedPass() {
  const event = buildMixedPassEvent()
  event.age_disclosure.entries = []
  event.ticket_types[0] = {
    ...event.ticket_types[0],
    on_sale: false,
    included_events: event.ticket_types[0].included_events.slice(0, 1),
    sale_unavailable_reason: 'ticket_selection_unavailable',
  }
  return event
}

const configResponse = {
  payment_mode: 'simulate',
  buyer_terms_version: '2026-10-24',
  service_fee_percent: '5',
  service_fee_flat_cents: 0,
  processing_fee_bearer: 'organizer',
}

function renderCheckout({ event, lineItems, catalogSelections, search = '', strict = false }) {
  const checkout = (
    <HelmetProvider>
      <MemoryRouter
        initialEntries={[
          {
            pathname: `/checkout/${event.slug}`,
            search,
            state: { event, lineItems, catalogSelections },
          },
        ]}
      >
        <Routes>
          <Route path="/checkout/:slug" element={<CheckoutPage />} />
          <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
          <Route path="/events/:slug" element={<div>Event Page</div>} />
        </Routes>
      </MemoryRouter>
    </HelmetProvider>
  )
  return render(strict ? <StrictMode>{checkout}</StrictMode> : checkout)
}

describe('CheckoutPage age disclosure (p1.05)', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    window.localStorage.clear()
    resetMemoryAttribution()
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: buildMixedPassEvent() })
    })
  })

  afterEach(() => {
    configureEnabledLanguages('en')
    setActiveLanguage('en')
  })

  it('stops a mixed cart when the validated event marks the selected pass unavailable', async () => {
    const event = buildMixedPassEvent()
    apiClient.get.mockImplementation(async url => ({
      data: url === '/config' ? configResponse : buildEventWithPausedPass(),
    }))
    renderCheckout({
      event,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }, { ticket_type_id: 78, quantity: 1 }],
      search: '?ref=SCHOOL&code=FAMILY',
    })

    expect(await screen.findByRole('alert')).toHaveTextContent('A selected ticket option is currently unavailable.')
    expect(screen.getByRole('link', { name: 'Back to event' })).toHaveAttribute(
      'href', '/events/guam-music-weekend?code=FAMILY&ref=SCHOOL',
    )
    expect(screen.queryByRole('button', { name: /Place Order|Get Free Tickets/i })).not.toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalledWith('/orders', expect.anything())
  })

  it('shows reselect after the authoritative refusal and clears only the definitively rejected attempt', async () => {
    const user = userEvent.setup()
    const event = buildMixedPassEvent()
    apiClient.post.mockImplementation(async url => {
      if (url === '/orders') {
        throw { response: { status: 422, data: {
          code: 'ticket_selection_unavailable', checkout_recovery_required: false,
        } } }
      }
      return { data: {} }
    })
    const lineItems = [{ ticket_type_id: 77, quantity: 1 }, { ticket_type_id: 78, quantity: 1 }]
    renderCheckout({ event, lineItems, search: '?ref=SCHOOL' })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Synthetic Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    expect(await screen.findByRole('alert')).toHaveTextContent('A selected ticket option is currently unavailable.')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toEqual([
      ['/orders', expect.objectContaining({ line_items: lineItems })],
    ])
    expect(getCheckoutAttempt(event.slug)).toBeNull()
    expect(screen.getByRole('link', { name: 'Back to event' })).toHaveAttribute(
      'href', '/events/guam-music-weekend?ref=SCHOOL',
    )
  })

  it('shows only restricted nights for a mixed-night pass, requires confirmation, and posts exact p1.01 scope while preserving ref', async () => {
    const user = userEvent.setup()
    const event = buildMixedPassEvent({ minAge: 21, noRefund: false })
    let orderPostCount = 0
    apiClient.post.mockImplementation((url) => {
      if (url === '/orders') {
        orderPostCount += 1
        return Promise.resolve({ data: { id: 901, status: 'completed' } })
      }
      return Promise.resolve({ data: {} })
    })

    renderCheckout({
      event,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
      search: '?ref=BARVIP',
    })

    const disclosure = await screen.findByTestId('checkout-age-disclosure')
    expect(disclosure).toHaveTextContent('2-Night Mixed Pass')
    expect(disclosure).toHaveTextContent('Night 2: Late Lounge')
    expect(disclosure).toHaveTextContent('21+ · photo ID required')
    expect(disclosure).not.toHaveTextContent('Night 1: Family Opening')
    expect(screen.queryByTestId('checkout-age-no-refund-notice')).not.toBeInTheDocument()
    expect(screen.getByLabelText(/21\+ age rule/i)).toHaveAttribute('aria-required', 'true')

    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))

    // Submitting without checking age box blocks submission and focuses the age checkbox.
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(orderPostCount).toBe(0)
    expect(screen.getByText('Confirm the age and photo ID requirement to continue')).toBeInTheDocument()

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.any(Object)))
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted.referral_code).toBe('BARVIP')
    expect(posted.age_acknowledgement).toEqual({
      confirmed: true,
      scope: [
        {
          selling_ticket_type_id: 77,
          admission_event_id: 52,
          min_age: 21,
          rule_version: 1,
          disclosure_version: 'age-photo-id-v1',
        },
      ],
    })
  })

  it('renders server no-refund copy when enabled and refreshes cleanly on 422 age_confirmation_refresh_required without losing buyer or attendee details', async () => {
    const user = userEvent.setup()
    const initialEvent = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const updatedEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })

    for (const event of [initialEvent, updatedEvent]) {
      event.ticket_types[0].attendee_info_mode = 'name_and_email'
      event.registration_questions = [
        { id: 30, prompt: 'Team name', kind: 'short_text', required: true, scope: 'ticket', ticket_type_ids: [77] },
      ]
    }

    let eventGetCalls = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${initialEvent.slug}`) {
        eventGetCalls += 1
        return Promise.resolve({ data: eventGetCalls === 1 ? initialEvent : updatedEvent })
      }
      return Promise.resolve({ data: updatedEvent })
    })
    let orderPostAttempts = 0
    apiClient.post.mockImplementation((url) => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      orderPostAttempts += 1
      if (orderPostAttempts === 1) {
        return Promise.reject({
          response: {
            status: 422,
            data: {
              code: 'age_confirmation_refresh_required',
              error: 'Please refresh to confirm age',
              checkout_recovery_required: false,
            },
          },
        })
      }
      return Promise.resolve({ data: { id: 902, status: 'completed' } })
    })

    renderCheckout({
      event: initialEvent,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    expect(screen.getByTestId('checkout-age-disclosure')).toHaveTextContent('18+ · photo ID required')

    await user.type(screen.getByLabelText(/Full Name/i, { selector: '#buyerName' }), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i, { selector: '#buyerEmail' }), 'ana@example.invalid')
    const attendee = within(screen.getByRole('region', { name: /2-Night Mixed Pass/ }))
    await user.type(attendee.getByLabelText(/Full Name/i), 'Emi Cruz')
    await user.type(attendee.getByLabelText(/Email Address/i), 'emi@example.invalid')
    await user.type(attendee.getByLabelText(/Team name/i), 'Island Team')
    await user.click(screen.getByLabelText(/18\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    // After 422 refresh required, rejected attempt is cleared, event reloads with 21+ no-refund copy, checkbox is unchecked, buyer info kept.
    await waitFor(() => {
      expect(screen.getByTestId('checkout-age-no-refund-notice')).toHaveTextContent('non-refundable')
    })
    expect(getCheckoutAttempt(initialEvent.slug)).toBeNull()
    expect(screen.getByLabelText(/Full Name/i, { selector: '#buyerName' })).toHaveValue('Ana Cruz')
    const refreshedAttendee = within(screen.getByRole('region', { name: /2-Night Mixed Pass/ }))
    expect(refreshedAttendee.getByLabelText(/Full Name/i)).toHaveValue('Emi Cruz')
    expect(refreshedAttendee.getByLabelText(/Email Address/i)).toHaveValue('emi@example.invalid')
    expect(refreshedAttendee.getByLabelText(/Team name/i)).toHaveValue('Island Team')
    expect(screen.getByLabelText(/21\+ age rule/i)).not.toBeChecked()

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(2)
    expect(orderPosts[1][1].attendee_assignments).toEqual(orderPosts[0][1].attendee_assignments)
    expect(orderPosts[1][1].age_acknowledgement.scope[0]).toEqual({
      selling_ticket_type_id: 77,
      admission_event_id: 52,
      min_age: 21,
      rule_version: 2,
      disclosure_version: 'age-no-refund-v1',
    })
  })

  it('preserves the safe CheckoutAttempt on network timeout so exact payload replays', async () => {
    const user = userEvent.setup()
    const event = buildMixedPassEvent({ minAge: 21, noRefund: false })
    apiClient.post.mockImplementation((url) => {
      if (url === '/orders') {
        return Promise.reject({ code: 'ECONNABORTED', message: 'timeout of 10000ms exceeded' })
      }
      return Promise.resolve({ data: {} })
    })

    renderCheckout({
      event,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(getCheckoutAttempt(event.slug)).not.toBeNull())
    expect(getCheckoutAttempt(event.slug).payload.age_acknowledgement.scope[0].disclosure_version).toBe('age-photo-id-v1')
  })

  it('omits age UI and age_acknowledgement for all-ages tickets and catalog-only carts', async () => {
    const user = userEvent.setup()
    const event = buildMixedPassEvent({ minAge: 21, noRefund: true })
    apiClient.post.mockImplementation((url) => {
      if (url === '/orders') return Promise.resolve({ data: { id: 903, status: 'completed' } })
      return Promise.resolve({ data: {} })
    })

    renderCheckout({
      event,
      lineItems: [{ ticket_type_id: 78, quantity: 1 }],
    })

    await screen.findByLabelText(/Full Name/i)
    expect(screen.queryByTestId('checkout-age-disclosure')).not.toBeInTheDocument()

    await user.type(screen.getByLabelText(/Full Name/i), 'Ben T.')
    await user.type(screen.getByLabelText(/Email Address/i), 'ben@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/orders', expect.any(Object)))
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted).not.toHaveProperty('age_acknowledgement')
  })

  it('checks current server disclosure on direct checkout arrival from stale all-ages state and requires a fresh check before posting', async () => {
    const user = userEvent.setup()
    const staleAllAges = {
      ...buildMixedPassEvent(),
      age_disclosure: {
        disclosure_version: 'age-photo-id-v1',
        no_refund_disclosed: false,
        event_rule: null,
        copy: buildMixedPassEvent().age_disclosure.copy,
        entries: [],
      },
    }
    const newlyRestricted = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    let resolveArrival
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${staleAllAges.slug}`) {
        return new Promise((resolve) => { resolveArrival = () => resolve({ data: newlyRestricted }) })
      }
      return Promise.resolve({ data: newlyRestricted })
    })
    apiClient.post.mockResolvedValue({ data: { id: 910, status: 'completed' } })

    renderCheckout({
      event: staleAllAges,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
      search: '?ref=STALEBAR',
    })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    expect(screen.queryByTestId('checkout-age-disclosure')).not.toBeInTheDocument()

    // Submit while arrival refresh is still in flight; resolve with newly restricted 21+ disclosure.
    const submitClick = user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => expect(resolveArrival).toBeTypeOf('function'))
    resolveArrival()
    await submitClick

    // Must NOT post /orders without a fresh buyer check; age disclosure appears and blocks submission.
    await screen.findByTestId('checkout-age-disclosure')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(screen.getByLabelText(/21\+ age rule/i)).not.toBeChecked()

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted.referral_code).toBe('STALEBAR')
    expect(posted.age_acknowledgement.scope[0]).toEqual({
      selling_ticket_type_id: 77,
      admission_event_id: 52,
      min_age: 21,
      rule_version: 2,
      disclosure_version: 'age-photo-id-v1',
    })
  })

  it('checks current server disclosure after waiting-room admission from stale all-ages state and preserves waiting_room_token and ref', async () => {
    const user = userEvent.setup()
    const staleAllAges = {
      ...buildMixedPassEvent(),
      checkout_waiting_room_enabled: true,
      age_disclosure: {
        disclosure_version: 'age-photo-id-v1',
        no_refund_disclosed: false,
        event_rule: null,
        copy: buildMixedPassEvent().age_disclosure.copy,
        entries: [],
      },
    }
    const freshRestricted = {
      ...buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true }),
      checkout_waiting_room_enabled: true,
    }
    apiClient.get.mockImplementation((url) => {
      if (url === `/events/${staleAllAges.slug}/waiting_room`) {
        return Promise.resolve({
          data: { status: 'admitted', slug: staleAllAges.slug, admission_token: 'wr-admit-token', expires_at: new Date(Date.now() + 300000).toISOString() },
        })
      }
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${staleAllAges.slug}`) return Promise.resolve({ data: freshRestricted })
      return Promise.resolve({ data: {} })
    })
    apiClient.post.mockResolvedValue({ data: { id: 911, status: 'completed' } })

    render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/events/${staleAllAges.slug}/waiting-room`,
              search: '?ref=WRBAR',
              state: { event: staleAllAges, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    // Admitted from waiting room -> CheckoutPage checks live server disclosure and renders 21+ no-refund copy.
    await screen.findByTestId('checkout-age-no-refund-notice')
    await user.type(screen.getByLabelText(/Full Name/i), 'Maria Santos')
    await user.type(screen.getByLabelText(/Email Address/i), 'maria@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted.waiting_room_token).toBe('wr-admit-token')
    expect(posted.referral_code).toBe('WRBAR')
    expect(posted.age_acknowledgement.scope[0]).toEqual({
      selling_ticket_type_id: 77,
      admission_event_id: 52,
      min_age: 21,
      rule_version: 2,
      disclosure_version: 'age-no-refund-v1',
    })
  })

  it('asks for safe reselection preserving code, ref, and waitlist_offer when arrival check sees an event identity conflict', async () => {
    const seededEvent = buildMixedPassEvent()
    const conflictingEvent = { ...buildMixedPassEvent(), id: 999 }
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url.startsWith(`/events/${seededEvent.slug}`)) return Promise.resolve({ data: conflictingEvent })
      return Promise.resolve({ data: {} })
    })
    function ReselectDestination() {
      const loc = useLocation()
      return <div data-testid="reselect-dest">{`${loc.pathname}${loc.search}`}</div>
    }

    render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/checkout/${seededEvent.slug}`,
              search: '?code=VIPCODE&ref=BAR1',
              state: { event: seededEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }], waitlistOfferToken: 'wl-tok-1' },
            },
          ]}
        >
          <Routes>
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/events/:slug" element={<ReselectDestination />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    const dest = await screen.findByTestId('reselect-dest')
    expect(dest.textContent).toContain(`/events/${seededEvent.slug}`)
    expect(dest.textContent).toContain('code=VIPCODE')
    expect(dest.textContent).toContain('ref=BAR1')
    expect(dest.textContent).toContain('waitlist_offer=wl-tok-1')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
  })

  it('stays backward compatible with older API responses that omit age_disclosure', async () => {
    const user = userEvent.setup()
    const legacyEvent = { ...buildMixedPassEvent() }
    delete legacyEvent.age_disclosure
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: legacyEvent })
    })
    apiClient.post.mockResolvedValue({ data: { id: 912, status: 'completed' } })

    renderCheckout({
      event: legacyEvent,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Legacy Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'legacy@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    expect(screen.queryByTestId('checkout-age-disclosure')).not.toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted).not.toHaveProperty('age_acknowledgement')
  })

  it('requires a new check after attendee_grouping_changed reloads a changed age scope, and retains consent when the reloaded scope is unchanged', async () => {
    const user = userEvent.setup()
    const initial18 = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const changed21 = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })

    let eventGetCalls = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      eventGetCalls += 1
      return Promise.resolve({ data: eventGetCalls === 1 ? initial18 : changed21 })
    })
    let orderPosts = 0
    apiClient.post.mockImplementation((url) => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      orderPosts += 1
      if (orderPosts === 1) {
        return Promise.reject({
          response: {
            status: 422,
            data: { code: 'attendee_grouping_changed', error: 'Attendee details updated', checkout_recovery_required: false },
          },
        })
      }
      return Promise.resolve({ data: { id: 913, status: 'completed' } })
    })

    const { unmount } = renderCheckout({
      event: initial18,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/18\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    // Changed scope after attendee_grouping_changed -> checkbox MUST be unchecked.
    await screen.findByTestId('checkout-age-no-refund-notice')
    expect(screen.getByLabelText(/21\+ age rule/i)).not.toBeChecked()
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(1)

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    unmount()

    // Same-scope reload after attendee_grouping_changed retains consent.
    vi.clearAllMocks()
    window.sessionStorage.clear()
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: initial18 })
    })
    let sameScopePosts = 0
    apiClient.post.mockImplementation((url) => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      sameScopePosts += 1
      if (sameScopePosts === 1) {
        return Promise.reject({
          response: {
            status: 422,
            data: { code: 'attendee_grouping_changed', error: 'Attendee details updated', checkout_recovery_required: false },
          },
        })
      }
      return Promise.resolve({ data: { id: 914, status: 'completed' } })
    })

    renderCheckout({
      event: initial18,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })
    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/18\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText(en.buyerErrors.codes.attendee_grouping_changed)).toBeInTheDocument())
    expect(screen.getByLabelText(/18\+ age rule/i)).toBeChecked()
  })

  it('replays an uncertain older unchecked CheckoutAttempt with its exact payload and key even when the pass is paused', async () => {
    const event = buildEventWithPausedPass()
    const originalPayload = {
      event_id: event.id,
      checkout_key: 'c'.repeat(64),
      buyer_name: 'Earlier Buyer',
      buyer_email: 'earlier@example.invalid',
      line_items: [{ ticket_type_id: 77, quantity: 1 }],
      terms_accepted: true,
      terms_version: '2026-10-24',
    }
    window.sessionStorage.setItem(
      `hafapass:checkout-attempt:${event.slug}`,
      JSON.stringify({ payload: originalPayload, expiresAt: Date.now() + 300000 })
    )
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: event })
    })
    apiClient.post.mockImplementation((url) => {
      if (url === '/orders') return Promise.resolve({ data: { id: 915, status: 'completed' } })
      if (url === '/orders/915/payment_resume') return Promise.resolve({ data: { id: 915, status: 'completed', client_secret: null } })
      return Promise.resolve({ data: {} })
    })

    renderCheckout({
      event,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(1)
    expect(orderPosts[0][1]).toEqual(originalPayload)
    expect(orderPosts[0][1]).not.toHaveProperty('age_acknowledgement')
  })

  it('prevents a delayed older arrival response from overwriting a newer validated language refresh (CodeRabbit 4801170988)', async () => {
    configureEnabledLanguages('en,ko')
    const testI18n = i18next.createInstance()
    await testI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      supportedLngs: ['en', 'ko'],
      resources: { en: { translation: en }, ko: { translation: en } },
      interpolation: { escapeValue: false },
      react: { useSuspense: false },
    })
    const user = userEvent.setup()
    const seeded18 = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const delayedOlderArrival = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const newerLanguage21 = {
      ...buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true }),
      title: 'Guam Music Weekend (KO)',
    }

    let resolveArrival
    let eventCalls = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${seeded18.slug}`) {
        eventCalls += 1
        if (eventCalls === 1) {
          return new Promise((resolve) => { resolveArrival = () => resolve({ data: delayedOlderArrival }) })
        }
        return Promise.resolve({ data: newerLanguage21 })
      }
      return Promise.resolve({ data: newerLanguage21 })
    })
    apiClient.post.mockResolvedValue({ data: { id: 916, status: 'completed' } })

    render(
      <I18nextProvider i18n={testI18n}>
        <HelmetProvider>
          <MemoryRouter
            initialEntries={[
              {
                pathname: `/checkout/${seeded18.slug}`,
                state: { event: seeded18, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
              },
            ]}
          >
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
              <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>
      </I18nextProvider>
    )

    await screen.findByTestId('checkout-age-disclosure')
    await waitFor(() => expect(resolveArrival).toBeTypeOf('function'))

    // Language switch fires a newer request that resolves with 21+ no-refund before arrival finishes.
    await act(async () => { await testI18n.changeLanguage('ko') })
    await screen.findByTestId('checkout-age-no-refund-notice')
    expect(screen.getByTestId('checkout-age-disclosure')).toHaveTextContent('21+ · photo ID required')

    // Now the delayed older arrival response settles with 18+ baseline; it MUST NOT overwrite the newer 21+ state.
    await act(async () => { resolveArrival() })
    expect(screen.getByTestId('checkout-age-no-refund-notice')).toHaveTextContent('non-refundable')
    expect(screen.getByTestId('checkout-age-disclosure')).toHaveTextContent('21+ · photo ID required')
    expect(screen.queryByText(/18\+ · photo ID required/)).not.toBeInTheDocument()

    await user.type(document.getElementById('buyerName'), 'Ana Cruz')
    await user.type(document.getElementById('buyerEmail'), 'ana@example.invalid')
    await user.click(document.getElementById('ageAcknowledged'))
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, posted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(posted.age_acknowledgement.scope[0]).toEqual({
      selling_ticket_type_id: 77,
      admission_event_id: 52,
      min_age: 21,
      rule_version: 2,
      disclosure_version: 'age-no-refund-v1',
    })
  })

  it('keeps checkout open when an older response loses the selection while the latest request is pending', async () => {
    configureEnabledLanguages('en,ko')
    const testI18n = i18next.createInstance()
    await testI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      supportedLngs: ['en', 'ko'],
      resources: { en: { translation: en }, ko: { translation: en } },
      interpolation: { escapeValue: false },
    })
    const event = buildMixedPassEvent()
    const eventResponses = []
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { eventResponses.push(resolve) }))

    render(
      <I18nextProvider i18n={testI18n}>
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: `/checkout/${event.slug}`,
            state: { event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
          }]}>
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
              <Route path="/events/:slug" element={<div>Event Page</div>} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>
      </I18nextProvider>
    )
    await waitFor(() => expect(eventResponses).toHaveLength(1))
    await act(async () => { await testI18n.changeLanguage('ko') })
    await waitFor(() => expect(eventResponses).toHaveLength(2))

    await act(async () => {
      eventResponses[0]({ data: { ...event, ticket_types: event.ticket_types.filter(ticket => ticket.id !== 77) } })
    })
    expect(screen.getByTestId('checkout-age-disclosure')).toBeInTheDocument()
    expect(screen.queryByText('Event Page')).not.toBeInTheDocument()

    await act(async () => {
      eventResponses[1]({ data: { ...event, title: 'Refreshed Music Weekend' } })
    })
    expect(screen.getByText('Refreshed Music Weekend')).toBeInTheDocument()
  })

  it.each([
    ['explicit modern null age_disclosure', (base) => ({ ...base, age_disclosure: null })],
    ['non-event object payload', () => ({ payment_mode: 'simulate' })],
    ['malformed age_disclosure entries', (base) => ({ ...base, age_disclosure: { disclosure_version: 'age-photo-id-v1', no_refund_disclosed: false, entries: [{ selling_ticket_type_id: 'bad' }] } })],
  ])('rejects malformed success (%s) from both trusted-restricted and legacy direct checkout without marking verified or posting an order', async (_label, buildMalformed) => {
    const user = userEvent.setup()

    // 1. From trusted-restricted seeded state: preserves restricted UI and blocks order post.
    const trustedRestricted = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const malformed = buildMalformed(trustedRestricted)
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: malformed })
    })
    apiClient.post.mockResolvedValue({ data: { id: 917, status: 'completed' } })

    const { unmount } = renderCheckout({
      event: trustedRestricted,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => {
      expect(screen.getByText(/couldn't verify current age requirements/i)).toBeInTheDocument()
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(screen.getByTestId('checkout-age-disclosure')).toHaveTextContent('21+ · photo ID required')
    unmount()

    // 2. From legacy seeded state (no age_disclosure property): still rejects malformed success without posting.
    vi.clearAllMocks()
    window.sessionStorage.clear()
    const legacySeeded = { ...buildMixedPassEvent() }
    delete legacySeeded.age_disclosure
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: buildMalformed(legacySeeded) })
    })

    renderCheckout({
      event: legacySeeded,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Legacy Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'legacy@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => {
      expect(screen.getByText(/couldn't verify current age requirements/i)).toBeInTheDocument()
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
  })

  it('preserves a same-event trusted restricted snapshot against a valid older API omitting age_disclosure (direct and admitted waiting room)', async () => {
    const user = userEvent.setup()
    const trustedRestricted = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const validOlderApi = { ...buildMixedPassEvent() }
    delete validOlderApi.age_disclosure

    // 1. Direct checkout from trusted-restricted state: valid older API omitting age_disclosure cannot downgrade to unchecked.
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: validOlderApi })
    })
    apiClient.post.mockResolvedValue({ data: { id: 918, status: 'completed' } })

    const { unmount } = renderCheckout({
      event: trustedRestricted,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))

    // Without checking the preserved 21+ box, submission is blocked (no unchecked downgrade).
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(screen.getByText('Confirm the age and photo ID requirement to continue')).toBeInTheDocument()

    // After checking the preserved 21+ box, order posts with the preserved restricted scope.
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, directPosted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(directPosted.age_acknowledgement.scope[0]).toEqual({
      selling_ticket_type_id: 77,
      admission_event_id: 52,
      min_age: 21,
      rule_version: 1,
      disclosure_version: 'age-photo-id-v1',
    })
    unmount()

    // 2. Admitted waiting room from trusted-restricted state with valid older API omitting age_disclosure.
    vi.clearAllMocks()
    window.sessionStorage.clear()
    const wrRestricted = { ...trustedRestricted, checkout_waiting_room_enabled: true }
    const wrOlderApi = { ...validOlderApi, checkout_waiting_room_enabled: true }
    apiClient.get.mockImplementation((url) => {
      if (url === `/events/${wrRestricted.slug}/waiting_room`) {
        return Promise.resolve({
          data: { status: 'admitted', slug: wrRestricted.slug, admission_token: 'wr-older-token', expires_at: new Date(Date.now() + 300000).toISOString() },
        })
      }
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: wrOlderApi })
    })
    apiClient.post.mockResolvedValue({ data: { id: 919, status: 'completed' } })

    const wrView = render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/events/${wrRestricted.slug}/waiting-room`,
              search: '?ref=WROLD',
              state: { event: wrRestricted, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Maria Santos')
    await user.type(screen.getByLabelText(/Email Address/i), 'maria@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, wrPosted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(wrPosted.waiting_room_token).toBe('wr-older-token')
    expect(wrPosted.referral_code).toBe('WROLD')
    expect(wrPosted.age_acknowledgement.scope[0].min_age).toBe(21)
    wrView.unmount()
  })

  it('keeps admitted waiting room compatible with older API responses from legacy state while rejecting explicit modern null', async () => {
    const user = userEvent.setup()
    const validOlderApi = { ...buildMixedPassEvent() }
    delete validOlderApi.age_disclosure
    const wrLegacy = { ...validOlderApi, checkout_waiting_room_enabled: true }
    apiClient.get.mockImplementation((url) => {
      if (url === `/events/${wrLegacy.slug}/waiting_room`) {
        return Promise.resolve({
          data: { status: 'admitted', slug: wrLegacy.slug, admission_token: 'wr-legacy-token', expires_at: new Date(Date.now() + 300000).toISOString() },
        })
      }
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: wrLegacy })
    })
    apiClient.post.mockResolvedValue({ data: { id: 920, status: 'completed' } })

    const wrLegacyView = render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/events/${wrLegacy.slug}/waiting-room`,
              state: { event: wrLegacy, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    await user.type(await screen.findByLabelText(/Full Name/i), 'Legacy WR Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'legacy-wr@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    expect(screen.queryByTestId('checkout-age-disclosure')).not.toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const [, wrLegacyPosted] = apiClient.post.mock.calls.find(([url]) => url === '/orders')
    expect(wrLegacyPosted.waiting_room_token).toBe('wr-legacy-token')
    expect(wrLegacyPosted).not.toHaveProperty('age_acknowledgement')
    wrLegacyView.unmount()

    // Admitted waiting room receiving explicit modern null rejects without posting.
    vi.clearAllMocks()
    window.sessionStorage.clear()
    apiClient.get.mockImplementation((url) => {
      if (url === `/events/${wrLegacy.slug}/waiting_room`) {
        return Promise.resolve({
          data: { status: 'admitted', slug: wrLegacy.slug, admission_token: 'wr-null-token', expires_at: new Date(Date.now() + 300000).toISOString() },
        })
      }
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: { ...wrLegacy, age_disclosure: null } })
    })

    render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/events/${wrLegacy.slug}/waiting-room`,
              state: { event: wrLegacy, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    await user.type(await screen.findByLabelText(/Full Name/i), 'Null WR Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'null-wr@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => {
      expect(screen.getByText(/couldn't verify current age requirements/i)).toBeInTheDocument()
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
  })

  it('resets attendee assignments when a 422 age refresh returns an event whose attendee grouping actually changed', async () => {
    const user = userEvent.setup()
    const initialEvent = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    initialEvent.ticket_types[0].attendee_info_mode = 'name_only'
    initialEvent.ticket_types[0].admissions_per_night = 2
    const regroupedEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })
    regroupedEvent.ticket_types[0].attendee_info_mode = 'name_only'
    regroupedEvent.ticket_types[0].admissions_per_night = 1

    let calls = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      calls += 1
      return Promise.resolve({ data: calls === 1 ? initialEvent : regroupedEvent })
    })
    apiClient.post.mockImplementation((url) => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      return Promise.reject({
        response: {
          status: 422,
          data: { code: 'age_confirmation_refresh_required', error: 'Please refresh to confirm age', checkout_recovery_required: false },
        },
      })
    })

    renderCheckout({
      event: initialEvent,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i, { selector: '#buyerName' }), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i, { selector: '#buyerEmail' }), 'ana@example.invalid')
    const passSlot1 = within(screen.getByRole('region', { name: /Pass 1, admission 1/i }))
    await user.type(passSlot1.getByLabelText(/Full Name/i), 'Emi Cruz')
    await user.click(screen.getByLabelText(/18\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await screen.findByTestId('checkout-age-no-refund-notice')
    const singleSlot = within(screen.getByRole('region', { name: /2-Night Mixed Pass Ticket #1/i }))
    expect(singleSlot.getByLabelText(/Full Name/i)).toHaveValue('')
    expect(screen.getByLabelText(/Full Name/i, { selector: '#buyerName' })).toHaveValue('Ana Cruz')
  })

  it('keeps language A->B refresh alive when editing an addon while pending and renders B with the edited selection', async () => {
    const user = userEvent.setup()
    configureEnabledLanguages(['en', 'ja'])
    const localI18n = i18next.createInstance()
    await localI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      resources: { en: { translation: en }, ja: { translation: en } },
      interpolation: { escapeValue: false },
    })

    const eventEn = {
      ...buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false }),
      title: 'Guam Music Weekend EN',
      catalog_items: [
        { id: 301, kind: 'add_on', name: 'Festival Tee', price_cents: 1500, quantity_remaining: 10 },
      ],
    }
    const eventJa = {
      ...eventEn,
      title: 'Guam Music Weekend JA',
    }

    let resolveJa
    let eventGets = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${eventEn.slug}`) {
        eventGets += 1
        if (eventGets === 1) return Promise.resolve({ data: eventEn })
        return new Promise((resolve) => { resolveJa = resolve })
      }
      return new Promise(() => {})
    })

    render(
      <HelmetProvider>
        <I18nextProvider i18n={localI18n}>
          <MemoryRouter
            initialEntries={[
              {
                pathname: `/checkout/${eventEn.slug}`,
                state: { event: eventEn, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
              },
            ]}
          >
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
            </Routes>
          </MemoryRouter>
        </I18nextProvider>
      </HelmetProvider>
    )

    expect(await screen.findByText('Guam Music Weekend EN')).toBeInTheDocument()
    await waitFor(() => expect(eventGets).toBe(1))

    // Switch language en -> ja so language B request starts and remains pending.
    await act(async () => {
      setActiveLanguage('ja')
      await localI18n.changeLanguage('ja')
    })
    await waitFor(() => expect(eventGets).toBe(2))

    // Edit addon quantity while language B request is pending.
    const qtyInput = screen.getByLabelText(/Festival Tee/i)
    await user.clear(qtyInput)
    await user.type(qtyInput, '2')
    expect(qtyInput).toHaveValue(2)

    // Language B resolves and renders with the buyer's edited addon selection intact and no extra infinite fetch.
    await act(async () => {
      resolveJa({ data: eventJa })
    })
    expect(await screen.findByText('Guam Music Weekend JA')).toBeInTheDocument()
    expect(screen.getByLabelText(/Festival Tee/i)).toHaveValue(2)
    expect(eventGets).toBe(2)
  })

  it('invalidates a delayed submit across same-URL new location.key and history return without leaving submitting stuck or injecting old data', async () => {
    const user = userEvent.setup()
    const baseEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    let resolveVisit1Refresh
    let eventGets = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${baseEvent.slug}`) {
        eventGets += 1
        if (eventGets === 1) return new Promise((resolve) => { resolveVisit1Refresh = resolve })
        return Promise.resolve({ data: baseEvent })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockImplementation((url, body) => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      return Promise.resolve({ data: { id: 991, status: 'completed', buyer_name: body.buyer_name } })
    })

    let nav
    function NavHarness() {
      nav = useNavigate()
      return null
    }

    render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/checkout/${baseEvent.slug}`,
              state: { event: baseEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <NavHarness />
          <Routes>
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div data-testid="confirmed-screen">Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Old Visit Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'old@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    // Start submit while arrival refresh (visit 1) is still pending.
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(screen.getByRole('button', { name: /Placing order|Setting up payment/i })).toBeDisabled()

    // Navigate to same URL with a new location.key, then navigate back via history (-1) before visit 1's promise settles.
    await act(async () => {
      nav(`/checkout/${baseEvent.slug}`, {
        state: { event: baseEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
      })
    })
    await act(async () => {
      nav(-1)
    })

    // Submitting flag must NOT be stuck after navigation/history return.
    await waitFor(() => {
      expect(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i })).toBeEnabled()
    })

    // Now resolve visit 1's delayed refresh; stale submit must NOT post an order or overwrite state.
    await act(async () => {
      resolveVisit1Refresh({ data: baseEvent })
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)

    // New valid submission in current visit completes cleanly.
    const nameInput = screen.getByLabelText(/Full Name/i)
    await user.clear(nameInput)
    await user.type(nameInput, 'Fresh Visit Buyer')
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(await screen.findByTestId('confirmed-screen')).toBeInTheDocument()
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(1)
    expect(orderPosts[0][1].buyer_name).toBe('Fresh Visit Buyer')
  })

  it('gates submit on a pending newer language refresh after verified arrival, requires acknowledgement when newly restricted, and rejects outdated responses after failure', async () => {
    const user = userEvent.setup()
    configureEnabledLanguages(['en', 'ja'])
    const localI18n = i18next.createInstance()
    await localI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      resources: { en: { translation: en }, ja: { translation: en } },
      interpolation: { escapeValue: false },
    })

    const allAgesEvent = {
      ...buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false }),
      age_disclosure: {
        disclosure_version: 'age-photo-id-v1',
        no_refund_disclosed: false,
        event_rule: null,
        copy: buildMixedPassEvent().age_disclosure.copy,
        entries: [],
      },
    }
    const restrictedEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })

    let resolveLangJa
    let eventGets = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${allAgesEvent.slug}`) {
        eventGets += 1
        if (eventGets === 1) return Promise.resolve({ data: allAgesEvent })
        if (eventGets === 2) return new Promise((resolve) => { resolveLangJa = resolve })
        return Promise.resolve({ data: restrictedEvent })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockResolvedValue({ data: { id: 992, status: 'completed' } })

    render(
      <HelmetProvider>
        <I18nextProvider i18n={localI18n}>
          <MemoryRouter
            initialEntries={[
              {
                pathname: `/checkout/${allAgesEvent.slug}`,
                state: { event: allAgesEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
              },
            ]}
          >
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
              <Route path="/orders/:id/confirmation" element={<div data-testid="confirmed-restricted">Confirmed</div>} />
            </Routes>
          </MemoryRouter>
        </I18nextProvider>
      </HelmetProvider>
    )

    await user.type(await screen.findByLabelText(/Full Name/i), 'Pending Gate Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'gate@example.invalid')
    await user.click(screen.getByLabelText(/I agree to the/i))
    // Arrival (all-ages) is already verified.
    await waitFor(() => expect(eventGets).toBe(1))

    // Start a newer language request after arrival already verified.
    await act(async () => {
      setActiveLanguage('ja')
      await localI18n.changeLanguage('ja')
    })
    await waitFor(() => expect(eventGets).toBe(2))

    // Submit while newer language request is still pending.
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)

    // Newer language response makes the cart restricted: must require acknowledgement before any POST.
    await act(async () => {
      resolveLangJa({ data: restrictedEvent })
    })
    expect(await screen.findByTestId('checkout-age-disclosure')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(getCheckoutAttempt(allAgesEvent.slug)).toBeNull()
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Pending Gate Buyer')

    // After checking the new age box, submission succeeds with the reconciled restricted acknowledgement.
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(await screen.findByTestId('confirmed-restricted')).toBeInTheDocument()
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(1)
    expect(orderPosts[0][1].age_acknowledgement).toEqual({
      confirmed: true,
      scope: [{
        selling_ticket_type_id: 77,
        admission_event_id: 52,
        min_age: 21,
        rule_version: 2,
        disclosure_version: 'age-no-refund-v1',
      }],
    })
  })

  it('ignores an outdated arrival response after a newer request returns malformed, preserves buyer data, and requires a valid fresh response before POST', async () => {
    const user = userEvent.setup()
    configureEnabledLanguages(['en', 'ja'])
    const localI18n = i18next.createInstance()
    await localI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      resources: { en: { translation: en }, ja: { translation: en } },
      interpolation: { escapeValue: false },
    })

    const baseEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const malformedCopy = {
      ...baseEvent,
      age_disclosure: { ...baseEvent.age_disclosure, copy: {} },
    }
    let resolveArrival
    let resolveLangJa
    let eventGets = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${baseEvent.slug}`) {
        eventGets += 1
        if (eventGets === 1) return new Promise((resolve) => { resolveArrival = resolve })
        if (eventGets === 2) return new Promise((resolve) => { resolveLangJa = resolve })
        return Promise.resolve({ data: malformedCopy })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockResolvedValue({ data: { id: 993, status: 'completed' } })

    render(
      <HelmetProvider>
        <I18nextProvider i18n={localI18n}>
          <MemoryRouter
            initialEntries={[
              {
                pathname: `/checkout/${baseEvent.slug}`,
                state: { event: baseEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
              },
            ]}
          >
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
            </Routes>
          </MemoryRouter>
        </I18nextProvider>
      </HelmetProvider>
    )

    await user.type(await screen.findByLabelText(/Full Name/i), 'Keep Me Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'keep@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await waitFor(() => expect(eventGets).toBe(1))

    await act(async () => {
      setActiveLanguage('ja')
      await localI18n.changeLanguage('ja')
    })
    await waitFor(() => expect(eventGets).toBe(2))

    // Newer request returns malformed (copy: {}), THEN outdated arrival resolves.
    await act(async () => {
      resolveLangJa({ data: malformedCopy })
    })
    await act(async () => {
      resolveArrival({ data: baseEvent })
    })

    // Submitting must NOT accept the outdated arrival response; fresh GET also returns malformed -> blocks POST and keeps buyer data.
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    await waitFor(() => {
      expect(screen.getByText(/couldn't verify current age requirements/i)).toBeInTheDocument()
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Keep Me Buyer')
    expect(screen.getByLabelText(/Email Address/i)).toHaveValue('keep@example.invalid')
  })

  it.each([
    ['empty copy object', (base) => ({ ...base, age_disclosure: { ...base.age_disclosure, copy: {} } })],
    ['blank selected checkbox label', (base) => ({ ...base, age_disclosure: { ...base.age_disclosure, copy: { ...base.age_disclosure.copy, checkbox_label_21: '   ' } } })],
    ['wrong-type selected checkbox label', (base) => ({ ...base, age_disclosure: { ...base.age_disclosure, copy: { ...base.age_disclosure.copy, checkbox_label_21: 42 } } })],
    ['missing no-refund copy when no_refund_disclosed is true', (base) => ({ ...base, age_disclosure: { ...base.age_disclosure, no_refund_disclosed: true, copy: { ...base.age_disclosure.copy, no_refund_notice: '' } } })],
  ])('fails closed with usable feedback and no blank checkbox label on malformed modern copy (%s)', async (_label, buildBad) => {
    const baseEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const malformed = buildBad(baseEvent)
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: malformed })
    })
    apiClient.post.mockResolvedValue({ data: { id: 994, status: 'completed' } })

    renderCheckout({
      event: malformed,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    expect(await screen.findByText(/Unable to load event details/i)).toBeInTheDocument()
    expect(document.getElementById('ageAcknowledged')).toBeNull()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
  })

  it.each(['v1', 'v2'])('requires a fresh signature when refresh changes the waiver text at version %s', async (version) => {
    const user = userEvent.setup()
    const waiver = {
      id: 19, title: 'Participation waiver', body: 'Original terms', required: true,
      version: 'v1', content_digest: 'a'.repeat(64),
    }
    const event = { ...buildMixedPassEvent(), waivers: [waiver] }
    const updatedEvent = {
      ...event,
      waivers: [{ ...waiver, body: 'Updated terms', version, content_digest: 'b'.repeat(64) }],
    }
    let resolveArrival
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { resolveArrival = resolve }))
    apiClient.post.mockResolvedValue({ data: { id: 997, status: 'completed' } })
    renderCheckout({ event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Waiver Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    const signature = () => document.getElementById('waiver-19-77-0-signed-name')
    const submit = () => screen.getByRole('button', { name: /Place Order/i })
    await user.type(signature(), 'Waiver Buyer')
    await user.click(submit())
    await act(async () => { resolveArrival({ data: updatedEvent }) })

    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(getCheckoutAttempt(event.slug)).toBeNull()
    expect(screen.getByText('Updated terms')).toBeInTheDocument()
    expect(signature()).toHaveValue('')
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Waiver Buyer')
    await user.click(submit())
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    await user.type(signature(), 'Waiver Buyer')
    await user.click(submit())
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].waiver_acceptances)
      .toEqual([expect.objectContaining({ version, signed_name: 'Waiver Buyer' })])
  })

  it.each(['before', 'after'])('refreshes checkout when submit starts %s switching back from a stalled language request', async (submitTiming) => {
    configureEnabledLanguages('en,ko')
    const testI18n = i18next.createInstance()
    await testI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      supportedLngs: ['en', 'ko'],
      resources: { en: { translation: en }, ko: { translation: en } },
      interpolation: { escapeValue: false },
    })
    const user = userEvent.setup()
    const event = buildMixedPassEvent()
    const eventResponses = []
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { eventResponses.push(resolve) }))
    apiClient.post.mockResolvedValue({ data: { id: 999, status: 'completed' } })
    render(
      <I18nextProvider i18n={testI18n}>
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: `/checkout/${event.slug}`,
            state: { event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
          }]}>
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
              <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>
      </I18nextProvider>
    )

    await waitFor(() => expect(eventResponses).toHaveLength(1))
    await act(async () => { eventResponses[0]({ data: event }) })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Language Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await act(async () => { await testI18n.changeLanguage('ko') })
    await waitFor(() => expect(eventResponses).toHaveLength(2))

    const submit = () => user.click(screen.getByRole('button', { name: /Place Order/i }))
    if (submitTiming === 'before') await submit()
    await act(async () => { await testI18n.changeLanguage('en') })
    if (submitTiming === 'after') await submit()

    await waitFor(() => expect(eventResponses).toHaveLength(3))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    await act(async () => { eventResponses[2]({ data: event }) })
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(1)
  })

  it('continues a submit when a newer response supersedes a stalled arrival request', async () => {
    configureEnabledLanguages('en,ko')
    const testI18n = i18next.createInstance()
    await testI18n.init({
      lng: 'en',
      fallbackLng: 'en',
      supportedLngs: ['en', 'ko'],
      resources: { en: { translation: en }, ko: { translation: en } },
      interpolation: { escapeValue: false },
    })
    const user = userEvent.setup()
    const event = buildMixedPassEvent()
    const eventResponses = []
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { eventResponses.push(resolve) }))
    apiClient.post.mockResolvedValue({ data: { id: 998, status: 'completed' } })
    render(
      <I18nextProvider i18n={testI18n}>
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: `/checkout/${event.slug}`,
            state: { event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
          }]}>
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
              <Route path="/orders/:id/confirmation" element={<div>Confirmed</div>} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>
      </I18nextProvider>
    )

    await user.type(await screen.findByLabelText(/Full Name/i), 'Arrival Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await waitFor(() => expect(eventResponses).toHaveLength(1))
    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    await act(async () => { await testI18n.changeLanguage('ko') })
    await waitFor(() => expect(eventResponses).toHaveLength(2))
    await act(async () => { eventResponses[1]({ data: event }) })

    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(1)
  })

  it('rechecks a catalog-only cart when pricing detects a conflict before submit', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const now = Date.now()
    const event = {
      ...base,
      server_now: new Date(now).toISOString(),
      ticket_types: base.ticket_types.map(ticket => ({
        ...ticket, pricing_schedule: { next_tier: { starts_at: new Date(now + 60000).toISOString() } },
      })),
    }
    const eventResponses = []
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { eventResponses.push(resolve) }))
    apiClient.post.mockResolvedValue({ data: { id: 1005, status: 'completed' } })
    renderCheckout({ event, lineItems: [], catalogSelections: { 90: { quantity: 1 } } })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Catalog Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(document.getElementById('termsAccepted'))
    window.dispatchEvent(new Event('focus'))
    await waitFor(() => expect(eventResponses).toHaveLength(1))
    const unavailable = { ...event, catalog_items: [] }
    await act(async () => { eventResponses[0]({ data: unavailable }) })

    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    await waitFor(() => expect(eventResponses).toHaveLength(2))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    await act(async () => { eventResponses[1]({ data: unavailable }) })
    expect(await screen.findByText('Event Page')).toBeInTheDocument()
  })

  it('restarts an eligible scheduled refresh immediately after Strict Mode aborts the first request', async () => {
    const base = buildMixedPassEvent()
    const event = {
      ...base,
      server_now: '2000-01-01T00:00:00Z',
      ticket_types: base.ticket_types.map(ticket => ({
        ...ticket, pricing_schedule: { next_tier: { starts_at: '2000-01-01T00:01:00Z' } },
      })),
    }
    const requests = []
    apiClient.get.mockImplementation((url, options) => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { requests.push({ signal: options?.signal, resolve }) }))
    renderCheckout({ event, lineItems: [], catalogSelections: { 90: { quantity: 1 } }, strict: true })

    await waitFor(() => expect(requests).toHaveLength(2))
    expect(requests[0].signal.aborted).toBe(true)
    expect(requests[1].signal.aborted).toBe(false)
    await act(async () => { requests[1].resolve({
      data: {
        ...event,
        catalog_items: [{ ...event.catalog_items[0], price_cents: 3000 }],
      },
    }) })
    expect(await screen.findByRole('button', { name: /Place Order.*\$30\.00/i })).toBeInTheDocument()
  })

  it('returns to ticket selection when a pricing refresh invalidates the cart during submit', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const event = {
      ...base,
      server_now: new Date().toISOString(),
      ticket_types: base.ticket_types.map(ticket => ({
        ...ticket, pricing_schedule: { next_tier: { starts_at: new Date(Date.now() + 60_000).toISOString() } },
      })),
    }
    const eventResponses = []
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { eventResponses.push(resolve) }))
    renderCheckout({ event, lineItems: [{ ticket_type_id: 77, quantity: 1 }], search: '?ref=PARTNER' })
    await waitFor(() => expect(eventResponses).toHaveLength(1))
    await act(async () => { eventResponses[0]({ data: event }) })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Selection Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    window.dispatchEvent(new Event('focus'))
    await waitFor(() => expect(eventResponses).toHaveLength(2))
    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    await act(async () => { eventResponses[1]({
      data: { ...event, ticket_types: event.ticket_types.filter(ticket => ticket.id !== 77) },
    }) })
    expect(await screen.findByText('Event Page')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(getCheckoutAttempt(event.slug)).toBeNull()
  })

  it('uses the live total when a pending refresh replaces a conflict quote', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const now = Date.now()
    const endsAt = new Date(now + 60_000).toISOString()
    const atPrice = (price, offset) => ({
      ...base,
      server_now: new Date(now + offset).toISOString(),
      pricing_as_of: new Date(now + offset).toISOString(),
      ticket_types: base.ticket_types.map(ticket => ticket.id === 77
        ? {
            ...ticket, price_cents: price, current_price_cents: price, all_in_price_cents: price,
            pricing_schedule: { active_tier: { name: 'Presale', ends_at: endsAt } },
          }
        : ticket),
    })
    const initial = atPrice(1000, 0)
    let focusResponse
    let eventReads = 0
    apiClient.get.mockImplementation(url => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (eventReads++ === 0) return Promise.resolve({ data: initial })
      return new Promise(resolve => { focusResponse = resolve })
    })
    let orderPosts = 0
    apiClient.post.mockImplementation(url => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      if (orderPosts++ > 0) return Promise.resolve({ data: { id: 1000, status: 'completed' } })
      return Promise.reject({ response: { status: 409, data: {
        code: 'price_changed', server_now: new Date(now + 1000).toISOString(), checkout_recovery_required: false,
        current_total_cents: 1200, subtotal_cents: 1200, service_fee_cents: 0, discount_cents: 0,
        items: [{ ticket_type_id: 77, unit_price_cents: 1200, all_in_price_cents: 1200 }],
      } } })
    })
    renderCheckout({ event: initial, lineItems: [{ ticket_type_id: 77, quantity: 1 }] })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Quote Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$10\.00/i }))
    await screen.findByRole('button', { name: /Place Order.*\$12\.00/i })

    window.dispatchEvent(new Event('focus'))
    await waitFor(() => expect(focusResponse).toBeTypeOf('function'))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$12\.00/i }))
    await act(async () => { focusResponse({ data: atPrice(1500, 2000) }) })

    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(1)
    expect(screen.getByText('Your total is now $15.00. Review and continue.')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place Order.*\$15\.00/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')[1][1].expected_total_cents).toBe(1500)
  })

  it('does not post a promo removed while checkout waits for a refresh', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const event = {
      ...base,
      ticket_types: base.ticket_types.map(ticket => ticket.id === 77
        ? { ...ticket, price_cents: 1000, current_price_cents: 1000, all_in_price_cents: 1000 }
        : ticket),
    }
    let resolveArrival
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { resolveArrival = resolve }))
    apiClient.post.mockImplementation(url => Promise.resolve({ data: url === '/promo_codes/validate'
      ? { valid: true, promo_code_id: 71, code: 'SAVE', kind: 'discount', discount_cents: 100 }
      : { id: 1001, status: 'completed' } }))
    renderCheckout({ event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Promo Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Have a promo code/i }))
    await user.type(screen.getByRole('textbox', { name: /Promo code/i }), 'SAVE')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    await user.click(await screen.findByRole('button', { name: /Place Order.*\$9\.00/i }))
    await user.click(screen.getByRole('button', { name: 'Remove promo code' }))
    await act(async () => { resolveArrival({ data: event }) })

    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    await user.click(screen.getByRole('button', { name: /Place Order.*\$10\.00/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1])
      .toEqual(expect.objectContaining({ promo_code: null, promo_code_id: null, expected_total_cents: 1000 }))
  })

  it('keeps corrected ticket prices after a donation edit or promo removal', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const event = {
      ...base,
      catalog_items: [...base.catalog_items, { id: 91, name: 'Event Donation', kind: 'donation', minimum_price_cents: 100 }],
      ticket_types: base.ticket_types.map(ticket => ticket.id === 77
        ? { ...ticket, price_cents: 4000, current_price_cents: 4000, all_in_price_cents: 4000 }
        : ticket),
    }
    let orderPosts = 0
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? configResponse : event }))
    apiClient.post.mockImplementation(url => {
      if (url === '/promo_codes/validate') return Promise.resolve({
        data: { valid: true, promo_code_id: 71, code: 'SAVE', kind: 'discount', discount_cents: 500 },
      })
      if (url !== '/orders') return Promise.resolve({ data: {} })
      if (orderPosts++ > 0) return Promise.resolve({ data: { id: 1004, status: 'completed' } })
      return Promise.reject({ response: { status: 409, data: {
        code: 'price_changed', checkout_recovery_required: false, current_total_cents: 4800,
        subtotal_cents: 5500, service_fee_cents: 0, discount_cents: 700,
        items: [{ ticket_type_id: 77, unit_price_cents: 5000, all_in_price_cents: 5000 }],
      } } })
    })
    renderCheckout({
      event, lineItems: [{ ticket_type_id: 77, quantity: 1 }],
      catalogSelections: { 91: { quantity: 1, amount_cents: 500 } },
    })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Quote Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Have a promo code/i }))
    await user.type(screen.getByRole('textbox', { name: /Promo code/i }), 'SAVE')
    await user.click(screen.getByRole('button', { name: 'Apply' }))
    await user.click(await screen.findByRole('button', { name: /Place Order.*\$40\.00/i }))
    await screen.findByRole('button', { name: /Place Order.*\$48\.00/i })

    const donation = screen.getByRole('spinbutton', { name: 'Event Donation amount' })
    await user.clear(donation)
    await user.type(donation, '15')
    expect(screen.getByRole('button', { name: /Place Order.*\$58\.00/i })).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Remove promo code' }))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$65\.00/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')[1][1])
      .toEqual(expect.objectContaining({ expected_total_cents: 6500, promo_code: null }))
  })

  it('discards a conflict quote for a donation changed while the order POST is pending', async () => {
    const user = userEvent.setup()
    const base = buildMixedPassEvent()
    const event = {
      ...base,
      catalog_items: [...base.catalog_items, { id: 91, name: 'Event Donation', kind: 'donation', minimum_price_cents: 100 }],
    }
    let rejectFirstOrder
    let orderPosts = 0
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? configResponse : event }))
    apiClient.post.mockImplementation(url => {
      if (url !== '/orders') return Promise.resolve({ data: {} })
      if (orderPosts++ > 0) return Promise.resolve({ data: { id: 1003, status: 'completed' } })
      return new Promise((_resolve, reject) => { rejectFirstOrder = reject })
    })
    renderCheckout({
      event, lineItems: [{ ticket_type_id: 77, quantity: 1 }],
      catalogSelections: { 91: { quantity: 1, amount_cents: 500 } },
    })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Donation Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$5\.00/i }))
    await waitFor(() => expect(rejectFirstOrder).toBeTypeOf('function'))
    const donation = screen.getByRole('spinbutton', { name: 'Event Donation amount' })
    await user.clear(donation)
    await user.type(donation, '15')
    await act(async () => { rejectFirstOrder({ response: { status: 409, data: {
      code: 'price_changed', checkout_recovery_required: false, current_total_cents: 600,
      subtotal_cents: 600, service_fee_cents: 0, discount_cents: 0,
      items: [{ ticket_type_id: 77, unit_price_cents: 0, all_in_price_cents: 0 }],
    } } }) })

    expect(screen.queryByText('Your total is now $6.00. Review and continue.')).not.toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Place Order.*\$15\.00/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')[1][1])
      .toEqual(expect.objectContaining({
        expected_total_cents: 1500,
        catalog_items: [{ catalog_item_id: 91, quantity: 1, amount_cents: 1500 }],
      }))
  })

  it('requires the new checkbox answer after a refreshed question changes type', async () => {
    const user = userEvent.setup()
    const question = { id: 88, scope: 'order', kind: 'short_text', required: true, prompt: 'Participation', ticket_type_ids: [] }
    const event = { ...buildMixedPassEvent(), registration_questions: [question] }
    let resolveArrival
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { resolveArrival = resolve }))
    apiClient.post.mockResolvedValue({ data: { id: 1002, status: 'completed' } })
    renderCheckout({ event, lineItems: [{ ticket_type_id: 77, quantity: 1 }] })
    await user.type(await screen.findByLabelText(/Full Name/i), 'Question Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(document.getElementById('termsAccepted'))
    await user.type(screen.getByRole('textbox', { name: /Participation/i }), 'Yes')
    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    await act(async () => { resolveArrival({
      data: { ...event, registration_questions: [{ ...question, kind: 'checkbox' }] },
    }) })

    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    const questionBox = screen.getByRole('checkbox', { name: /Participation/i })
    expect(questionBox).not.toBeChecked()
    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    await user.click(questionBox)
    await user.click(screen.getByRole('button', { name: /Place Order/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].registration_answers).toEqual({ 88: true })
  })

  it('requires the buyer to confirm the total shown after a pending refresh changes the price', async () => {
    const user = userEvent.setup()
    const baseEvent = buildMixedPassEvent()
    const eventAtPrice = (price) => ({
      ...baseEvent,
      ticket_types: baseEvent.ticket_types.map(ticket => ticket.id === 77
        ? { ...ticket, price_cents: price, current_price_cents: price, all_in_price_cents: price }
        : ticket),
    })
    let resolveArrival
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: configResponse })
      : new Promise(resolve => { resolveArrival = resolve }))
    apiClient.post.mockResolvedValue({ data: { id: 996, status: 'completed' } })
    renderCheckout({ event: eventAtPrice(1000), lineItems: [{ ticket_type_id: 77, quantity: 1 }] })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Price Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'buyer@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order.*\$10\.00/i }))

    await act(async () => { resolveArrival({ data: eventAtPrice(1500) }) })

    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)
    expect(getCheckoutAttempt(baseEvent.slug)).toBeNull()
    expect(screen.getByText('Your total is now $15.00. Review and continue.')).toBeInTheDocument()
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Price Buyer')
    await user.click(screen.getByRole('button', { name: /Place Order.*\$15\.00/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.find(([url]) => url === '/orders')[1].expected_total_cents).toBe(1500)
  })

  it('stops before creating an attempt when submit-time refresh adds a new required registration question, while allowing unchanged submissions', async () => {
    const user = userEvent.setup()
    const baseEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const eventWithNewQuestion = {
      ...baseEvent,
      registration_questions: [
        { id: 88, scope: 'order', field_type: 'text', required: true, prompt: 'Emergency Contact Name', ticket_type_ids: [] },
      ],
    }

    let resolveArrival
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${baseEvent.slug}`) {
        return new Promise((resolve) => { resolveArrival = resolve })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockResolvedValue({ data: { id: 995, status: 'completed' } })

    renderCheckout({
      event: baseEvent,
      lineItems: [{ ticket_type_id: 77, quantity: 1 }],
    })

    await user.type(await screen.findByLabelText(/Full Name/i), 'Question Buyer')
    await user.type(screen.getByLabelText(/Email Address/i), 'q@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    // Arrival refresh resolves with a new required registration question.
    await act(async () => {
      resolveArrival({ data: eventWithNewQuestion })
    })

    // Must render the new required field, preserve buyer entries, and NOT create an attempt or POST /orders.
    const emergencyInput = await screen.findByLabelText(/Emergency Contact Name/i)
    expect(emergencyInput).toBeInTheDocument()
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Question Buyer')
    expect(getCheckoutAttempt(baseEvent.slug)).toBeNull()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/orders')).toHaveLength(0)

    // Filling the new required question and resubmitting (unchanged requirements) completes cleanly.
    await user.type(emergencyInput, 'Maria Cruz')
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))
    expect(await screen.findByText('Confirmed')).toBeInTheDocument()
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(1)
    expect(orderPosts[0][1].registration_answers).toEqual({ 88: 'Maria Cruz' })
  })

  it('preserves exact original saved checkout attempt payload and key across same-URL new location.key', async () => {
    const user = userEvent.setup()
    const baseEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${baseEvent.slug}`) return Promise.resolve({ data: baseEvent })
      return new Promise(() => {})
    })
    let resolveFirstPost
    let postCount = 0
    const postedPayloads = []
    apiClient.post.mockImplementation((url, body) => {
      if (url === '/orders') {
        postCount += 1
        postedPayloads.push(body)
        if (postCount === 1) return new Promise((resolve) => { resolveFirstPost = resolve })
        return Promise.resolve({ data: { id: 996, status: 'completed' } })
      }
      if (url === '/orders/996/payment_resume') {
        return Promise.resolve({ data: { id: 996, status: 'completed', client_secret: null, event: baseEvent } })
      }
      return Promise.resolve({ data: {} })
    })

    let nav
    function NavHarness() {
      nav = useNavigate()
      return null
    }

    render(
      <HelmetProvider>
        <MemoryRouter
          initialEntries={[
            {
              pathname: `/checkout/${baseEvent.slug}`,
              state: { event: baseEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
            },
          ]}
        >
          <NavHarness />
          <Routes>
            <Route path="/checkout/:slug" element={<CheckoutPage />} />
            <Route path="/orders/:id/confirmation" element={<div data-testid="recovered-confirm">Confirmed</div>} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>
    )

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Attempt Owner')
    await user.type(screen.getByLabelText(/Email Address/i), 'owner@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(postCount).toBe(1))
    const savedBeforeNav = getCheckoutAttempt(baseEvent.slug)
    expect(savedBeforeNav).not.toBeNull()

    // Navigate to same URL with a new location.key while first /orders POST is still in flight.
    await act(async () => {
      nav(`/checkout/${baseEvent.slug}`, {
        state: { event: baseEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
      })
    })

    // Recovery replays the EXACT saved payload and checkout_key, completing confirmation cleanly.
    expect(await screen.findByTestId('recovered-confirm')).toBeInTheDocument()
    expect(postedPayloads.length).toBeGreaterThanOrEqual(2)
    expect(postedPayloads[1]).toEqual(postedPayloads[0])
    expect(postedPayloads[1].checkout_key).toBe(savedBeforeNav.payload.checkout_key)

    // Late resolution of the superseded visit's POST must not throw or corrupt state.
    await act(async () => {
      resolveFirstPost({ data: { id: 996, status: 'completed' } })
    })
  })

  it('localizes 422 age_confirmation_refresh_required and pre-submit refresh errors through buyerApiErrorMessage on non-English checkout', async () => {
    const user = userEvent.setup()
    configureEnabledLanguages(['en', 'ja'])
    const jaResources = {
      ...en,
      ageDisclosure: {
        ...en.ageDisclosure,
        refreshCheckFailed: 'JA_AGE_REFRESH_FAILED',
      },
      buyerErrors: {
        ...en.buyerErrors,
        codes: {
          ...en.buyerErrors.codes,
          age_confirmation_refresh_required: 'JA_AGE_CONFIRMATION_REFRESH_REQUIRED',
        },
      },
    }
    const localI18n = i18next.createInstance()
    await localI18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: { en: { translation: en }, ja: { translation: jaResources } },
      interpolation: { escapeValue: false },
    })

    const initialEvent = {
      ...buildMixedPassEvent({ minAge: 21, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false }),
      ticket_types: [
        {
          id: 77,
          name: 'VIP Pass',
          price_cents: 0,
          quantity_available: 10,
          admissions_per_night: 1,
          age_restriction: {
            minimum_age: 21,
            id_required: true,
            no_refund_policy: false,
            label: '21+ · photo ID required',
            confirmation_prompt: 'I confirm all attendees meet the 21+ age rule.',
            rule_version: 1,
            disclosure_version: 'age-photo-id-v1',
          },
        },
      ],
    }

    let eventGetCalls = 0
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${initialEvent.slug}`) {
        eventGetCalls += 1
        if (eventGetCalls === 1) return Promise.resolve({ data: initialEvent })
        return Promise.reject({
          response: {
            status: 500,
            data: { error: 'Raw English refresh failure should not leak' },
          },
        })
      }
      return new Promise(() => {})
    })
    apiClient.post.mockImplementation((url) => {
      if (url === '/orders') {
        return Promise.reject({
          response: {
            status: 422,
            data: {
              code: 'age_confirmation_refresh_required',
              error: 'Raw English server message should not leak',
              checkout_recovery_required: false,
            },
          },
        })
      }
      return Promise.resolve({ data: {} })
    })

    render(
      <HelmetProvider>
        <I18nextProvider i18n={localI18n}>
          <MemoryRouter
            initialEntries={[
              {
                pathname: `/checkout/${initialEvent.slug}`,
                state: { event: initialEvent, lineItems: [{ ticket_type_id: 77, quantity: 1 }] },
              },
            ]}
          >
            <Routes>
              <Route path="/checkout/:slug" element={<CheckoutPage />} />
            </Routes>
          </MemoryRouter>
        </I18nextProvider>
      </HelmetProvider>
    )

    await screen.findByTestId('checkout-age-disclosure')
    await user.type(screen.getByLabelText(/Full Name/i), 'Kenji Sato')
    await user.type(screen.getByLabelText(/Email Address/i), 'kenji@example.invalid')
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => {
      expect(screen.getAllByText('JA_AGE_CONFIRMATION_REFRESH_REQUIRED').length).toBeGreaterThanOrEqual(1)
    })
    expect(screen.queryByText('Raw English server message should not leak')).not.toBeInTheDocument()

    // Re-check age confirmation and submit again while event sync is stale; the pre-submit refresh fails with raw English.
    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => {
      expect(screen.getByText('JA_AGE_REFRESH_FAILED')).toBeInTheDocument()
    })
    expect(screen.queryByText('Raw English refresh failure should not leak')).not.toBeInTheDocument()
  })
})
