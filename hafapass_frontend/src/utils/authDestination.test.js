import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  clearAuthReturnIntent,
  clearScannerInviteToken,
  createAuthReturnIntent,
  readAuthReturnIntent,
  readScannerInviteToken,
  safeReturnPath,
  signInDestination,
  stashScannerInviteToken,
  storeAuthReturnIntent,
} from './authDestination'

describe('authentication destination', () => {
  beforeEach(() => window.sessionStorage.clear())
  afterEach(() => vi.restoreAllMocks())

  it('preserves invitation tokens, query, and fragment through sign in', () => {
    const location = { pathname: '/organization-invitations/accept', search: '?token=signed-value', hash: '#accept' }
    const redirect = signInDestination(location)
    expect(new URL(redirect, window.location.origin).searchParams.get('returnTo')).toBe('/organization-invitations/accept?token=signed-value#accept')
    expect(safeReturnPath('/ticket-transfers/accept?token=signed-value')).toBe('/ticket-transfers/accept?token=signed-value')
  })

  it('stashes volunteer scanner invite bearer tokens from fragment and legacy query across trailing-slash, case, slash, and percent-encoded variants', () => {
    const secretToken = 'volunteer-secret-bearer-token-123456'
    const variants = [
      { pathname: '/scanner-invites/join', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites/join/', search: '', hash: `#token=${secretToken}` },
      { pathname: '/Scanner-Invites/Join/', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites/jo%69n', search: '', hash: `#token=${secretToken}` },
      { pathname: '/%73canner-invites/%6Aoin/', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner%2Dinvites/join', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites//join/', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites/./join', search: '', hash: `#token=${secretToken}` },
      { pathname: '/a/../scanner-invites/join', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites/join', search: `?token=${secretToken}`, hash: '' },
      { pathname: '/scanner-invites/join/', search: `?token=${secretToken}`, hash: '' },
      { pathname: '/scanner-invites/jo%69n', search: `?token=${secretToken}`, hash: '' },
      { pathname: '/%73canner-invites/join/', search: `?TOKEN=${secretToken}`, hash: '' },
    ]

    for (const variant of variants) {
      const redirect = signInDestination(variant)
      expect(redirect).not.toContain(secretToken)
      const redirectUrl = new URL(redirect, window.location.origin)
      const returnTo = redirectUrl.searchParams.get('returnTo')
      expect(returnTo).toMatch(/^\/scanner-invites\/join\?intent=[0-9a-f-]+$/i)
      expect(returnTo).not.toContain(secretToken)

      const nonce = new URL(returnTo, window.location.origin).searchParams.get('intent')
      expect(readScannerInviteToken(nonce)).toBe(secretToken)
      clearScannerInviteToken(nonce)
      expect(readScannerInviteToken(nonce)).toBeNull()
    }
  })

  it('never forwards a raw scanner invite token through safeReturnPath', () => {
    const secretToken = 'direct-safe-return-secret-987654'
    for (const raw of [
      `/scanner-invites/join#token=${secretToken}`,
      `/scanner-invites/join/#token=${secretToken}`,
      `/scanner-invites/join/?token=${secretToken}`,
      `/scanner-invites/jo%69n#token=${secretToken}`,
      `/%73canner-invites/%6Aoin/?token=${secretToken}`,
      `/scanner-invites//join/#token=${secretToken}`,
    ]) {
      const sanitized = safeReturnPath(raw)
      expect(sanitized).toMatch(/^\/scanner-invites\/join\?intent=[0-9a-f-]+$/i)
      expect(sanitized).not.toContain(secretToken)
      const nonce = new URL(sanitized, window.location.origin).searchParams.get('intent')
      expect(readScannerInviteToken(nonce)).toBe(secretToken)
      clearScannerInviteToken(nonce)
    }
  })

  it('replaces any supplied intent parameter with a fresh nonce when a raw scanner invite token is also present', () => {
    const secretToken = 'fresh-auth-handoff-token-456'
    for (const raw of [
      `/scanner-invites/join?intent=stale-nonce#token=${secretToken}`,
      `/scanner-invites/join?INTENT=stale-nonce&token=${secretToken}`,
    ]) {
      const sanitized = safeReturnPath(raw)
      expect(sanitized).toMatch(/^\/scanner-invites\/join\?intent=[0-9a-f-]+$/i)
      expect(sanitized).not.toContain('stale-nonce')
      expect(sanitized).not.toContain(secretToken)
      const url = new URL(sanitized, window.location.origin)
      const nonce = url.searchParams.get('intent')
      expect(url.searchParams.getAll('intent')).toEqual([nonce])
      expect(readScannerInviteToken(nonce)).toBe(secretToken)
      clearScannerInviteToken(nonce)
    }
  })

  it('strips token parameters from query and fragment on arbitrary non-email-bound paths', () => {
    const secretToken = 'arbitrary-route-secret-token-777'
    for (const variant of [
      { pathname: '/dashboard', search: `?token=${secretToken}&tab=team`, hash: '' },
      { pathname: '/dashboard', search: '', hash: `#token=${secretToken}` },
      { pathname: '/waivers/sign', search: '', hash: `#token=${secretToken}` },
      { pathname: '/waivers/sign', search: `?token=${secretToken}`, hash: '' },
      { pathname: '/scanner-invites%2fjoin', search: '', hash: `#token=${secretToken}` },
      { pathname: '/scanner-invites/jo%2569n', search: `?token=${secretToken}`, hash: `#token=${secretToken}` },
      { pathname: '/unknown/%E0%A4%A', search: `?token=${secretToken}`, hash: `#token=${secretToken}` },
    ]) {
      const redirect = signInDestination(variant)
      expect(redirect).not.toContain(secretToken)
      const returnTo = new URL(redirect, window.location.origin).searchParams.get('returnTo')
      expect(returnTo).not.toContain(secretToken)
      expect(returnTo).not.toContain('token=')

      const direct = safeReturnPath(`${variant.pathname}${variant.search}${variant.hash}`)
      expect(direct).not.toContain(secretToken)
      expect(direct).not.toContain('token=')
    }
  })

  it('still keeps scanner invite tokens off auth URLs if sessionStorage fails', () => {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new Error('QuotaExceeded') })
    const secretToken = 'memory-only-volunteer-token'
    const nonce = stashScannerInviteToken(secretToken)
    expect(nonce).toBeTruthy()
    expect(readScannerInviteToken(nonce)).toBe(secretToken)
    clearScannerInviteToken(nonce)
    expect(readScannerInviteToken(nonce)).toBeNull()
  })

  it('rejects external and browser-normalized redirect paths including normalized double slashes', () => {
    for (const path of [
      'https://untrusted.invalid',
      '//untrusted.invalid',
      '/\\untrusted.invalid',
      '/\n/untrusted.invalid',
      '/\t/untrusted.invalid',
      '/a/..//untrusted.invalid',
      '/./..//untrusted.invalid',
      '///untrusted.invalid',
      null,
    ]) {
      expect(safeReturnPath(path), `expected ${String(path)} to resolve to /`).toBe('/')
    }
  })

  it('does not let an old completed attempt erase a newer destination', () => {
    const original = createAuthReturnIntent('/my-tickets')
    const current = createAuthReturnIntent('/dashboard')
    storeAuthReturnIntent(original)
    storeAuthReturnIntent(current)
    clearAuthReturnIntent(original.id)
    expect(readAuthReturnIntent()?.destination).toBe('/dashboard')
    clearAuthReturnIntent(current.id)
    expect(readAuthReturnIntent()).toBeNull()
  })

  it('rejects a tampered external destination persisted in the tab', () => {
    storeAuthReturnIntent({ id: 'synthetic-intent', destination: '//untrusted.invalid', expiresAt: Date.now() + 1000 })
    expect(readAuthReturnIntent()).toBeNull()
  })

  it('treats corrupt or unavailable stored intent as absent', () => {
    vi.spyOn(Storage.prototype, 'getItem').mockReturnValue('not-json')
    expect(readAuthReturnIntent()).toBeNull()
    Storage.prototype.getItem.mockImplementation(() => { throw new Error('Storage unavailable') })
    expect(readAuthReturnIntent()).toBeNull()
  })
})
