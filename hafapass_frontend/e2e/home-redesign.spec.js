import { expect, test } from '@playwright/test'


const VIEWPORTS = [
  { name: '320px', width: 320, height: 740 },
  { name: '375px', width: 375, height: 667 },
  { name: '390px', width: 390, height: 844 },
  { name: '430px', width: 430, height: 932 },
  { name: '1440px', width: 1440, height: 900 },
]

async function expectNoHorizontalOverflow(page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
  expect(overflow).toBeLessThanOrEqual(1)
}

async function expectAllChipRowsSingleLine(page) {
  const violations = await page.evaluate(() => {
    const rows = Array.from(document.querySelectorAll('[data-chip-row="true"]'))
    const bad = []
    for (const row of rows) {
      const style = getComputedStyle(row)
      if (style.display === 'none' || row.offsetParent === null) continue
      const children = Array.from(row.children).filter(el => el.getBoundingClientRect().height > 0)
      if (children.length < 2) continue
      const tops = children.map(el => Math.round(el.getBoundingClientRect().top))
      const minTop = Math.min(...tops)
      const maxTop = Math.max(...tops)
      if (maxTop - minTop > 8) {
        bad.push({ label: row.getAttribute('aria-label') || row.className, tops })
      }
    }
    return bad
  })
  expect(violations).toEqual([])
}

async function measureHeroHeadline(page) {
  return page.evaluate(() => {
    const h1 = document.querySelector('.hm-hero h1')
    if (!h1) return null
    const cs = getComputedStyle(h1)
    const rect = h1.getBoundingClientRect()
    const range = document.createRange()
    range.selectNodeContents(h1)
    const lineTops = [...new Set(Array.from(range.getClientRects()).filter(r => r.width > 1).map(r => Math.round(r.top)))]
    return {
      fontSize: cs.fontSize,
      maxWidth: cs.maxWidth,
      width: Math.round(rect.width),
      height: Math.round(rect.height),
      lineCount: lineTops.length,
    }
  })
}

