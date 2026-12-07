import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import MarketplaceAdminPage from './MarketplaceAdminPage'

vi.mock('../../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('./AdminLayout', () => ({ default: ({ children }) => <div>{children}</div> }))

describe('MarketplaceAdminPage platform distribution labels', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    apiClient.get.mockImplementation(path => {
      if (path === '/admin/marketplace') {
        return Promise.resolve({
          data: {
            supply: { purchasable_upcoming: 2, sold_out_or_unavailable: 0, empty_collections: 0 },
            checkout_conversion_percent: 25,
            attribution: [],
          },
        })
      }
      if (path === '/admin/events') return Promise.resolve({ data: { events: [] } })
      if (path === '/admin/marketplace_collections') return Promise.resolve({ data: { collections: [] } })
      if (path === '/admin/distribution_partners') return Promise.resolve({ data: { distribution_partners: [{ id: 1, name: 'Hotel Guam', kind: 'hotel' }] } })
      if (path === '/admin/distribution_links') return Promise.resolve({ data: { distribution_links: [] } })
      if (path === '/admin/venues') return Promise.resolve({ data: { venues: [] } })
      return Promise.resolve({ data: {} })
    })
  })

  it('uses separate Distribution partners and Distribution links labels for platform admin tools', async () => {
    render(
      <MemoryRouter>
        <MarketplaceAdminPage />
      </MemoryRouter>,
    )

    expect(await screen.findByRole('heading', { name: 'Distribution partners' })).toBeInTheDocument()
    expect(screen.getByRole('heading', { name: 'Distribution links' })).toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: 'Partner links' })).not.toBeInTheDocument()
  })
})
