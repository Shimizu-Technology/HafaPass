import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, it, vi } from 'vitest'
import TicketTypesSection from './TicketTypesSection'
vi.mock('../utils/workspace', () => ({ useAccountRole: () => null }))
const config = vi.hoisted(() => ({ adminOnly: false }))
vi.mock('../hooks/usePaidCheckoutAdminOnly', () => ({ default: enabled => enabled && config.adminOnly }))

describe('ticket selection with changing availability', () => {
  it('requires removing a selected pass that pauses before sending the remaining tickets', async () => {
    const checkout = vi.fn()
    const pass = { id: 1, name: 'Weekend pass', price_cents: 1000, quantity_remaining: 5, on_sale: true, is_pass: true }
    const single = { id: 2, name: 'Single night', price_cents: 500, quantity_remaining: 5, on_sale: true }
    const { rerender } = render(<TicketTypesSection ticketTypes={[pass, single]} onCheckout={checkout} />)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Weekend pass' }))
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Single night' }))

    rerender(<TicketTypesSection ticketTypes={[
      { ...pass, on_sale: false, sale_unavailable_reason: 'ticket_selection_unavailable' }, single,
    ]} onCheckout={checkout} />)
    expect(screen.getByRole('status')).toHaveTextContent('A selected ticket option is currently unavailable.')
    expect(screen.queryByRole('button', { name: /Checkout/ })).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Increase quantity for Weekend pass' })).toBeDisabled()
    await user.click(screen.getByRole('button', { name: 'Decrease quantity for Weekend pass' }))
    await user.click(screen.getByRole('button', { name: /Checkout/ }))

    expect(checkout).toHaveBeenCalledExactlyOnceWith([{ ticket_type_id: 2, quantity: 1 }])
  })

  it('has the picks back after checkout, limited to what is still for sale', async () => {
    const event = { slug: 'back-from-checkout', title: 'Lantern Market' }
    const type = { id: 1, name: 'Entry', price_cents: 1000, quantity_remaining: 5, on_sale: true }
    const user = userEvent.setup()
    const first = render(<TicketTypesSection event={event} ticketTypes={[type]} onCheckout={vi.fn()} />)
    for (let count = 0; count < 3; count += 1) await user.click(screen.getByRole('button', { name: 'Increase quantity for Entry' }))
    await user.click(screen.getByRole('button', { name: /Checkout/ }))
    first.unmount()

    const checkout = vi.fn()
    render(<TicketTypesSection event={event} ticketTypes={[{ ...type, quantity_remaining: 2 }]} onCheckout={checkout} />)
    await user.click(screen.getByRole('button', { name: /Checkout/ }))
    expect(checkout).toHaveBeenCalledWith([{ ticket_type_id: 1, quantity: 2 }])
    sessionStorage.clear()
  })

  it('clears closed selections from the displayed total and checkout request', async () => {
    const checkout = vi.fn()
    const a = { id: 1, name: 'VIP table admission', price_cents: 2000, current_price_cents: 1250, quantity_remaining: 2, on_sale: true }
    const b = { id: 2, name: 'Standard entry', price_cents: 500, quantity_remaining: 5, on_sale: true }
    const { rerender } = render(<TicketTypesSection ticketTypes={[a, b]} onCheckout={checkout} />)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for VIP table admission' }))
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Standard entry' }))
    expect(screen.getByRole('button', { name: /Checkout/ })).toHaveTextContent('$17.50')
    rerender(<TicketTypesSection ticketTypes={[{ ...a, on_sale: false }, b]} onCheckout={checkout} />)
    expect(screen.queryByRole('button', { name: 'Increase quantity for VIP table admission' })).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Checkout/ })).toHaveTextContent('$5.00')
    await user.click(screen.getByRole('button', { name: /Checkout/ }))
    expect(checkout).toHaveBeenCalledWith([{ ticket_type_id: 2, quantity: 1 }])
  })
  it('clamps selected inventory after availability falls, and removes the action when all tickets sell out', async () => {
    const ticket = { id: 1, name: 'Entry', price_cents: 1250, quantity_remaining: 3, on_sale: true }
    const checkout = vi.fn()
    const { rerender } = render(<TicketTypesSection ticketTypes={[ticket]} onCheckout={checkout} />)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Entry' }))
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Entry' }))
    rerender(<TicketTypesSection ticketTypes={[{ ...ticket, quantity_remaining: 1 }]} onCheckout={checkout} />)
    await user.click(screen.getByRole('button', { name: /Checkout/ }))
    expect(checkout).toHaveBeenCalledWith([{ ticket_type_id: 1, quantity: 1 }])
    rerender(<TicketTypesSection ticketTypes={[{ ...ticket, quantity_remaining: 0 }]} onCheckout={checkout} />)
    expect(screen.queryByRole('button', { name: /Checkout/ })).not.toBeInTheDocument()
  })
  it('shows ticket prices in neutral text rather than an alert color', () => {
    render(<TicketTypesSection ticketTypes={[
      { id: 1, name: 'Entry', price_cents: 1250, quantity_remaining: 3, on_sale: true },
      { id: 2, name: 'Early bird', price_cents: 2000, current_price_cents: 1500, active_tier: { name: 'Early' }, quantity_remaining: 3, on_sale: true },
    ]} onCheckout={vi.fn()} />)
    const regular = screen.getByText('$12.50')
    const tier = screen.getByText('Early — $15.00')
    expect(regular).toHaveClass('text-ink', 'font-bold')
    expect(tier).toHaveClass('text-neutral-900', 'font-semibold')
    for (const price of [regular, tier]) {
      expect(price.className).not.toMatch(/accent|red|action/)
    }
  })

  it('leads with all-in prices and totals, with the fee as a secondary line', async () => {
    const checkout = vi.fn()
    render(<TicketTypesSection ticketTypes={[
      { id: 1, name: 'General', price_cents: 1999, current_price_cents: 1999, all_in_price_cents: 2199, service_fee_cents: 200, quantity_remaining: 9, on_sale: true },
      { id: 2, name: 'Child', price_cents: 0, current_price_cents: 0, all_in_price_cents: 0, service_fee_cents: 0, quantity_remaining: 9, on_sale: true },
    ]} onCheckout={checkout} />)
    expect(screen.getByText('$21.99')).toHaveClass('font-bold', 'text-lg')
    expect(screen.getByText('$19.99 ticket + $2.00 service fee')).toBeInTheDocument()
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: 'Increase quantity for General' }))
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Child' }))
    expect(screen.getByRole('button', { name: /Checkout/ })).toHaveTextContent('$43.98')
    expect(screen.queryByTestId('buy-total-fee')).not.toBeInTheDocument()
  })
  it('shows the ticket price alone, with no fee line, when the organizer absorbs the fee', () => {
    render(<TicketTypesSection ticketTypes={[
      { id: 1, name: 'General', price_cents: 2500, current_price_cents: 2500, all_in_price_cents: 2500, service_fee_cents: 0, quantity_remaining: 9, on_sale: true },
    ]} onCheckout={vi.fn()} />)
    expect(screen.getByText('$25.00')).toBeInTheDocument()
    expect(screen.queryByText(/pricing.ticketPlusFee/)).not.toBeInTheDocument()
  })
  it('does not repeat the regular price when the next tier returns to it', () => {
    render(<TicketTypesSection ticketTypes={[{ id: 3, name: 'Early', price_cents: 2000, current_price_cents: 1500,
      all_in_price_cents: 1675, service_fee_cents: 175, regular_all_in_price_cents: 2200, active_tier: { name: 'Early bird' },
      next_tier: { name: 'Regular', price_cents: 2000, all_in_price_cents: 2200 }, quantity_remaining: 5, on_sale: true }]} onCheckout={vi.fn()} />)
    expect(screen.getAllByText(/\$22\.00/)).toHaveLength(1)
    expect(screen.queryByText(/pricing.regularPrice/)).not.toBeInTheDocument()
  })

  it('keeps free tickets buyable but says paid sales open soon when paid checkout is locked', async () => {
    const checkout = vi.fn()
    const paid = { id: 1, name: 'Entry', price_cents: 1250, quantity_remaining: 3, on_sale: true }
    const free = { id: 2, name: 'Kids', price_cents: 0, quantity_remaining: 3, on_sale: true }
    config.adminOnly = true
    render(<TicketTypesSection ticketTypes={[paid, free]} onCheckout={checkout} />)
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Kids' }))
    await user.click(screen.getByRole('button', { name: /Reserve/ }))
    expect(checkout).toHaveBeenCalledWith([{ ticket_type_id: 2, quantity: 1 }])
    await user.click(screen.getByRole('button', { name: 'Increase quantity for Entry' }))
    expect(screen.getByRole('status')).toHaveTextContent("Paid ticket sales open soon")
    expect(screen.queryByRole('button', { name: /Checkout/ })).not.toBeInTheDocument()
    config.adminOnly = false
  })
})

