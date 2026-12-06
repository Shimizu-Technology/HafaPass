import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import EventOverviewPage from './EventOverviewPage'

vi.mock('../../api/client', async importOriginal => ({ ...(await importOriginal()), default: { get: vi.fn(), post: vi.fn() } }))
const launch = vi.hoisted(() => ({}))
vi.mock('../../hooks/useLaunchCapabilities', () => ({ default: () => launch, useLaunchCapabilityState: () => ({ capabilities: launch, status: 'ready', retry: () => {} }) }))

const manager = { view_events: true, manage_events: true, edit_event_content: true, manage_inventory: true, view_attendees: true,
  manage_attendees: true, manage_marketing: true, manage_staff: true, scan: true, box_office: true, view_finance: true }
const base = { id: 37, organization_id: 1, organization_name: 'Island events', title: 'Synthetic reef night', slug: 'synthetic-reef-night',
  starts_at: '2026-11-20T09:00:00Z', timezone: 'Pacific/Guam', venue_name: 'Tumon pavilion', status: 'published',
  ticket_types: [{ id: 1, quantity_available: 100, quantity_sold: 40 }], publish_checklist: [], permissions: manager }

function mount(event, extra = {}, organization = { id: 1, name: 'Island events' }) {
  apiClient.get.mockImplementation(path => {
    if (path === '/organizer/organizations') return Promise.resolve({ data: [organization] })
    if (path === '/organizer/events/37') return Promise.resolve({ data: event })
    if (path in extra) return typeof extra[path] === 'function' ? extra[path]() : Promise.resolve({ data: extra[path] })
    return Promise.reject(new Error(`Unexpected ${path}`))
  })
  return render(<MemoryRouter initialEntries={['/dashboard/events/37']}><Routes>
    <Route path="/dashboard/events/:id" element={<EventOverviewPage />} />
  </Routes></MemoryRouter>)
}
const requested = path => apiClient.get.mock.calls.some(([url]) => url === path)
const tools = () => within(screen.getByRole('region', { name: 'Event tools' })).getAllByRole('link').map(link => [link.textContent, link.getAttribute('href')])

const sidebarTools = () => within(screen.getByRole('navigation', { name: 'Event workspace' })).getAllByRole('link')
  .map(link => [link.textContent, link.getAttribute('href')]).filter(([label]) => label !== 'Overview')
const clipboard = Object.getOwnPropertyDescriptor(window.navigator, 'clipboard')
const setClipboard = value => Object.defineProperty(window.navigator, 'clipboard', { configurable: true, value })

beforeEach(() => {
  vi.clearAllMocks(); window.localStorage.clear(); window.localStorage.setItem('hafapass_organization_id', '1')
  for (const key of Object.keys(launch)) delete launch[key]
  if (clipboard) Object.defineProperty(window.navigator, 'clipboard', clipboard)
  else delete window.navigator.clipboard
})

