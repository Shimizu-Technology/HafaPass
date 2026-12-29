import { act, fireEvent, render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, expect, it, vi } from 'vitest'
import { ticketStock } from '../utils/ticketStock'
import EventRack, { RackLoading } from './EventRack'
import EventTicket from './EventTicket'
import OrderTicket from './OrderTicket'
import TicketFan from './TicketFan'

const event = { slug: 'night-market', title: 'Night Market', starts_at: '2027-04-01T09:00:00Z' }
const types = [{ id: 1, name: 'Adult', price_cents: 1200 }, { id: 2, name: 'Child', price_cents: 0 }]

it('uses the same slug stock across listing, event and purchased ticket payloads', () => {
  const listed = { ...event, id: 37 }
  const purchased = { ...event, id: 92, title: 'Translated name' }
  const { palette } = ticketStock(event)
  expect(ticketStock(purchased)).toEqual(ticketStock(listed))
  render(<MemoryRouter>
    <EventRack events={[listed]} />
    <EventTicket event={event} data-testid="detail" />
    <EventTicket event={purchased} torn data-testid="owned" />
  </MemoryRouter>)
  for (const card of [screen.getByRole('link'), screen.getByTestId('detail'), screen.getByTestId('owned')]) {
    expect(card).toHaveAttribute('data-stock', 'solid')
    expect(card.style.getPropertyValue('--tk-ground')).toBe(palette[0])
    expect(card.style.getPropertyValue('--tk-ink')).toBe(palette[4])
  }
})

it('announces loading, then renders an empty rack without placeholder events', () => {
  const view = render(<RackLoading label="Loading events" />)
  expect(screen.getByRole('status', { name: 'Loading events' }).firstChild).toHaveAttribute('aria-hidden', 'true')
  view.rerender(<EventRack events={[]} aria-label="Upcoming" />)
  expect(screen.queryByRole('status')).toBeNull()
  expect(screen.getByRole('list', { name: 'Upcoming' })).toBeEmptyDOMElement()
})

it.each([
  [{ 1: 2, 2: 1 }, ['base', 'base', 'free'], '3 tickets. Yours after checkout.'],
  [{ 1: 10 }, Array(8).fill('base'), '10 tickets. Yours after checkout.'],
])('fans the selection %j, capping the drawing only', (quantities, tiers, note) => {
  render(<TicketFan event={event} types={types} quantities={quantities} />)
  const fan = screen.getByTestId('ticket-fan')
  expect([...fan.querySelectorAll('[data-tier]')].map(card => card.dataset.tier)).toEqual(tiers)
  expect(screen.getByText(note)).toBeVisible()
})

it('writes the names under the fan when they do not fit on the cards', () => {
  const long = [{ id: 1, name: 'Three-day pass', price_cents: 6000 }, { id: 2, name: 'Saturday only, with the long table lunch included', price_cents: 4800 }, { id: 3, name: 'Under 5', price_cents: 0 }]
  render(<TicketFan event={event} types={long} quantities={{ 1: 1, 2: 2, 3: 1 }} />)
  expect(screen.getAllByRole('listitem').map(item => item.textContent)).toEqual(['Three-day pass ×1', 'Saturday only, with the long table lunch included ×2', 'Under 5 ×1'])
  expect(document.querySelectorAll('.tf-name')).toHaveLength(1)
})

it('asks for a ticket in one line while nothing is picked', () => {
  render(<TicketFan event={event} types={types} quantities={{}} />)
  expect(screen.getByText('Add a ticket and it shows up here.')).toBeVisible()
  expect(screen.queryByTestId('ticket-fan')).not.toBeInTheDocument()
})

function receipt(orderId, age = 0) {
  return render(<MemoryRouter><Routes>
    <Route path="/" element={<OrderTicket orderId={orderId} event={event} title={event.title}
      to="/tickets/first" tickets={types.map(ticket_type => ({ ticket_type }))} orderedAt={new Date(Date.now() - age).toISOString()} />} />
    <Route path="/tickets/first" element={<h1>Ticket QR</h1>} />
  </Routes></MemoryRouter>)
}

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
  localStorage.clear()
})

const plain = () => screen.getByRole('link', { name: 'Show my tickets' })
const stub = () => screen.getByRole('link', { name: 'Tear here. Show my tickets' })

it('offers a direct link before tearing and tears once per order', () => {
  vi.useFakeTimers()
  const first = receipt(1)
  expect(plain()).toHaveAttribute('href', '/tickets/first')
  fireEvent.click(stub())
  expect(screen.getByTestId('order-ticket')).toHaveAttribute('data-tearing')
  act(() => vi.advanceTimersByTime(480))
  expect(screen.getByText('Ticket QR')).toBeVisible()
  first.unmount()
  const again = receipt(1)
  expect(screen.getByTestId('order-ticket')).toHaveAttribute('data-torn')
  expect(screen.getAllByRole('link')).toEqual([plain()])
  again.unmount()
  receipt(2)
  expect(stub()).toBeVisible()
})

it('lets a buyer bypass the tear permanently with the plain link', () => {
  const first = receipt(1)
  fireEvent.click(plain())
  expect(screen.getByText('Ticket QR')).toBeVisible()
  first.unmount()
  receipt(1)
  expect(screen.getAllByRole('link')).toEqual([plain()])
})

it('opens an older order with only the direct ticket link', () => {
  receipt(1, 16 * 60000)
  expect(screen.getAllByRole('link')).toEqual([plain()])
  fireEvent.click(plain())
  expect(screen.getByText('Ticket QR')).toBeVisible()
})

it('opens immediately with reduced motion', () => {
  vi.stubGlobal('matchMedia', query => ({ matches: query === '(prefers-reduced-motion: reduce)' }))
  receipt(1)
  fireEvent.click(stub())
  expect(screen.getByText('Ticket QR')).toBeVisible()
})

it('tears, then leads down to the tickets on the same page when there are several to choose from', () => {
  vi.useFakeTimers()
  const scrolled = vi.fn()
  Element.prototype.scrollIntoView = scrolled
  render(<MemoryRouter><OrderTicket orderId={3} event={event} title={event.title} to="#order-tickets"
    tickets={[{ ticket_type: types[0] }]} orderedAt={new Date().toISOString()} />
  <section id="order-tickets" tabIndex={-1}>Every night</section></MemoryRouter>)
  fireEvent.click(screen.getByRole('link', { name: 'Tear here. Show my ticket' }))
  expect(scrolled).not.toHaveBeenCalled()
  act(() => vi.advanceTimersByTime(480))
  expect(screen.getByText('Every night')).toHaveFocus()
  expect(scrolled).toHaveBeenCalledOnce()
  expect(screen.getByTestId('order-ticket')).toHaveAttribute('data-torn')
  fireEvent.click(screen.getByRole('link', { name: 'Show my ticket' }))
  expect(scrolled).toHaveBeenCalledTimes(2)
  delete Element.prototype.scrollIntoView
})
