import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import GetDirections from './GetDirections'
import MapLocationField from './MapLocationField'
import TicketPage from '../pages/TicketPage'
import MyTicketsPage from '../pages/MyTicketsPage'
import apiClient from '../api/client'
import { buyerCacheAccountKey, saveCachedTicket, saveCachedTickets } from '../utils/buyerTicketCache'

const stableAuthContext = { ready: true, userId: null, sessionId: null, generation: 0 }
vi.mock('../api/client', () => ({
  default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
  getApiAuthContext: () => stableAuthContext,
  subscribeApiAuthContext: () => () => {},
}))
vi.mock('@clerk/clerk-react', () => ({
  useAuth: () => ({ isLoaded: true, userId: null, sessionId: null, getToken: vi.fn() }),
  useClerk: () => ({ signOut: vi.fn() }),
}))
vi.mock('./SEO', () => ({ default: () => null }))
vi.mock('./QRCode', () => ({ default: () => <div data-testid="qr-code">QR</div> }))

const sampleEvent = {
  id: 42,
  slug: 'tumon-night',
  title: 'Tumon Sunset Concert',
  status: 'published',
  starts_at: '2099-11-20T09:00:00Z',
  timezone: 'Pacific/Guam',
  venue_name: 'Tumon Bay Pavilion',
  venue_address: '123 Pale San Vitores Rd, Tumon',
  venue_city: 'Tumon',
  latitude: 13.514321,
  longitude: 144.806543,
  getting_there_notes: 'Park free in the north lot and enter via Gate B.',
}

describe('GetDirections chooser', () => {
  const originalUA = navigator.userAgent

  beforeEach(() => {
    vi.clearAllMocks()
    window.localStorage.clear()
  })

  afterEach(() => {
    Object.defineProperty(window.navigator, 'userAgent', { value: originalUA, configurable: true })
  })

  it('opens an accessible dialog with Apple Maps first on Apple platforms, safe links, copy address, and Escape focus restore', async () => {
    Object.defineProperty(window.navigator, 'userAgent', {
      value: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)',
      configurable: true,
    })
    const user = userEvent.setup()
    const writeText = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue(undefined)
    render(<GetDirections event={sampleEvent} />)

    const trigger = screen.getByRole('button', { name: 'Get directions' })
    expect(trigger).toHaveAttribute('aria-haspopup', 'dialog')
    expect(trigger).toHaveAttribute('aria-expanded', 'false')

    await user.click(trigger)

    const dialog = screen.getByRole('dialog', { name: 'Get directions' })
    const links = within(dialog).getAllByRole('link')
    expect(links.map(link => link.textContent)).toEqual([
      expect.stringContaining('Apple Maps'),
      expect.stringContaining('Google Maps'),
      expect.stringContaining('Waze'),
    ])
    links.forEach(link => {
      expect(link).toHaveAttribute('target', '_blank')
      expect(link).toHaveAttribute('rel', 'noopener noreferrer')
    })
    expect(links[0]).toHaveAttribute('href', 'https://maps.apple.com/?daddr=13.514321,144.806543&q=Tumon%20Bay%20Pavilion')
    expect(links[1]).toHaveAttribute('href', 'https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543')
    expect(links[2]).toHaveAttribute('href', 'https://waze.com/ul?ll=13.514321,144.806543&navigate=yes')

    await user.click(within(dialog).getByRole('button', { name: 'Copy address' }))
    expect(writeText).toHaveBeenCalledWith('Tumon Bay Pavilion, 123 Pale San Vitores Rd, Tumon')
    expect(await within(dialog).findByRole('button', { name: 'Address copied' })).toBeInTheDocument()

    await user.keyboard('{Escape}')
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(trigger).toHaveFocus()
  })

  it('orders Google Maps first on non-Apple platforms and skips rendering for online events', async () => {
    Object.defineProperty(window.navigator, 'userAgent', {
      value: 'Mozilla/5.0 (Linux; Android 15; Pixel 8)',
      configurable: true,
    })
    const user = userEvent.setup()
    const { rerender } = render(<GetDirections event={sampleEvent} />)

    await user.click(screen.getByRole('button', { name: 'Get directions' }))
    const links = within(screen.getByRole('dialog')).getAllByRole('link')
    expect(links[0].textContent).toContain('Google Maps')

    rerender(<GetDirections event={{ venue_name: 'Online' }} />)
    expect(screen.queryByRole('button', { name: 'Get directions' })).not.toBeInTheDocument()
  })
})

