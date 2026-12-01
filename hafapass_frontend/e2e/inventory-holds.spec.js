import { env } from 'node:process'
import { expect, test } from '@playwright/test'

const slug = 'inventory-holds-qa'
const liveApi = env.INVENTORY_HOLDS_QA_API
if (liveApi && !['localhost', '127.0.0.1', '[::1]'].includes(new URL(liveApi).hostname)) {
  throw new Error('Inventory holds browser fixtures require a loopback API')
}
const eventId = Number(env.INVENTORY_HOLDS_QA_EVENT_ID || 602)
const typeId = 61
const base = `/api/v1/organizer/events/${eventId}`
const location = 'Deal Depot'
const title = 'Inventory holds QA'
const scopes = { manage_inventory: true, manage_events: true, edit_event_content: true, view_events: true, view_finance: true, box_office: true }

async function attach(context) {
  const startsAt = new Date(Date.now() + 86_400_000).toISOString()
  let sold = 0
  let hold = null
  const orders = new Map()
  const remaining = () => 4 - sold - (hold?.remaining_quantity || 0)
  const event = () => ({
    id: eventId, organization_id: 1, slug, title, starts_at: startsAt, status: 'published', timezone: 'Pacific/Guam',
    purchasable: remaining() > 0, max_capacity: 4, permissions: scopes,
    fee_policy: 'organizer_absorbs', buyer_fee_percent: 0,
    inventory_allocations: hold ? [hold] : [],
    box_office_locations: [{ name: 'Door', admits_at_door: true }, { name: location, admits_at_door: false }],
    box_office_held_inventory: hold?.purpose === 'box_office'
      ? { [typeId]: [{ sales_location: location, remaining_quantity: hold.remaining_quantity }] } : {},
    ticket_types: [{ id: typeId, name: 'General admission', price_cents: 0, on_sale: true,
      quantity_remaining: remaining(), quantity_available: 4, quantity_sold: sold }],
  })
  await context.route('**/api/v1/**', async route => {
    const url = new URL(route.request().url())
    const path = url.pathname
    if (liveApi) {
      if (url.origin === new URL(liveApi).origin) return route.continue()
      const upstream = await route.fetch({ url: `${liveApi}${path}${url.search}` })
      return route.fulfill({ response: upstream })
    }
    const method = route.request().method()
    const json = (body, status = 200) => route.fulfill({ json: body, status })
    if (path.endsWith('/health')) return json({ status: 'ok' })
    if (path.endsWith('/config')) return json({ payment_mode: 'simulate', buyer_terms_version: 'fixture-v1',
      service_fee_percent: 0, service_fee_flat_cents: 0 })
    if (path.endsWith('/organizer/organizations')) return json([{ id: 1, name: 'Fixture organizer' }])
    if (path === base) return json(event())
    if (path === `/api/v1/events/${slug}`) {
      const publicEvent = event()
      delete publicEvent.inventory_allocations
      delete publicEvent.box_office_held_inventory
      return json(publicEvent)
    }
    if (path === `${base}/inventory_allocations` && method === 'POST') {
      const payload = route.request().postDataJSON()
      hold = { ...payload, id: 27, ticket_type_id: typeId, quantity: Number(payload.quantity),
        remaining_quantity: Number(payload.quantity), issued_quantity: 0, released_quantity: 0, deletable: true }
      return json(hold, 201)
    }
    if (path === `${base}/inventory_allocations/27` && method === 'PATCH') {
      const payload = route.request().postDataJSON()
      hold.remaining_quantity += Number(payload.quantity) - hold.quantity
      hold.quantity = Number(payload.quantity)
      return json(hold)
    }
    if (path === `${base}/inventory_allocations/27` && method === 'DELETE') {
      hold = null
      return route.fulfill({ status: 204 })
    }
    if (path === `${base}/inventory_allocations/27/issue_comp`) {
      hold.issued_quantity += 1
      hold.deletable = false
      hold.remaining_quantity -= 1
      sold += 1
      return json({ hold, order_id: 201 }, 201)
    }
    if (path === `${base}/inventory_allocations/27/release`) {
      const count = Number(route.request().postDataJSON().quantity)
      hold.remaining_quantity -= count
      hold.released_quantity += count
      return json(hold)
    }
    if (path === '/api/v1/orders' && method === 'POST') {
      const payload = route.request().postDataJSON()
      const count = payload.line_items[0].quantity
      if (count > remaining()) return json({ error: 'Sold out' }, 422)
      sold += count
      const id = 300 + sold
      const order = { id, reference: `QA-HOLD-${id}`, status: 'completed', event: event(),
        buyer_email: payload.buyer_email, buyer_name: payload.buyer_name,
        subtotal_cents: 0, total_cents: 0, tickets: [], order_items: [] }
      orders.set(id, order)
      return json(order, 201)
    }
    if (/\/orders\/\d+$/.test(path)) return json(orders.get(Number(path.split('/').at(-1))) || {})
    return json({})
  })
}

