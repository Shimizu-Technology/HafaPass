import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import i18next from 'i18next'
import { I18nextProvider } from 'react-i18next'
import en from '../locales/en.json'
import { configureEnabledLanguages, setActiveLanguage } from '../utils/locale'
import EventCard from '../components/EventCard'
import HeroFannedDeck from '../components/HeroFannedDeck'
import TicketTypesSection from '../components/TicketTypesSection'
import { AllInPriceNote, SellerLine } from '../components/PriceDisclosure'
import CheckoutPage from '../pages/CheckoutPage'
import OrderConfirmationPage from '../pages/OrderConfirmationPage'
import apiClient from '../api/client'

vi.mock('../api/client', async importOriginal => ({ ...(await importOriginal()), default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() } }))
vi.mock('@clerk/clerk-react', () => ({ useAuth: vi.fn(() => ({ isLoaded: true, isSignedIn: false })) }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/StripeProvider', () => ({ default: ({ children }) => children }))
vi.mock('../components/PaymentForm', () => ({ default: () => null }))
vi.mock('../utils/workspace', async importOriginal => ({ ...(await importOriginal()), useAccountRole: vi.fn(() => null) }))
vi.mock('../hooks/usePaidCheckoutAdminOnly', () => ({ default: () => false }))

// A simulated Japanese catalog built in memory from en.json (the tracked ja.json
// is never read or changed). Every message is marked and its placeholders are
// moved to the front, so a value that was formatted into the English sentence
// instead of bound as a placeholder would show up as a mismatch.
function pseudoJapanese(value) {
  if (typeof value === 'string') {
    const placeholders = value.match(/{{[^}]+}}/g) || []
    const text = value.replace(/{{[^}]+}}/g, '').replace(/\s+/g, ' ').trim()
    return `【ja】${placeholders.join(' ')}${placeholders.length ? '：' : ''}${text}`
  }
  if (Array.isArray(value)) return value.map(pseudoJapanese)
  return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, pseudoJapanese(child)]))
}

const MONEY = /[−-]?\$[\d,]+\.\d{2}/g
const amounts = node => node.textContent.match(MONEY) || []
// Both catalogs keep the English words, so one query finds a control in either language.
const increase = name => screen.getByRole('button', { name: label => label.includes('Increase quantity for') && label.includes(name) })

const pseudoJaCatalog = pseudoJapanese(en)

// Renders the same screen in English and simulated Japanese using an isolated
// i18next instance (no lazyLocales backend, so tracked ja.json is never read).
async function inBothLanguages(renderScreen) {
  configureEnabledLanguages(['en', 'ja'])
  const shown = {}
  for (const language of ['en', 'ja']) {
    const testI18n = i18next.createInstance()
    await testI18n.init({
      lng: language,
      fallbackLng: 'en',
      supportedLngs: ['en', 'ja'],
      resources: {
        en: { translation: en },
        ja: { translation: pseudoJaCatalog },
      },
      interpolation: { escapeValue: false },
    })
    setActiveLanguage(language)
    const wrap = ui => <I18nextProvider i18n={testI18n}>{ui}</I18nextProvider>
    shown[language] = await renderScreen(wrap)
    cleanup()
  }
  return shown
}

beforeEach(() => {
  vi.clearAllMocks()
  window.sessionStorage.clear()
  window.localStorage.clear()
})

afterEach(() => {
  configureEnabledLanguages('en')
  setActiveLanguage('en')
})

const earlyBird = {
  id: 8, name: 'General Admission', price_cents: 2500, current_price_cents: 2000, service_fee_cents: 200, all_in_price_cents: 2200,
  regular_all_in_price_cents: 2725, active_tier: { name: 'Early Bird' }, quantity_remaining: 50, on_sale: true,
}
const vip = { id: 9, name: 'VIP', price_cents: 6000, current_price_cents: 6000, service_fee_cents: 480, all_in_price_cents: 6480, quantity_remaining: 10, on_sale: true }
const comp = { id: 10, name: 'Guest list', price_cents: 0, current_price_cents: 0, service_fee_cents: 0, all_in_price_cents: 0, quantity_remaining: 10, on_sale: true }
const seller = { seller_name: 'Island Events', ticketing_service: 'HåfaPass' }

