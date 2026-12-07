import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { describe, expect, it, vi } from 'vitest'
import EventCard from './EventCard'
vi.mock('react-i18next', () => ({ useTranslation: () => ({ t: (key, options) => key === 'buyer.SeatSelector.feeIncluded'
  ? `Includes ${options.fee} service fee` : key === 'events.fromPrice' ? `From ${options.price}` : options?.defaultValue || key }) }))
const event = { id: 1, title: 'Guam event', slug: 'guam-event', status: 'published' }
function mount(tickets) { render(<MemoryRouter><EventCard event={{ ...event, ticket_types: tickets }} /></MemoryRouter>) }
describe('event card availability and prices', () => {
  it('distinguishes unopened or paused sales from exhausted inventory', () => {
    mount([{ price_cents: 1250, quantity_remaining: 20, on_sale: false }])
    expect(screen.getByText('events.salesUnavailable')).toBeInTheDocument()
    expect(screen.queryByText('events.soldOut')).not.toBeInTheDocument()
    expect(screen.queryByText(/\$12.50/)).not.toBeInTheDocument()
  })
  it('shows sold out when inventory is exhausted', () => {
    mount([{ price_cents: 0, quantity_remaining: 0, on_sale: true }])
    expect(screen.getByText('events.soldOut')).toBeInTheDocument()
    expect(screen.queryByText('events.free')).not.toBeInTheDocument()
  })
  it.each([
    [[], 'events.salesUnavailable'],
    [[{ price_cents: 1200, quantity_remaining: 0, on_sale: true }], 'events.soldOut'],
    [[{ price_cents: 1200, quantity_remaining: 1, on_sale: true }], 'events.ticketsAvailable'],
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
    expect(screen.getByText('events.ticketsAvailable')).toBeInTheDocument()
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

  it.each([undefined, 'https://unapproved.example/cover.jpg'])('uses the date as artwork with no blank frame for %s', cover_image_url => {
    const { container } = render(<MemoryRouter><EventCard event={{ ...datedEvent, cover_image_url }} /></MemoryRouter>)
    const tile = screen.getByLabelText('Sunday, Nov 1, 2026')
    expect(tile).toHaveAttribute('datetime', datedEvent.starts_at)
    expect(tile).toHaveTextContent('Sunday1November')
    expect(container.querySelector('img')).toBeNull()
    expect(container.querySelector('[class*="aspect-"]')).toBeNull()
    expect(screen.getByRole('link')).toHaveAttribute('href', '/events/guam-event')
  })

  it('keeps approved organizer artwork and its focal point', () => {
    render(<MemoryRouter><EventCard event={{ ...datedEvent, image_asset_host: 'art.example.test',
      cover_image_url: 'https://art.example.test/uploads/cover.jpg', page_customization: { focal_point: { x: 35, y: 65 } } }} /></MemoryRouter>)
    const image = screen.getByRole('img', { name: event.title })
    expect(image).toHaveAttribute('src', 'https://art.example.test/uploads/cover.jpg')
    expect(image).toHaveStyle({ objectPosition: '35% 65%' })
    expect(image.parentElement.className).toContain('aspect-video')
    expect(screen.queryByLabelText('Sunday, Nov 1, 2026')).not.toBeInTheDocument()
  })
})
