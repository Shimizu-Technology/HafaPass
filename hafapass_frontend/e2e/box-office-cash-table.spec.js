import { expect, test } from '@playwright/test'

const eventId = 602
const base = `**/api/v1/organizer/events/${eventId}`

const eventData = {
  id: eventId,
  organization_id: 1,
  slug: 'copa-de-marianas-demo',
  title: 'Copa de Marianas 2027 (demo)',
  timezone: 'Pacific/Guam',
  venue_name: 'UOG Calvo Field House (demo)',
  venue_address: 'Mangilao, GU',
  starts_at: '2027-01-30T09:00:00+10:00',
  status: 'published',
  permissions: { box_office: true, view_finance: true },
  box_office_locations: [
    { name: 'Door', admits_at_door: true },
    { name: 'Deal Depot', admits_at_door: false },
  ],
  box_office_admit_window: {
    server_now: '2027-01-30T08:30:00+10:00',
    opens_at: '2027-01-30T08:00:00+10:00',
    closes_at: '2027-01-30T18:00:00+10:00',
    open: true,
  },
  ticket_types: [
    { id: 11, name: 'Adult Spectator', quantity_available: 200, quantity_sold: 0, price_cents: 1700, is_pass: false, door_check_mode: 'instant' },
    { id: 12, name: 'Child Spectator', quantity_available: 100, quantity_sold: 0, price_cents: 1200, is_pass: false, door_check_mode: 'instant' },
  ],
}

function createSharedBackend() {
  const orders = new Map()
  const byKey = new Map()
  let nextId = 400

  return {
    async attach(page, { sellerName }) {
      await page.route('**/api/v1/health', route => route.fulfill({ json: { status: 'ok' } }))
      await page.route('**/api/v1/config', route => route.fulfill({ json: { launch_capabilities: { door_card: false } } }))
      await page.route('**/api/v1/organizer/organizations', route => route.fulfill({ json: [{ id: 1, name: 'Guam Demo Org' }] }))
      await page.route('**/api/v1/organizer/card_present_account', route => route.fulfill({ json: { payment_ready: false } }))
      await page.route(base, route => route.fulfill({ json: eventData }))

      await page.route(`${base}/box_office/summary`, route => {
        const list = [...orders.values()]
        const totalRevenue = list.reduce((sum, o) => sum + o.total_cents, 0)
        const totalTickets = list.reduce((sum, o) => sum + o.ticket_count, 0)
        return route.fulfill({
          json: {
            total_orders: list.length,
            total_tickets: totalTickets,
            total_revenue_cents: totalRevenue,
            by_payment_method: { door_cash: totalRevenue, door_card: 0 },
          },
        })
      })

      await page.route(`${base}/box_office`, route => {
        const payload = route.request().postDataJSON()
        const key = route.request().headers()['idempotency-key']
        if (key && byKey.has(key)) {
          return route.fulfill({ status: 200, json: byKey.get(key) })
        }
        const id = ++nextId
        const qty = payload.line_items.reduce((s, i) => s + i.quantity, 0)
        const total = payload.expected_total_cents
        const admitted = payload.admit_now === true
        const loc = payload.sales_location || 'Door'
        const receipt = {
          id,
          reference: `HP-COPA-${id}`,
          status: 'completed',
          total_cents: total,
          payment_method: 'door_cash',
          sales_location: loc,
          seller_name: sellerName,
          admitted,
          admitted_count: admitted ? qty : 0,
          event_title: eventData.title,
          email: null,
          email_available: true,
          email_status: null,
          admissions: Array.from({ length: qty }, (_, idx) => ({
            id: id * 10 + idx,
            scan_credential: `copa-cred-${id}-${idx}`,
            tier: 'Adult Spectator',
            status: admitted ? 'checked_in' : 'issued',
            admitted,
            event: eventData,
          })),
        }
        const record = {
          id,
          reference: receipt.reference,
          status: 'completed',
          total_cents: total,
          payment_method: 'door_cash',
          sales_location: loc,
          seller_name: sellerName,
          ticket_count: qty,
          admitted,
          admitted_count: admitted ? qty : 0,
          receipt,
        }
        orders.set(id, record)
        if (key) byKey.set(key, record)
        return route.fulfill({ status: 201, json: record })
      })

      await page.route(`${base}/box_office/orders`, route => {
        const list = [...orders.values()].reverse()
        return route.fulfill({ json: { orders: list } })
      })

      await page.route(`${base}/box_office/orders/**`, route => {
        const url = route.request().url()
        if (url.endsWith('/email')) {
          const id = Number(url.match(/\/orders\/(\d+)\/email/)[1])
          const record = orders.get(id)
          const email = route.request().postDataJSON().email
          record.receipt.email = email
          record.receipt.email_status = 'queued'
          return route.fulfill({ status: 202, json: { email, email_status: 'queued' } })
        }
        const id = Number(url.match(/\/orders\/(\d+)$/)[1])
        const record = orders.get(id)
        if (!record) return route.fulfill({ status: 404, json: { error: 'Not found' } })
        return route.fulfill({ json: record.receipt })
      })

      await page.route(`${base}/box_office/recover`, route => {
        const key = route.request().headers()['idempotency-key']
        const found = key ? byKey.get(key) : null
        return route.fulfill({
          json: found
            ? {
              found: true,
              state: 'completed',
              order_id: found.id,
              reference: found.reference,
              status: found.status,
              payment_method: found.payment_method,
              sales_location: found.sales_location,
              card_sale_accessible: false,
              receipt: found.receipt,
            }
            : { found: false, state: 'not_found', order_id: null, receipt: null },
        })
      })

      await page.route(`${base}/box_office/drawer_report`, route => {
        const list = [...orders.values()]
        const totalCash = list.reduce((sum, o) => sum + o.total_cents, 0)
        const totalTickets = list.reduce((sum, o) => sum + o.ticket_count, 0)
        return route.fulfill({
          json: {
            event_id: eventId,
            currency: 'USD',
            timezone: 'Pacific/Guam',
            scope: 'all',
            totals: {
              orders_count: list.length,
              tickets_count: totalTickets,
              cash_cents: totalCash,
              cash_refunded_cents: 0,
              card_cents: 0,
              card_refunded_cents: 0,
              total_cents: totalCash,
            },
            by_seller: [{
              seller_id: 1,
              seller_name: 'Ana Cruz',
              orders_count: list.length,
              tickets_count: totalTickets,
              cash_cents: totalCash,
              cash_refunded_cents: 0,
              card_cents: 0,
              total_cents: totalCash,
            }],
            by_location: [{
              location: 'Door',
              orders_count: list.length,
              tickets_count: totalTickets,
              cash_cents: totalCash,
              cash_refunded_cents: 0,
              card_cents: 0,
              total_cents: totalCash,
            }],
          },
        })
      })
    },
  }
}