it.each([1, 2])('labels the next tier and uses the correct day plural (%s)', days => {
  render(<TicketTypesSection ticketTypes={[{ id: 3, name: 'Entry', price_cents: 3000, current_price_cents: 1500,
    active_tier: { name: 'Early', tier_type: 'time_based', ends_at: new Date(Date.now() + days * 86400000 - 60000).toISOString() },
    next_tier: { name: 'Second release', price_cents: 2000 }, quantity_remaining: 5, on_sale: true }]} onCheckout={vi.fn()} />)
  expect(screen.getByText('Next price: $20.00')).toBeInTheDocument()
  expect(screen.getByText(`Ends in ${days} ${days === 1 ? 'day' : 'days'}`)).toBeInTheDocument()
})

it('shows a Multi-Night Pass badge and expandable included nights schedule on pass tiers', async () => {
  render(<TicketTypesSection ticketTypes={[{
    id: 9,
    name: 'All-Tournament Pass',
    price_cents: 5000,
    all_in_price_cents: 5000,
    service_fee_cents: 0,
    quantity_remaining: 10,
    on_sale: true,
    is_pass: true,
    included_events: [
      { id: 101, title: 'Opening Night', starts_at: '2026-11-21T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
      { id: 102, title: 'Championship Night', starts_at: '2026-11-28T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
    ],
  }]} onCheckout={vi.fn()} />)

  expect(screen.getByText('Multi-Night Pass · 2 nights')).toBeInTheDocument()
  const toggle = screen.getByRole('button', { name: 'View included nights (2)' })
  expect(toggle).toHaveAttribute('aria-expanded', 'false')
  expect(screen.queryByText('Opening Night')).not.toBeInTheDocument()

  await userEvent.setup().click(toggle)
  expect(toggle).toHaveAttribute('aria-expanded', 'true')
  expect(screen.getByText('Opening Night')).toBeInTheDocument()
  expect(screen.getByText('Championship Night')).toBeInTheDocument()
})

it('shows the server-selected tier, its named transition, and the sales closing time', () => {
  const early = { name: 'Early Bird', tier_type: 'time_based', ends_at: '2026-05-01T13:59:00Z' }
  const ticket = { id: 14, name: 'Admission', price_cents: 50000, current_price_cents: 40000,
    all_in_price_cents: 42016, quantity_remaining: 10, on_sale: true, active_tier: early,
    pricing_schedule: { timezone: 'Pacific/Guam', active_tier: early,
      next_tier: { name: 'Regular', starts_at: early.ends_at, all_in_price_cents: 52016 },
      sales_end_at: '2026-05-02T13:59:00Z' } }
  render(<TicketTypesSection ticketTypes={[ticket]} onCheckout={vi.fn()} />)
  expect(screen.getByText('Early Bird · $420.16')).toBeInTheDocument()
  expect(screen.getByText(/Ends Fri, May 1 at 11:59 PM Guam time/)).toHaveTextContent('then Regular $520.16')
  expect(screen.getByText(/Sales close Sat, May 2 at 11:59 PM Guam time/)).toBeInTheDocument()
})

it('gives every quantity stepper a 48px target and says a free ticket needs no payment', async () => {
  const free = { id: 4, name: 'Free alumni', price_cents: 0, quantity_remaining: 50, on_sale: true }
  const paid = { id: 5, name: 'Adult', price_cents: 1500, all_in_price_cents: 1650, service_fee_cents: 150, quantity_remaining: 50, on_sale: true }
  render(<TicketTypesSection ticketTypes={[free, paid]} onCheckout={vi.fn()} />)
  for (const name of ['Free alumni', 'Adult']) {
    expect(screen.getByRole('button', { name: `Increase quantity for ${name}` })).toHaveClass('min-h-12', 'min-w-12')
    expect(screen.getByRole('button', { name: `Decrease quantity for ${name}` })).toHaveClass('min-h-12', 'min-w-12')
  }
  expect(screen.queryByText('Free — no payment needed.')).not.toBeInTheDocument()
})
