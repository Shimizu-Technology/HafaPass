import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import CheckoutPage from './CheckoutPage'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import apiClient from '../api/client'
import { getCheckoutAttempt } from '../utils/orderAccess'

vi.mock('../api/client', () => ({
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

const configResponse = {
  payment_mode: 'simulate',
  buyer_terms_version: '2026-10-24',
  service_fee_percent: '5',
  service_fee_flat_cents: 0,
  processing_fee_bearer: 'organizer',
}

function renderCheckout({ event, lineItems, catalogSelections, search = '' }) {
  return render(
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
}

describe('CheckoutPage age disclosure (p1.05)', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    window.localStorage.clear()
    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      return Promise.resolve({ data: buildMixedPassEvent() })
    })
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

    await waitFor(() => expect(screen.getByText('Attendee details updated')).toBeInTheDocument())
    expect(screen.getByLabelText(/18\+ age rule/i)).toBeChecked()
  })

  it('replays an uncertain older unchecked CheckoutAttempt with the exact original payload and key without injecting age_acknowledgement', async () => {
    const event = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })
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
})