describe('all-in pricing parity between English and Japanese', () => {
  it('leads event cards with the same fee-inclusive lowest price', async () => {
    const shown = await inBothLanguages((wrap) => {
      const { container } = render(wrap(<MemoryRouter><EventCard event={{ id: 1, title: 'Guam Night', slug: 'guam-night', status: 'published', ticket_types: [vip, earlyBird] }} /></MemoryRouter>))
      return { amounts: amounts(container), text: container.textContent }
    })
    expect(shown.en.amounts).toEqual(['$22.00', '$2.00'])
    expect(shown.ja.amounts).toEqual(shown.en.amounts)
    expect(shown.en.text).toContain('From $22.00')
    expect(shown.ja.text).toContain('【ja】$22.00：From')
    expect(shown.ja.text).toContain('【ja】$2.00：Includes service fee')
  })

  it('preserves the <Trans> label span and all-in price in HeroFannedDeck when reordered', async () => {
    const heroEvent = {
      id: 1, title: 'Guam Night', slug: 'guam-night', status: 'published',
      venue_name: 'Tumon Bay', starts_at: '2026-11-20T09:00:00Z', timezone: 'Pacific/Guam',
      ticket_types: [vip, earlyBird],
    }
    const shown = await inBothLanguages((wrap) => {
      const { container } = render(wrap(<MemoryRouter><HeroFannedDeck events={[heroEvent]} /></MemoryRouter>))
      const priceLabel = Array.from(container.querySelectorAll('span')).find(node => node.textContent === 'From')
      return { amounts: amounts(container), text: container.textContent, labelClass: priceLabel?.className }
    })
    expect(shown.en.amounts).toEqual(['$22.00'])
    expect(shown.ja.amounts).toEqual(shown.en.amounts)
    expect(shown.en.text).toContain('From $22.00')
    expect(shown.ja.text).toContain('【ja】$22.00：From')
    expect(shown.ja.labelClass).toContain('text-neutral-700')
  })

  it('shows the same all-in prices, component breakdown, promotions and selected total on event detail', async () => {
    const shown = await inBothLanguages(async (wrap) => {
      const onCheckout = vi.fn()
      const { container } = render(wrap(<MemoryRouter>
        <TicketTypesSection ticketTypes={[earlyBird, vip, comp]} onCheckout={onCheckout} />
        <AllInPriceNote ticketTypes={[earlyBird, vip, comp]} />
        <SellerLine seller={seller} />
      </MemoryRouter>))
      const user = userEvent.setup()
      await user.click(increase('General Admission'))
      await user.click(increase('General Admission'))
      await user.click(increase('VIP'))
      await user.click(increase('Guest list'))
      await user.click(screen.getByRole('button', { name: /Checkout/ }))
      // The headline all-in price comes before, and is larger than, its ticket + fee breakdown.
      const headline = screen.getByText(content => content.includes('Early Bird') && content.includes('$22.00'), { selector: 'p' })
      const breakdown = screen.getByText(content => content.includes('$20.00') && content.includes('$2.00'), { selector: 'p' })
      expect(headline.compareDocumentPosition(breakdown) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
      expect(headline).toHaveClass('text-sm', 'font-semibold')
      expect(breakdown).toHaveClass('text-xs')
      return {
        amounts: amounts(container),
        checkout: screen.getByRole('button', { name: /Checkout/ }).textContent.match(MONEY),
        request: onCheckout.mock.calls[0][0],
        note: screen.getByTestId('all-in-note').textContent,
        seller: screen.getByTestId('seller-line').textContent,
      }
    })
    expect(shown.en.amounts).toEqual(['$22.00', '$27.25', '$20.00', '$2.00', '$64.80', '$60.00', '$4.80', '$108.80'])
    expect(shown.ja.amounts).toEqual(shown.en.amounts)
    expect(shown.ja.checkout).toEqual(['$108.80'])
    expect(shown.ja.request).toEqual(shown.en.request)
    expect(shown.ja.note).toBe('【ja】{{platform}}：Prices include all mandatory fees. The service fee pays for ticketing.'.replace('{{platform}}', 'HåfaPass'))
    expect(shown.ja.seller).toContain('Island Events')
    expect(shown.ja.seller).toContain('HåfaPass')
  })

  it('prices checkout identically with a carried promotion, comp ticket, optional add-on and fees', async () => {
    const event = {
      id: 38, slug: 'paid-event', title: 'Paid Event', timezone: 'Pacific/Guam', buyer_fee_percent: 100, seller,
      ticket_types: [earlyBird, comp],
      catalog_items: [{ id: 90, name: 'Event T-Shirt', kind: 'merchandise', price_cents: 2500, quantity_remaining: 10 }],
    }
    apiClient.get.mockImplementation(url => url === '/config'
      ? Promise.resolve({ data: { payment_mode: 'simulate', buyer_terms_version: 'buyer-v1', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform' } })
      : url === '/events/paid-event' ? Promise.resolve({ data: event }) : new Promise(() => {}))
    apiClient.post.mockImplementation(url => url === '/promo_codes/validate'
      ? Promise.resolve({ data: { valid: true, promo_code_id: 41, code: 'ISLAND', discount_cents: 400, description: 'Island discount' } })
      : new Promise(() => {}))

    const shown = await inBothLanguages(async (wrap) => {
      render(wrap(<HelmetProvider><MemoryRouter initialEntries={[{ pathname: '/checkout/paid-event', search: '?code=ISLAND', state: {
        event, lineItems: [{ ticket_type_id: 8, quantity: 2 }, { ticket_type_id: 10, quantity: 1 }], catalogSelections: { 90: { quantity: 1 } },
      } }]}><Routes><Route path="/checkout/:slug" element={<CheckoutPage />} /></Routes></MemoryRouter></HelmetProvider>))
      await screen.findByText(content => content.includes('Island discount'))
      const summary = screen.getByRole('heading', { name: /Order summary/i }).parentElement
      expect(within(summary).getByText('ISLAND')).toBeInTheDocument()
      const total = within(summary).getAllByText(/\$[\d,]+\.\d{2}/).at(-1)
      // The total is the last and boldest amount in the summary.
      expect(total).toHaveClass('font-bold', 'text-lg')
      return { amounts: amounts(summary), total: total.textContent, free: within(summary).queryAllByText(/Free/).length, translated: summary.textContent.includes('【ja】') }
    })
    // Lines: 2 × $22.00 all-in, the comp ticket (free) and the $25.00 T-shirt. Subtotal 2 × $20.00 + $25.00,
    // the $4.00 service fee, then the ISLAND $4.00 discount.
    expect(shown.en.amounts).toEqual(['$44.00', '$25.00', '$65.00', '$4.00', '-$4.00', '$65.00'])
    expect(shown.ja.amounts).toEqual(shown.en.amounts)
    expect(shown.ja.total).toBe(shown.en.total)
    expect(shown.ja.free).toBe(shown.en.free)
    expect([shown.en.translated, shown.ja.translated]).toEqual([false, true])
  })

  it('shows the same receipt, refunds, seller and card on order confirmation', async () => {
    const order = {
      id: 922, reference: 'HP-922', status: 'partially_refunded', buyer_email: 'guest@example.invalid',
      subtotal_cents: 6900, service_fee_cents: 400, discount_cents: 400, total_cents: 6900, refunded_cents: 2200,
      processing_fee_bearer: 'platform', payment_method: { card_brand: 'visa', last4: '4242' },
      seller: { seller_name: 'Island Events', ticketing_service: 'HåfaPass' },
      order_items: [
        { id: 1, name: 'General Admission', quantity: 2, subtotal_cents: 4400, item_kind: 'ticket' },
        { id: 2, name: 'Guest list', quantity: 1, subtotal_cents: 0, item_kind: 'ticket' },
        { id: 3, name: 'Event T-Shirt', quantity: 1, subtotal_cents: 2500, item_kind: 'merchandise' },
      ],
      refund_history: [{ id: 7, amount_cents: 2200, status: 'succeeded', requested_at: '2026-12-01T00:00:00Z' }],
      tickets: [],
      event: { slug: 'paid-event', title: 'Paid Event', status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-12-12T08:00:00Z' },
    }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { launch_capabilities: {} } : order }))

    const shown = await inBothLanguages(async (wrap) => {
      const { container } = render(wrap(<MemoryRouter initialEntries={['/orders/922/confirmation']}><Routes><Route path="/orders/:id/confirmation" element={<OrderConfirmationPage />} /></Routes></MemoryRouter>))
      await screen.findByTestId('receipt-seller')
      const total = screen.getAllByText('$69.00').find(node => node.parentElement.className.includes('text-lg'))
      expect(total.parentElement).toHaveClass('font-bold')
      return { amounts: amounts(container), seller: screen.getByTestId('receipt-seller').textContent, translated: container.textContent.includes('【ja】') }
    })
    expect(shown.en.amounts).toEqual(expect.arrayContaining(['$44.00', '$25.00', '$69.00', '$4.00', '−$4.00', '−$22.00', '$22.00']))
    expect(shown.ja.amounts).toEqual(shown.en.amounts)
    expect(shown.ja.seller).toContain('Island Events')
    expect([shown.en.translated, shown.ja.translated]).toEqual([false, true])
  })
})