test.describe('Home redesign — ticket, filters and buyer flow', () => {

  for (const vp of VIEWPORTS) {
    test(`meets all layout, ticket, cover, single-line chip, and no-reflow gates at ${vp.name}`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height })

      // 1. Fresh load: prove zero h1 reflow across t=0, 100ms, 300ms, and settled.
      await page.goto('/', { waitUntil: 'domcontentloaded' })
      const h1 = page.locator('.hm-hero h1')
      await expect(h1).toBeVisible()
      const t0 = await measureHeroHeadline(page)
      await page.waitForTimeout(100)
      const t100 = await measureHeroHeadline(page)
      await page.waitForTimeout(200)
      const t300 = await measureHeroHeadline(page)
      await page.waitForTimeout(450)
      const settled = await measureHeroHeadline(page)

      expect(t0.lineCount).toBe(2)
      expect(t100.lineCount).toBe(t0.lineCount)
      expect(t300.lineCount).toBe(t0.lineCount)
      expect(settled.lineCount).toBe(t0.lineCount)
      expect(Math.abs(t100.height - t0.height)).toBeLessThanOrEqual(1)
      expect(Math.abs(t300.height - t0.height)).toBeLessThanOrEqual(1)
      expect(Math.abs(settled.height - t0.height)).toBeLessThanOrEqual(1)
      expect(settled.width).toBe(t0.width)

      const sample = page.getByTestId('tear-ticket')
      await expect(sample).toContainText('Sample ticket')
      await expect(sample.getByRole('button', { name: 'Tear the sample ticket' })).toBeVisible()
      const stubBox = await sample.getByRole('button').boundingBox()
      expect(stubBox.width).toBeGreaterThanOrEqual(44)
      expect(stubBox.height).toBeGreaterThanOrEqual(44)
      const rack = page.getByRole('list', { name: 'Next on Guam' })
      await expect(rack.locator('a.et')).toHaveCount(6)
      for (const cover of await rack.locator('.et-art .ev-cover').all()) {
        const box = await cover.boundingBox()
        expect(box.width / box.height).toBeGreaterThanOrEqual(1.7)
        expect(box.width / box.height).toBeLessThanOrEqual(1.85)
      }
      await expect(page.getByRole('heading', { name: 'Featured on Guam' })).toHaveCount(0)
      await expectAllChipRowsSingleLine(page)
      await expectNoHorizontalOverflow(page)
      const story = page.getByRole('region', { name: 'Three screens between you and the door.' })
      await expect(story.getByRole('img')).toHaveCount(3)
      await expect(story).toContainText('Real HåfaPass screens, with a sample event.')
      await expect(story).not.toContainText('Reef Cup Volleyball')
      await page.getByRole('group', { name: 'Quick filters' }).getByRole('link', { name: 'This weekend' }).click()
      await expect(page).toHaveURL(/events\?date=weekend$/)
    })
  }

  test('classic inventory shows the lowest all-in price and the free option together', async ({ page }) => {
    await page.goto('/?sample=classic')
    const reef = page.getByRole('list', { name: 'Next on Guam' }).getByRole('link', { name: /Reef Cup Volleyball 2027/ })
    await expect(reef.locator('.et-price')).toContainText('From $11.50')
    await expect(reef.getByText('Free tickets available', { exact: true })).toBeVisible()
  })

  test('dragging the sample stub reveals the phone and moves focus to the event', async ({ page }) => {
    await page.goto('/?sample=1')
    const sample = page.getByTestId('tear-ticket')
    await expect(sample).toContainText('Lantern Market')
    const stub = sample.getByRole('button')
    await stub.scrollIntoViewIfNeeded()
    const box = await stub.boundingBox()
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
    await page.mouse.down()
    await page.mouse.move(box.x + box.width / 2 + 70, box.y + box.height / 2, { steps: 5 })
    await page.mouse.up()
    await expect(sample).toHaveAttribute('data-state', 'torn')
    await expect(page.locator('.tt-next a')).toBeFocused()
    await expect(page.locator('.tt-next a')).toHaveAttribute('href', '/events/lantern-market')
  })

  for (const vp of VIEWPORTS) {
    test(`hero height stays identical from first paint to settled and after navigation back at ${vp.name}`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height })

      // Record every hero height observation from the very first painted frame.
      await page.addInitScript(() => {
        window.__heroHeights = []
        const poll = () => {
          const hero = document.querySelector('[data-testid="home-hero-section"]')
          if (hero) {
            const h = Math.round(hero.getBoundingClientRect().height)
            if (h > 0) window.__heroHeights.push(h)
          }
          if (window.__heroHeights.length < 60) requestAnimationFrame(poll)
        }
        requestAnimationFrame(poll)
      })

      await page.goto('/', { waitUntil: 'domcontentloaded' })
      await expect(page.getByRole('list', { name: 'Next on Guam' })).toBeVisible()
      await page.waitForTimeout(700)

      const firstLoadHeights = await page.evaluate(() => {
        const hero = document.querySelector('[data-testid="home-hero-section"]')
        return {
          samples: window.__heroHeights,
          settled: Math.round(hero.getBoundingClientRect().height),
        }
      })
      expect(firstLoadHeights.samples.length).toBeGreaterThan(0)
      expect(Math.min(...firstLoadHeights.samples)).toBe(firstLoadHeights.settled)
      expect(Math.max(...firstLoadHeights.samples)).toBe(firstLoadHeights.settled)

      // Navigate to /events and back via logo link; verify zero shift and no headline replay (S8).
      await page.getByRole('link', { name: 'All 20 events' }).click()
      await expect(page).toHaveURL(/\/events$/)
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible()
      await page.locator('header a[href="/"]').first().click()
      await expect(page).toHaveURL(/\/$/)
      const logoReturnHeights = await page.evaluate(() => new Promise(resolve => {
        const list = []
        const start = performance.now()
        const tick = now => {
          const hero = document.querySelector('[data-testid="home-hero-section"]')
          if (hero) list.push(Math.round(hero.getBoundingClientRect().height))
          if (now - start < 700) requestAnimationFrame(tick)
          else resolve(list)
        }
        requestAnimationFrame(tick)
      }))
      expect(Math.min(...logoReturnHeights)).toBe(firstLoadHeights.settled)
      expect(Math.max(...logoReturnHeights)).toBe(firstLoadHeights.settled)

      // Navigate to an event detail and return via browser Back; verify zero shift.
      await page.getByRole('list', { name: 'Next on Guam' }).locator('a').first().click()
      await expect(page).toHaveURL(/\/events\//)
      await page.goBack()
      await expect(page).toHaveURL(/\/$/)
      const backReturnHeights = await page.evaluate(() => new Promise(resolve => {
        const list = []
        const start = performance.now()
        const tick = now => {
          const hero = document.querySelector('[data-testid="home-hero-section"]')
          if (hero) list.push(Math.round(hero.getBoundingClientRect().height))
          if (now - start < 700) requestAnimationFrame(tick)
          else resolve(list)
        }
        requestAnimationFrame(tick)
      }))
      expect(Math.min(...backReturnHeights)).toBe(firstLoadHeights.settled)
      expect(Math.max(...backReturnHeights)).toBe(firstLoadHeights.settled)
    })
  }

  test('ticket wallet shows the full cover', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 })
    // S9: Ticket wallet cover renders at full 16:9 ratio so badges aren't cropped.
    await page.goto('/tickets/demo-ticket-reef-cup-adult-1?order=demo-reef-cup-2027')
    const coverImg = page.locator('.tp .tk-art img').first()
    await expect(coverImg).toBeVisible()
    const coverBox = await coverImg.boundingBox()
    const ratio = coverBox.width / coverBox.height
    expect(ratio).toBeGreaterThanOrEqual(1.7)
    expect(ratio).toBeLessThanOrEqual(1.85)
  })

  for (const vp of [{ name: '390px', width: 390, height: 844 }, { name: '1440px', width: 1440, height: 900 }]) {
    test(`keeps hero headline identical on fresh load, in-app navigation back, and browser Back at ${vp.name}`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height })
      await page.goto('/')
      await expect(page.locator('.hm-hero h1')).toBeVisible()
      await page.waitForTimeout(700)
      const fresh = await measureHeroHeadline(page)
      expect(fresh.lineCount).toBe(2)

      // Navigate to /events and back via in-app logo link.
      await page.getByRole('link', { name: 'All 20 events' }).click()
      await expect(page).toHaveURL(/\/events$/)
      await page.locator('header a[href="/"]').first().click()
      await expect(page).toHaveURL(/\/$/)
      await expect(page.locator('.hm-hero h1')).toBeVisible()
      await page.waitForTimeout(700)
      const afterInAppBack = await measureHeroHeadline(page)
      expect(afterInAppBack).toEqual(fresh)

      // Navigate to an event detail page and return via browser Back.
      await page.getByRole('list', { name: 'Next on Guam' }).locator('a').first().click()
      await expect(page).toHaveURL(/\/events\//)
      await page.goBack()
      await expect(page).toHaveURL(/\/$/)
      await expect(page.locator('.hm-hero h1')).toBeVisible()
      await page.waitForTimeout(700)
      const afterBrowserBack = await measureHeroHeadline(page)
      expect(afterBrowserBack).toEqual(fresh)
    })
  }

  test('reduced motion keeps the headline and sample still and supports keyboard use', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' })
    await page.goto('/?sample=0')
    await expect(page.locator('h1')).toHaveCSS('animation-name', 'none')
    await page.getByRole('button', { name: 'Tear the sample ticket' }).press('Enter')
    const ticket = page.getByTestId('tear-ticket')
    await expect(ticket).toHaveAttribute('data-state', 'torn')
    await expect(ticket.locator('.tt-paper')).toHaveCSS('animation-name', 'none')
    await expect(page.getByText('The sample ticket is on the phone, with its QR code.')).toBeAttached()
    await page.getByRole('button', { name: 'Tear it again' }).click()
    await expect(ticket).toHaveAttribute('data-state', 'paper')
  })
})
