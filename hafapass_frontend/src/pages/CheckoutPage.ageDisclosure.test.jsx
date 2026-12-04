import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import CheckoutPage from './CheckoutPage'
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

  it('renders server no-refund copy when enabled and refreshes cleanly on 422 age_confirmation_refresh_required without losing buyer info', async () => {
    const user = userEvent.setup()
    const initialEvent = buildMixedPassEvent({ minAge: 18, ruleVersion: 1, disclosureVersion: 'age-photo-id-v1', noRefund: false })
    const updatedEvent = buildMixedPassEvent({ minAge: 21, ruleVersion: 2, disclosureVersion: 'age-no-refund-v1', noRefund: true })

    apiClient.get.mockImplementation((url) => {
      if (url === '/config') return Promise.resolve({ data: configResponse })
      if (url === `/events/${initialEvent.slug}`) return Promise.resolve({ data: updatedEvent })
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

    await user.type(screen.getByLabelText(/Full Name/i), 'Ana Cruz')
    await user.type(screen.getByLabelText(/Email Address/i), 'ana@example.invalid')
    await user.click(screen.getByLabelText(/18\+ age rule/i))
    await user.click(screen.getByLabelText(/I agree to the/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    // After 422 refresh required, rejected attempt is cleared, event reloads with 21+ no-refund copy, checkbox is unchecked, buyer info kept.
    await waitFor(() => {
      expect(screen.getByTestId('checkout-age-no-refund-notice')).toHaveTextContent('non-refundable')
    })
    expect(getCheckoutAttempt(initialEvent.slug)).toBeNull()
    expect(screen.getByLabelText(/Full Name/i)).toHaveValue('Ana Cruz')
    expect(screen.getByLabelText(/21\+ age rule/i)).not.toBeChecked()

    await user.click(screen.getByLabelText(/21\+ age rule/i))
    await user.click(screen.getByRole('button', { name: /Place Order|Get Free Tickets/i }))

    await waitFor(() => expect(screen.getByText('Confirmed')).toBeInTheDocument())
    const orderPosts = apiClient.post.mock.calls.filter(([url]) => url === '/orders')
    expect(orderPosts).toHaveLength(2)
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
})