async function buyRemaining(page, email) {
  await page.getByRole('button', { name: 'Increase quantity for General admission' }).click()
  await page.getByRole('button', { name: /^(Checkout|Reserve \d+ ticket)/ }).click()
  await page.getByLabel('Full name').fill('Sample Online Guest')
  await page.getByLabel('Email address').fill(email)
  await page.locator('input#termsAccepted:visible').check()
  await page.getByRole('button', { name: /Place order|Get free tickets/ }).click()
  await expect(page.getByRole('heading', { name: 'Your order is confirmed' })).toBeVisible()
}

test('organizer holds remain available for comps after online sellout and return to online sale', async ({ page, context }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await attach(context)
  const editor = `/dashboard/events/${eventId}/edit`
  await page.goto(editor)
  const open = page.getByRole('button', { name: 'Create hold', exact: true })
  await open.focus()
  await page.keyboard.press('Enter')
  let dialog = page.getByRole('dialog', { name: 'Create hold' })
  await expect(dialog.getByLabel('Hold name')).toBeFocused()
  await dialog.getByLabel('Hold name').fill('Unused hold')
  await dialog.getByLabel('Purpose').selectOption('team')
  await dialog.getByLabel('Total quantity held').fill('2')
  await dialog.getByRole('button', { name: 'Save hold' }).click()
  await expect(page.getByText('Hold created.')).toBeVisible()
  await expect(open).toBeFocused()

  const unused = page.getByRole('listitem').filter({ has: page.getByRole('heading', { name: 'Unused hold' }) })
  await unused.getByRole('button', { name: 'Delete hold' }).click()
  dialog = page.getByRole('dialog', { name: 'Delete hold' })
  await dialog.getByRole('button', { name: 'Delete hold' }).click()
  await expect(page.getByText('Hold deleted.')).toBeVisible()
  await expect(unused).toHaveCount(0)

  await open.click()
  dialog = page.getByRole('dialog', { name: 'Create hold' })
  await dialog.getByLabel('Hold name').fill('Team seats')
  await dialog.getByLabel('Purpose').selectOption('team')
  await dialog.getByLabel('Total quantity held').fill('2')
  await dialog.getByRole('button', { name: 'Save hold' }).click()
  await expect(page.getByText('Hold created.')).toBeVisible()

  const row = page.getByRole('listitem').filter({ has: page.getByRole('heading', { name: 'Team seats' }) })
  await row.getByRole('button', { name: 'Edit hold' }).click()
  dialog = page.getByRole('dialog', { name: 'Edit hold' })
  await dialog.getByLabel('Total quantity held').fill('3')
  await dialog.getByRole('button', { name: 'Save hold' }).click()
  await expect(page.getByText('Hold updated.')).toBeVisible()

  const buyer = await context.newPage()
  await buyer.goto(`/events/${slug}`)
  await buyRemaining(buyer, 'first@example.invalid')
  await buyer.goto(`/events/${slug}`)
  await expect(buyer.getByText(/sold out/i).first()).toBeVisible()
  await expect(buyer.getByRole('button', { name: 'Increase quantity for General admission' })).toHaveCount(0)
  await expect(row.getByText('3', { exact: true })).toHaveCount(2)
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(390)

  await row.getByRole('button', { name: 'Issue comp' }).click()
  dialog = page.getByRole('dialog', { name: 'Issue comp' })
  await dialog.getByLabel('Attendee name').fill('Sample Team Guest')
  await dialog.getByLabel('Attendee email').fill('team@example.invalid')
  await dialog.getByRole('button', { name: 'Issue comp' }).click()
  await expect(page.getByText('Complimentary ticket issued.')).toBeVisible()
  await expect(row.getByRole('button', { name: 'Delete hold' })).toHaveCount(0)

  await row.getByRole('button', { name: 'Release tickets' }).click()
  dialog = page.getByRole('dialog', { name: 'Release tickets' })
  await expect(dialog.getByLabel('Quantity to return to sale')).toHaveValue('2')
  await dialog.getByRole('button', { name: 'Release tickets' }).click()
  await expect(page.getByText('Tickets released back to sale.')).toBeVisible()

  await buyer.reload()
  await buyRemaining(buyer, 'second@example.invalid')
  await page.reload()
  await expect(row.locator('dd')).toHaveText(['3', '1', '0', '1', '2', '0'])
})