describe('MapLocationField', () => {
  beforeEach(() => { vi.clearAllMocks() })

  it('parses a pasted URL through the server API and displays coordinates and check link', async () => {
    apiClient.post.mockResolvedValue({
      data: {
        latitude: 13.514321,
        longitude: 144.806543,
        google_maps_url: 'https://www.google.com/maps/search/?api=1&query=13.514321,144.806543',
      },
    })
    const onChange = vi.fn()
    const user = userEvent.setup()
    const { rerender } = render(<MapLocationField latitude={null} longitude={null} onChange={onChange} />)

    await user.type(screen.getByLabelText('Map location'), 'https://maps.app.goo.gl/abc123')
    await user.click(screen.getByRole('button', { name: 'Set pin' }))

    expect(apiClient.post).toHaveBeenCalledWith('/map_locations/parse', { input: 'https://maps.app.goo.gl/abc123' }, undefined)
    expect(onChange).toHaveBeenCalledWith({ latitude: 13.514321, longitude: 144.806543 })

    rerender(<MapLocationField latitude={13.514321} longitude={144.806543} onChange={onChange} />)
    expect(screen.getByText('Pinned at 13.514321, 144.806543')).toBeInTheDocument()
    const checkLink = screen.getByRole('link', { name: 'Open in Google Maps to check' })
    expect(checkLink).toHaveAttribute('href', 'https://www.google.com/maps/search/?api=1&query=13.514321,144.806543')
    expect(checkLink).toHaveAttribute('rel', 'noopener noreferrer')

    await user.click(screen.getByRole('button', { name: 'Clear pin' }))
    expect(onChange).toHaveBeenCalledWith({ latitude: null, longitude: null })
  })

  it('shows server validation errors for rejected hosts', async () => {
    apiClient.post.mockRejectedValue({ response: { data: { error: 'Only Google Maps and Apple Maps links are supported.' } } })
    const user = userEvent.setup()
    render(<MapLocationField latitude={null} longitude={null} onChange={vi.fn()} />)

    await user.type(screen.getByLabelText('Map location'), 'https://evil.example.com/@13.5,144.8')
    await user.click(screen.getByRole('button', { name: 'Set pin' }))

    expect(await screen.findByRole('alert')).toHaveTextContent('Only Google Maps and Apple Maps links are supported.')
  })
})

describe('Offline cached directions on My Tickets and TicketPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.localStorage.clear()
  })

  it('renders cached single ticket with directions and getting-there notes when offline', async () => {
    const accountKey = buyerCacheAccountKey(null)
    saveCachedTicket(accountKey, 'offline-cred', {
      id: 99,
      status: 'issued',
      admission_allowed: true,
      scan_credential: 'qr-offline-token',
      event: sampleEvent,
      ticket_type: { id: 1, name: 'General Admission' },
    })
    apiClient.get.mockRejectedValue(new Error('Network Error'))

    render(
      <MemoryRouter initialEntries={['/tickets/offline-cred']}>
        <Routes>
          <Route path="/tickets/:credential" element={<TicketPage />} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByText('Showing saved ticket details while offline.')).toBeInTheDocument()
    expect(screen.getByText(/Park free in the north lot/)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Get directions' })).toBeInTheDocument()
  })

  it('renders cached My Tickets list with Get directions when offline', async () => {
    const accountKey = buyerCacheAccountKey(null)
    saveCachedTickets(accountKey, [{
      id: 99,
      order_id: 500,
      display_credential: 'offline-cred',
      status: 'issued',
      admission_allowed: true,
      event: sampleEvent,
      ticket_type: { id: 1, name: 'General Admission', price_cents: 2500 },
    }])
    apiClient.get.mockRejectedValue(new Error('Network Error'))
    apiClient.post.mockRejectedValue(new Error('Network Error'))

    render(
      <MemoryRouter initialEntries={['/my-tickets']}>
        <MyTicketsPage />
      </MemoryRouter>,
    )

    expect(await screen.findByText('Showing saved ticket details while offline.')).toBeInTheDocument()
    await waitFor(() => {
      expect(screen.getByRole('button', { name: 'Get directions' })).toBeInTheDocument()
    })
  })
})
