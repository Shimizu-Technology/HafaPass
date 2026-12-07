import { expect, test } from '@playwright/test'

const json = (route, body, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) })
const event = {
  id: 601, slug: 'guam-community-night', title: 'Guam Community Night: Music and Food with Our Neighbors',
  description: 'A long event description. '.repeat(70), status: 'published', starts_at: '2099-10-11T08:00:00Z',
  timezone: 'Pacific/Guam', venue_name: 'Community Venue in Tamuning', purchasable: true,
  attendee_count: 10, attendees_preview: ['Ada', 'Ben', 'Cam', 'Dan', 'Eve', 'Fay', 'Gia', 'Hal'], show_attendees: true,
  fee_policy: 'organizer_absorbs', buyer_fee_percent: 0,
  ticket_types: [
    { id: 9, name: 'Earlier free tickets', price_cents: 0, quantity_remaining: 0, on_sale: false },
    { id: 10, name: 'General admission with dinner and entertainment', description: 'Entry, dinner and performances included.',
      price_cents: 2000, current_price_cents: 1250, quantity_remaining: 20, on_sale: true },
  ],
}
async function prepare(page) {
  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { payment_mode: 'simulate', service_fee_percent: 0,
    service_fee_flat_cents: 0, buyer_terms_version: 'qa-v1' }))
  await page.route('**/api/v1/events/guam-community-night', route => json(route, event))
  await page.route('**/api/v1/marketplace*', route => json(route, {}))
}

for (const [width, height] of [[375, 812], [1024, 768], [1280, 800], [1440, 900]]) {
  test(`event artwork keeps purchasing reachable at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height })
    await prepare(page)
    const covered = { ...event, image_asset_host: 'art.example.test', cover_image_url: 'https://art.example.test/uploads/cover.jpg' }
    await page.route(covered.cover_image_url, route => route.fulfill({ path: 'public/og-host.jpg', contentType: 'image/jpeg' }))
    await page.route('**/api/v1/events/guam-community-night', route => json(route, covered))
    await page.goto('/events/guam-community-night')
    await expect(page.getByRole('heading', { name: event.title })).toBeVisible()
    await page.evaluate(() => document.fonts.ready)
    const layout = await page.evaluate(() => {
      const rect = selector => document.querySelector(selector).getBoundingClientRect().toJSON()
      return { panel: rect('#tickets'), row: rect('#tickets h3'), image: rect('main img'),
        title: rect('h1'), about: [...document.querySelectorAll('h2')].find(node => node.textContent === 'About').getBoundingClientRect().top,
        width: document.documentElement.clientWidth, content: document.documentElement.scrollWidth }
    })
    expect(layout.content).toBeLessThanOrEqual(layout.width)
    if (width >= 1024) {
      expect(layout.row.bottom).toBeLessThan(height)
      expect(layout.panel.left).toBeGreaterThan(layout.image.right)
      await expect(page.getByRole('link', { name: 'Get tickets', exact: true })).toBeHidden()
      await page.evaluate(() => window.scrollTo(0, 400))
      const stickyTop = await page.locator('#tickets > div').evaluate(node => node.getBoundingClientRect().top)
      expect(stickyTop).toBeCloseTo(96, 0)
    } else {
      expect(layout.image.bottom).toBeLessThan(layout.title.top)
      expect(layout.image.bottom).toBeLessThan(layout.panel.top)
      expect(layout.panel.top).toBeLessThan(layout.about)
      await page.getByRole('link', { name: 'Get tickets', exact: true }).click()
      await expect(page.locator('#tickets h2')).toBeInViewport()
      await page.getByRole('button', { name: 'Read more', exact: true }).click()
      await page.getByRole('heading', { name: 'About', exact: true }).evaluate(node => node.scrollIntoView({ block: 'start' }))
      await expect(page.getByTestId('mobile-buy-bar')).toHaveAttribute('data-visible', 'true')
      await page.getByTestId('mobile-buy-bar').getByRole('link', { name: 'Get tickets', exact: true }).click()
      await expect(page.locator('#tickets')).toBeFocused()
      await expect(page.locator('#tickets h2')).toBeInViewport()
    }
  })
}

for (const width of [320, 390, 1440]) {
  test(`buyer can select the current ticket and keep its displayed estimate on checkout at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 })
    await page.emulateMedia({ reducedMotion: 'reduce' })
    await prepare(page)
    await page.route('https://fonts.googleapis.com/**', route => route.abort())
    await page.route('https://fonts.gstatic.com/**', route => route.abort())
    await page.goto('/events/guam-community-night')
    await expect(page.getByRole('heading', { name: event.title })).toBeVisible()
    await page.evaluate(() => document.fonts.ready)
    expect(await page.evaluate(() => [...document.fonts].some(font => font.family.includes('Plus Jakarta Sans Variable') && font.status === 'loaded'))).toBe(true)
    const layout = await page.evaluate(() => ({
      width: document.documentElement.clientWidth, content: document.documentElement.scrollWidth,
      ticketsTop: document.querySelector('#tickets').getBoundingClientRect().top,
      aboutTop: [...document.querySelectorAll('h2')].find(element => element.textContent === 'About').getBoundingClientRect().top,
    }))
    expect(layout.content).toBeLessThanOrEqual(layout.width)
    if (width < 1024) expect(layout.ticketsTop).toBeLessThan(layout.aboutTop)
    await page.getByRole('button', { name: 'Increase quantity for General admission with dinner and entertainment', exact: true }).click()
    await expect(page.getByRole('button', { name: /Checkout/ })).toContainText('$12.50')
    await page.getByRole('button', { name: /Checkout/ }).click()
    await expect(page).toHaveURL(/\/checkout\/guam-community-night$/)
    await expect(page.getByLabel('Full name')).toBeVisible()
    await expect(page.getByText('General admission with dinner and entertainment', { exact: true })).toBeVisible()
    await expect(page.getByText('$12.50', { exact: true }).first()).toBeVisible()
  })
}

