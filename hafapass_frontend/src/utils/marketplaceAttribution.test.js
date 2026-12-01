import { beforeEach, describe, expect, it, vi } from 'vitest'
import { anonymousId, capturePromoterRef, captureQueryAttribution, checkoutCarrySearch, currentAttribution, promoterRefFor, trackFunnel } from './marketplaceAttribution'

describe('marketplace attribution', () => {
  beforeEach(() => localStorage.clear())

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

describe('promoter ref', () => {
  beforeEach(() => localStorage.clear())

  it('keeps a ?ref= code for its own event only and out of funnel payloads', async () => {
    captureQueryAttribution('?ref=JOSE10&utm_source=instagram')
    capturePromoterRef('?ref=JOSE10&utm_source=instagram', 'copa-2027')

    expect(promoterRefFor('copa-2027')).toBe('JOSE10')
    expect(promoterRefFor('fd-tourney')).toBeNull()
    expect(currentAttribution()).not.toHaveProperty('ref')
    const apiClient = { post: vi.fn().mockResolvedValue({}) }
    await trackFunnel(apiClient, 1, 'event_view')
    expect(apiClient.post.mock.calls[0][1]).not.toHaveProperty('ref')
  })

  it('keeps each event\'s ref when the buyer opens a second event with its own ref', () => {
    capturePromoterRef('?ref=JOSE10', 'copa')
    capturePromoterRef('?ref=OTHER', 'tourney')

    expect(promoterRefFor('copa')).toBe('JOSE10')
    expect(promoterRefFor('tourney')).toBe('OTHER')
    capturePromoterRef('?ref=MARIA5', 'copa')
    expect(promoterRefFor('copa')).toBe('MARIA5')
    expect(promoterRefFor('tourney')).toBe('OTHER')
  })

  it('reads a ref saved in the earlier single-event format and drops expired refs', () => {
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ code: 'JOSE10', event_slug: 'copa', captured_at: new Date().toISOString() }))
    expect(promoterRefFor('copa')).toBe('JOSE10')
    capturePromoterRef('?ref=OTHER', 'tourney')
    expect(promoterRefFor('copa')).toBe('JOSE10')

    const old = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ copa: { code: 'JOSE10', captured_at: old } }))
    expect(promoterRefFor('copa')).toBeNull()
  })

  it('ignores malformed refs and builds the checkout query string', () => {
    capturePromoterRef('?ref=%3Cscript%3E', 'copa-2027')
    expect(promoterRefFor('copa-2027')).toBeNull()
    expect(checkoutCarrySearch({ code: 'VIP', ref: 'JOSE10' })).toBe('?code=VIP&ref=JOSE10')
    expect(checkoutCarrySearch({})).toBe('')
  })
})
