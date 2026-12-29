import { expect, test } from '@playwright/test'
import { env } from 'node:process'
import { mkdirSync } from 'node:fs'
const states = [
  ['paid', 'reef-cup-2027', 'Get tickets'],
  ['free-selection', 'island-alumni-basketball-night-1', 'Get tickets'],
  ['soldout', 'tumon-bay-acoustic-sessions', 'Join waitlist'],
  ['prelaunch', 'guam-night-market-spring-preview', 'Notify me'],
  ['pass', 'island-alumni-basketball-night-2', 'Get tickets'],
]
for (const [state, slug, label] of states) test(`preview event ${state} is actionable and cover-first`, async ({ page }, testInfo) => {
  await page.goto(`/events/${slug}`)
  await expect(page.getByTestId('demo-preview-banner')).toBeVisible()
  const art = page.locator('.evp-ticket .tk-art')
  await expect(art).toBeVisible()
  expect((await art.boundingBox()).y).toBeLessThan((await page.locator('h1').boundingBox()).y)
  await expect(page.locator('.evp-ticket a.tk-stub b')).toHaveText(label)
  await expect(page.getByRole('heading', { name: 'Location', exact: true })).toHaveCount(0)
  if (state === 'paid' || state === 'pass') {
    await page.getByRole('button', { name: /^Increase quantity for/ }).first().click()
    const submit = page.locator('#tickets button.event-buy')
    await expect(submit).toContainText('Checkout · $')
    if ((await page.viewportSize()).width >= 1024) {
      await expect(page.locator('.evp-ticket a.tk-stub b')).toHaveText('Checkout')
      await expect(page.locator('.evp-ticket a.tk-stub b')).toBeInViewport()
    }
  } else if (state === 'free-selection') {
    await page.getByRole('button', { name: /Increase quantity for Free Alumni/ }).click()
    await expect(page.locator('#tickets button.event-buy')).toHaveText('Reserve 1 ticket')
  } else if (state === 'soldout') {
    await expect(page.locator('#waitlist')).toBeVisible()
    await page.getByPlaceholder('Your name').fill('Fictional Demo Visitor')
    await page.locator('#waitlist').getByPlaceholder('Email address', { exact: true }).fill('visitor@example.invalid')
    await page.locator('#waitlist').getByRole('button', { name: 'Join waitlist', exact: true }).click()
    await expect(page.locator('#waitlist')).toContainText("#14")
  } else if (state === 'prelaunch') {
    await expect(page.locator('#tickets')).toContainText('Opens Feb 15')
    await page.locator('#tickets').getByRole('button', { name: 'Notify me', exact: true }).click()
    await expect(page.getByText('Saved for this demo visit.', { exact: false })).toBeVisible()
    await expect(page).toHaveURL(new RegExp(`/events/${slug}$`))
  }
  await page.evaluate(() => window.scrollTo({ top: 0, behavior: 'instant' }))
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
  if (env.HP_QA_SCREEN_DIR) {
    mkdirSync(env.HP_QA_SCREEN_DIR, { recursive: true })
    await page.screenshot({ path: `${env.HP_QA_SCREEN_DIR}/${testInfo.project.name}-${state}.png`, fullPage: true })
  }
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(1)
})

test('preview Save, Remind me, Follow, PDF, account and pass summary have clear outcomes', async ({ page }) => {
  await page.goto('/events/reef-cup-2027')
  for (const [label, result] of [['Save', 'Saved'], ['Remind me', 'Reminder set'], ['Follow', 'Following']]) {
    await page.getByRole('button', { name: label, exact: true }).click()
    await expect(page.getByRole('button', { name: result, exact: true })).toHaveAttribute('aria-pressed', 'true')
    await expect(page).toHaveURL(/\/events\/reef-cup-2027$/)
  }
  await expect(page.getByText('Saved. Your preference is up to date.', { exact: true })).toBeVisible()
  await page.goto('/tickets/demo-ticket-reef-cup-adult-1?order=demo-reef-cup-2027')
  await page.getByRole('button', { name: /Download PDF/ }).click()
  await expect(page.getByText(/PDF download is off in this demo preview/)).toBeVisible()
  await expect(page.getByText(/check your connection/i)).toHaveCount(0)
  await page.goto('/sign-in')
  await expect(page.getByText(/Sign-in is off in this preview/)).toBeVisible()
  await page.getByTestId('demo-preview-banner').locator('summary').click()
  await expect(page.getByRole('link', { name: 'Sample ticket', exact: true }).last()).toBeVisible()
  await page.goto('/my-tickets')
  await expect(page.getByRole('heading', { name: 'My tickets', exact: true })).toBeVisible()
  await expect(page.getByText('Sign-in is off in this preview. These are sample tickets.')).toBeVisible()
  await expect(page.getByText('Used', { exact: true })).toBeVisible()
  await page.goto('/tickets/demo-ticket-fd-pass-1?order=demo-pass-2027')
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(/2-Night Tournament Pass|Island Alumni Basketball Tournament 2027/)
})


test('mobile closing action reflects quantities and checks out directly', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await page.goto('/events/reef-cup-2027')
  const plus = page.getByRole('button', { name: 'Increase quantity for Adult Spectator', exact: true })
  await plus.click()
  await plus.click()
  await page.getByRole('heading', { name: 'About', exact: true }).evaluate(el => el.scrollIntoView({ block: 'start' }))
  const bar = page.getByTestId('event-closing-cta')
  await expect(bar).toBeVisible()
  await expect(bar).toContainText('2 tickets · $33.50')
  await bar.getByRole('link', { name: 'Checkout', exact: true }).click()
  await expect(page).toHaveURL(/checkout\/reef-cup-2027$/)
  await expect(page.getByTestId('demo-payments-off-notice')).toBeVisible()
  // Back keeps the picks, and a change made then is the one that is kept next.
  await page.goBack()
  await expect(bar).toContainText('2 tickets · $33.50')
  await plus.click()
  await page.locator('a.tk-stub').click()
  await expect(page).toHaveURL(/checkout\/reef-cup-2027$/)
  await page.goBack()
  await expect(bar).toContainText('3 tickets · $50.25')
})
