import { act, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, useLocation, useNavigate } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import EventsPage from './EventsPage'
import apiClient from '../api/client'

vi.mock('../api/client', () => ({ default: { get: vi.fn() } }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('../components/EventCard', () => ({ default: ({ event }) => <p>{event.title}</p> }))
vi.mock('../components/ui/ScrollReveal', () => ({ StaggerContainer: ({ children }) => <div>{children}</div>, StaggerItem: ({ children }) => <div>{children}</div> }))
vi.mock('../hooks/useEventCategories', () => ({ default: () => [{ value: 'dining', label: 'Food & Drink' }, { value: 'concert', label: 'Music & Concerts' }] }))
function OpenNextEvent() { const navigate = useNavigate(); return <button onClick={() => navigate('/events/next?waitlist_offer=protected-fixture')}>Open next event</button> }
function Location() { return <output aria-label="Browse URL">{useLocation().search}</output> }
const mount = path => render(<MemoryRouter initialEntries={[path || '/events']}><EventsPage /><Location /><OpenNextEvent /></MemoryRouter>)
const result = (page = 1) => ({ data: { events: [{ id: page, title: `Event page ${page}` }], meta: { current_page: page, total_pages: 3, total_count: 30, prev_page: page > 1 ? page - 1 : null, next_page: page < 3 ? page + 1 : null } } })
beforeEach(() => { vi.clearAllMocks(); apiClient.get.mockImplementation((_url, { params }) => Promise.resolve(result(params.page))) })

describe('event guide filters and recovery', () => {
  it('hydrates native controls and requests from URL filters', async () => {
    mount('/events?search=music&category=dining&date=tonight&price=free&village=Hag%C3%A5t%C3%B1a&page=3')
    expect(await screen.findByText('Event page 3')).toBeInTheDocument()
    expect(screen.getByRole('searchbox', { name: 'Search events and venues' })).toHaveValue('music')
    expect(screen.getByRole('button', { name: 'Food & Drink', pressed: true })).toBeInTheDocument()
    expect(screen.getByRole('combobox', { name: 'When' })).toHaveValue('tonight')
    expect(screen.getByRole('combobox', { name: 'Price' })).toHaveValue('free')
    expect(screen.getByRole('combobox', { name: 'Village' })).toHaveValue('Hagåtña')
    expect(apiClient.get).toHaveBeenLastCalledWith('/events', { params: { page: 3, per_page: 12, q: 'music', category: 'dining', window: 'tonight', price: 'free', village: 'Hagåtña' } })
  })

  it('asks again, without a loading state, once a listed event ends in an open page', async () => {
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'], now: Date.parse('2027-01-05T10:00:00Z') })
    try {
      const tonight = { id: 1, title: 'Reef Night', starts_at: '2027-01-05T08:00:00Z', ends_at: '2027-01-05T10:30:00Z' }
      const later = { id: 2, title: 'Later', starts_at: '2027-01-09T08:00:00Z', ends_at: '2027-01-09T10:30:00Z' }
      const list = events => Promise.resolve({ data: { events, meta: { current_page: 1, total_pages: 1, total_count: events.length } } })
      apiClient.get.mockImplementation(() => list([tonight, later]))
      mount('/events?category=dining')
      await act(async () => { await vi.advanceTimersByTimeAsync(300) })
      expect(screen.getByText('Reef Night')).toBeInTheDocument()
      let answer
      apiClient.get.mockImplementation(() => new Promise(resolve => { answer = resolve }))
      await act(async () => { await vi.advanceTimersByTimeAsync(31 * 60_000) })
      expect(apiClient.get).toHaveBeenCalledTimes(2)
      expect(apiClient.get).toHaveBeenLastCalledWith('/events', { params: { page: 1, per_page: 12, category: 'dining' } })
      expect(screen.getByText('Later')).toBeInTheDocument()
      expect(screen.queryByRole('status', { name: 'Loading events' })).toBeNull()
      await act(async () => { answer((await list([later]))) })
      expect(screen.queryByText('Reef Night')).toBeNull()
      expect(screen.getByText('Later')).toBeInTheDocument()
    } finally { vi.useRealTimers() }
  })

  it('resets search pagination while retaining the other native filters', async () => {
    mount('/events?category=dining&price=free&page=3')
    await screen.findByText('Event page 3')
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search events and venues' }), 'new')
    await screen.findByText('Event page 1')
    expect(apiClient.get).toHaveBeenLastCalledWith('/events', { params: { page: 1, per_page: 12, q: 'new', category: 'dining', price: 'free' } })
    expect(screen.getByLabelText('Browse URL')).toHaveTextContent('search=new&category=dining&price=free')
    expect(screen.getByLabelText('Browse URL')).not.toHaveTextContent('page=')
  })

  it('keeps an outage distinct from empty results and retries the saved filters', async () => {
    apiClient.get.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce(result())
    mount('/events?category=dining&price=free')
    expect(await screen.findByRole('alert')).toHaveTextContent('Your filters are saved')
    expect(screen.queryByRole('heading', { name: 'No events yet' })).not.toBeInTheDocument()
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }))
    await screen.findByText('Event page 1')
    expect(apiClient.get.mock.calls[0][1]).toEqual(apiClient.get.mock.calls[1][1])
    expect(screen.getByRole('combobox', { name: 'Price' })).toHaveValue('free')
  })

  it('keeps no-match filters when the marketplace has events and restores results after clearing', async () => {
    apiClient.get.mockImplementation((_url, { params }) => Promise.resolve(params.q
      ? { data: { events: [], meta: { total_count: 0 } } } : result()))
    mount('/events?search=nothing&category=dining&date=tonight&price=free&village=Hag%C3%A5t%C3%B1a')
    await screen.findByRole('heading', { name: 'No matching events' })
    expect(screen.getByRole('searchbox', { name: 'Search events and venues' })).toHaveValue('nothing')
    await userEvent.click(screen.getAllByRole('button', { name: 'Clear filters' }).at(-1))
    await screen.findByText('Event page 1')
    await waitFor(() => expect(screen.getByLabelText('Browse URL')).toHaveTextContent(/^$/))
  })

  it('offers hosting and hides filters for an unfiltered empty marketplace', async () => {
    apiClient.get.mockResolvedValue({ data: { events: [], meta: { total_count: 0, total_pages: 1 } } })
    mount('/events')
    await screen.findByRole('heading', { name: 'No public events are on sale right now.' })
    expect(screen.getByRole('link', { name: 'Host an event' })).toHaveAttribute('href', '/host')
    // The footer band has the one email signup.
    expect(screen.queryByRole('textbox', { name: 'Email for event alerts' })).not.toBeInTheDocument()
    expect(screen.queryByRole('searchbox')).not.toBeInTheDocument()
    expect(screen.queryByRole('combobox')).not.toBeInTheDocument()
  })

  it.each([
    'search=nothing', 'category=dining', 'date=today', 'date=tonight',
    'date=weekend', 'date=week', 'price=free', 'village=Hag%C3%A5t%C3%B1a',
    'search=nothing&category=dining&page=2',
  ])('keeps controls and recovery for empty filtered inventory: %s', async query => {
    apiClient.get.mockResolvedValue({ data: { events: [], meta: { total_count: 0 } } })
    mount(`/events?${query}`)
    await screen.findByRole('heading', { name: 'No matching events' })
    expect(screen.getByRole('searchbox', { name: 'Search events and venues' })).toBeInTheDocument()
    expect(screen.getByRole('group', { name: 'Category' })).toBeInTheDocument()
    expect(screen.queryByText('No public events are on sale right now.')).not.toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledTimes(1)
    await userEvent.click(screen.getAllByRole('button', { name: 'Clear filters' }).at(-1))
    await screen.findByRole('heading', { name: 'No public events are on sale right now.' })
    expect(screen.getByLabelText('Browse URL')).toHaveTextContent(/^$/)
  })

  it.each([
    ['q=music', 'music'],
    ['q=music&search=concert', 'concert'],
  ])('accepts q links and canonicalizes the search URL: %s', async (query, value) => {
    mount(`/events?${query}`)
    await screen.findByText('Event page 1')
    expect(screen.getByRole('searchbox', { name: 'Search events and venues' })).toHaveValue(value)
    expect(apiClient.get).toHaveBeenLastCalledWith('/events', { params: { page: 1, per_page: 12, q: value } })
    expect(screen.getByLabelText('Browse URL')).toHaveTextContent(`?search=${value}`)
    expect(screen.getByLabelText('Browse URL')).not.toHaveTextContent('?q=')
  })

  it('does not overwrite the next event’s offer URL while the listing outlet is retained', async () => {
    mount('/events?search=music&price=free')
    await screen.findByText('Event page 1')
    await userEvent.click(screen.getByRole('button', { name: 'Open next event' }))
    await waitFor(() => expect(screen.getByLabelText('Browse URL')).toHaveTextContent('?waitlist_offer=protected-fixture'))
    expect(screen.getByLabelText('Browse URL')).not.toHaveTextContent('search=')
    expect(screen.queryByRole('searchbox', { name: 'Search events and venues' })).not.toBeInTheDocument()
  })

})
