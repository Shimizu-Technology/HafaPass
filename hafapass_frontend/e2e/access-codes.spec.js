import { expect, test } from '@playwright/test'

const json = (route, body, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) })

// A sponsor VIP presale: the VIP type is hidden until the buyer opens the
// organizer's ?code=VIP link. The mock API keeps one VIP use, so the second
// buyer meets the cap at checkout and then on the event page.
test('hidden VIP tickets open from a code link, sell once, then explain the cap', async ({ page, browser }) => {
  const startsAt = new Date(Date.now() + 14 * 86400_000).toISOString()
  const general = { id: 7, name: 'General Admission', price_cents: 2000, current_price_cents: 2000, all_in_price_cents: 2000, service_fee_cents: 0, quantity_available: 200,
    quantity_sold: 0, quantity_remaining: 200, on_sale: true, max_per_order: 10 }
  const vip = { id: 8, name: 'Sponsor VIP', price_cents: 7500, current_price_cents: 7500, all_in_price_cents: 7500, service_fee_cents: 0, quantity_available: 20,
    quantity_sold: 0, quantity_remaining: 20, on_sale: true, max_per_order: 4 }
  const base = {
    id: 42, slug: 'ambros-night', title: 'Ambros Sponsor Night', description: 'Sponsor appreciation night', status: 'published',
    starts_at: startsAt, timezone: 'Pacific/Guam', venue_name: 'Tumon Bay', purchasable: true, fee_policy: 'organizer_absorbs',
    buyer_fee_percent: 0, organizer: { business_name: 'Ambros Events', verified: true }, attendee_count: 0, attendees_preview: [],
    accepts_codes: true, ticket_types: [general],
  }
  let vipUses = 0
  const submitted = []
  const eventFor = url => {
    const code = new URL(url).searchParams.get('code')
    if (!code) return base
    if (code !== 'VIP') return { ...base, applied_code: { code, valid: false, error_code: 'not_found', error: "This code isn't valid for this event" } }
    if (vipUses >= 1) return { ...base, applied_code: { code, valid: false, error_code: 'used_up', error: 'This code has reached its usage limit' } }
    return { ...base, ticket_types: [general, vip], applied_code: { code: 'VIP', valid: true, kind: 'access', description: null,
      unlocked_ticket_type_ids: [8], ticket_type_ids: [8] } }
  }
  const order = { id: 99, reference: 'HP-VIP1', status: 'completed', buyer_email: 'first@example.com', buyer_name: 'First Buyer',
    subtotal_cents: 7500, service_fee_cents: 0, discount_cents: 0, total_cents: 7500, refunded_cents: 0, ticket_access_blocked: false,
    event: base, order_items: [{ id: 1, name: 'Sponsor VIP', quantity: 1, subtotal_cents: 7500 }], tickets: [] }
  const mockApi = async target => {
    await target.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await target.route('**/api/v1/config', route => json(route, { payment_mode: 'simulate', service_fee_percent: 3,
      service_fee_flat_cents: 50, buyer_terms_version: 'buyer-v1' }))
    await target.route('**/api/v1/events/ambros-night*', route => json(route, eventFor(route.request().url())))
    await target.route('**/api/v1/marketplace_funnel_events', route => json(route, {}))
    await target.route('**/api/v1/promo_codes/validate', route => json(route, vipUses >= 1
      ? { valid: false, error: 'This code has reached its usage limit' }
      : { valid: true, promo_code_id: 5, code: 'VIP', kind: 'access', discount_cents: 0, description: null, ticket_type_ids: [8] }))
    await target.route('**/api/v1/orders', async route => {
      if (route.request().method() !== 'POST') return route.continue()
      const payload = route.request().postDataJSON()
      submitted.push(payload)
      if (vipUses >= 1) return json(route, { error: 'Code VIP is no longer available: it has reached its usage limit' }, 422)
      vipUses += 1
      return json(route, order, 201)
    })
    await target.route('**/api/v1/orders/99', route => json(route, order))
  }

  await page.setViewportSize({ width: 375, height: 812 })
  await mockApi(page)
  const second = await browser.newContext({ viewport: { width: 375, height: 812 } })
  const late = await second.newPage()
  await mockApi(late)

  // Without the code the VIP type does not exist on the page.
  await page.goto('/events/ambros-night')
  await expect(page.getByText('General Admission').first()).toBeVisible()
  await expect(page.getByText('Sponsor VIP')).toHaveCount(0)

  // The late buyer reaches checkout with the code before the last use goes.
  await late.goto('/events/ambros-night?code=VIP')
  await late.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }).click()
  await late.getByRole('button', { name: /Checkout/ }).first().click()
  await expect(late).toHaveURL(/\/checkout\/ambros-night\?code=VIP$/)
  await expect(late.getByText('Access code', { exact: true })).toBeVisible()

  // The code link shows and sells the VIP type.
  await page.goto('/events/ambros-night?code=VIP&ref=JOSE10')
  await expect(page.getByText('Code VIP applied')).toBeVisible()
  await expect(page.getByText('Unlocked: Sponsor VIP')).toBeVisible()
  await page.getByRole('button', { name: 'Increase quantity for Sponsor VIP' }).click()
  await page.getByRole('button', { name: /Checkout/ }).first().click()
  await expect(page).toHaveURL(/\/checkout\/ambros-night\?code=VIP&ref=JOSE10$/)
  await expect(page.getByText('Needed for Sponsor VIP')).toBeVisible()
  await page.getByLabel('Full name').fill('First Buyer')
  await page.getByLabel('Email address').fill('first@example.com')
  await page.locator('input#termsAccepted:visible').check()
  await page.getByRole('button', { name: /Place order/ }).click()
  await expect(page.getByRole('heading', { name: 'Your order is confirmed' })).toBeVisible()
  expect(submitted[0]).toMatchObject({ promo_code: 'VIP', referral_code: 'JOSE10', line_items: [{ ticket_type_id: 8, quantity: 1 }] })

  // The cap is reached: the late buyer's checkout gets a clear message.
  await late.getByLabel('Full name').fill('Late Buyer')
  await late.getByLabel('Email address').fill('late@example.com')
  await late.locator('input#termsAccepted:visible').check()
  await late.getByRole('button', { name: /Place order/ }).click()
  await expect(late.getByText('Code VIP is no longer available: it has reached its usage limit')).toBeVisible()

  // Opening the link again explains the cap and keeps the public tickets.
  await late.goto('/events/ambros-night?code=VIP')
  await expect(late.getByRole('alert')).toContainText('Code VIP has reached its limit. No more tickets are available with it.')
  await expect(late.getByText('Sponsor VIP')).toHaveCount(0)
  await expect(late.getByText('General Admission').first()).toBeVisible()
  expect(await late.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  await second.close()
})
