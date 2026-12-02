import { expect, test } from '@playwright/test'

// Door kit: walk-up sign, end-of-night summary and "Undo last sale" at phone
// and desktop widths. Payloads are shaped from the real API responses.
const eventId = 717
const base = `**/api/v1/organizer/events/${eventId}`

const permissions = { view_events: true, manage_events: true, box_office: true, scan: true, view_attendees: true, view_finance: true,
  manage_marketing: true, refund: true }
const eventData = {
  id: eventId, organization_id: 1, slug: 'copa-day-1-demo', title: 'Copa de Marianas 2027 — Day 1 (demo)', status: 'published',
  timezone: 'Pacific/Guam', venue_name: 'UOG Calvo Field House (demo)', starts_at: '2027-01-30T09:00:00+10:00', permissions,
  box_office_locations: [{ name: 'Door', admits_at_door: true }, { name: 'Gate B', admits_at_door: false }],
  box_office_admit_window: { server_now: '2027-01-30T10:00:00+10:00', opens_at: '2027-01-30T08:30:00+10:00', closes_at: '2027-01-30T18:00:00+10:00', open: true },
  ticket_types: [
    { id: 49, name: 'Adult', quantity_available: 500, quantity_sold: 9, price_cents: 1700, is_pass: false, door_check_mode: 'instant' },
    { id: 51, name: 'Under 5', quantity_available: 500, quantity_sold: 1, price_cents: 0, is_pass: false, door_check_mode: 'instant' },
  ],
}

const type = (id, name, price, allIn, visibility = 'public') => ({ id, name, visibility, is_pass: false, price_cents: price, all_in_price_cents: allIn, sold_out: false })
const doorKit = {
  event: { id: eventId, title: eventData.title, slug: eventData.slug, status: 'published', starts_at: eventData.starts_at,
    timezone: 'Pacific/Guam', venue_name: eventData.venue_name, venue_city: 'Mangilao' },
  public_url: 'https://hafapass.example/events/copa-day-1-demo',
  ticket_types: [type(49, 'Adult', 1700, 1885), type(50, 'Child (6–12)', 1200, 1360), type(51, 'Under 5', 0, 0)],
  access_codes: [{ code: 'COPADOOR', discounts: false, remaining_uses: null, expires_at: null,
    ticket_types: [type(52, 'Adult — door price', 1500, 1675, 'hidden')] }],
  can_manage_codes: true,
}

const drawerRow = (extra, cash) => ({ orders_count: 2, tickets_count: 7, cash_orders_count: 2, cash_gross_cents: cash, cash_refunded_cents: 0,
  cash_cents: cash, cash_proceeds_cents: cash, card_orders_count: 0, card_cents: 0, total_cents: cash, ...extra })
const summary = {
  event: { id: eventId, title: eventData.title, slug: eventData.slug, timezone: 'Pacific/Guam', venue_name: eventData.venue_name },
  generated_at: '2027-01-30T21:30:00+10:00', currency: 'USD', includes_amounts: true, includes_counts: true,
  channels: [
    { key: 'online', orders_count: 1, tickets_count: 3, gross_cents: 5400, refunded_cents: 0, net_cents: 5400 },
    { key: 'door_card', orders_count: 0, tickets_count: 0, gross_cents: 0, refunded_cents: 0, net_cents: 0 },
    { key: 'door_cash', orders_count: 4, tickets_count: 11, gross_cents: 16400, refunded_cents: 1200, net_cents: 15200 },
    { key: 'comps', orders_count: 0, tickets_count: 0, gross_cents: 0, refunded_cents: 0, net_cents: 0 },
  ],
  channel_totals: { orders_count: 5, tickets_count: 14, gross_cents: 21800, refunded_cents: 1200, net_cents: 20600 },
  ticket_types: [
    { name: 'Adult', sold_count: 7, active_count: 7, free: false, pass: false, gross_cents: 11900 },
    { name: 'Adult — door price', sold_count: 4, active_count: 4, free: false, pass: false, gross_cents: 6000 },
    { name: 'Child (6–12)', sold_count: 3, active_count: 2, free: false, pass: false, gross_cents: 3600 },
    { name: 'Under 5', sold_count: 1, active_count: 1, free: true, pass: false, gross_cents: 0 },
  ],
  refunds: { refunds_count: 0, voids_count: 1, refunded_cents: 0, voided_cents: 1200 },
  check_ins: { admitted_count: 7, door_sold_admitted_count: 7, online_admitted_count: 0, guest_list_admitted_count: 0, re_entry_count: 0 },
  drawer: {
    by_seller: [drawerRow({ seller_name: 'Ana Cruz' }, 9200), drawerRow({ seller_name: 'Benedicto Jonathan Santos-Taitano' }, 6000)],
    by_location: [drawerRow({ location: 'Door' }, 9200), drawerRow({ location: 'Gate B' }, 6000)],
    totals: drawerRow({ orders_count: 4 }, 15200),
  },
  payout: { status: 'sales_open', status_label: 'Sales open', statement_reconciles: true, door_cash_cents: 15200,
    organizer_terminal_cents: 0, hafapass_holds_cents: 5100, net_proceeds_cents: 5100, transferred_cents: 0, in_progress_cents: 0,
    reserve_held_cents: 0, still_to_come_label: 'Still to come', still_to_come_cents: 5100 },
  reconciliation: {},
  reconciles: true,
}

