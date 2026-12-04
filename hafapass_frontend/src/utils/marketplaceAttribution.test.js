import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  anonymousId,
  capturePromoterRef,
  captureQueryAttribution,
  checkoutCarrySearch,
  currentAttribution,
  promoterRefFor,
  resetMemoryAttribution,
  resolvePromoterRef,
  saveValidatedPromoterRef,
  trackFunnel,
  waitingRoomCarrySearch,
} from './marketplaceAttribution'

describe('marketplace attribution', () => {
  beforeEach(() => {
    localStorage.clear()
    resetMemoryAttribution()
  })

  afterEach(() => vi.restoreAllMocks())

  it('keeps an anonymous browser identifier separate from campaign data', async () => {
    captureQueryAttribution('?utm_source=hotel&utm_medium=partner&utm_campaign=summer&distribution_code=GUAM123')
    const identity = anonymousId()
    const apiClient = { post: vi.fn().mockResolvedValue({}) }

    await trackFunnel(apiClient, 42, 'event_view')

    expect(identity).toHaveLength(36)
    expect(currentAttribution()).toMatchObject({ source: 'hotel', medium: 'partner', campaign: 'summer', distribution_code: 'GUAM123' })
    expect(apiClient.post).toHaveBeenCalledWith('/marketplace_funnel_events', expect.objectContaining({
      event_id: 42, stage: 'event_view', anonymous_id: identity, source: 'hotel',
    }))
  })

  it('preserves trusted referral attribution when the redirect query is captured', () => {
    captureQueryAttribution('?utm_source=user_referral&utm_medium=share&utm_campaign=FAN123&event_referral_code=FAN123')
    captureQueryAttribution('?event_referral_code=FAN123')

    expect(currentAttribution()).toMatchObject({
      source: 'user_referral', medium: 'share', campaign: 'FAN123', event_referral_code: 'FAN123',
    })
  })

  it('replaces stale channel codes when the acquisition channel changes', () => {
    captureQueryAttribution('?utm_source=hotel&utm_medium=partner&distribution_code=HOTEL1')
    captureQueryAttribution('?utm_source=user_referral&utm_medium=share&event_referral_code=FAN1')
    expect(currentAttribution()).toMatchObject({ event_referral_code: 'FAN1', source: 'user_referral' })
    expect(currentAttribution()).not.toHaveProperty('distribution_code')

    captureQueryAttribution('?utm_source=search&utm_medium=organic')
    expect(currentAttribution()).not.toHaveProperty('event_referral_code')
  })
})