test('buyer-pays prices are all-in from the first display through the checkout total', async ({ page }) => {
  await prepare(page)
  const allIn = { ...event, fee_policy: 'buyer_pays', buyer_fee_percent: 100, service_fee_includes_processing: true,
    seller: { seller_name: 'Island Nights', ticketing_service: 'HåfaPass', line: 'Sold by Island Nights · Tickets by HåfaPass' },
    ticket_types: [{ id: 10, name: 'General admission with dinner and entertainment', price_cents: 1999, current_price_cents: 1999,
      all_in_price_cents: 2199, service_fee_cents: 200, quantity_remaining: 20, on_sale: true }] }
  await page.route('**/api/v1/config', route => json(route, { payment_mode: 'simulate', service_fee_percent: 5,
    service_fee_flat_cents: 100, processing_fee_bearer: 'platform', buyer_terms_version: 'qa-v1' }))
  await page.route('**/api/v1/events/guam-community-night', route => json(route, allIn))
  await page.goto('/events/guam-community-night')
  const tickets = page.locator('#tickets')
  await expect(tickets.getByText('$21.99', { exact: true })).toBeVisible()
  await expect(tickets.getByText('$19.99 ticket + $2.00 service fee')).toBeVisible()
  await expect(tickets.getByText('Sold by Island Nights · Tickets by HåfaPass')).toBeVisible()
  await tickets.getByRole('button', { name: 'Increase quantity for General admission with dinner and entertainment', exact: true }).click()
  await tickets.getByRole('button', { name: 'Increase quantity for General admission with dinner and entertainment', exact: true }).click()
  await expect(tickets.getByRole('button', { name: /Checkout/ })).toContainText('$43.98')
  await tickets.getByRole('button', { name: /Checkout/ }).click()
  await expect(page).toHaveURL(/\/checkout\/guam-community-night$/)
  await expect(page.getByText('$4.00', { exact: true })).toBeVisible()
  await expect(page.getByText('$43.98', { exact: true }).first()).toBeVisible()
})

test('an event outage retries in place instead of pretending the event is missing', async ({ page }) => {
  await prepare(page)
  let requests = 0
  let restored = false
  await page.route('**/api/v1/events/guam-community-night', route => {
    requests += 1
    return !restored ? json(route, { error: 'Synthetic outage' }, 503) : json(route, event)
  })
  await page.goto('/events/guam-community-night')
  await expect(page.getByRole('alert')).toContainText('couldn’t load')
  const failedRequests = requests
  restored = true
  await page.getByRole('button', { name: 'Retry event', exact: true }).click()
  await expect(page.getByRole('heading', { name: event.title })).toBeVisible()
  expect(requests).toBeGreaterThan(failedRequests)
  await expect(page).toHaveURL(/\/events\/guam-community-night$/)
})