test('cash sale with quick tender + admit now at Door (and off at Deal Depot) + receipt reopen by a second staffer at phone width', async ({ browser }) => {
  const backend = createSharedBackend()

  // Staffer 1 on phone viewport
  const ctx1 = await browser.newContext({ viewport: { width: 390, height: 844 } })
  const page1 = await ctx1.newPage()
  await backend.attach(page1, { sellerName: 'Ana Cruz' })

  await page1.goto(`/dashboard/events/${eventId}/box-office`)
  // Deal Depot turns Sell and admit now OFF automatically
  await page1.getByRole('button', { name: 'Deal Depot' }).click()
  await expect(page1.getByRole('checkbox', { name: /Sell and admit now/i })).not.toBeChecked()
  await expect(page1.getByRole('checkbox', { name: /Sell and admit now/i })).toBeDisabled()

  // Switch back to Door (admits at door) -> Sell and admit now is ON by default
  await page1.getByRole('button', { name: 'Door', exact: true }).click()
  await expect(page1.getByRole('checkbox', { name: /Sell and admit now/i })).toBeChecked()

  await page1.getByRole('button', { name: 'Add Adult Spectator' }).click()

  // Quick tender $20 for $17 ticket -> Change due $3.00
  const twentyBtn = page1.getByRole('button', { name: '$20' })
  await expect(twentyBtn).toBeVisible()
  expect((await twentyBtn.boundingBox()).height).toBeGreaterThanOrEqual(48)
  await twentyBtn.click()
  await expect(page1.getByTestId('tender-readout')).toContainText('Change due')
  await expect(page1.getByTestId('tender-readout')).toContainText('$3.00')

  await page1.getByRole('button', { name: /Process sale/ }).click()
  await expect(page1.getByTestId('receipt-admitted-badge')).toHaveText('Admitted')
  await expect(page1.getByTestId('receipt-tender-summary')).toContainText('Tendered $20.00 · Change due $3.00')
  expect(await page1.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)

  // Staffer 2 in a completely separate browser context (no sessionStorage from Staffer 1!)
  const ctx2 = await browser.newContext({ viewport: { width: 390, height: 844 } })
  const page2 = await ctx2.newPage()
  await backend.attach(page2, { sellerName: 'Ben Santos' })

  await page2.goto(`/dashboard/events/${eventId}/box-office`)
  const recentList = page2.getByTestId('recent-sales-list')
  await expect(recentList).toContainText('HP-COPA-401')
  await expect(recentList).toContainText('Ana Cruz · Door · Paid')

  // Staffer 2 opens Staffer 1's receipt and emails tickets
  await recentList.getByRole('button', { name: 'Open receipt' }).click()
  await expect(page2.getByTestId('receipt-admitted-badge')).toHaveText('Admitted')
  await page2.getByRole('button', { name: 'Email tickets' }).click()
  await page2.getByRole('textbox', { name: 'Confirm buyer email' }).fill('walkup@example.test')
  await page2.getByRole('button', { name: 'Send tickets' }).click()
  await expect(page2.getByText('Ticket email queued for walkup@example.test.')).toBeVisible()

  // Drawer report shows Ana Cruz, Door, and Pacific/Guam timezone note
  await page2.getByRole('button', { name: 'Drawer report' }).click()
  const drawer = page2.getByTestId('drawer-report-section')
  await expect(drawer).toContainText('Ana Cruz')
  await expect(drawer).toContainText('Door')
  await expect(drawer).toContainText('Pacific/Guam')
  await expect(drawer).toContainText('$17.00')
  expect(await page2.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)

  await ctx1.close()
  await ctx2.close()
})