describe('partner link referral attribution', () => {
  beforeEach(() => {
    localStorage.clear()
    resetMemoryAttribution()
  })

  afterEach(() => vi.restoreAllMocks())

  it('validates a ?ref= landing, stores it keyed by event ID, and keeps it out of generic funnel payloads', async () => {
    const apiClient = {
      post: vi.fn().mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa-2027', referral_code: 'JOSE10', recorded: true },
      }),
    }

    captureQueryAttribution('?ref=JOSE10&utm_source=instagram')
    const outcome = await capturePromoterRef('?ref=jose10&utm_source=instagram', 'copa-2027', { eventId: 9, apiClient })

    expect(outcome).toMatchObject({ status: 'valid', code: 'JOSE10', eventId: 9 })
    expect(apiClient.post).toHaveBeenCalledWith('/partner_landings', expect.objectContaining({
      event_id: 9, referral_code: 'JOSE10', anonymous_id: expect.any(String),
    }))
    expect(promoterRefFor('copa-2027', 9)).toBe('JOSE10')
    // Survives slug rename because new storage is keyed by event ID.
    expect(promoterRefFor('copa-2027-renamed', 9)).toBe('JOSE10')
    expect(promoterRefFor('fd-tourney', 10)).toBeNull()

    const raw = JSON.parse(localStorage.getItem('hafapass_promoter_ref'))
    expect(Object.keys(raw)).toEqual(['event:9'])
    expect(currentAttribution()).not.toHaveProperty('ref')

    const funnelClient = { post: vi.fn().mockResolvedValue({}) }
    await trackFunnel(funnelClient, 9, 'event_view')
    expect(funnelClient.post.mock.calls[0][1]).not.toHaveProperty('ref')
  })

  it('lets the last valid partner per event win while preserving prior attribution on invalid or untagged visits', async () => {
    const apiClient = {
      post: vi.fn((_path, body) => {
        if (body.event_id === 9 && ['JOSE10', 'MARIA5'].includes(body.referral_code)) {
          return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: body.referral_code } })
        }
        if (body.event_id === 10 && body.referral_code === 'OTHER') {
          return Promise.resolve({ data: { valid: true, event_id: 10, event_slug: 'tourney', referral_code: 'OTHER' } })
        }
        return Promise.reject({ response: { status: 422, data: { valid: false } } })
      }),
    }

    await capturePromoterRef('?ref=JOSE10', 'copa', { eventId: 9, apiClient })
    await capturePromoterRef('?ref=OTHER', 'tourney', { eventId: 10, apiClient })
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')
    expect(promoterRefFor('tourney', 10)).toBe('OTHER')

    // Invalid ref does not overwrite accepted attribution.
    const invalidOutcome = await capturePromoterRef('?ref=BOGUS', 'copa', { eventId: 9, apiClient })
    expect(invalidOutcome).toEqual({ status: 'invalid', ref: 'BOGUS', code: null })
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')
    expect(resolvePromoterRef('?ref=BOGUS', 'copa', 9, invalidOutcome)).toBe('JOSE10')

    // Untagged visit preserves accepted attribution.
    const untaggedOutcome = await capturePromoterRef('', 'copa', { eventId: 9, apiClient })
    expect(untaggedOutcome).toEqual({ status: 'none', ref: null, code: null })
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')
    expect(resolvePromoterRef('', 'copa', 9, untaggedOutcome)).toBe('JOSE10')

    // Second valid partner on same event replaces the first; other event stays intact.
    await capturePromoterRef('?ref=MARIA5', 'copa', { eventId: 9, apiClient })
    expect(promoterRefFor('copa', 9)).toBe('MARIA5')
    expect(promoterRefFor('tourney', 10)).toBe('OTHER')
  })

  it('reads both historic slug-keyed storage formats with their original 30-day expiry without resetting timestamps', () => {
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    const day31 = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString()

    // Oldest single-event format (still fresh at day 29)
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ code: 'JOSE10', event_slug: 'copa', captured_at: day29 }))
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')
    // Saving a validated ref for another event preserves copa's original day-29 timestamp.
    saveValidatedPromoterRef({ eventId: 10, slug: 'tourney', code: 'OTHER' })
    const saved = JSON.parse(localStorage.getItem('hafapass_promoter_ref'))
    expect(saved.copa.captured_at).toBe(day29)
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')

    // Expired legacy single-event format (day 31)
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ code: 'JOSE10', event_slug: 'copa', captured_at: day31 }))
    expect(promoterRefFor('copa', 9)).toBeNull()

    // Expired legacy slug-keyed map format (day 31)
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ copa: { code: 'JOSE10', captured_at: day31 } }))
    expect(promoterRefFor('copa', 9)).toBeNull()
  })

  it('handles browser storage failures gracefully and still carries ref and code independently', async () => {
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new DOMException('Blocked', 'SecurityError') })
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new DOMException('Blocked', 'QuotaExceededError') })

    expect(() => anonymousId()).not.toThrow()
    expect(anonymousId().length).toBeGreaterThanOrEqual(16)
    expect(() => captureQueryAttribution('?utm_source=flyer')).not.toThrow()

    const apiClient = {
      post: vi.fn().mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true },
      }),
    }
    const outcome = await capturePromoterRef('?ref=TUMON10&code=VIP', 'copa', { eventId: 9, apiClient })
    expect(outcome).toMatchObject({ status: 'valid', code: 'TUMON10' })
    expect(resolvePromoterRef('?ref=TUMON10&code=VIP', 'copa', 9, outcome)).toBe('TUMON10')
    expect(promoterRefFor('copa', 9)).toBe('TUMON10')

    expect(checkoutCarrySearch({ code: 'VIP', ref: 'TUMON10' })).toBe('?code=VIP&ref=TUMON10')
    expect(checkoutCarrySearch({ code: 'VIP' })).toBe('?code=VIP')
    expect(waitingRoomCarrySearch('?code=VIP&ref=BAD', { ref: 'TUMON10', dropInvalidRef: true })).toBe('?code=VIP&ref=TUMON10')
    expect(waitingRoomCarrySearch('?code=VIP&ref=BAD', { ref: null, dropInvalidRef: true })).toBe('?code=VIP')
  })

  it('ignores malformed refs and builds empty search cleanly', async () => {
    const apiClient = { post: vi.fn() }
    await capturePromoterRef('?ref=%3Cscript%3E', 'copa-2027', { eventId: 9, apiClient })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(promoterRefFor('copa-2027', 9)).toBeNull()
    expect(checkoutCarrySearch({})).toBe('')
  })
})
