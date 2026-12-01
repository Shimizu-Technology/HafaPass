import { render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import { readScannerInviteToken, signInDestination } from '../../utils/authDestination'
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
    window.sessionStorage.clear()
  })

  it.each([
    ['fragment /join#token=', '/scanner-invites/join#token=valid-volunteer-token'],
    ['trailing slash /join/#token=', '/scanner-invites/join/#token=valid-volunteer-token'],
    ['percent-encoded /jo%69n#token=', '/scanner-invites/jo%69n#token=valid-volunteer-token'],
    ['percent-encoded /%73canner-invites/%6Aoin/#token=', '/%73canner-invites/%6Aoin/#token=valid-volunteer-token'],
    ['legacy query /join?token=', '/scanner-invites/join?token=valid-volunteer-token'],
    ['legacy trailing slash /join/?token=', '/scanner-invites/join/?token=valid-volunteer-token'],
  ])('redeems a direct token, scrubs window location via replaceState, and redirects straight to the event scanner (%s)', async (_label, url) => {
    window.history.replaceState({}, '', url)
    const replaceSpy = vi.spyOn(window.history, 'replaceState')

    apiClient.post.mockResolvedValue({
      data: {
        already_joined: false,
        redemption_id: 501,
        organization_id: 9,
        organization_name: 'Marianas Open',
        role: 'scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: { id: 77, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
        scanner_path: '/dashboard/scanner?event=77',
      },
    })

    renderJoin(url)

    expect(await screen.findByRole('heading', { name: 'Scanner landed' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/scanner_invites/join',
      { token: 'valid-volunteer-token' },
      expect.any(Object),
    )
    expect(replaceSpy).toHaveBeenCalled()
    expect(window.location.href).not.toContain('valid-volunteer-token')
    expect(window.localStorage.getItem('hafapass_organization_id')).toBe('9')
    expect(screen.getByTestId('scanner-search')).toHaveTextContent('?event=77')
    expect(screen.getByTestId('scanner-state')).toHaveTextContent('Copa de Marianas 2027')
    replaceSpy.mockRestore()
  })

  it('redeems a token stashed through the signed-out auth handoff without putting the token in sign-in or sign-up URLs', async () => {
    const secretToken = 'signed-out-handoff-secret-token'
    const authRedirect = signInDestination({
      pathname: '/scanner-invites/join/',
      search: '',
      hash: `#token=${secretToken}`,
    })
    expect(authRedirect).not.toContain(secretToken)

    const returnTo = new URL(authRedirect, window.location.origin).searchParams.get('returnTo')
    expect(returnTo).not.toContain(secretToken)
    const intentNonce = new URL(returnTo, window.location.origin).searchParams.get('intent')
    expect(readScannerInviteToken(intentNonce)).toBe(secretToken)

    apiClient.post.mockResolvedValue({
      data: {
        already_joined: false,
        redemption_id: 502,
        organization_id: 9,
        organization_name: 'Marianas Open',
        role: 'scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: { id: 77, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
        scanner_path: '/dashboard/scanner?event=77',
      },
    })

    renderJoin(returnTo)

    expect(await screen.findByRole('heading', { name: 'Scanner landed' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/scanner_invites/join',
      { token: secretToken },
      expect.any(Object),
    )
    expect(readScannerInviteToken(intentNonce)).toBeNull()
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

  it('preserves a direct-link token under an expiring intent nonce before scrubbing the URL so a failed request can be retried after reload', async () => {
    const directToken = 'transient-retry-volunteer-token'
    window.history.replaceState({}, '', `/scanner-invites/join#token=${directToken}`)

    apiClient.post.mockRejectedValueOnce(new Error('Network Error'))
    const firstRender = renderJoin(`/scanner-invites/join#token=${directToken}`)

    expect(await screen.findByRole('heading', { name: 'Volunteer link unavailable' })).toBeInTheDocument()
    expect(window.location.href).not.toContain(directToken)
    const scrubbedUrl = new URL(window.location.href)
    const intentNonce = scrubbedUrl.searchParams.get('intent')
    expect(intentNonce).toBeTruthy()
    expect(readScannerInviteToken(intentNonce)).toBe(directToken)
    firstRender.unmount()

    // Reload at the scrubbed URL (?intent=...) retries with the stashed token and clears it on success
    apiClient.post.mockResolvedValueOnce({
      data: {
        already_joined: false,
        redemption_id: 503,
        organization_id: 9,
        organization_name: 'Marianas Open',
        role: 'scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: { id: 77, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
        scanner_path: '/dashboard/scanner?event=77',
      },
    })

    renderJoin(`${scrubbedUrl.pathname}${scrubbedUrl.search}`)
    expect(await screen.findByRole('heading', { name: 'Scanner landed' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenLastCalledWith(
      '/scanner_invites/join',
      { token: directToken },
      expect.any(Object),
    )
    expect(readScannerInviteToken(intentNonce)).toBeNull()
  })

  it.each([
    ['fragment token with stale intent', '/scanner-invites/join?intent=stale-supplied-nonce#token=fresh-raw-volunteer-token'],
    ['query token with stale intent', '/scanner-invites/join?intent=stale-supplied-nonce&token=fresh-raw-volunteer-token'],
    ['fragment token with uppercase INTENT', '/scanner-invites/join?INTENT=stale-supplied-nonce#token=fresh-raw-volunteer-token'],
  ])('always stashes a raw token under a fresh nonce when both raw token and intent are present so reload retries work (%s)', async (_label, url) => {
    const directToken = 'fresh-raw-volunteer-token'
    window.history.replaceState({}, '', url)

    apiClient.post.mockRejectedValueOnce(new Error('Network Error'))
    const firstRender = renderJoin(url)

    expect(await screen.findByRole('heading', { name: 'Volunteer link unavailable' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/scanner_invites/join',
      { token: directToken },
      expect.any(Object),
    )
    expect(window.location.href).not.toContain(directToken)
    expect(window.location.href).not.toContain('stale-supplied-nonce')

    const scrubbedUrl = new URL(window.location.href)
    const freshNonce = scrubbedUrl.searchParams.get('intent')
    expect(freshNonce).toBeTruthy()
    expect(freshNonce).not.toBe('stale-supplied-nonce')
    expect(scrubbedUrl.searchParams.getAll('intent')).toEqual([freshNonce])
    expect(readScannerInviteToken(freshNonce)).toBe(directToken)
    firstRender.unmount()

    // Reloading at the scrubbed URL retries with the raw token stored under the fresh nonce
    apiClient.post.mockResolvedValueOnce({
      data: {
        already_joined: false,
        redemption_id: 504,
        organization_id: 9,
        organization_name: 'Marianas Open',
        role: 'scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: { id: 77, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
        scanner_path: '/dashboard/scanner?event=77',
      },
    })

    renderJoin(`${scrubbedUrl.pathname}${scrubbedUrl.search}`)
    expect(await screen.findByRole('heading', { name: 'Scanner landed' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenLastCalledWith(
      '/scanner_invites/join',
      { token: directToken },
      expect.any(Object),
    )
    expect(readScannerInviteToken(freshNonce)).toBeNull()
  })
})
