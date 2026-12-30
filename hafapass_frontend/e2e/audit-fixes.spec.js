import { expect, test } from '@playwright/test'
import { prepare } from '../scripts/qa/buyer-pages-fixtures.mjs'
import { prepareRound2, verifySelect, openCheckout, verifyCheckout } from '../scripts/qa/audit-round-2-fixtures.mjs'

test('guest header offers ticket recovery and optional account creation at 1024', async ({ page }) => {
  await page.setViewportSize({ width: 1024, height: 768 })
  await prepare(page)
  await page.goto('/events')
  const nav = page.getByRole('navigation', { name: 'Primary navigation', exact: true })
  await expect(nav).toBeVisible()
  await expect(nav.getByRole('link', { name: 'Find my tickets' })).toHaveAttribute('href', '/orders/recover')
  await expect(page.locator('header').getByRole('link', { name: 'Sign up', exact: true })).toHaveAttribute('href', '/sign-up')
  await expect(page.getByRole('button', { name: 'Toggle menu' })).toBeHidden()
  await page.getByRole('button', { name: 'Search events', exact: true }).click()
  expect(await page.locator('header').evaluate(el => el.getBoundingClientRect().height)).toBe(65)
  await page.getByPlaceholder('Search events...').fill('music')
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(1024)
  await nav.getByRole('link', { name: 'Find my tickets' }).click()
  await expect(page.getByRole('heading', { name: 'Find your tickets', exact: true })).toBeVisible()
})

test('mobile one-line filters persist through reload and clear', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepare(page)
  await page.goto('/events?price=free&village=Hag%C3%A5t%C3%B1a')
  await expect(page.getByLabel('Price', { exact: true })).toBeVisible()
  await expect(page.getByLabel('Village', { exact: true })).toHaveValue('Hagåtña')
  await page.getByLabel('When', { exact: true }).selectOption('weekend')
  await expect(page).toHaveURL(/date=weekend/)
  await page.reload()
  await expect(page.getByLabel('When', { exact: true })).toHaveValue('weekend')
  await expect(page.getByLabel('Price', { exact: true })).toHaveValue('free')
  await page.getByLabel('Search events and venues', { exact: true }).fill('nothing')
  await page.getByRole('button', { name: 'Clear filters', exact: true }).click()
  await expect(page).toHaveURL(/\/events$/)
  await expect(page.getByLabel('When', { exact: true })).toHaveValue('upcoming')
  await expect(page.locator('.et')).toHaveCount(3)
})

test('mobile guest links support recovery and keyboard menu close', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepare(page)
  await page.goto('/')
  const toggle = page.getByRole('button', { name: 'Toggle menu' })
  await toggle.click()
  const nav = page.getByRole('navigation', { name: 'Mobile navigation', exact: true })
  await expect(nav.getByRole('link', { name: 'Find my tickets' })).toHaveAttribute('href', '/orders/recover')
  await expect(nav.getByRole('link', { name: 'Sign up', exact: true })).toHaveAttribute('href', '/sign-up')
  await nav.getByRole('link', { name: 'Find my tickets' }).focus()
  await page.keyboard.press('Escape')
  await expect(toggle).toBeFocused()
  await expect(nav).toHaveCount(0)
})

