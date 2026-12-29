import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { describe, expect, it } from 'vitest'
import EventCard from './EventCard'
const event = { id: 1, title: 'Guam event', slug: 'guam-event', status: 'published' }
function mount(tickets) { render(<MemoryRouter><EventCard event={{ ...event, ticket_types: tickets }} /></MemoryRouter>) }
describe('event card availability and prices', () => {
  it('distinguishes unopened or paused sales from exhausted inventory', () => {
    mount([{ price_cents: 1250, quantity_remaining: 20, on_sale: false }])
    expect(screen.getByText('Sales unavailable')).toBeInTheDocument()
    expect(screen.queryByText('Sold out')).not.toBeInTheDocument()
    expect(screen.queryByText(/\$12.50/)).not.toBeInTheDocument()
  })
  it('shows sold out when inventory is exhausted', () => {
    mount([{ price_cents: 0, quantity_remaining: 0, on_sale: true }])
    expect(screen.getByText('Sold out')).toBeInTheDocument()
    expect(screen.queryByText('Free')).not.toBeInTheDocument()
  })
  it.each([
    [[], 'Sales unavailable'],
    [[{ price_cents: 1200, quantity_remaining: 0, on_sale: true }], 'Sold out'],
    [[{ price_cents: 1200, quantity_remaining: 1, on_sale: true }], 'From $12.00'],
  ])('reports availability of other tickets when a pass is paused (%j)', (others, label) => {
    mount([{ price_cents: 500, quantity_remaining: 3, on_sale: false,
      sale_unavailable_reason: 'ticket_selection_unavailable' }, ...others])
    expect(screen.getByText(label)).toBeInTheDocument()
    expect(screen.queryByText(/\$5\.00/)).not.toBeInTheDocument()
  })
  it('prices only the purchasable current tier', () => {
    mount([{ price_cents: 0, quantity_remaining: 0 },
      { price_cents: 2000, current_price_cents: 1250, quantity_remaining: 3, on_sale: true }])
    expect(screen.getByText('From $12.50')).toBeInTheDocument()
    expect(screen.queryByText(/Sales unavailable|Sold out/)).not.toBeInTheDocument()
  })
  it('leads with the lowest all-in price including the buyer service fee', () => {
    mount([{ price_cents: 2000, current_price_cents: 2000, all_in_price_cents: 2200, service_fee_cents: 200, quantity_remaining: 3, on_sale: true },
      { price_cents: 1900, current_price_cents: 1900, all_in_price_cents: 2295, service_fee_cents: 395, quantity_remaining: 3, on_sale: true }])
    expect(screen.getByText('From $22.00')).toBeInTheDocument()
    expect(screen.getByText('Includes $2.00 service fee')).toBeInTheDocument()
    expect(screen.queryByText(/\$19.00|\$20.00/)).not.toBeInTheDocument()
  })
})


describe('event card artwork', () => {
  const datedEvent = { ...event, starts_at: '2026-10-31T14:00:00Z', timezone: 'Pacific/Guam' }

  it.each([undefined, 'https://unapproved.example/cover.jpg'])('uses drawn artwork and a dated stub with no blank frame for %s', cover_image_url => {
    const { container } = render(<MemoryRouter><EventCard event={{ ...datedEvent, cover_image_url }} /></MemoryRouter>)
    const tile = screen.getByLabelText('Sunday, Nov 1, 2026')
    expect(tile).toHaveAttribute('datetime', datedEvent.starts_at)
    expect(tile).toHaveTextContent('Sun1Nov')
    expect(container.querySelector('img')).toBeNull()
    expect(container.querySelector('[class*="aspect-"]')).toBeNull()
    expect(screen.getByRole('link')).toHaveAttribute('href', '/events/guam-event')
  })

  it('keeps approved organizer artwork and its focal point', () => {
    const { container } = render(<MemoryRouter><EventCard event={{ ...datedEvent, image_asset_host: 'art.example.test',
      cover_image_url: 'https://art.example.test/uploads/cover.jpg', page_customization: { focal_point: { x: 35, y: 65 } } }} /></MemoryRouter>)
    const image = container.querySelector('.et-art img')
    expect(image).toHaveAttribute('src', 'https://art.example.test/uploads/cover.jpg')
    expect(image).toHaveStyle({ objectPosition: '35% 65%' })
    expect(image).toHaveAttribute('alt', '')
    expect(screen.getByRole('link')).toHaveAccessibleName(/Guam event/)
    expect(screen.getByLabelText('Sunday, Nov 1, 2026')).toBeInTheDocument()
  })
})

describe('date on the ticket stub', () => {
  it.each([
    ['2026-10-31T13:59:59Z', undefined, 'Saturday, Oct 31, 2026', 'Sat31Oct'],
    ['2026-10-31T14:00:00Z', undefined, 'Sunday, Nov 1, 2026', 'Sun1Nov'],
    ['2026-12-31T14:00:00Z', undefined, 'Friday, Jan 1, 2027', 'Fri1Jan'],
    ['2026-10-31T14:00:00Z', 'Pacific/Honolulu', 'Saturday, Oct 31, 2026', 'Sat31Oct'],
  ])('uses the event timezone or Guam at %s in %s', (starts_at, timezone, label, printed) => {
    render(<MemoryRouter><EventCard event={{ ...event, starts_at, timezone }} /></MemoryRouter>)
    const date = screen.getByLabelText(label)
    expect(date).toHaveAttribute('datetime', starts_at)
    expect(date.textContent).toBe(printed)
  })

  it('never invents a date when the start time is absent', () => {
    mount([])
    expect(screen.getByRole('link').querySelector('time')).toBeNull()
    expect(screen.getByRole('link').querySelector('.et-stub').textContent).toBe('')
  })
})