async function routeShell(page) {
  await page.route('**/api/v1/**', route => route.fulfill({ status: 404, json: { error: 'Not mocked' } }))
  await page.route('**/api/v1/health', route => route.fulfill({ json: { status: 'ok' } }))
  await page.route('**/api/v1/config', route => route.fulfill({ json: { launch_capabilities: {} } }))
  await page.route('**/api/v1/organizer/organizations', route => route.fulfill({ json: [{ id: 1, name: 'Guam Demo League', role: 'owner' }] }))
  await page.route(base, route => route.fulfill({ json: eventData }))
}

async function expectNoSideScroll(page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
  expect(overflow).toBeLessThanOrEqual(0)
}

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`door kit at ${viewport.width}px`, () => {
    test.use({ viewport })

    test('walk-up sign shows prices, adds an access code and prints on one Letter page', async ({ page, browserName }, testInfo) => {
      await routeShell(page)
      await page.route(`${base}/door_kit`, route => route.fulfill({ json: doorKit }))
      await page.goto(`/dashboard/events/${eventId}/door-kit`)
      const preview = page.getByTestId('door-kit-sign-preview')
      await expect(preview.getByText('Buy here')).toBeVisible()
      await expect(preview.getByText('Pay with card on your phone, show your ticket at the door.')).toBeVisible()
      await expect(preview.getByRole('listitem').filter({ hasText: 'Adult' }).first()).toContainText('$18.85')
      await expect(preview.getByRole('listitem').filter({ hasText: 'Under 5' })).toContainText('Free')
      await page.getByLabel('Access code on the sign').selectOption('COPADOOR')
      await expect(preview.getByRole('img', { name: 'QR code for https://hafapass.example/events/copa-day-1-demo?code=COPADOOR' })).toBeVisible()
      await expect(preview.getByRole('listitem').filter({ hasText: 'Adult — door price' })).toContainText('$16.75')
      await expectNoSideScroll(page)
      const fallback = preview.getByText(/Or go to .*copa-day-1-demo/)
      const queryLines = await fallback.locator('wbr').evaluate(breakPoint => {
        const query = document.createRange()
        query.selectNodeContents(breakPoint.nextSibling)
        return query.getClientRects().length
      })
      expect(queryLines).toBe(1)
      const qr = await preview.getByRole('img').first().boundingBox()
      expect(qr.width).toBeGreaterThanOrEqual(200)

      await page.getByRole('button', { name: 'Show on this phone' }).click()
      await expect(page.getByRole('dialog')).toBeVisible()
      await page.getByRole('button', { name: 'Close' }).click()

      await page.emulateMedia({ media: 'print' })
      const printSign = page.locator('.door-kit-print .door-kit-sign-page')
      await expect(printSign).toBeVisible()
      const printQr = await printSign.getByRole('img', { includeHidden: true }).boundingBox()
      const printPage = await printSign.boundingBox()
      expect(Math.abs(printQr.x + printQr.width / 2 - (printPage.x + printPage.width / 2))).toBeLessThan(1)
      await expect(page.getByTestId('door-kit-sign-preview')).toBeHidden()
      if (browserName === 'chromium') {
        const pdf = await page.pdf({ format: 'Letter', preferCSSPageSize: true, path: testInfo.outputPath('walk-up-sign.pdf') })
        expect(pdf.toString('latin1').match(/\/Type\s*\/Page[^s]/g)).toHaveLength(1)
      }
    })

    test('end-of-night summary shows channels, drawers, check-ins and the payout picture', async ({ page }) => {
      await routeShell(page)
      await page.route(`${base}/night_summary`, route => route.fulfill({ json: summary }))
      await page.goto(`/dashboard/events/${eventId}/night-summary`)
      const screenCopy = page.getByTestId('night-summary')
      await expect(screenCopy.getByText('Matches the drawer report and payout statement to the cent.')).toBeVisible()
      await expect(screenCopy.getByRole('rowheader', { name: 'Door cash' }).locator('..')).toContainText('$152.00')
      await expect(screenCopy.getByRole('rowheader', { name: 'Benedicto Jonathan Santos-Taitano' }).locator('..')).toContainText('$60.00')
      await expect(screenCopy.getByText('Door cash you collected').locator('..')).toContainText('$152.00')
      await expect(screenCopy.getByText('HåfaPass holds for you now').locator('..')).toContainText('$51.00')
      await expect(screenCopy.getByText('Door-sold tickets admitted').locator('..')).toContainText('7')
      await expectNoSideScroll(page)

      await page.emulateMedia({ media: 'print' })
      await expect(page.locator('.door-kit-print .night-summary-page')).toBeVisible()
      await expect(screenCopy).toBeHidden()
    })
  })
}

