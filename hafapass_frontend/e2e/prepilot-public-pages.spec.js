import { expect, test } from '@playwright/test'
import AxeBuilder from '@axe-core/playwright'

const json = (route, data) => route.fulfill({ contentType: 'application/json', body: JSON.stringify(data) })
const config = { payment_mode: 'live', service_fee_percent: '5.0', service_fee_flat_cents: 100, processing_fee_bearer: 'platform', payout_schedule_text: 'within 3 to 5 business days after your event', support_email: 'public-pages-qa@example.test' }

const checkPayout = 'Payouts are made by check on the schedule in your Organizer Agreement, unless another method is approved and recorded for you.'
const cancellation = 'If an event is cancelled, we automatically start eligible card refunds, including the service fee.'
const bankPayout = 'Standard payout target: bank transfer within 2–3 business days after your event.'

for (const width of [390, 1440]) {
  for (const activated of [false, true]) {
    test(`host payout terms for the ${activated ? 'replacement' : 'current'} agreement at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 900 })
      await page.emulateMedia({ reducedMotion: 'reduce' })
      await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
      await page.route('**/api/v1/config', route => json(route, activated ? {
        ...config,
        organizer_payout_terms: 'bank_transfer_with_reserve',
        payout_schedule_text: 'within 2–3 business days after your event',
      } : { ...config, organizer_payout_terms: null }))
      await page.goto('/host')
      const expectedPayout = activated ? bankPayout : checkPayout
      await expect(page.locator('#pricing').getByText(`${expectedPayout} ${cancellation}`, { exact: true })).toBeVisible()
      const faq = page.locator('summary').filter({ hasText: 'When do I get paid?' })
      await faq.focus()
      await page.keyboard.press('Enter')
      const answer = faq.locator('..')
      await expect(answer).toHaveAttribute('open', '')
      await expect(answer).toContainText(expectedPayout)
      const reserve = /Check payouts require an approved exception.*about 10%.*remaining reserve 30 days after your event/
      if (activated) {
        await expect(answer).toContainText(reserve)
      } else {
        await expect(answer).not.toContainText(/bank transfer|reserve/i)
        await expect(page.getByText(bankPayout, { exact: false })).toHaveCount(0)
      }
      await expect(answer.getByRole('link', { name: /current Organizer Agreement/ })).toHaveAttribute('href', '/policies/organizer-agreement')
      await expect(page.getByText(/3 to 5 business days/)).toHaveCount(0)
      expect(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)).toBe(false)
    })
  }
}

for (const [width, height] of [[375, 812], [768, 1024], [1280, 800]]) {
  test(`pending inventory preserves hosting and policy navigation at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height })
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, config))
    await page.route('**/api/v1/events*', () => {}) // Deliberately leave inventory pending.
    await page.goto('/')
    await expect(page.getByRole('status').filter({ hasText: 'Tickets for Guam events, on your phone.' })).toBeVisible()
    await expect(page.getByText('No public events are on sale right now. Go ahead, tear this sample.')).toHaveCount(0)
    await expect(page.locator('footer a[href="/events"]')).toHaveAttribute('href', '/events')
    const footer = page.locator('footer')
    for (const policy of ['privacy', 'buyer-terms', 'refunds', 'organizer-agreement', 'accessibility', 'cookies']) {
      await expect(footer.locator(`a[href="/policies/${policy}"]:visible`)).toBeVisible()
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)).toBe(false)
    const host = page.locator('main').getByRole('link', { name: 'Host an event', exact: true })
    await host.focus()
    await page.keyboard.press('Enter')
    await expect(page.getByRole('heading', { level: 1, name: 'Sell it out. Scan them in.' })).toBeVisible()
    await page.goto('/')
    await footer.locator('a[href="/policies/privacy"]').click()
    await expect(page).toHaveURL(/\/policies\/privacy$/)
  })

  test(`public ticket, pricing and keyboard navigation at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height })
    await page.emulateMedia({ reducedMotion: 'reduce' })
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, config))
    await page.route('**/api/v1/events*', route => json(route, { events: [] }))
    await page.goto('/')
    await expect(page.getByText('No public events are on sale right now. Go ahead, tear this sample.')).toBeVisible()
    await expect(page.locator('.hm-screens img')).toHaveCount(3)
    await expect(page.locator('footer .ft-credits')).toContainText('Photos show Guam, not HåfaPass events.')
    const hosting = page.locator('main').getByRole('link', { name: 'Host an event', exact: true })
    await hosting.focus()
    await expect(hosting).toBeFocused()
    await expect(hosting).toHaveCSS('outline-style', 'solid')
    await page.goto('/host')
    await expect(page.getByTestId('host-fee-summary')).toContainText('5% + $1.00 per paid ticket')
    const pick = page.getByRole('button', { name: '$59', exact: true })
    await pick.focus()
    await expect(pick).toBeFocused()
    await expect(pick).toHaveCSS('outline-style', 'solid')
    await page.keyboard.press('Enter')
    await expect(pick).toHaveAttribute('aria-pressed', 'true')
    await expect(page.getByLabel('Ticket price', { exact: true })).toHaveValue('59')
    await expect(page.getByRole('region', { name: 'Buyer pays the fee', exact: true })).toContainText('$62.95')
    await expect(page.getByRole('region', { name: 'You absorb the fee', exact: true })).toContainText('$55.05')
    await expect(page.getByRole('link', { name: 'Talk to us about your event' })).toHaveAttribute('href', /^mailto:public-pages-qa@example.test/)
    const door = page.locator('.ho-door')
    const under5Button = door.getByRole('button', { name: 'Calla Yorke Under 5', exact: true })
    if (width >= 640) {
      const [frontBox, backBox] = await Promise.all([
        door.locator('.ho-phone').boundingBox(),
        door.locator('.ho-line').boundingBox(),
      ])
      expect(frontBox).not.toBeNull()
      expect(backBox).not.toBeNull()
      const overlaps =
        frontBox.x < backBox.x + backBox.width &&
        frontBox.x + frontBox.width > backBox.x &&
        frontBox.y < backBox.y + backBox.height &&
        frontBox.y + frontBox.height > backBox.y
      expect(overlaps).toBe(false)
    }
    expect((await under5Button.boundingBox()).height).toBeGreaterThanOrEqual(44)
    await under5Button.click()
    await expect(door.locator('[data-door-state]')).toHaveAttribute('data-door-state', 'hold')
    await expect(door).toContainText('Verify before admitting')
    await expect(door).toContainText('Calla Yorke')
    for (const name of ['Admit', 'Cancel']) {
      expect((await door.getByRole('button', { name, exact: true }).boundingBox()).height).toBeGreaterThanOrEqual(48)
    }
    await door.getByRole('button', { name: 'Admit', exact: true }).click()
    await expect(door).toContainText('Admitted')
    await door.getByRole('button', { name: 'Avery Lindqvist General admission', exact: true }).click()
    await expect(door).toContainText('Avery Lindqvist')
    const faq = page.locator('summary').filter({ hasText: 'Does my door staff need an app?' })
    await faq.focus()
    await page.keyboard.press('Enter')
    await expect(faq.locator('..')).toHaveAttribute('open', '')
    await expect(faq.locator('..')).toContainText('Each device must be prepared online before the event.')
    const audit = await new AxeBuilder({ page }).include('main').withTags(['wcag2a', 'wcag2aa']).analyze()
    expect(audit.violations).toEqual([])
    expect(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)).toBe(false)
  })

  test(`delayed inventory and pricing keep layout stable at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height })
    await page.emulateMedia({ reducedMotion: 'reduce' })
    await page.addInitScript(() => {
      window.publicPageCLS = 0
      new PerformanceObserver(list => {
        for (const entry of list.getEntries()) if (!entry.hadRecentInput) window.publicPageCLS += entry.value
      }).observe({ type: 'layout-shift', buffered: true })
    })
    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', async route => {
      await new Promise(resolve => setTimeout(resolve, 200))
      return json(route, config)
    })
    let events = []
    await page.route('**/api/v1/events*', async route => {
      await new Promise(resolve => setTimeout(resolve, 200))
      return json(route, { events })
    })
    for (const populated of [false, true]) {
      events = populated ? [{ id: 1, slug: 'qa-music-night', title: 'QA music night', is_featured: true, starts_at: '2099-10-11T08:00:00Z', timezone: 'Pacific/Guam', ticket_types: [] }, { id: 2, slug: 'qa-other', title: 'QA other', starts_at: '2099-10-12T08:00:00Z', ticket_types: [] }] : []
      await page.goto('/')
      await expect(populated ? page.getByRole('heading', { name: 'QA music night', exact: true }) : page.getByText('No public events are on sale right now. Go ahead, tear this sample.')).toBeVisible()
      if (populated) {
        // An event without a poster gets drawn artwork on both tickets.
        const card = page.locator('a.et').filter({ hasText: 'QA music night' })
        await expect(card.locator('img')).toHaveCount(0)
        await expect(card.locator('[class*="aspect-"]')).toHaveCount(0)
        const pass = page.getByTestId('tear-ticket')
        await expect(pass).toContainText('QA music night')
        await expect(pass.locator('img')).toHaveCount(0)
        await expect(pass.locator('.tt-face').getByTestId('cover-pattern')).toBeVisible()
        await expect(card.getByTestId('cover-pattern')).toBeVisible()
        await expect(card.getByLabel('Sunday, Oct 11, 2099')).toContainText('11')
        await expect(page.locator('time[datetime="2099-10-11T08:00:00Z"]')).toHaveCount(1)
      }
      await page.evaluate(() => document.fonts.ready)
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
      expect(await page.evaluate(() => window.publicPageCLS)).toBeLessThan(0.1)
    }
    await page.goto('/host')
    await expect(page.getByTestId('host-fee-summary')).toBeVisible()
    await page.evaluate(() => document.fonts.ready)
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    expect(await page.evaluate(() => window.publicPageCLS)).toBeLessThan(0.1)
  })

}
