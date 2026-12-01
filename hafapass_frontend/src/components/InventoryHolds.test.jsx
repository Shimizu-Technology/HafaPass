import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import InventoryHolds from './InventoryHolds'

vi.mock('../api/client', () => ({ default: { post: vi.fn(), patch: vi.fn() } }))

const ticketTypes = [{ id: 9, name: 'General admission' }]
const hold = { id: 7, ticket_type_id: 9, name: 'Sponsor seats', purpose: 'sponsor',
  quantity: 4, issued_quantity: 1, released_quantity: 1, remaining_quantity: 2 }
const event = { id: 42, timezone: 'Pacific/Guam', inventory_allocations: [hold],
  box_office_locations: [{ name: 'Deal Depot', admits_at_door: false }] }

function setup() {
  const onRefresh = vi.fn()
  const config = { headers: { 'X-Organization-Id': '4' } }
  render(<InventoryHolds event={event} ticketTypes={ticketTypes} onRefresh={onRefresh}
    beginRequest={() => ({ config, current: () => true, release: vi.fn() })} />)
  return { onRefresh, config, user: userEvent.setup() }
}

describe('Inventory holds', () => {
  beforeEach(() => vi.resetAllMocks())

  it('creates a hold tied to the selected box office location', async () => {
    apiClient.post.mockResolvedValue({ data: {} })
    const { user, config, onRefresh } = setup()
    await user.click(screen.getByRole('button', { name: 'Create hold' }))
    const dialog = within(screen.getByRole('dialog'))
    await user.type(dialog.getByLabelText('Hold name'), 'Retail allocation')
    await user.selectOptions(dialog.getByLabelText('Purpose'), 'box_office')
    await user.selectOptions(dialog.getByLabelText('Sales location'), 'Deal Depot')
    await user.click(dialog.getByRole('button', { name: 'Save hold' }))
    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/42/inventory_allocations',
      expect.objectContaining({ purpose: 'box_office', sales_location: 'Deal Depot', ticket_type_id: 9 }), config)
    expect(await screen.findByRole('status')).toHaveTextContent('Hold created.')
    expect(onRefresh).toHaveBeenCalledOnce()
  })

  it('shows returned and net issued counts on a saved hold', () => {
    render(<InventoryHolds event={{ ...event, inventory_allocations: [{ ...hold, returned_quantity: 1, net_issued_quantity: 0 }] }}
      ticketTypes={ticketTypes} />)
    const counts = screen.getByText('Returned', { exact: true }).closest('dl')
    expect(within(counts).getByText('Net issued', { exact: true }).nextElementSibling).toHaveTextContent('0')
    expect(within(counts).getByText('Returned', { exact: true }).nextElementSibling).toHaveTextContent('1')
  })

  it('keeps the requested release quantity after the server rejects it', async () => {
    const { user, onRefresh } = setup()
    apiClient.post.mockRejectedValue({ response: { status: 422, data: { error: 'Only one ticket remains.' } } })
    await user.click(screen.getByRole('button', { name: 'Release tickets' }))
    const dialog = within(screen.getByRole('dialog'))
    const quantity = dialog.getByLabelText('Quantity to return to sale')
    expect(quantity).toHaveValue(2)
    await user.click(dialog.getByRole('button', { name: 'Release tickets' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Only one ticket remains.')
    expect(quantity).toHaveValue(2)
    expect(onRefresh).not.toHaveBeenCalled()
  })
})