// Round-2 regression checks share measurements with the visual evidence runner.
for (const width of [320, 390, 1024, 1280]) {
  test(`cards and buyer selects stay readable at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 })
    await prepareRound2(page)
    await page.goto('/events')
    const cards = page.locator('a.et')
    await expect(cards).toHaveCount(3)
    const columns = new Set()
    for (const card of await cards.all()) {
      const box = await card.boundingBox()
      columns.add(Math.round(box.x))
      const date = card.locator('.et-stub time')
      await expect(date).toHaveAttribute('aria-label', 'Friday, Nov 20, 2099')
      await expect(date).toHaveAttribute('datetime', '2099-11-20T08:00:00Z')
      const day = await date.boundingBox()
      const details = await card.locator('.et-meta p').boundingBox()
      expect(day.width).toBeGreaterThan(0)
      expect(details.width).toBeGreaterThan(0)
      expect(details.x + details.width).toBeLessThanOrEqual(box.x + box.width)
      expect(details.y + details.height <= day.y || details.x + details.width <= day.x).toBe(true)
      await expect(card.locator('.et-meta p br')).toHaveCount(1)
      expect(await card.locator('.et-meta p').evaluate(p => p.scrollWidth <= p.clientWidth)).toBe(true)
    }
    expect(columns.size).toBe(width >= 1024 ? 3 : 1)
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width)
    for (const id of ['event-date-range', 'event-price', 'event-village']) await verifySelect(page.locator(`#${id}`))
    await page.goto('/')
    // Three events are all on the page, so Home offers no filters.
    await expect(page.getByRole('list', { name: 'Next on Guam' }).getByRole('listitem')).toHaveCount(3)
    await expect(page.getByRole('group', { name: 'Quick filters' })).toHaveCount(0)
    await expect(page.getByRole('button', { name: 'Choose a date or village' })).toHaveCount(0)
  })
}

for (const width of [320, 390, 1024, 1280]) {
  test(`checkout keeps help reachable and its zone together at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 })
    await prepareRound2(page)
    await openCheckout(page)
    await verifyCheckout(page)
  })
}

for (const width of [390, 1280]) {
  test(`shared selects preserve admin filters and organizer drafts at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 })
    await prepareRound2(page)
    await page.goto('/admin/refund_reconciliation')
    const status = page.getByRole('combobox', { name: 'Status', exact: true })
    await verifySelect(status)
    await verifySelect(page.getByRole('combobox', { name: 'Age', exact: true }))
    await status.selectOption('failed')
    await page.reload()
    await expect(page.getByRole('combobox', { name: 'Status', exact: true })).toHaveValue('failed')
    await page.goto('/dashboard/events/new')
    await verifySelect(page.getByLabel('Category', { exact: true }))
    const age = page.getByLabel('Age restriction', { exact: true })
    await verifySelect(age)
    await age.selectOption('eighteen_plus')
    await page.reload()
    await expect(page.getByLabel('Age restriction', { exact: true })).toHaveValue('eighteen_plus')
  })
}


test('checkout configuration failure keeps cached support reachable at 390px', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await prepareRound2(page)
  await page.goto('/events/community-night')
  await expect(page.locator('footer').getByRole('link', { name: 'Contact support', exact: true })).toHaveAttribute('href', /^mailto:support@shimizu-technology\.com\?/)
  await page.getByRole('button', { name: 'Increase quantity for General admission', exact: true }).click()
  // The event page never takes a missing answer about paid sales for a yes.
  let answersEventPage = false
  await page.route('**/api/v1/config', route => (answersEventPage && !page.url().includes('/checkout/')
    ? route.fallback() : route.fulfill({ status: 503, json: { error: 'Synthetic config outage' } })))
  await page.getByRole('button', { name: /Checkout/ }).click()
  await expect(page.getByText('nothing has been reserved')).toBeVisible({ timeout: 15_000 })
  await expect(page).toHaveURL(/\/events\/community-night$/)
  await expect(page.locator('footer').getByRole('link', { name: 'Contact support', exact: true })).toBeVisible()
  // The outage can also start between the event page and checkout.
  answersEventPage = true
  await page.locator('#tickets').getByRole('button', { name: 'Try again', exact: true }).click()
  await expect(page).toHaveURL(/\/checkout\/community-night/)
  await expect(page.getByRole('button', { name: 'Retry', exact: true })).toBeVisible()
  await expect(page.locator('main').getByRole('link', { name: 'Contact support', exact: true })).toHaveAttribute('href', /^mailto:support@shimizu-technology\.com\?/)
  await expect(page.locator('main').getByRole('link', { name: '(671) 483-0219', exact: true })).toHaveAttribute('href', 'tel:6714830219')
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)
})
