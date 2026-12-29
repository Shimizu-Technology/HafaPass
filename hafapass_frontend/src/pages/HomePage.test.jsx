import { act, fireEvent, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import PublicFooter from '../components/PublicFooter'
import HomePage from './HomePage'
import apiClient from '../api/client'
vi.mock('../api/client', () => ({ default: { get: vi.fn() } }))
vi.mock('../components/SEO', () => ({ default: () => null }))
const event = { id: 37, slug: 'community-night', title: 'Community night', starts_at: '2099-10-20T08:00:00Z', timezone: 'Pacific/Guam', venue_city: 'Hagåtña', ticket_types: [] }
function Destination() { const location = useLocation(); return <p>Browse destination {location.pathname}{location.search}</p> }
function mount() { return render(<MemoryRouter><Routes><Route path="/" element={<><HomePage /><PublicFooter /></>} /><Route path="/events" element={<Destination />} /><Route path="/events/:slug" element={<Destination />} /><Route path="/host" element={<h1>Host your event</h1>} /></Routes></MemoryRouter>) }
beforeEach(() => { apiClient.get.mockReset(); apiClient.get.mockResolvedValue({ data: { events: [] } }) })

const other = { ...event, id: 42, slug: 'other', title: 'Other event' }
const empty = 'No public events are on sale right now. Go ahead, tear this sample.'
const headline = /^Get your ticket\.\s+Walk right in\.$/

describe('the public ticket', () => {
  it('labels the sample when inventory is empty and offers alerts without search or categories', async () => {
    mount()
    await screen.findByText(empty)
    expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent(headline)
    expect(screen.getByTestId('tear-ticket')).toHaveTextContent(/sample/i)
    expect(screen.getByRole('link', { name: 'Tell me what’s next' })).toHaveAttribute('href', '#alerts')
    expect(document.querySelector('a[href^="/events/"]')).toBeNull()
    expect(screen.queryByText(/soon/i)).not.toBeInTheDocument()
    expect(screen.queryByRole('search')).not.toBeInTheDocument()
    expect(screen.queryByRole('combobox')).not.toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: 'Next on Guam' })).not.toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: /Explore by category/i })).not.toBeInTheDocument()
    const footer = screen.getByRole('contentinfo')
    for (const policy of ['privacy', 'buyer-terms', 'refunds', 'organizer-agreement', 'accessibility', 'cookies']) {
      expect(footer.querySelector(`a[href="/policies/${policy}"]`)).toBeInTheDocument()
    }
  })

  it('offers recovery and explains the three steps with a clearly labelled example', async () => {
    mount()
    await screen.findByText(empty)
    expect(screen.getAllByRole('link', { name: 'Find my tickets' }).map(link => link.getAttribute('href'))).toEqual(['/orders/recover', '/orders/recover'])
    const steps = screen.getByRole('region', { name: 'Three screens between you and the door.' })
    expect(within(steps).getAllByRole('listitem').map(item => item.textContent)).toEqual([
      'PickThe price you see is the price you pay, fee included.',
      'KeepYour ticket arrives by email. You don’t need an account.',
      'ShowDoor staff scan it from your phone and you’re in.',
    ])
    expect(steps).toHaveTextContent('Real HåfaPass screens, with a sample event.')
    expect(within(steps).getAllByRole('img')).toHaveLength(3)
  })

  it('features a single event directly and keeps recovery in the footer', async () => {
    apiClient.get.mockResolvedValue({ data: { events: [event] } })
    mount()
    expect(await screen.findByRole('link', { name: 'See tickets' })).toHaveAttribute('href', '/events/community-night')
    expect(screen.getByTestId('tear-ticket')).toHaveTextContent(event.title)
    expect(screen.getByRole('heading', { level: 1, name: headline }).children).toHaveLength(0)
    expect(screen.getByRole('link', { name: 'Find my tickets' })).toHaveAttribute('href', '/orders/recover')
    expect(screen.queryByText(empty)).toBeNull()
    expect(screen.getByRole('heading', { name: 'You bring the crowd. We’ll do the tickets.' })).toBeVisible()
  })

  it('shows a season pass that is still on sale after its first night', async () => {
    const pass = { ...event, title: 'Season pass', starts_at: '2020-01-01T08:00:00Z', ends_at: '2020-01-01T12:00:00Z', purchasable: true,
      ticket_types: [{ id: 1, name: 'All nights', price_cents: 6000, on_sale: true, quantity_remaining: 9, is_pass: true, included_events: [{ id: 2, status: 'published', starts_at: '2099-01-08T08:00:00Z' }] }] }
    apiClient.get.mockResolvedValue({ data: { events: [pass], meta: { total_count: 1 } } })
    mount()
    expect((await screen.findAllByRole('link', { name: 'Get tickets' }))[0]).toHaveAttribute('href', '/events/community-night')
    expect(screen.getByTestId('tear-ticket')).toHaveTextContent('Season pass')
    expect(screen.queryByText(empty)).toBeNull()
  })

  it('names the time zone of an event that is not on Guam', async () => {
    apiClient.get.mockResolvedValue({ data: { events: [{ ...event, timezone: 'Pacific/Honolulu' }] } })
    mount()
    await screen.findByRole('link', { name: 'See tickets' })
    expect(screen.getByTestId('tear-ticket')).toHaveTextContent('10:00 PM HST')
    expect(screen.getByText(/10:00 PM HST/, { selector: '.pp-lede span' })).toBeInTheDocument()
  })

  it('asks again once an event ends in an open page, and keeps the page up meanwhile', async () => {
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'], now: Date.parse('2027-01-05T10:00:00Z') })
    try {
      const tonight = { ...event, title: 'Tonight', starts_at: '2027-01-05T08:00:00Z', ends_at: '2027-01-05T11:00:00Z' }
      let events = [tonight]
      apiClient.get.mockImplementation(() => Promise.resolve({ data: { events } }))
      mount()
      await act(async () => {})
      const calls = () => apiClient.get.mock.calls.filter(([url]) => url === '/events').length
      expect(screen.getByTestId('tear-ticket')).toHaveTextContent('Tonight')
      expect(calls()).toBe(1)
      events = [other]
      await act(async () => { await vi.advanceTimersByTimeAsync(60 * 60_000 + 20_000) })
      expect(calls()).toBe(2)
      expect(screen.getByTestId('tear-ticket')).toHaveTextContent('Other event')
    } finally { vi.useRealTimers() }
  })

  it.each(['Sell tickets', 'Host an event'])('opens hosting from %s', async name => {
    mount()
    await screen.findByText(empty)
    await userEvent.setup().click(screen.getAllByRole('link', { name, exact: true })[0])
    expect(screen.getByRole('heading', { name: 'Host your event' })).toBeInTheDocument()
  })

  it('keeps the HåfaPass default pass and footer usable while inventory is pending', async () => {
    let finish
    apiClient.get.mockImplementationOnce(() => new Promise(resolve => { finish = resolve }))
    mount()
    expect(within(screen.getByTestId('home-hero-section')).getByText('Tickets for Guam events, on your phone.')).toBeInTheDocument()
    expect(screen.getByTestId('tear-ticket')).toBeInTheDocument()
    expect(screen.getAllByRole('link', { name: 'Browse events' })[0]).toHaveAttribute('href', '/events')
    const footer = screen.getByRole('contentinfo')
    for (const policy of ['privacy', 'buyer-terms', 'refunds', 'organizer-agreement', 'accessibility', 'cookies']) {
      expect(footer.querySelector(`a[href="/policies/${policy}"]`)).toBeInTheDocument()
    }
    await act(async () => finish({ data: { events: [] } }))
    expect(within(screen.getByTestId('home-hero-section')).queryByText('Tickets for Guam events, on your phone.')).not.toBeInTheDocument()
    expect(screen.queryByRole('search')).not.toBeInTheDocument()
  })


  it('recovers an outage without declaring inventory empty', async () => {
    apiClient.get.mockRejectedValueOnce(Error('offline')).mockResolvedValue({ data: { events: [event] } })
    mount()
    expect(await screen.findByRole('alert')).toHaveTextContent('We couldn’t load the event list just now.')
    expect(screen.queryByText(empty)).toBeNull()
    await userEvent.setup().click(screen.getByRole('button', { name: 'Retry events' }))
    expect(await screen.findByRole('link', { name: 'See tickets' })).toHaveAttribute('href', '/events/community-night')
    expect(screen.queryByRole('alert')).toBeNull()
  })

  it('counts and filters events only when there are more than the page shows', async () => {
    const list = count => Array.from({ length: count }, (_, i) => ({ ...event, id: 100 + i, slug: `event-${i}`, title: `Event ${i}` }))
    apiClient.get.mockResolvedValue({ data: { events: list(2), meta: { total_count: 2 } } })
    const { unmount } = mount()
    await screen.findByRole('list', { name: 'Next on Guam' })
    expect(screen.queryByRole('group', { name: 'Quick filters' })).toBeNull()
    expect(screen.queryByRole('link', { name: /All \d+ events/ })).toBeNull()
    unmount()
    apiClient.get.mockResolvedValue({ data: { events: list(8), meta: { total_count: 24 } } })
    mount()
    expect(await screen.findByRole('link', { name: 'All 24 events' })).toHaveAttribute('href', '/events')
    expect(screen.getByRole('group', { name: 'Quick filters' })).toBeInTheDocument()
  })

  it('routes quick filters to the Events query contract', async () => {
    apiClient.get.mockResolvedValue({ data: { events: [event, other, { ...other, id: 43, slug: 'third' }, { ...other, id: 44, slug: 'fourth' }] } })
    mount()
    const filters = within(await screen.findByRole('group', { name: 'Quick filters' }))
    expect(filters.getAllByRole('link').map(link => link.getAttribute('href'))).toEqual([
      '/events?date=tonight', '/events?date=weekend', '/events?price=free', '/events?category=concert',
      '/events?category=dining', '/events?category=sports', '/events?category=festival',
    ])
    await userEvent.setup().click(filters.getByRole('link', { name: 'This weekend' }))
    expect(screen.getByText('Browse destination /events?date=weekend')).toBeVisible()
  })

  it('uses current purchasable all-in prices and included fees on the cards', async () => {
    apiClient.get.mockResolvedValue({
      data: {
        events: [other, {
          ...event,
          ticket_types: [
            { price_cents: 0, quantity_remaining: 0 },
            { price_cents: 2500, all_in_price_cents: 2725, service_fee_cents: 225, quantity_remaining: 20, on_sale: true },
          ],
        }],
      },
    })
    mount()
    const row = await screen.findByRole('list', { name: 'Next on Guam' })
    expect(within(row).getByText('From $27.25')).toBeInTheDocument()
    expect(within(row).getByText('Includes $2.25 service fee')).toBeInTheDocument()
  })

  it('folds featured events into one row and sorts without mutating the API array', async () => {
    const events = Object.freeze([
      { ...event, id: 38, slug: 'later', title: 'Later featured event', is_featured: true, ticket_types: [{ price_cents: 1200, quantity_remaining: 2 }], starts_at: '2099-10-21T08:00:00Z' },
      event,
    ])
    apiClient.get.mockResolvedValue({ data: { events } })
    mount()
    const row = await screen.findByRole('list', { name: 'Next on Guam' })
    expect(within(row).getAllByRole('link').map(a => a.getAttribute('href'))).toEqual(['/events/community-night', '/events/later'])
    expect(screen.getByTestId('tear-ticket')).toHaveTextContent('Later featured event')
    expect(events.map(e => e.id)).toEqual([38, 37])
  })

  it('falls back to the drawn cover and keeps the date when organizer artwork fails', async () => {
    apiClient.get.mockResolvedValue({
      data: { events: [other, { ...event, image_asset_host: 'art.example.test', cover_image_url: 'https://art.example.test/uploads/poster.jpg' }] },
    })
    mount()
    const card = await screen.findByRole('link', { name: /Community night/ })
    fireEvent.error(card.querySelector('.et-art img'))
    expect(card.querySelector('.et-art img')).toBeNull()
    expect(within(card).getByTestId('cover-pattern')).toBeVisible()
    expect(within(card).getByLabelText('Tuesday, Oct 20, 2099')).toBeInTheDocument()
  })
})
