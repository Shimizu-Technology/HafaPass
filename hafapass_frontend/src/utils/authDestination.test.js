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

  it('stashes volunteer scanner invite bearer tokens out of sign-in URLs under an opaque intent nonce', () => {
    const secretToken = 'volunteer-secret-bearer-token-123456'
    const redirect = signInDestination({
      pathname: '/scanner-invites/join',
      search: `?token=${secretToken}`,
      hash: '',
    })

    expect(redirect).not.toContain(secretToken)
    const redirectUrl = new URL(redirect, window.location.origin)
    const returnTo = redirectUrl.searchParams.get('returnTo')
    expect(returnTo).toMatch(/^\/scanner-invites\/join\?intent=[0-9a-f-]+$/i)
    expect(returnTo).not.toContain(secretToken)

    const nonce = new URL(returnTo, window.location.origin).searchParams.get('intent')
    expect(readScannerInviteToken(nonce)).toBe(secretToken)
    clearScannerInviteToken(nonce)
    expect(readScannerInviteToken(nonce)).toBeNull()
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
