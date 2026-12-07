import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import SponsorClaimPage from './SponsorClaimPage'

vi.mock('../api/client', () => ({
  default: { post: vi.fn() },
}))

vi.mock('react-i18next', () => ({
  useTranslation: () => ({
    t: (key, fallback) => fallback || key,
  }),
}))

describe('SponsorClaimPage', () => {
  beforeEach(() => {
    window.location.hash = ''
  })

  it('shows an error when no token is provided', () => {
    render(
      <MemoryRouter>
        <SponsorClaimPage />
      </MemoryRouter>,
    )
    expect(screen.getByText('This claim link is not valid.')).toBeTruthy()
  })

  it('shows loading state with a valid hash token', async () => {
    window.location.hash = '#token=test-token-123'
    const apiClient = (await import('../api/client')).default
    apiClient.post.mockRejectedValueOnce({ response: { data: { error: 'expired' } } })

    render(
      <MemoryRouter>
        <SponsorClaimPage />
      </MemoryRouter>,
    )
    expect(screen.getByText('Loading claim details...')).toBeTruthy()
  })
})