test('opening an event preserves filters without rewriting the event URL from an exiting listing', async ({ page }) => {
  await prepare(page)
  await page.route('**/api/v1/event_categories', route => json(route, { categories: [] }))
  await page.route('**/api/v1/events**', route => new URL(route.request().url()).pathname === '/api/v1/events'
    ? json(route, { events: [event], meta: { current_page: 1, total_pages: 1, total_count: 1 } }) : route.fallback())
  await page.goto('/events?search=Music')
  await page.getByRole('link', { name: /Guam Community Night/ }).click()
  await expect(page).toHaveURL(/\/events\/guam-community-night$/)
  const back = page.getByRole('link', { name: 'All events', exact: true })
  await expect(back).toHaveAttribute('href', '/events?search=Music')
  await back.click()
  await expect(page.getByRole('textbox', { name: 'Search events and venues' })).toHaveValue('Music')
})

test('busy checkout announces the retry and submits the same selection and key', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepare(page)
  const requests = []
  const completed = {
    id: 100, reference: 'QA-RUSH-100', status: 'completed', event, guest_access_token: 'qa-guest-order',
    buyer_email: 'buyer@example.invalid', buyer_name: 'Rush Buyer',
    subtotal_cents: 1250, service_fee_cents: 0, discount_cents: 0, total_cents: 1250,
    tickets: [], order_items: [],
  }
  await page.route('**/api/v1/orders/100', route => json(route, completed))
  await page.route('**/api/v1/orders', route => {
    requests.push(route.request().postDataJSON())
    if (requests.length === 1) {
      return route.fulfill({ status: 503, headers: { 'Retry-After': '1' }, json: { code: 'checkout_busy' } })
    }
    return json(route, completed, 201)
  })

  await page.goto('/events/guam-community-night')
  await page.getByRole('button', { name: 'Increase quantity for General admission with dinner and entertainment' }).click()
  await page.getByRole('button', { name: /Checkout/ }).click()
  await page.getByLabel('Full name').fill('Rush Buyer')
  await page.getByLabel('Email address').fill('buyer@example.invalid')
  await page.locator('input#termsAccepted:visible').check()
  await page.getByRole('button', { name: /Place order/ }).click()
  await expect(page.getByRole('status').filter({ hasText: /Lots of people are buying/ })).toBeVisible()
  await expect(page.getByLabel('Full name')).toHaveValue('Rush Buyer')
  await expect(page).toHaveURL(/\/orders\/100\/confirmation$/)
  await expect(page.getByRole('heading', { name: 'Your order is confirmed' })).toBeVisible()
  expect(requests).toHaveLength(2)
  expect(requests[0].checkout_key).toMatch(/^[a-f0-9]{64}$/)
  expect(requests[1]).toEqual(requests[0])
})

