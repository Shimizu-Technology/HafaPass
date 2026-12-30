import { expect, test } from '@playwright/test'
import { join } from 'node:path'
import process from 'node:process'

const json = (route, body) => route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) })
const screenshotDir = process.env.QA_SCREENSHOT_DIR || ''

const syntheticEvent = {
  id: 701,
  slug: 'reef-lantern-showcase',
  title: 'Reef Lantern Showcase (Demo)',
  short_description: 'Evening coastal showcase with synthetic demo data.',
  description: 'Synthetic demo event verifying venue directions and getting-there notes.',
  status: 'published',
  purchasable: true,
  category: 'music',
  category_label: 'Music',
  age_restriction: 'all_ages',
  timezone: 'Pacific/Guam',
  starts_at: '2099-11-20T09:00:00Z',
  ends_at: '2099-11-20T12:00:00Z',
  doors_open_at: '2099-11-20T08:30:00Z',
  venue_name: 'Starfruit Bay Pavilion',
  venue_address: '410 Lagoon Loop, Tumon',
  venue_city: 'Tumon',
  latitude: 13.514321,
  longitude: 144.806543,
  getting_there_notes: 'Free parking in the north lot behind the pavilion. Enter through Gate B next to the coral wall.',
  attendee_count: 0,
  attendees_preview: [],
  organizer: { id: 12, business_name: 'Lantern Coast Productions (Demo)', slug: 'lantern-coast-demo', verified: true },
  seller: { seller_name: 'Lantern Coast Productions (Demo)', ticketing_service: 'HåfaPass', line: 'Sold by Lantern Coast Productions (Demo) · Tickets by HåfaPass' },
  ticket_types: [
    { id: 1, name: 'General Admission', price_cents: 2500, current_price_cents: 2500, all_in_price_cents: 2750, service_fee_cents: 250, on_sale: true, quantity_remaining: 40 },
  ],
}

const syntheticOrder = {
  id: 801,
  reference: 'HP-DEMO-801',
  event_id: syntheticEvent.id,
  status: 'completed',
  buyer_status: 'completed',
  currency: 'usd',
  subtotal_cents: 2500,
  service_fee_cents: 250,
  discount_cents: 0,
  total_cents: 2750,
  refunded_cents: 0,
  buyer_email: 'demo.buyer@synthetic.invalid',
  buyer_name: 'Demo Attendee',
  payment_environment: 'simulate',
  receipt_available: true,
  event: syntheticEvent,
  seller: syntheticEvent.seller,
  order_items: [
    { id: 1, name: 'General Admission', item_kind: 'ticket', quantity: 1, unit_price_cents: 2500, subtotal_cents: 2500 },
  ],
  tickets: [
    {
      id: 901,
      display_credential: 'demo-ticket-cred-901',
      scan_credential: 'demo-scan-cred-901',
      status: 'issued',
      admission_allowed: true,
      attendee_name: 'Demo Attendee',
      ticket_type: { id: 1, name: 'General Admission', price_cents: 2500 },
    },
  ],
  refund_history: [],
}

const syntheticTicket = {
  id: 901,
  status: 'issued',
  admission_allowed: true,
  scan_credential: 'demo-scan-cred-901',
  attendee_name: 'Demo Attendee',
  wallet_availability: { apple: false, google: false },
  event: syntheticEvent,
  seller: syntheticEvent.seller,
  ticket_type: { id: 1, name: 'General Admission', price_cents: 2500 },
}

async function stubApi(page) {
  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { environment: 'test', payment_mode: 'simulate', launch_capabilities: {} }))
  await page.route('**/api/v1/events/reef-lantern-showcase*', route => json(route, syntheticEvent))
  await page.route('**/api/v1/orders/801', route => json(route, syntheticOrder))
  await page.route('**/api/v1/tickets/demo-ticket-cred-901', route => json(route, syntheticTicket))
}

