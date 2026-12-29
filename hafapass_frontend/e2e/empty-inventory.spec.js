import { expect, test } from '@playwright/test'
import AxeBuilder from '@axe-core/playwright'

const json = (route, body) => route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) })
const event = { id: 1, slug: 'community-night', title: 'Community night', starts_at: '2099-10-11T08:00:00Z', timezone: 'Pacific/Guam', ticket_types: [] }

for (const width of [375, 1280]) {
  test(`empty inventory leads to hosting and automatically restores browsing at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 812 })
    await page.emulateMedia({ reducedMotion: 'reduce' })
    let hasEvents = false
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, { payment_mode: 'simulate', service_fee_percent: 0, service_fee_flat_cents: 0 }))
    await page.route('**/api/v1/event_categories', route => json(route, { categories: [] }))
    await page.route('**/api/v1/marketplace_collections', route => json(route, { collections: [] }))
    await page.route('**/api/v1/events*', route => {
      const filtered = new URL(route.request().url()).searchParams.has('q')
      const events = hasEvents && !filtered ? [event, { ...event, id: 2, slug: 'second', title: 'Second' }] : []
      return json(route, { events, meta: { total_count: events.length, total_pages: 1, current_page: 1 } })
    })
    for (const path of ['/', '/events', '/discover']) {
      await page.goto(path)
      await expect(path === '/' ? page.getByText('No public events are on sale right now. Go ahead, tear this sample.') : page.getByRole('heading', { name: 'No public events are on sale right now.' })).toBeVisible()
      const main = page.getByRole('main')
      if (path === '/') {
        await expect(main.getByRole('heading', { level: 1, name: 'Get your ticket. Walk right in.' })).toBeVisible()
        await expect(main.getByText('Your event guide on Guam')).toHaveCount(0)
        await expect(main.getByRole('img')).toHaveCount(4)
        await expect(main.getByRole('heading', { name: 'You bring the crowd. We’ll do the tickets.' })).toBeVisible()
        await expect(main.getByRole('link', { name: 'Host an event' })).toHaveAttribute('href', '/host')
        await expect(main.getByRole('link', { name: 'Sell tickets' })).toHaveAttribute('href', '/host')
        await expect(main.getByText('Add to Home Screen', { exact: true })).toHaveCount(0)
        await expect(main.getByRole('button', { name: 'Install HåfaPass' })).toHaveCount(0)
        await expect(main.locator('a[href="/orders/recover"]:not(footer a)')).toHaveAttribute('href', '/orders/recover')
        await expect(main.getByRole('heading', { name: 'Three screens between you and the door.' })).toBeVisible()
        await expect(main.getByRole('heading', { name: /^Explore by category$/i })).toHaveCount(0)
        await expect(page.locator('main a[href="/events"]:not(footer a)')).toHaveCount(0)
        await expect(main.getByRole('group', { name: 'Quick filters' })).toHaveCount(0)
        await expect(main.getByRole('heading', { name: 'Next on Guam' })).toHaveCount(0)
      } else {
        await expect(main.getByRole('link', { name: 'Host an event' })).toHaveAttribute('href', '/host')
        await expect(main.getByText('New events show up here the moment an organizer puts them on sale. Yours could be the first.')).toBeVisible()
        await expect(main.getByRole('link', { name: 'Back to event guide' })).toHaveCount(0)
        await expect(main.getByRole('heading', { level: 1, name: path === '/events' ? 'What’s on' : 'Discover', exact: true })).toBeVisible()
      }
      // One email signup a page, never two.
      await expect(page.getByRole('textbox', { name: 'Email for event alerts' })).toHaveCount(1)
      await expect(page.getByRole('main').getByRole('searchbox')).toHaveCount(0)
      await expect(page.getByRole('main').getByRole('combobox')).toHaveCount(0)
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width)
      const results = await new AxeBuilder({ page }).analyze()
      expect(results.violations.filter(v => ['serious', 'critical'].includes(v.impact))).toEqual([])
    }
    for (const query of ['search=music', 'category=concert', 'q=music']) {
      await page.goto(`/events?${query}`)
      await expect(page.getByRole('heading', { name: 'No matching events' })).toBeVisible()
      await expect(page.getByRole('searchbox', { name: 'Search events and venues' })).toBeVisible()
      if (query.includes('music')) {
        await expect(page.getByRole('searchbox', { name: 'Search events and venues' })).toHaveValue('music')
        await expect(page).toHaveURL(/search=music/)
      }
      const results = await new AxeBuilder({ page }).analyze()
      expect(results.violations.filter(v => ['serious', 'critical'].includes(v.impact))).toEqual([])
      await page.getByRole('button', { name: 'Clear filters' }).last().click()
      await expect(page.getByRole('heading', { name: 'No public events are on sale right now.' })).toBeVisible()
      await expect(page).toHaveURL(/\/events$/)
    }
    hasEvents = true
    await page.goto('/')
    await expect(page.getByRole('heading', { name: 'Get your ticket. Walk right in.' })).toBeVisible()
    // Two events are both on the page already, so no filters and no "All 2 events".
    await expect(page.getByRole('group', { name: 'Quick filters' })).toHaveCount(0)
    await expect(page.getByRole('link', { name: /All \d+ events/ })).toHaveCount(0)
    await expect(page.getByRole('heading', { name: 'Next on Guam' })).toBeVisible()
    // The event shows as the hero's featured pass and as a card in the list.
    await expect(page.getByTestId('tear-ticket')).toContainText('Community night')
    await expect(page.locator('a.et').filter({ hasText: 'Community night' })).toBeVisible()
    await expect(page.getByText('No public events are on sale right now. Go ahead, tear this sample.')).toHaveCount(0)
    await page.goto('/events?search=nothing')
    await expect(page.getByRole('heading', { name: 'No matching events' })).toBeVisible()
    await page.getByRole('button', { name: 'Clear filters' }).last().click()
    await expect(page.getByRole('link', { name: /Community night/ })).toBeVisible()
    await page.goto('/discover')
    // Scoped to the page: the footer has its own Browse events link, and matching
    // both only passed when the check ran before collections loaded.
    await expect(page.getByRole('main').getByRole('link', { name: 'Browse events', exact: true })).toBeVisible()
    await expect(page.getByText('No public events are on sale right now.')).toHaveCount(0)
  })
}

for (const width of [375, 768, 1280]) {
  test(`footer keeps buyer policies visible and all policies reachable at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 812 })
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, {}))
    await page.route('**/api/v1/events*', route => json(route, { events: [] }))
    await page.goto('/')
    const footer = page.locator('footer')
    for (const slug of ['privacy', 'buyer-terms', 'refunds', 'organizer-agreement', 'accessibility', 'cookies']) {
      const link = footer.locator(`a[href="/policies/${slug}"]:visible`)
      await expect(link).toHaveCount(1)
      await expect(link).toBeVisible()
      await link.focus()
      await expect(link).toBeFocused()
      expect((await link.boundingBox()).height).toBeGreaterThanOrEqual(44)
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width)
  })
}

test.describe('on a touch phone', () => {
  test.use({ hasTouch: true, viewport: { width: 375, height: 812 } })

  test('the empty Home offers a touch sample and order recovery', async ({ page }) => {
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, { payment_mode: 'simulate', service_fee_percent: 0, service_fee_flat_cents: 0 }))
    await page.route('**/api/v1/event_categories', route => json(route, { categories: [] }))
    await page.route('**/api/v1/marketplace_collections', route => json(route, { collections: [] }))
    await page.route('**/api/v1/events*', route => json(route, { events: [], meta: { total_count: 0, total_pages: 1, current_page: 1 } }))
    await page.goto('/')
    expect(await page.evaluate(() => matchMedia('(pointer: coarse)').matches)).toBe(true)
    const main = page.getByRole('main')
    const stub = main.getByRole('button', { name: 'Tear the sample ticket' })
    await expect(stub).toBeVisible()
    await expect(main.locator('a[href="/orders/recover"]:not(footer a)')).toBeVisible()
    await stub.tap()
    await expect(main.getByTestId('tear-ticket')).toHaveAttribute('data-state', 'torn')
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(375)
  })
})
