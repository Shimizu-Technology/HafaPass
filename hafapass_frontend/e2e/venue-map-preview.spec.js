import { expect, test } from '@playwright/test'
import { readFileSync } from 'node:fs'
import { Buffer } from 'node:buffer'
import { join } from 'node:path'
import process from 'node:process'

const json = (route, body) => route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) })
const screenshotDir = process.env.QA_SCREENSHOT_DIR || ''

// Valid 20x10 (2:1) JPEG fallback so CI runs self-contained without external fixture files.
const FALLBACK_JPEG_BASE64 = [
  '/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAFKADAAQA',
  'AAABAAAACgAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/+ICKElD',
  'Q19QUk9GSUxFAAEBAAACGAAAAAACEAAAbW50clJHQiBYWVogAAAAAAAAAAAAAAAAYWNzcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
  'AAAAAAAAAPbWAAEAAAAA0y0AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAJZGVzYwAA',
  'APAAAAB0clhZWgAAAWQAAAAUZ1hZWgAAAXgAAAAUYlhZWgAAAYwAAAAUclRSQwAAAaAAAAAoZ1RSQwAAAaAAAAAoYlRSQwAAAaAA',
  'AAAod3RwdAAAAcgAAAAUY3BydAAAAdwAAAA8bWx1YwAAAAAAAAABAAAADGVuVVMAAABYAAAAHABzAFIARwBCAAAAAAAAAAAAAAAA',
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABYWVogAAAA',
  'AAAAb6IAADj1AAADkFhZWiAAAAAAAABimQAAt4UAABjaWFlaIAAAAAAAACSgAAAPhAAAts9wYXJhAAAAAAAEAAAAAmZmAADypwAA',
  'DVkAABPQAAAKWwAAAAAAAAAAWFlaIAAAAAAAAPbWAAEAAAAA0y1tbHVjAAAAAAAAAAEAAAAMZW5VUwAAACAAAAAcAEcAbwBvAGcA',
  'bABlACAASQBuAGMALgAgADIAMAAxADb/wAARCAAKABQDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL',
  '/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3',
  'ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXG',
  'x8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgEC',
  'BAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZH',
  'SElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU',
  '1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwAPDw8PDw8aDw8aJBoaGiQxJCQkJDE+MTExMTE+Sz4+Pj4+PktLS0tLS0tLWlpa',
  'WlpaaWlpaWl2dnZ2dnZ2dnZ2/9sAQwESExMeHB40HBw0e1RFVHt7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7',
  'e3t7e3t7e3t7e3t7/90ABAAC/9oADAMBAAIRAxEAPwDvCRTORzR3oepAUkUZHpUWTS5NAH//2Q==',
].join('')

const mapFixtureBytes = process.env.QA_MAP_FIXTURE
  ? readFileSync(process.env.QA_MAP_FIXTURE)
  : Buffer.from(FALLBACK_JPEG_BASE64, 'base64')

const syntheticEvent = {
  id: 702,
  slug: 'uog-night-market',
  title: 'UOG Night Market & Island Showcase (Demo)',
  short_description: 'Community music and food night at the University of Guam.',
  description: 'Synthetic demo event verifying the Phase B static venue map preview and directions chooser.',
  status: 'published',
  purchasable: true,
  category: 'festival',
  category_label: 'Festivals & Culture',
  age_restriction: 'all_ages',
  timezone: 'Pacific/Guam',
  starts_at: '2099-11-22T08:00:00Z',
  ends_at: '2099-11-22T12:00:00Z',
  doors_open_at: '2099-11-22T07:30:00Z',
  venue_name: 'UOG Calvo Field House',
  venue_address: '303 University Dr, Mangilao, GU 96923',
  venue_city: 'Mangilao',
  latitude: 13.43105,
  longitude: 144.80012,
  getting_there_notes: 'Free parking in the UOG overflow lot off Route 32. Main entrance faces University Drive.',
  map_preview: {
    url: '/api/v1/events/uog-night-market/map_preview?v=0123456789abcdef',
    width: 1200,
    height: 600,
  },
  attendee_count: 0,
  attendees_preview: [],
  organizer: { id: 14, business_name: 'Guam Island Events (Demo)', slug: 'guam-island-events-demo', verified: true },
  seller: { seller_name: 'Guam Island Events (Demo)', ticketing_service: 'HåfaPass', line: 'Sold by Guam Island Events (Demo) · Tickets by HåfaPass' },
  ticket_types: [
    { id: 1, name: 'General Admission', price_cents: 1500, current_price_cents: 1500, all_in_price_cents: 1675, service_fee_cents: 175, on_sale: true, quantity_remaining: 50 },
  ],
}