test.describe('undo last sale at the box office', () => {
  test.use({ viewport: { width: 390, height: 844 } })

  test('offers the seller’s last cash sale and undoes it after confirmation', async ({ page }) => {
    let undone = false
    const checkedAt = new Date().toISOString()
    const sale = { order_id: 39, reference: 'HP-DEMO-39', status: 'completed', total_cents: 3400, sales_location: 'Door',
      completed_at: checkedAt, timezone: 'Pacific/Guam', undo_until: new Date(Date.now() + 4 * 60_000).toISOString(), can_undo: true, unavailable_reason: null,
      ticket_count: 2, admitted_count: 2, lines: [{ name: 'Adult', quantity: 2 }] }
    await routeShell(page)
    await page.route('**/api/v1/organizer/card_present_account', route => route.fulfill({ json: { payment_ready: false } }))
    await page.route(`${base}/box_office/summary`, route => route.fulfill({ json: { total_orders: 1, total_tickets: 2,
      total_revenue_cents: undone ? 0 : 3400, by_payment_method: { door_cash: undone ? 0 : 3400, door_card: 0 } } }))
    await page.route(`${base}/box_office/orders`, route => route.fulfill({ json: { orders: [{ id: 39, reference: 'HP-DEMO-39',
      seller_name: 'Ana Cruz', sales_location: 'Door', payment_method: 'door_cash', status: undone ? 'refunded' : 'completed',
      ticket_count: undone ? 0 : 2, admitted_count: undone ? 0 : 2, admitted: !undone, total_cents: 3400, completed_at: checkedAt }] } }))
    await page.route(`${base}/box_office_undo`, route => {
      if (route.request().method() === 'POST') {
        expect(route.request().postDataJSON()).toEqual({ order_id: 39 })
        undone = true
        return route.fulfill({ status: 201, json: { order_id: 39, reference: 'HP-DEMO-39', status: 'refunded', refunded_cents: 3400,
          replayed: false, returned_cents: 3400, recorded_at: new Date().toISOString(), recorded_by: 'Ana Cruz', timezone: 'Pacific/Guam' } })
      }
      return route.fulfill({ json: { sale: undone ? { ...sale, can_undo: false } : sale, checked_at: new Date().toISOString() } })
    })
    await page.goto(`/dashboard/events/${eventId}/box-office`)
    const panel = page.getByTestId('undo-last-sale')
    await expect(panel).toContainText('HP-DEMO-39')
    await expect(panel).toContainText('2 × Adult')
    await expect(panel).toContainText(/Undo available for [34]:\d\d/)
    await panel.getByRole('button', { name: 'Undo last sale' }).click()
    await expect(panel).toContainText('The tickets from this sale will stop working and go back on sale.')
    await expect(panel).not.toContainText('Hand back')
    await expectNoSideScroll(page)
    await panel.getByRole('button', { name: 'Yes, undo sale' }).click()
    await expect(panel.getByRole('status')).toHaveText('Sale HP-DEMO-39 undone. Hand back $34.00.')
    await expect(page.getByTestId('recent-sales-list')).toContainText('Refunded')
  })
})