describe('event overview', () => {
  it('shows the eligible recipient count and sends only after confirmation', async () => {
    const user = userEvent.setup()
    const endpoint = '/organizer/events/37/event_updates'
    const body = 'The match starts at 8 PM.'
    const update = { id: 5, body, created_at: base.starts_at, recipient_count: 3, organizer_name: 'Island events' }
    let history = []
    apiClient.post.mockImplementation(path => {
      if (path.endsWith('/preview')) return Promise.resolve({ data: { ...update, confirmation_token: 'signed' } })
      history = [update]
      return Promise.resolve({ data: update })
    })
    mount({ ...base, can_manage_event_updates: true }, {
      '/organizer/events/37/stats': {},
      [endpoint]: () => Promise.resolve({ data: { updates: history, can_send: true } }),
    })

    await user.click(await screen.findByRole('button', { name: 'Write an event update' }))
    await user.type(screen.getByLabelText('Message'), body)
    await user.click(screen.getByRole('button', { name: 'Preview update' }))
    const preview = await screen.findByRole('dialog', { name: 'Confirm event update' })
    expect(within(preview).getByText('3 recipients')).toBeVisible()
    expect(within(preview).getByText(body)).toBeVisible()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    await user.click(within(preview).getByRole('button', { name: 'Send event update' }))
    expect(await screen.findByText('Event update queued for delivery.')).toBeVisible()
    expect(within(screen.getByRole('region', { name: 'Event updates' })).getByText(body)).toBeVisible()
    expect(apiClient.post).toHaveBeenLastCalledWith(endpoint, { body, confirmation_token: 'signed' }, expect.anything())
  })

  it('links to activity with the event filter for an authorized organization teammate', async () => {
    mount(base, { '/organizer/events/37/stats': {} }, { id: 1, name: 'Island events', role: 'manager', permissions: { view_activity_events: true } })
    expect(await screen.findByRole('link', { name: 'View activity' })).toHaveAttribute('href', '/dashboard/settings/activity?event_id=37')
  })

  it('does not offer activity to event staff without organization activity access', async () => {
    mount(base, { '/organizer/events/37/stats': {} }, { id: 1, name: 'Island events', role: 'scanner', permissions: { scan: true } })
    await screen.findByRole('heading', { name: base.title })
    expect(screen.queryByRole('link', { name: 'View activity' })).not.toBeInTheDocument()
  })

  it('offers activity to an assigned manager through the event permission', async () => {
    mount({ ...base, permissions: { ...base.permissions, view_activity_events: true } }, { '/organizer/events/37/stats': {} },
      { id: 1, name: 'Island events', role: 'marketer', permissions: { manage_marketing: true } })
    expect(await screen.findByRole('link', { name: 'View activity' })).toHaveAttribute('href', '/dashboard/settings/activity?event_id=37')
  })
  it('does not request a preview link for a suspended organizer', async () => {
    mount({ ...base, publicly_visible: false, sales_status: { reason: 'organizer_paused' } }, {
      '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
      '/organizer_profile': { verification_status: 'suspended', organization: { role: 'owner' } },
    })
    await screen.findByRole('heading', { name: 'Synthetic reef night' })
    await waitFor(() => expect(requested('/organizer_profile')).toBe(true))
    expect(requested('/organizer/events/37/preview_link')).toBe(false)
  })

  it('uses a preview link for an unverified published event even with a sales-only hold', async () => {
    mount({ ...base, publicly_visible: false, organizer_verification_status: 'unverified',
      sales_status: { on_sale: false, reason: 'event_paused', message: 'Sales paused.' } }, {
      '/organizer/events/37/preview_link': { url: 'https://example.test/events/synthetic-reef-night/preview#t=secret' },
      '/organizer_profile': { verification_status: 'unverified', organization: { role: 'owner' } },
      '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
    })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(await within(next).findByRole('link', { name: 'Preview event' })).toBeInTheDocument()
    expect(within(next).queryByRole('link', { name: 'View public page' })).not.toBeInTheDocument()
    expect(within(next).queryByRole('button', { name: 'Copy event link' })).not.toBeInTheDocument()
  })

  it('offers no dead public link for an event hidden by a platform hold', async () => {
    mount({ ...base, publicly_visible: false, organizer_verification_status: 'verified',
      sales_status: { on_sale: false, reason: 'event_paused', message: 'Sales paused.' },
      policy_hold_scope: 'hidden' }, {
      '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
    })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(within(next).queryByRole('link', { name: 'View public page' })).not.toBeInTheDocument()
    expect(within(next).queryByRole('button', { name: 'Copy event link' })).not.toBeInTheDocument()
    expect(next).toHaveTextContent('This event has no public link right now.')
  })

  it('confirms before replacing a private preview link', async () => {
    const user = userEvent.setup()
    apiClient.post.mockResolvedValue({ data: { url: 'https://example.test/new-preview' } })
    mount({ ...base, publicly_visible: false, organizer_verification_status: 'pending',
      sales_status: { on_sale: false, reason: 'organizer_verification_requested' } }, {
      '/organizer/events/37/preview_link': { url: 'https://example.test/old-preview' },
      '/organizer_profile': { verification_status: 'pending', organization: { role: 'owner' } },
      '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
    })
    await user.click(await screen.findByRole('button', { name: 'Get a new preview link' }))
    expect(screen.getByText('Anyone using the old link will lose access.')).toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()
    await user.click(screen.getByRole('button', { name: 'Get new link' }))
    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/37/rotate_preview_link', {}, expect.anything())
  })

  it('leaves the clipboard alone when the native preview share is cancelled', async () => {
    const user = userEvent.setup()
    const share = vi.fn(() => Promise.reject(new DOMException('Cancelled', 'AbortError')))
    const writeText = vi.fn()
    const previousShare = Object.getOwnPropertyDescriptor(window.navigator, 'share')
    Object.defineProperty(window.navigator, 'share', { configurable: true, value: share })
    setClipboard({ writeText })
    try {
      mount({ ...base, publicly_visible: false, sales_status: { on_sale: false, reason: 'organizer_not_verified' } }, {
        '/organizer/events/37/preview_link': { url: 'https://example.test/events/synthetic-reef-night/preview#t=secret' },
        '/organizer_profile': { verification_status: 'pending', organization: { role: 'owner' } },
        '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
      })
      await user.click(await screen.findByRole('button', { name: 'Share preview' }))
      expect(share).toHaveBeenCalledWith(expect.objectContaining({ url: expect.stringContaining('/preview#t=') }))
      expect(writeText).not.toHaveBeenCalled()
    } finally {
      if (previousShare) Object.defineProperty(window.navigator, 'share', previousShare)
      else delete window.navigator.share
    }
  })
  it('shows live sales, check-ins, sharing and every manager tool for a published event', async () => {
    mount(base, { '/organizer/events/37/stats': { total_tickets_sold: 42, total_revenue_cents: 105000, tickets_checked_in: 10 } })
    const sales = await screen.findByRole('region', { name: 'Sales so far' })
    expect(await within(sales).findByText('$1,050.00')).toBeInTheDocument()
    expect(sales).toHaveTextContent('Tickets sold42 / 100')
    expect(sales).toHaveTextContent('Checked in10 / 42')
    expect(screen.getByRole('link', { name: 'View public page' })).toHaveAttribute('href', '/events/synthetic-reef-night')
    expect(screen.getByRole('button', { name: 'Copy event link' })).toBeInTheDocument()
    expect(within(screen.getByRole('region', { name: 'Next steps' })).getByRole('link', { name: 'Open Door Scanner' })).toHaveAttribute('href', '/dashboard/scanner?event=37')
    expect(tools().map(([label]) => label)).toEqual(['Edit event', 'Ticket types', 'Attendee list', 'Guest list', 'Participant import', 'Waitlist', 'Door Scanner', 'Box office', 'Door kit', 'Promo codes', 'Questions & Waivers', 'Event team', 'Reports', 'End-of-night summary', 'Reports & Sales'])
    expect(screen.getByRole('link', { name: 'Overview' })).toHaveAttribute('aria-current', 'page')
    expect(screen.getByText('Island events')).toBeInTheDocument()
    expect(requested('/organizer/events/37/admissions')).toBe(false)
  })

  it('walks a draft through its open publish checks with a link to finish setup', async () => {
    mount({ ...base, status: 'draft', permissions: { view_events: true, manage_events: true, edit_event_content: true },
      publish_checklist: [{ code: 'title', label: 'Event title added', complete: true }, { code: 'tickets', label: 'At least one ticket type added', complete: false },
        { code: 'retired_launch_gate', label: 'Internal review', complete: false }] })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(next).toHaveTextContent('1 of 2 publish checks done.')
    expect(next).toHaveTextContent('Add at least one ticket type')
    expect(next).not.toHaveTextContent('Internal review')
    expect(within(next).getByRole('link', { name: 'Finish setup' })).toHaveAttribute('href', '/dashboard/events/37/edit')
    expect(screen.queryByRole('link', { name: 'View public page' })).not.toBeInTheDocument()
    expect(screen.getByRole('region', { name: 'Sales so far' })).not.toHaveTextContent('Revenue')
    expect(requested('/organizer/events/37/stats')).toBe(false)
  })

  it('gives door staff check-in progress and only their tools, without finance requests', async () => {
    mount({ ...base, permissions: { view_events: true, scan: true } }, { '/organizer/events/37/admissions': { counts: { admitted: 5, remaining: 15 } } })
    const sales = await screen.findByRole('region', { name: 'Sales so far' })
    expect(await within(sales).findByText('Checked in')).toBeInTheDocument()
    expect(sales).toHaveTextContent('Checked in5 / 20')
    expect(sales).not.toHaveTextContent('Revenue')
    expect(tools()).toEqual([['Door Scanner', '/dashboard/scanner?event=37']])
    expect(requested('/organizer/events/37/stats')).toBe(false)
  })

  it('tells staff who cannot edit a draft who can publish it', async () => {
    mount({ ...base, status: 'draft', permissions: { view_events: true, scan: true }, publish_checklist: [{ code: 'tickets', label: 'Tickets', complete: false }] })
    expect(await screen.findByText('Ask an event manager to finish setup and publish.')).toBeInTheDocument()
    expect(screen.queryByRole('link', { name: 'Finish setup' })).not.toBeInTheDocument()
  })

  it('explains a missing event and offers a retry', async () => {
    apiClient.get.mockImplementation(() => Promise.reject({ response: { status: 404 } }))
    render(<MemoryRouter initialEntries={['/dashboard/events/37']}><Routes><Route path="/dashboard/events/:id" element={<EventOverviewPage />} /></Routes></MemoryRouter>)
    expect(await screen.findByRole('alert')).toHaveTextContent('Event not found.')
    expect(screen.getByRole('button', { name: 'Try again' })).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'All events' })).toHaveAttribute('href', '/dashboard')
  })

  it('offers exactly the workspace tools, including refunds and sales tools when granted', async () => {
    launch.advanced_sales_tools = true; launch.assigned_seating = true
    mount({ ...base, permissions: { ...manager, refund: true } }, { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    await screen.findByRole('region', { name: 'Event tools' })
    const labels = tools().map(([label]) => label)
    expect(labels).toEqual(expect.arrayContaining(['Refunds', 'Questions & Waivers', 'Assigned seating']))
    expect(tools()).toEqual(sidebarTools())
  })

  it('formats revenue in the organization currency', async () => {
    mount(base, { '/organizer/events/37/stats': { total_tickets_sold: 1, total_revenue_cents: 105000, tickets_checked_in: 0 } }, { id: 1, name: 'Island events', currency: 'eur' })
    expect(await screen.findByText('€1,050.00')).toBeInTheDocument()
  })

  it('shows placeholders while sales figures load and a retry when they fail', async () => {
    let attempt = 0, resolveSecond
    mount(base, { '/organizer/events/37/stats': () => ++attempt === 1 ? Promise.reject(new Error('Synthetic outage'))
      : new Promise(resolve => { resolveSecond = resolve }) })
    const sales = await screen.findByRole('region', { name: 'Sales so far' })
    expect(await within(sales).findByRole('alert')).toHaveTextContent('Sales figures unavailable.')
    await userEvent.setup().click(within(sales).getByRole('button', { name: 'Retry' }))
    expect(within(sales).getByText('Loading sales figures…')).toBeInTheDocument()
    expect(within(sales).queryByRole('alert')).not.toBeInTheDocument()
    resolveSecond({ data: { total_tickets_sold: 2, total_revenue_cents: 5000, tickets_checked_in: 1 } })
    expect(await within(sales).findByText('$50.00')).toBeInTheDocument()
    expect(within(sales).queryByText('Loading sales figures…')).not.toBeInTheDocument()
  })

  it('confirms a copied event link', async () => {
    // user-event installs its own clipboard on setup, so replace it afterwards.
    const user = userEvent.setup()
    const writeText = vi.fn(() => Promise.resolve())
    setClipboard({ writeText })
    mount(base, { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    await user.click(await screen.findByRole('button', { name: 'Copy event link' }))
    expect(writeText).toHaveBeenCalledWith(expect.stringMatching(/\/events\/synthetic-reef-night$/))
    expect(await screen.findByRole('button', { name: 'Link copied' })).toBeInTheDocument()
  })

  it.each([
    ['writeText rejects', () => setClipboard({ writeText: vi.fn(() => Promise.reject(new Error('Denied'))) })],
    ['the clipboard is unavailable', () => setClipboard(undefined)],
  ])('falls back to a selectable link when %s', async (_case, prepare) => {
    const user = userEvent.setup()
    prepare()
    mount(base, { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    await user.click(await screen.findByRole('button', { name: 'Copy event link' }))
    expect(await screen.findByText("Couldn't copy. Select the link below.")).toBeInTheDocument()
    const input = screen.getByRole('textbox', { name: 'Event link' })
    expect(input).toHaveAttribute('readonly')
    await waitFor(() => expect(input.value).toMatch(/\/events\/synthetic-reef-night$/))
  })
  it('never calls a published event live while HåfaPass has not verified the organizer', async () => {
    const user = userEvent.setup()
    apiClient.post.mockResolvedValue({ data: { verification_status: 'pending', verification_requested_at: '2026-10-21T00:30:00Z', organization: { role: 'owner' } } })
    mount({ ...base, sales_status: { on_sale: false, reason: 'organizer_not_verified', message: 'Visible but not on sale yet: waiting for HåfaPass to verify your organization.' } }, {
      '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 },
      '/organizer_profile': { business_name: 'Island Events', business_description: 'Island events', verification_phone: '+1-671-555-1234', verification_link: 'https://example.com', verification_status: 'unverified', organization: { role: 'owner' } },
    })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(next).toHaveTextContent('Waiting for verification')
    expect(next).toHaveTextContent('Get verified to start selling tickets')
    expect(next).not.toHaveTextContent('Your event is live')
    expect(screen.getByRole('region', { name: 'Overview' })).toHaveTextContent('private preview link')
    expect(within(next).queryByRole('link', { name: 'View public page' })).not.toBeInTheDocument()
    expect(within(next).getByRole('link', { name: 'Open Door Scanner' })).toBeInTheDocument()
    await user.click(await within(next).findByRole('button', { name: 'Request verification' }))
    await user.click(within(next).getByRole('button', { name: 'Send request' }))
    expect(apiClient.post).toHaveBeenCalledWith('/organizer_profile/submit_verification', expect.objectContaining({ verification_phone: '+1-671-555-1234' }), expect.objectContaining({ organizationId: '1' }))
    expect(await within(next).findByText(/We're reviewing your account/)).toBeInTheDocument()
  })

  it('shows the server reason when HåfaPass suspended sales for the event', async () => {
    mount({ ...base, sales_status: { on_sale: false, reason: 'sales_paused', message: 'Sales paused by HåfaPass: Chargeback review.' } },
      { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(next).toHaveTextContent('Sales paused by HåfaPass.Chargeback review.')
    expect(next).not.toHaveTextContent('Visible but not on sale yet')
    expect(requested('/organizer_profile')).toBe(false)
  })

  it('does not load the organizer profile when the event is on sale', async () => {
    mount({ ...base, sales_status: { on_sale: true, reason: null, message: null } }, { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    expect(await screen.findByText('Your event is live. Share it and get ready for the door.')).toBeInTheDocument()
    expect(requested('/organizer_profile')).toBe(false)
  })

  it('says HåfaPass paused sales for the event and shows the reason', async () => {
    mount({ ...base, sales_status: { on_sale: false, reason: 'event_paused', message: 'Sales are paused.' }, policy_hold: { scope: 'sales', reason: 'Venue permit under review.' } },
      { '/organizer/events/37/stats': { total_tickets_sold: 0, total_revenue_cents: 0, tickets_checked_in: 0 } })
    const next = await screen.findByRole('region', { name: 'Next steps' })
    expect(next).toHaveTextContent('Sales paused by HåfaPass.')
    expect(next).toHaveTextContent('Venue permit under review.')
    expect(next).not.toHaveTextContent('Your event is live')
    expect(within(next).queryByRole('button', { name: /Request approval/ })).not.toBeInTheDocument()
  })
})

describe('event setup checklist', () => {
  beforeEach(() => { vi.clearAllMocks(); window.localStorage.setItem('hafapass_organization_id', '1') })
  const checklist = () => screen.findByRole('region', { name: 'Event setup checklist' })
  const steps = region => within(region).getAllByRole('listitem').map(item => item.querySelector('p').textContent)

  it('walks a first-time organizer through a draft in plain words with a link for each step', async () => {
    mount({ ...base, status: 'draft', ticket_types: [] }, { '/organizer/events/37/stats': {} })
    const region = await checklist()
    expect(region).toHaveTextContent('0 of 3 steps done.')
    expect(steps(region)).toEqual(['Ticket types set up (to do)', 'Questions & waivers (optional)', 'Event published (to do)', 'Door scanner ready (to do)'])
    expect(within(region).getByRole('link', { name: 'Add tickets' })).toHaveAttribute('href', '/dashboard/events/37/edit#ticket-types')
    expect(within(region).getByRole('link', { name: 'Set up questions' })).toHaveAttribute('href', '/dashboard/events/37/sales-tools')
    expect(within(region).getByRole('link', { name: 'Review and publish' })).toHaveAttribute('href', '/dashboard/events/37/edit')
    expect(within(region).queryByRole('link', { name: 'Open Door Scanner' })).not.toBeInTheDocument()
    for (const link of within(region).getAllByRole('link')) expect(link).toHaveClass('min-h-12')
  })

  it('marks a published event with tickets ready for the door', async () => {
    mount(base, { '/organizer/events/37/stats': {} })
    const region = await checklist()
    expect(region).toHaveTextContent('3 of 3 steps done.')
    expect(within(region).getByRole('link', { name: 'Open Door Scanner' })).toHaveAttribute('href', '/dashboard/scanner?event=37')
    expect(within(region).queryByRole('link', { name: 'Review and publish' })).not.toBeInTheDocument()
  })

  it('offers door staff only the steps they can act on', async () => {
    mount({ ...base, permissions: { view_events: true, scan: true } }, { '/organizer/events/37/admissions': { counts: { admitted: 0, remaining: 0 } } })
    const region = await checklist()
    expect(within(region).getAllByRole('link').map(link => link.textContent)).toEqual(['Open Door Scanner'])
  })

  it('offers publishing only to teammates who can publish', async () => {
    mount({ ...base, status: 'draft', permissions: { view_events: true, edit_event_content: true, manage_inventory: true } }, {})
    const region = await checklist()
    expect(within(region).queryByRole('link', { name: 'Review and publish' })).not.toBeInTheDocument()
    expect(within(region).getByRole('link', { name: 'Review tickets' })).toBeInTheDocument()
  })

  it('calls a published private preview what it is', async () => {
    mount({ ...base, publicly_visible: false, organizer_verification_status: 'unverified' }, {
      '/organizer/events/37/stats': {}, '/organizer/events/37/preview_link': { url: 'https://example.test/p' },
      '/organizer_profile': { verification_status: 'unverified', organization: { role: 'owner' } },
    })
    const region = await checklist()
    expect(region).toHaveTextContent('Published as a private preview. Only people with the preview link can see it for now.')
    expect(region).not.toHaveTextContent('Buyers can find your event.')
    for (const detail of region.querySelectorAll('li p + p')) expect(detail).toHaveClass('text-base')
  })

  it('leaves closed events without a setup checklist', async () => {
    mount({ ...base, status: 'completed' }, { '/organizer/events/37/stats': {} })
    await screen.findByRole('region', { name: 'Next steps' })
    expect(screen.queryByRole('region', { name: 'Event setup checklist' })).not.toBeInTheDocument()
  })
})