async function stubApi(page, { mapStatus = 200 } = {}) {
  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { environment: 'test', payment_mode: 'simulate', launch_capabilities: {} }))
  await page.route('**/api/v1/events/uog-night-market*', route => json(route, syntheticEvent))
  await page.route('**/api/v1/events/uog-night-market/map_preview*', route => {
    if (mapStatus !== 200) {
      return route.fulfill({ status: mapStatus, body: '', headers: { 'Cache-Control': 'no-store' } })
    }
    return route.fulfill({
      status: 200,
      contentType: 'image/jpeg',
      headers: { 'Cache-Control': 'public, max-age=2592000, immutable' },
      body: mapFixtureBytes,
    })
  })
}

for (const [width, height] of [[390, 844], [1280, 900]]) {
  test(`static venue map preview renders cleanly and opens Get directions at ${width}px without third-party requests`, async ({ page }) => {
    const thirdPartyRequests = []
    page.on('request', request => {
      const url = request.url()
      if (/^https?:\/\//.test(url)
        && !url.startsWith('http://127.0.0.1')
        && !url.startsWith('http://localhost')
        && !url.startsWith('https://js.stripe.com/')) {
        thirdPartyRequests.push(url)
      }
    })

    await stubApi(page)
    await page.setViewportSize({ width, height })

    await page.goto('/events/uog-night-market')
    await expect(page.getByRole('heading', { name: 'UOG Night Market & Island Showcase (Demo)' })).toBeVisible()

    const mapImage = page.getByAltText('Map of UOG Calvo Field House. Get directions')
    await expect(mapImage).toBeVisible()
    await expect(mapImage).toHaveAttribute('width', '1200')
    await expect(mapImage).toHaveAttribute('height', '600')
    await expect(mapImage).toHaveAttribute('loading', 'lazy')
    await expect(page.getByText('© OpenStreetMap contributors · Powered by Geoapify')).toBeVisible()

    // Ensure the image decoded and renders at an uncropped 2:1 ratio.
    await expect.poll(async () => mapImage.evaluate(img => img.complete && img.naturalWidth > 0)).toBe(true)
    const imgBox = await mapImage.boundingBox()
    expect(imgBox.width).toBeGreaterThan(250)
    expect(imgBox.width / imgBox.height).toBeCloseTo(2.0, 1)
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)

    const directionsButton = page.getByRole('button', { name: 'Get directions', exact: true })
    await expect(directionsButton).toBeVisible()
    if (width < 1024) {
      await directionsButton.scrollIntoViewIfNeeded()
      await page.evaluate(() => window.scrollBy(0, 140))
    }
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `event-map-preview-${width}.png`), fullPage: width >= 1024 })
    }

    const previewButton = page.getByRole('button', { name: /Map of UOG Calvo Field House\. Get directions/ })
    await previewButton.click()

    const dialog = page.getByRole('dialog', { name: 'Get directions' })
    await expect(dialog).toBeVisible()
    await expect(dialog.getByRole('link', { name: /Google Maps/ })).toHaveAttribute(
      'href',
      'https://www.google.com/maps/dir/?api=1&destination=13.43105,144.80012&hl=en',
    )
    if (screenshotDir) {
      await page.screenshot({ path: join(screenshotDir, `chooser-from-map-${width}.png`), fullPage: false })
    }

    await page.keyboard.press('Escape')
    await expect(dialog).toBeHidden()
    await expect(previewButton).toBeFocused()

    await expect(page.locator('iframe')).toHaveCount(0)
    expect(thirdPartyRequests).toEqual([])
  })
}

test('degrades gracefully with a reserved placeholder when the map preview image endpoint fails', async ({ page }) => {
  await stubApi(page, { mapStatus: 503 })
  await page.setViewportSize({ width: 390, height: 844 })

  await page.goto('/events/uog-night-market')
  await expect(page.getByRole('heading', { name: 'UOG Night Market & Island Showcase (Demo)' })).toBeVisible()
  await expect(page.getByAltText(/UOG Calvo Field House/)).toHaveCount(0)
  const placeholder = page.getByTestId('venue-map-preview-placeholder')
  await expect(placeholder).toBeVisible()
  const box = await placeholder.boundingBox()
  expect(box.width / box.height).toBeCloseTo(2.0, 1)
  await expect(page.getByRole('button', { name: 'Get directions', exact: true })).toBeVisible()
})
