import { expect, test } from '@playwright/test'
import { prepare, event, order, tickets } from '../scripts/qa/buyer-pages-fixtures.mjs'

const json = (route, data) => route.fulfill({ contentType: 'application/json', body: JSON.stringify(data) })
const organizer = { id: 1, name: 'FD Alumni', role: 'owner', permissions: { manage_events: true, manage_organization: true } }
const organizerEvent = {
  ...event,
  organization_id: 1,
  publicly_visible: true,
  can_manage_event_updates: true,
  publish_checklist: [],
  permissions: { view_events: true, manage_events: true, edit_event_content: true },
}

async function prepareOrganizer(page) {
  await prepare(page)
  await page.route('**/api/v1/organizer/organizations', route => json(route, [organizer]))
  await page.route('**/api/v1/organizer_profile', route => json(route, { business_name: organizer.name, policy_accepted: true, verification_status: 'verified' }))
  await page.route('**/api/v1/organizer/events/601', route => json(route, organizerEvent))
}

test('an owner can opt into an urgent postponement', async ({ page }) => {
  await prepareOrganizer(page)
  let submitted
  await page.route('**/api/v1/organizer/events/601/postpone', route => {
    submitted = route.request().postDataJSON()
    return json(route, { ...organizerEvent, status: 'postponed' })
  })

  await page.goto('/dashboard/events/601/edit')
  await page.getByRole('button', { name: 'Postpone', exact: true }).click()
  const dialog = page.getByRole('dialog', { name: 'Postpone event?' })
  const urgent = dialog.getByRole('checkbox', { name: 'Send the change notice immediately' })
  await expect(urgent).not.toBeChecked()
  await dialog.getByLabel(/Reason/).fill('The gym lost power.')
  await urgent.check()
  await dialog.getByRole('button', { name: 'Yes, postpone' }).click()
  expect(submitted).toEqual({ reason: 'The gym lost power.', urgent_notice: true })
  await expect(page.getByText('Event has been postponed and sales are paused.')).toBeVisible()
})

test('preview, confirm and reopen a broadcast on organizer and buyer pages', async ({ page }) => {
  await prepareOrganizer(page)
  const path = '**/api/v1/organizer/events/601/event_updates'
  const text = 'Storm delay. Tip-off is at 8 PM.'
  let updates = []
  let showFinalCount = false
  await page.route(`${path}/preview`, route => {
    expect(route.request().postDataJSON()).toEqual({ body: text })
    return json(route, { body: text, organizer_name: organizer.name, recipient_count: 42, confirmation_token: 'example-confirmation' })
  })
  await page.route(path, route => {
    if (route.request().method() === 'POST') {
      expect(route.request().postDataJSON()).toEqual({ body: text, confirmation_token: 'example-confirmation' })
      updates = [{ id: 17, body: text, organizer_name: organizer.name, recipient_count: 42, event_title: event.title,
        created_at: '2099-11-20T07:00:00Z', dispatched_at: null }]
      return json(route, updates[0])
    }
    if (showFinalCount) {
      updates = updates.map(update => ({ ...update, recipient_count: 39, dispatched_at: '2099-11-20T07:00:01Z' }))
    }
    return json(route, { updates, can_send: true })
  })
  await page.route('**/api/v1/orders/601', route => json(route, { ...order, latest_event_update: updates[0] }))
  await page.route('**/api/v1/tickets/synthetic-ticket', route => json(route, { ...tickets[0], latest_event_update: updates[0] }))

  await page.goto('/dashboard/events/601')
  await page.getByRole('button', { name: 'Write an event update' }).click()
  await page.getByLabel('Message').fill(text)
  await page.getByRole('button', { name: 'Preview update' }).click()
  const confirmation = page.getByRole('dialog', { name: 'Confirm event update' })
  await expect(confirmation.getByText('42 recipients')).toBeVisible()
  await expect(confirmation.getByText(text)).toBeVisible()
  expect(updates).toHaveLength(0)
  await confirmation.getByRole('button', { name: 'Send event update' }).click()
  await expect(page.getByText('Event update queued for delivery.')).toBeVisible()
  await expect(page.getByText('Waiting to queue email')).toBeVisible()
  showFinalCount = true
  await expect(page.getByText('39 recipients')).toBeVisible({ timeout: 10000 })
  await page.reload()
  await expect(page.getByRole('region', { name: 'Event updates', exact: true }).getByText(text)).toBeVisible()

  await page.setViewportSize({ width: 390, height: 844 })
  for (const route of ['/orders/601/confirmation', '/tickets/synthetic-ticket']) {
    await page.goto(route)
    const note = page.getByRole('region', { name: `Event update for ${event.title}` })
    await expect(note.getByText(text)).toBeVisible()
    await expect(note.getByText('From FD Alumni')).toBeVisible()
  }
})