test('waiting room keeps the buyer’s place on refresh and sends admission with the original selection', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepare(page)
  const queuedEvent = { ...event, checkout_waiting_room_enabled: true }
  await page.route('**/api/v1/events/guam-community-night', route => json(route, queuedEvent))
  const visits = []
  let joined = false
  const opensAt = '2099-01-04T00:00:00Z'
  let admitted = false
  await page.route(url => url.pathname === '/api/v1/events/guam-community-night/waiting_room', route => {
    const request = route.request()
    const visitor = request.headers()['x-waiting-room-id']
    const method = request.method()
    const ticketTypeIds = method === 'POST' ? request.postDataJSON()?.ticket_type_ids
      : new URL(request.url()).searchParams.getAll('ticket_type_ids[]').map(Number)
    visits.push({ method, visitor, ticketTypeIds })
    if (method === 'POST') joined = true
    if (!joined) return json(route, { status: 'rejoin', place_lost: false })
    if (admitted) return json(route, { status: 'admitted', slug: event.slug,
      admission_token: 'qa-signed-admission', expires_at: new Date(Date.now() + 900_000).toISOString() })
    return json(route, { status: 'waiting', slug: event.slug, title: event.title, position: 4, sales_open_at: opensAt, poll_after: 15 })
  })
  let request
  const completed = {
    id: 102, reference: 'QA-QUEUE-102', status: 'completed', event, guest_access_token: 'qa-guest-order',
    buyer_email: 'buyer@example.invalid', buyer_name: 'Queue Buyer',
    subtotal_cents: 1250, service_fee_cents: 0, discount_cents: 0, total_cents: 1250, tickets: [], order_items: [],
  }
  await page.route('**/api/v1/orders/102', route => json(route, completed))
  await page.route('**/api/v1/orders', route => {
    request = route.request().postDataJSON()
    return json(route, completed, 201)
  })

  await page.goto('/events/guam-community-night')
  await page.getByRole('button', { name: 'Increase quantity for General admission with dinner and entertainment' }).click()
  await page.getByRole('button', { name: /Checkout/ }).click()
  await expect(page.getByRole('heading', { name: 'Checkout waiting room' })).toBeVisible()
  await expect(page.getByRole('status').filter({ hasText: 'number 4 in line' })).toBeVisible()
  await expect(page.getByText(/Sales open at.*10:00 AM.*Guam time/)).toBeVisible()
  await page.reload()
  await expect(page.getByRole('status').filter({ hasText: 'number 4 in line' })).toBeVisible()
  expect(visits.slice(0, 2).map(visit => visit.method)).toEqual(['GET', 'POST'])
  expect(visits.filter(visit => visit.method === 'POST')).toHaveLength(1)
  expect(visits[0].visitor).toMatch(/^[0-9a-f]{64}$/)
  expect(new Set(visits.map(visit => visit.visitor)).size).toBe(1)
  expect(visits.map(visit => visit.ticketTypeIds)).toEqual(visits.map(() => [10]))
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)

  admitted = true
  await page.evaluate(() => window.dispatchEvent(new Event('pageshow')))
  await expect(page).toHaveURL(/\/checkout\/guam-community-night$/)
  await expect(page.getByText('General admission with dinner and entertainment', { exact: true })).toBeVisible()
  await page.getByLabel('Full name').fill('Queue Buyer')
  await page.getByLabel('Email address').fill('buyer@example.invalid')
  await page.locator('input#termsAccepted:visible').check()
  await page.getByRole('button', { name: /Place order/ }).click()
  await expect(page.getByRole('heading', { name: 'Your order is confirmed' })).toBeVisible()
  expect(request.waiting_room_token).toBe('qa-signed-admission')
  expect(request.line_items).toEqual([{ ticket_type_id: 10, quantity: 1 }])
})

test('waiting room shows deep-queue band and resets position after automatic rejoin on mobile', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepare(page)
  let step = 0
  await page.route('**/api/v1/events/guam-community-night/waiting_room', route => {
    const method = route.request().method()
    if (method === 'GET' && step === 0) {
      step = 1
      return json(route, { status: 'waiting', slug: event.slug, title: event.title, generation: 1, entry_id: 10, position: 5, admissions_per_second: 3, poll_after: 60 })
    }
    if (method === 'GET' && step === 1) {
      step = 2
      return json(route, { status: 'rejoin', place_lost: false })
    }
    if (method === 'POST') {
      return json(route, {
        status: 'waiting', slug: event.slug, title: event.title, generation: 2, entry_id: 4000,
        position: null, position_band: { min: 2500, max: 5000 }, admissions_per_second: 3, poll_after: 60,
      })
    }
    return json(route, {
      status: 'waiting', slug: event.slug, title: event.title, generation: 2, entry_id: 4000,
      position: null, position_band: { min: 5000, max: 10000 }, admissions_per_second: 3, poll_after: 60,
    })
  })

  await page.goto('/events/guam-community-night/waiting-room')
  await expect(page.getByRole('status').filter({ hasText: 'You’re number 5 in line.' })).toBeVisible()

  // Room toggled off/on -> automatic rejoin clears #5 and displays the new deep band + wait estimate.
  await page.evaluate(() => window.dispatchEvent(new Event('focus')))
  await expect(page.getByRole('status').filter({ hasText: 'About 2,500–5,000 people are ahead of you.' })).toBeVisible()
  await expect(page.getByText('Estimated wait: about 14–28 minutes.')).toBeVisible()
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)

  // Band stays monotonic when a later poll reports a worse band.
  await page.evaluate(() => window.dispatchEvent(new Event('focus')))
  await expect(page.getByRole('status').filter({ hasText: 'About 2,500–5,000 people are ahead of you.' })).toBeVisible()
})
