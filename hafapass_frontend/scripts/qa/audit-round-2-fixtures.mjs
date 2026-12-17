import assert from 'node:assert/strict'
import { prepare, config } from './buyer-pages-fixtures.mjs'

// Isolated API fixtures and the existing no-Clerk development shell. These do
// not establish live account authorization, payments or production writes.
export async function prepareRound2(page) {
  await prepare(page)
  await page.route('**/api/v1/config', route => route.fulfill({ json: { ...config, support_email: 'support@shimizu-technology.com', support_phone: '(671) 483-0219' } }))
  await page.route('**/api/v1/organizer/organization', route => route.fulfill({ json: { id: 1, permissions: { manage_events: true } } }))
  await page.route('**/api/v1/organizer/organizations', route => route.fulfill({ json: [{ id: 1, name: 'Synthetic QA organizer' }] }))
  await page.route('**/api/v1/admin/refund_reconciliation*', route => route.fulfill({ json: { items: [], meta: { total_count: 0, total_pages: 1, current_page: 1 } } }))
}

export async function verifySelect(select) {
  await select.waitFor({ state: 'visible' })
  await select.focus()
  const metrics = await select.evaluate(el => {
    const style = getComputedStyle(el)
    const box = el.getBoundingClientRect()
    const context = document.createElement('canvas').getContext('2d')
    context.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`
    const selectedWidth = context.measureText(el.selectedOptions[0].textContent).width + parseFloat(style.paddingLeft) + parseFloat(style.paddingRight) + 2
    return { selectedWidth, height: box.height, width: box.width, appearance: style.appearance, fontSize: style.fontSize, border: style.borderTopWidth, radius: style.borderTopLeftRadius, paddingRight: style.paddingRight, backgroundImage: style.backgroundImage, focus: style.boxShadow }
  })
  assert.ok(metrics.height >= 44, `select target height: ${JSON.stringify(metrics)}`)
  assert.ok(metrics.width >= metrics.selectedWidth, `selected label fits beside chevron: ${JSON.stringify(metrics)}`)
  assert.equal(metrics.appearance, 'none')
  assert.equal(metrics.fontSize, '16px')
  assert.ok(parseFloat(metrics.border) >= 1 && parseFloat(metrics.radius) > 0)
  assert.ok(parseFloat(metrics.paddingRight) >= 36 && metrics.backgroundImage.includes('svg'))
  assert.notEqual(metrics.focus, 'none')
  return metrics
}

export async function verifyCardRows(page) {
  await page.locator('.event-card').first().waitFor()
  const cards = await page.locator('.event-card').evaluateAll(elements => elements.map(card => {
    const rect = element => element.getBoundingClientRect().toJSON()
    const date = card.querySelector('time')
    const details = card.querySelector('.stub-row-meta')
    const venue = details.querySelector('.stub-row-venue')
    return {
      ...rect(card),
      date: rect(date),
      dateLabel: date.getAttribute('aria-label'),
      time: rect(details.firstElementChild),
      venue: venue ? rect(venue) : null,
    }
  }))
  for (const card of cards) {
    assert.ok(card.dateLabel, 'date has an accessible label')
    assert.ok(card.date.width > 0 && card.date.right <= card.time.left, 'date has its own stub')
    assert.ok(card.time.width > 0 && card.time.right <= card.right, 'time fits inside the ticket')
    if (card.venue) {
      assert.ok(card.venue.width > 0 && card.venue.right <= card.right, 'venue fits inside the ticket')
      assert.ok(card.venue.top >= card.time.bottom - 1 || card.venue.left >= card.time.right,
        'venue and time have distinct positions')
    }
  }
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'page fits viewport')
  return cards
}

export async function openCheckout(page) {
  await page.goto('/events/community-night')
  await page.getByRole('button', { name: 'Increase quantity for General admission', exact: true }).click()
  await page.getByRole('button', { name: /Checkout/ }).click()
  await page.getByLabel('Full name').waitFor()
}

export async function verifyCheckout(page) {
  const help = page.locator('main').getByRole('link', { name: 'Contact support', exact: true })
  await help.waitFor()
  assert.match(await help.getAttribute('href'), /^mailto:support@shimizu-technology\.com\?/)
  assert.equal(await page.locator('main').getByRole('link', { name: '(671) 483-0219', exact: true }).getAttribute('href'), 'tel:6714830219')
  assert.equal(await page.locator('footer').count(), 0)
  const zone = await page.locator('main p').filter({ hasText: 'Guam\u00a0time' }).first().evaluate(el => {
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT)
    let node
    while ((node = walker.nextNode())) {
      const start = node.textContent.indexOf('Guam\u00a0time')
      if (start < 0) continue
      const range = document.createRange()
      range.setStart(node, start); range.setEnd(node, start + 'Guam\u00a0time'.length)
      return [...range.getClientRects()].map(rect => ({ x: rect.x, y: rect.y, right: rect.right }))
    }
    return []
  })
  assert.equal(zone.length, 1, 'Guam time stays together')
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'checkout fits viewport')
  return zone
}
