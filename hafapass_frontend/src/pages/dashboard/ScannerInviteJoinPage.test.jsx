import { render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import ScannerInviteJoinPage from './ScannerInviteJoinPage'

vi.mock('../../api/client', async original => ({
  ...(await original()),
  default: { post: vi.fn() },
}))

function ScannerLandingSpy() {
  const location = useLocation()
  return (
    <div>
      <h1>Scanner landed</h1>
      <p data-testid="scanner-search">{location.search}</p>
      <p data-testid="scanner-state">{JSON.stringify(location.state)}</p>
    </div>
  )
}

const renderJoin = url => render(
  <MemoryRouter initialEntries={[url]}>
    <Routes>
      <Route path="/scanner-invites/join" element={<ScannerInviteJoinPage />} />
      <Route path="/dashboard/scanner" element={<ScannerLandingSpy />} />
    </Routes>
  </MemoryRouter>,
)

describe('ScannerInviteJoinPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.localStorage.clear()
  })

  it('redeems the token, selects the event organization, and redirects straight to the event scanner', async () => {
    apiClient.post.mockResolvedValue({
      data: {
        already_joined: false,
        organization_id: 9,
        organization_name: 'Marianas Open',
        role: 'scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: { id: 77, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
        scanner_path: '/dashboard/scanner?event=77',
      },
    })

    renderJoin('/scanner-invites/join?token=valid-volunteer-token')

    expect(await screen.findByRole('heading', { name: 'Scanner landed' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/scanner_invites/join',
      { token: 'valid-volunteer-token' },
      expect.any(Object),
    )
    expect(window.localStorage.getItem('hafapass_organization_id')).toBe('9')
    expect(screen.getByTestId('scanner-search')).toHaveTextContent('?event=77')
    expect(screen.getByTestId('scanner-state')).toHaveTextContent('Copa de Marianas 2027')
  })

  it('shows a clear error when the token is missing', async () => {
    renderJoin('/scanner-invites/join')
    expect(await screen.findByRole('heading', { name: 'Volunteer link unavailable' })).toBeInTheDocument()
    expect(screen.getByRole('alert')).toHaveTextContent('missing its secure token')
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('shows the server error when a link is expired, revoked, or full', async () => {
    apiClient.post.mockRejectedValue({
      response: { data: { error: 'This scanner invite link has reached its volunteer limit.' } },
    })

    renderJoin('/scanner-invites/join?token=capped-token')
    expect(await screen.findByRole('heading', { name: 'Volunteer link unavailable' })).toBeInTheDocument()
    expect(screen.getByRole('alert')).toHaveTextContent('reached its volunteer limit')
  })
})
