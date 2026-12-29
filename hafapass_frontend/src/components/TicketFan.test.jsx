import { render, screen } from '@testing-library/react'
import { expect, it } from 'vitest'
import TicketFan from './TicketFan'

const event = { id: 7, slug: 'reef-night', title: 'Reef Night' }
const types = [
  { id: 1, name: '前売り券', original_name: 'Advance', price_cents: 1200 },
  { id: 2, name: '子ども', original_name: 'Family of four with the long table lunch included', price_cents: 4000 },
]

it('names the tickets in the language the picker is showing', () => {
  const { rerender } = render(<TicketFan event={event} types={types} quantities={{ 1: 2 }} />)
  expect(screen.getByTestId('ticket-fan')).toHaveTextContent('前売り券')
  rerender(<TicketFan event={event} types={types} quantities={{ 1: 2 }} showOriginal />)
  expect(screen.getByTestId('ticket-fan')).toHaveTextContent('Advance')
  expect(screen.getByTestId('ticket-fan')).not.toHaveTextContent('前売り券')
})

it('fits the names it shows, not the ones it hides', () => {
  const { rerender } = render(<TicketFan event={event} types={types} quantities={{ 1: 1, 2: 1 }} />)
  expect(screen.queryByRole('list')).toBeNull()
  rerender(<TicketFan event={event} types={types} quantities={{ 1: 1, 2: 1 }} showOriginal />)
  const list = screen.getByRole('list')
  expect(list).toHaveTextContent('Advance ×1')
  expect(list).toHaveTextContent('Family of four with the long table lunch included ×1')
})