for (const [width, height] of [[390, 844], [1280, 900]]) {
  test(`venue directions chooser and getting-there notes work cleanly at ${width}px without third-party requests`, async ({ page, context }) => {
    const mapOrThirdPartyRequests = []
    page.on('request', request => {
      const url = request.url()
      if (/^https?:\/\//.test(url)
        && !url.startsWith('http://127.0.0.1')
        && !url.startsWith('http://localhost')
        && !url.startsWith('https://js.stripe.com/')) {
        mapOrThirdPartyRequests.push(url)
      }
    })

    await stubApi(page)
    await page.setViewportSize({ width, height })

    // 1. Event page + open chooser
    await page.goto('/events/reef-lantern-showcase')
    await expect(page.getByRole('heading', { name: 'Reef Lantern Showcase (Demo)' })).toBeVisible()
    await expect(page.getByText(/Free parking in the north lot/)).toBeVisible()
    const eventTrigger = page.getByRole('button', { name: 'Get directions' })
    await expect(eventTrigger).toBeVisible()
    const triggerBox = await eventTrigger.boundingBox()
    expect(triggerBox.height).toBeGreaterThanOrEqual(44)
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `event-page-${width}.png`), fullPage: false })
    }

    await eventTrigger.click()
    const dialog = page.getByRole('dialog', { name: 'Get directions' })
    await expect(dialog).toBeVisible()
    const googleLink = dialog.getByRole('link', { name: /Google Maps/ })
    const appleLink = dialog.getByRole('link', { name: /Apple Maps/ })
    const wazeLink = dialog.getByRole('link', { name: /Waze/ })
    await expect(googleLink).toHaveAttribute('href', 'https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=en')
    await expect(appleLink).toHaveAttribute('href', 'https://maps.apple.com/?daddr=13.514321,144.806543')
    await expect(wazeLink).toHaveAttribute('href', 'https://waze.com/ul?ll=13.514321,144.806543&navigate=yes')
    for (const link of [googleLink, appleLink, wazeLink]) {
      await expect(link).toHaveAttribute('rel', 'noopener noreferrer')
      const box = await link.boundingBox()
      expect(box.height).toBeGreaterThanOrEqual(44)
    }
    const copyBtn = dialog.getByRole('button', { name: 'Copy address' })
    expect((await copyBtn.boundingBox()).height).toBeGreaterThanOrEqual(44)
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `chooser-open-${width}.png`), fullPage: false })
    }
    await page.keyboard.press('Escape')
    await expect(dialog).toBeHidden()
    await expect(eventTrigger).toBeFocused()

    // 2. Order confirmation page
    await page.goto('/orders/801/confirmation')
    await expect(page.getByText('HP-DEMO-801')).toBeVisible()
    await expect(page.getByText(/Free parking in the north lot/)).toBeVisible()
    const orderTrigger = page.getByRole('button', { name: 'Get directions' })
    await expect(orderTrigger).toBeVisible()
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `order-confirmation-${width}.png`), fullPage: true })
    }

    // 3. Single ticket view (online -> cached -> offline fallback)
    await page.goto('/tickets/demo-ticket-cred-901')
    await expect(page.getByText('Starfruit Bay Pavilion', { exact: true })).toBeVisible()
    await expect(page.getByText(/Free parking in the north lot/)).toBeVisible()
    const ticketTrigger = page.getByRole('button', { name: 'Get directions' })
    await expect(ticketTrigger).toBeVisible()
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `ticket-view-${width}.png`), fullPage: true })
    }

    // Verify localStorage holds only public venue directions — never credentials or PII
    const storageDump = await page.evaluate(() => JSON.stringify(window.localStorage))
    expect(storageDump).not.toContain('demo-scan-cred-901')
    expect(storageDump).not.toContain('demo-ticket-cred-901')
    expect(storageDump).not.toContain('Demo Attendee')
    expect(storageDump).not.toContain('demo.buyer@synthetic.invalid')

    // Simulate API failure/offline and reload: ticket unavailable alert renders AND saved venue directions remain usable
    await page.unroute('**/api/v1/tickets/demo-ticket-cred-901')
    await page.route('**/api/v1/tickets/demo-ticket-cred-901', route => route.abort('internetdisconnected'))
    await context.setOffline(false) // keep Vite dev server reachable while API is offline
    await page.reload()
    await expect(page.getByText("We couldn't load this ticket.", { exact: true })).toBeVisible()
    await expect(page.getByText('Saved venue directions')).toBeVisible()
    await expect(page.getByText(/Free parking in the north lot/)).toBeVisible()
    await expect(page.getByRole('button', { name: 'Get directions' })).toBeVisible()

    await expect(page.locator('iframe')).toHaveCount(0)
    expect(mapOrThirdPartyRequests).toEqual([])
  })
}
