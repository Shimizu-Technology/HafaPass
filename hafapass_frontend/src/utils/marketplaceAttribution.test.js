import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  anonymousId,
  capturePromoterRef,
  captureQueryAttribution,
  checkoutCarrySearch,
  confirmApiEventIdentity,
  createPartnerRefCarry,
  createPartnerRefHandoff,
  currentAttribution,
  getConfirmedApiEventIdentity,
  hasAnyFreshPromoterRef,
  isExpiredPartnerRefCarry,
  isValidPartnerRefCarry,
  parsePromoterRef,
  promoterRefFor,
  registerPartnerRefOperation,
  resetMemoryAttribution,
  resolvePartnerNavigation,
  resolvePartnerRefHandoff,
  resolvePromoterRef,
  saveValidatedPromoterRef,
  trackFunnel,
  validationMatchesTarget,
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
    expect(invalidOutcome).toMatchObject({ status: 'invalid', ref: 'BOGUS', code: null, eventId: 9, eventSlug: 'copa' })
    expect(promoterRefFor('copa', 9)).toBe('JOSE10')
    expect(resolvePromoterRef('?ref=BOGUS', 'copa', 9, invalidOutcome)).toBe('JOSE10')

    // Untagged visit preserves accepted attribution.
    const untaggedOutcome = await capturePromoterRef('', 'copa', { eventId: 9, apiClient })
    expect(untaggedOutcome).toMatchObject({ status: 'none', ref: null, code: null, eventId: 9, eventSlug: 'copa' })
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
    expect(waitingRoomCarrySearch('?code=VIP&code=OTHER&ref=BAD&keep=1', { ref: 'TUMON10' })).toBe('?code=VIP&ref=TUMON10&keep=1')
  })

  it('keeps one valid first referral and drops a malformed first referral without using later values', () => {
    expect(waitingRoomCarrySearch('?code=VIP&code=SECOND&ref=FIRST&ref=SECOND')).toBe('?code=VIP&ref=FIRST')
    expect(waitingRoomCarrySearch('?code=VIP&code=SECOND&ref=%21BAD&ref=SECOND')).toBe('?code=VIP')
  })

  it('ignores non-string referral codes from historical storage', () => {
    const capturedAt = new Date().toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 987, captured_at: capturedAt },
      copa: { code: ['WRONG'], captured_at: capturedAt },
    }))
    expect(promoterRefFor('copa', 9)).toBeNull()
  })

  it('drops a stale cached referral when there is no current valid credit', () => {
    const expiredAt = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString()
    const stale = { status: 'valid', stale: true, ref: 'OLD', code: 'NEWER', eventId: 9, capturedAt: expiredAt }
    expect(resolvePromoterRef('?ref=OLD', 'copa', 9, stale)).toBeNull()
  })

  it('does not renew an internal referral when the page reloads without its in-memory operation', async () => {
    const operation = registerPartnerRefOperation({
      ref: 'OLD',
      eventId: 9,
      eventSlug: 'copa',
      promise: Promise.resolve({ eventId: 9, status: 'valid', ref: 'OLD', code: 'OLD' }),
    })
    const handoff = createPartnerRefHandoff({ id: operation.id, ref: 'OLD', eventId: 9, slug: 'copa' })
    resetMemoryAttribution()
    const apiClient = { post: vi.fn().mockResolvedValue({ data: { valid: true, event_id: 9 } }) }
    const search = '?code=VIP&ref=OLD'
    const target = { eventId: 9, slug: 'copa' }

    expect(resolvePartnerNavigation(search, { slug: 'copa' }, null, { handoff }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })
    const outcome = await capturePromoterRef(search, 'copa', { eventId: 9, apiClient, handoff })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(resolvePromoterRef(search, target, null, outcome)).toBeNull()
    await capturePromoterRef(search, 'copa', { eventId: 9, apiClient })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('ignores malformed refs and builds empty search cleanly', async () => {
    const apiClient = { post: vi.fn() }
    await capturePromoterRef('?ref=%3Cscript%3E', 'copa-2027', { eventId: 9, apiClient })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(promoterRefFor('copa-2027', 9)).toBeNull()
    expect(checkoutCarrySearch({})).toBe('')
  })

  it('only rejects when the endpoint explicitly returns valid: false, preserving URL carry on old-API 404, blank, or network responses', async () => {
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })

    // Blank response (no explicit valid boolean) -> unavailable, preserves URL carry and does not overwrite storage
    const blankOutcome = await capturePromoterRef('?ref=CLASS98', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockResolvedValue({ data: {} }) },
    })
    expect(blankOutcome.status).toBe('unavailable')
    expect(resolvePromoterRef('?ref=CLASS98', 'copa', 9, blankOutcome)).toBe('CLASS98')
    expect(promoterRefFor('copa', 9)).toBe('PRIOR')

    // Old API missing-route 404 without valid: false -> unavailable, preserves URL carry
    const oldApi404 = await capturePromoterRef('?ref=CLASS98', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue({ response: { status: 404, data: { error: 'Not Found' } } }) },
    })
    expect(oldApi404.status).toBe('unavailable')
    expect(resolvePromoterRef('?ref=CLASS98', 'copa', 9, oldApi404)).toBe('CLASS98')

    // Network error / 503 -> unavailable, preserves existing prior same-event credit ahead of failed candidate
    const networkErr = await capturePromoterRef('?ref=CLASS98', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue(new Error('Network Error')) },
    })
    expect(networkErr.status).toBe('unavailable')
    expect(resolvePromoterRef('?ref=CLASS98', 'copa', 9, networkErr)).toBe('PRIOR')
    expect(resolvePartnerNavigation('?ref=CLASS98', { slug: 'copa', eventId: 9 }, networkErr, { eventId: 9 }))
      .toEqual({ ref: 'CLASS98', dropInvalidRef: false, carry: null })

    const server503 = await capturePromoterRef('?ref=CLASS98', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue({ response: { status: 503, data: { error: 'Service Unavailable' } } }) },
    })
    expect(server503.status).toBe('unavailable')
    expect(resolvePromoterRef('?ref=CLASS98', 'copa', 9, server503)).toBe('PRIOR')
    // Without prior same-event credit, transport/5xx still preserves candidate for /orders
    expect(resolvePromoterRef('?ref=CLASS98', 'other-event', 10, { ...server503, eventId: 10, eventSlug: 'other-event', requestedSlug: 'other-event' })).toBe('CLASS98')

    // Explicit valid: false (422 or 404) -> invalid, falls back to prior credit
    const explicit422 = await capturePromoterRef('?ref=BAD', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue({ response: { status: 422, data: { valid: false } } }) },
    })
    expect(explicit422.status).toBe('invalid')
    expect(resolvePromoterRef('?ref=BAD', 'copa', 9, explicit422)).toBe('PRIOR')

    const explicit404 = await capturePromoterRef('?ref=BAD', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue({ response: { status: 404, data: { valid: false } } }) },
    })
    expect(explicit404.status).toBe('invalid')
    expect(resolvePromoterRef('?ref=BAD', 'copa', 9, explicit404)).toBe('PRIOR')
  })

  it('preserves valid partner codes longer than 40 characters across parse, validation, storage, and carry', async () => {
    const longCode = `PARTNER_${'A'.repeat(45)}`
    const query = checkoutCarrySearch({ code: 'VIP', ref: longCode })
    expect(parsePromoterRef(query)).toBe(longCode)

    const apiClient = {
      post: vi.fn().mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: longCode, recorded: true },
      }),
    }
    const outcome = await capturePromoterRef(query, 'copa', { eventId: 9, apiClient })
    expect(outcome).toMatchObject({ status: 'valid', code: longCode })
    expect(promoterRefFor('copa', 9)).toBe(longCode)
    expect(resolvePromoterRef(query, 'copa', 9, outcome)).toBe(longCode)
  })

  it('lets the latest genuinely accepted landing win when an older async response resolves last, and prefers memory over stale storage on write failure', async () => {
    let finishOld
    const apiClient = {
      post: vi.fn((_url, body) => (body.referral_code === 'OLDER'
        ? new Promise(resolve => { finishOld = resolve })
        : Promise.resolve({ data: { valid: true, event_id: 19, event_slug: 'summer', referral_code: body.referral_code } }))),
    }

    const oldPromise = capturePromoterRef('?ref=OLDER', 'summer', { eventId: 19, apiClient })
    await capturePromoterRef('?ref=NEWER', 'summer', { eventId: 19, apiClient })
    finishOld({ data: { valid: true, event_id: 19, event_slug: 'summer', referral_code: 'OLDER' } })
    const oldOutcome = await oldPromise

    expect(oldOutcome.stale).toBe(true)
    expect(promoterRefFor('summer', 19)).toBe('NEWER')

    // Now block localStorage writes while reads still return OLDER/NEWER
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new DOMException('Blocked', 'QuotaExceededError') })
    await capturePromoterRef('?ref=NEWEST', 'summer', { eventId: 19, apiClient })
    expect(promoterRefFor('summer', 19)).toBe('NEWEST')
  })

  it('retains prior credit while a new URL candidate is pending and scopes validation outcomes to event plus candidate', () => {
    saveValidatedPromoterRef({ eventId: 19, slug: 'summer', code: 'ORIGINAL' })

    // Pending (no settled validation yet) retains ORIGINAL
    expect(resolvePromoterRef('?code=VIP&ref=WRONG', 'summer', 19)).toBe('ORIGINAL')
    expect(resolvePromoterRef('?code=VIP&ref=WRONG', 'summer', 19, { status: 'pending', ref: 'WRONG', eventId: 19 })).toBe('ORIGINAL')

    // Validation from another event with the same ref string is never trusted
    const otherEventValid = { status: 'valid', ref: 'WRONG', code: 'WRONG', eventId: 20, eventSlug: 'other' }
    expect(validationMatchesTarget(otherEventValid, { slug: 'summer', eventId: 19 }, 'WRONG')).toBe(false)
    expect(resolvePromoterRef('?ref=WRONG', 'summer', 19, otherEventValid)).toBe('ORIGINAL')
  })

  it('distinguishes verified same-event passive carry from explicit landings and refuses wrong-event, forged, or stale carry', async () => {
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    const day31 = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ summer: { code: 'ORIGINAL', captured_at: day29 } }))

    const carry = createPartnerRefCarry({ eventId: 19, slug: 'summer', ref: 'ORIGINAL', capturedAt: day29, validated: true })
    expect(isValidPartnerRefCarry(carry, { eventId: 19, slug: 'summer', ref: 'ORIGINAL' })).toBe(true)
    expect(isValidPartnerRefCarry(carry, { eventId: 20, slug: 'summer', ref: 'ORIGINAL' })).toBe(false)
    expect(isValidPartnerRefCarry({ ...carry, capturedAt: day31 }, { eventId: 19, slug: 'summer', ref: 'ORIGINAL' })).toBe(false)
    expect(isValidPartnerRefCarry({ ...carry, validated: false }, { eventId: 19, slug: 'summer', ref: 'ORIGINAL' })).toBe(false)
    // Forged router carry for a ref not backed by trusted storage/memory is rejected
    const forgedCarry = createPartnerRefCarry({ eventId: 19, slug: 'summer', ref: 'FORGED', validated: true })
    expect(isValidPartnerRefCarry(forgedCarry, { eventId: 19, slug: 'summer', ref: 'FORGED' })).toBe(false)

    const apiClient = { post: vi.fn() }
    const carriedOutcome = await capturePromoterRef('?code=VIP&ref=ORIGINAL', 'summer', {
      eventId: 19,
      carried: carry,
      apiClient,
    })
    expect(carriedOutcome).toMatchObject({ status: 'valid', carried: true, code: 'ORIGINAL', capturedAt: day29 })
    expect(apiClient.post).not.toHaveBeenCalled()
    // Original day-29 timestamp was not refreshed in localStorage
    expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref')).summer.captured_at).toBe(day29)

    // Forged carry with a fresh timestamp never extends a day-29 stored entry's expiry
    const forgedFreshTimestamp = createPartnerRefCarry({ eventId: 19, slug: 'summer', ref: 'ORIGINAL', validated: true })
    const keptExpiry = await capturePromoterRef('?ref=ORIGINAL', 'summer', {
      eventId: 19,
      carried: forgedFreshTimestamp,
      apiClient,
    })
    expect(keptExpiry.capturedAt).toBe(day29)
    expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref')).summer.captured_at).toBe(day29)
  })

  it('rejects forged router carry when a newer valid partner replaced an older valid partner', async () => {
    const apiClient = {
      post: vi.fn((_path, body) => Promise.resolve({
        data: { valid: true, event_id: 19, event_slug: 'summer', referral_code: body.referral_code },
      })),
    }
    await capturePromoterRef('?ref=OLDER_VALID', 'summer', { eventId: 19, apiClient })
    await capturePromoterRef('?ref=NEWER_VALID', 'summer', { eventId: 19, apiClient })
    expect(apiClient.post).toHaveBeenCalledTimes(2)

    const current = JSON.parse(localStorage.getItem('hafapass_promoter_ref'))['event:19']
    const forgedAt = new Date(Date.parse(current.captured_at) + 1).toISOString()
    const forgedOlderCarry = createPartnerRefCarry({ eventId: 19, slug: 'summer', ref: 'OLDER_VALID', capturedAt: forgedAt })
    expect(isValidPartnerRefCarry(forgedOlderCarry, { eventId: 19, slug: 'summer', ref: 'OLDER_VALID' })).toBe(false)

    // A later timestamp claimed by router state still requires validation.
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: { valid: false } } })
    const outcome = await capturePromoterRef('?ref=OLDER_VALID', 'summer', {
      eventId: 19,
      carried: forgedOlderCarry,
      apiClient,
    })
    expect(apiClient.post).toHaveBeenCalledTimes(3)
    expect(outcome.status).toBe('invalid')
    expect(resolvePromoterRef('?ref=OLDER_VALID', 'summer', 19, outcome)).toBe('NEWER_VALID')
  })

  it('preserves explicit original ref on bare 422 without valid:false', async () => {
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })
    const bare422 = await capturePromoterRef('?ref=CLASS98', 'copa', {
      eventId: 9,
      apiClient: { post: vi.fn().mockRejectedValue({ response: { status: 422, data: { error: 'Unprocessable' } } }) },
    })
    expect(bare422.status).toBe('unavailable')
    expect(resolvePromoterRef('?ref=CLASS98', 'copa', 9, bare422)).toBe('CLASS98')
    expect(promoterRefFor('copa', 9)).toBe('PRIOR')
  })

  it('preserves unexpired entries in both legacy shapes across retired-slug resolution without refreshing dates or leaking across events', () => {
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    const legacyEntry = { code: 'LEGACY', captured_at: day29 }

    for (const shape of [{ summer: legacyEntry }, { event_slug: 'summer', ...legacyEntry }]) {
      resetMemoryAttribution()
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify(shape))

      // Direct read on renamed event with server previous_slugs mapping
      expect(promoterRefFor({ slug: 'summer-new', eventId: 19, previousSlugs: ['summer'] })).toBe('LEGACY')
      // Verifiable alias cached for same event ID
      expect(promoterRefFor('summer-new', 19)).toBe('LEGACY')
      // Different event ID must never read the legacy entry
      expect(promoterRefFor('summer-new', 20)).toBeNull()
      // Original timestamp remains untouched in localStorage
      const raw = JSON.parse(localStorage.getItem('hafapass_promoter_ref'))
      expect(raw.captured_at || raw.summer.captured_at).toBe(day29)
    }
  })

  it('reads historical attribution only for an exact server-provided slug', () => {
    const capturedAt = new Date().toISOString()
    const renamed = { slug: 'partner-current', eventId: 19, previousSlugs: ['Partner-Original'] }
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'partner-original': { code: 'OTHER_EVENT', captured_at: capturedAt },
    }))
    expect(promoterRefFor(renamed)).toBeNull()

    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'Partner-Original': { code: 'SAME_EVENT', captured_at: capturedAt },
    }))
    expect(promoterRefFor(renamed)).toBe('SAME_EVENT')
  })

  it('preserves API-confirmed retired-slug aliases across resolvePartnerNavigation and resolvePromoterRef when valid:false lacks event_id', async () => {
    const capturedAt = new Date().toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'Copa-Old': { code: 'PRIOR_EXACT', captured_at: capturedAt },
      'copa-old': { code: 'WRONG_CASE', captured_at: capturedAt },
    }))

    // Explicit valid:false from /partner_landings at retired slug lacks event_id and event_slug.
    const invalidOutcome = await capturePromoterRef('?code=VIP&ref=INVALID', 'Copa-Old', {
      eventId: null,
      apiClient: {
        post: vi.fn().mockRejectedValue({
          response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } },
        }),
      },
    })
    expect(invalidOutcome).toMatchObject({ status: 'invalid', ref: 'INVALID', eventId: null, eventSlug: 'Copa-Old', requestedSlug: 'Copa-Old' })

    const apiConfirmedTarget = {
      slug: 'copa-2027',
      eventId: 9,
      previousSlugs: ['Copa-Old'],
      redirectedFrom: 'Copa-Old',
    }
    // Case mismatch must not match the retired slug alias before exact-case aliases are recorded.
    const wrongCaseTarget = { slug: 'copa-2027', eventId: 9, previousSlugs: ['copa-old'], redirectedFrom: 'copa-old' }
    expect(validationMatchesTarget(invalidOutcome, wrongCaseTarget, 'INVALID')).toBe(false)

    const nav = resolvePartnerNavigation('?code=VIP&ref=INVALID', apiConfirmedTarget, invalidOutcome, { eventId: 9 })
    expect(nav).toEqual({ ref: null, dropInvalidRef: true, carry: null })
    expect(resolvePromoterRef('?code=VIP&ref=INVALID', apiConfirmedTarget, 9, invalidOutcome)).toBe('PRIOR_EXACT')
  })

  it('tracks API-confirmed event identities by exact-case slug and reports fresh stored or in-memory referrals', () => {
    expect(getConfirmedApiEventIdentity('copa-2027')).toBeNull()
    expect(hasAnyFreshPromoterRef()).toBe(false)

    const confirmed = confirmApiEventIdentity({
      id: 9,
      slug: 'copa-2027',
      previous_slugs: ['Copa-Old'],
      redirected_from: 'Copa-Old',
    })
    expect(confirmed).toEqual({
      eventId: 9,
      slug: 'copa-2027',
      previousSlugs: ['Copa-Old'],
      redirectedFrom: 'Copa-Old',
    })
    expect(getConfirmedApiEventIdentity('copa-2027')).toEqual(confirmed)
    expect(getConfirmedApiEventIdentity('Copa-Old')).toEqual(confirmed)
    expect(getConfirmedApiEventIdentity('copa-old')).toBeNull()

    const day31 = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ 'event:9': { code: 'OLD', event_id: 9, captured_at: day31 } }))
    expect(hasAnyFreshPromoterRef()).toBe(false)
    expect(isExpiredPartnerRefCarry({ eventId: 9, slug: 'copa-2027', ref: 'OLD', capturedAt: day31, validated: true }, confirmed, 'OLD')).toBe(true)

    saveValidatedPromoterRef({ eventId: 9, slug: 'copa-2027', code: 'ACTIVE' })
    expect(hasAnyFreshPromoterRef()).toBe(true)

    resetMemoryAttribution()
    expect(getConfirmedApiEventIdentity('copa-2027')).toBeNull()
  })

  it('treats an expired day-31 internal carry as expired without posting a new landing or attributing the expired ref', async () => {
    const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockReturnValue(nowMs)
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'OLD_PARTNER', event_id: 9, captured_at: day31 },
    }))

    const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD_PARTNER', capturedAt: day31, validated: true }
    const apiClient = {
      post: vi.fn().mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD_PARTNER', recorded: true },
      }),
    }

    const expiredOutcome = await capturePromoterRef('?code=VIP&ref=OLD_PARTNER', 'copa', {
      eventId: 9,
      carried: oldCarry,
      apiClient,
    })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(expiredOutcome).toMatchObject({ status: 'expired', carried: true, ref: 'OLD_PARTNER', code: null, eventId: 9 })
    expect(resolvePromoterRef('?code=VIP&ref=OLD_PARTNER', 'copa', 9, expiredOutcome)).toBeNull()
    expect(resolvePartnerNavigation('?code=VIP&ref=OLD_PARTNER', { slug: 'copa', eventId: 9 }, expiredOutcome, { eventId: 9, carried: oldCarry }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })
    // Even before validation settles (e.g. immediate admission), resolvePartnerNavigation drops the expired carry.
    expect(resolvePartnerNavigation('?code=VIP&ref=OLD_PARTNER', { slug: 'copa', eventId: 9 }, null, { eventId: 9, carried: oldCarry }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })

    // A genuine new external URL landing (no carried state) on day 31 still validates normally.
    const freshExternal = await capturePromoterRef('?ref=OLD_PARTNER', 'copa', {
      eventId: 9,
      carried: null,
      apiClient,
    })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(freshExternal).toMatchObject({ status: 'valid', code: 'OLD_PARTNER', eventId: 9 })
    expect(resolvePromoterRef('?ref=OLD_PARTNER', 'copa', 9, freshExternal)).toBe('OLD_PARTNER')
  })

  it('drops a day-31 expired internal carry when eventId is unresolved without posting a landing or suppressing unrelated external arrivals', async () => {
    const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    vi.spyOn(Date, 'now').mockReturnValue(nowMs)
    const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
    const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD', capturedAt: day31, validated: true }
    const apiClient = {
      post: vi.fn().mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true },
      }),
    }

    // Matching slug carry with unresolved eventId (e.g. outgoing API disabled {status:'disabled', slug:'copa'})
    expect(isExpiredPartnerRefCarry(oldCarry, { slug: 'copa', eventId: null }, 'OLD')).toBe(true)
    expect(resolvePartnerNavigation('?code=VIP&ref=OLD', { slug: 'copa', eventId: null }, null, { eventId: null, carried: oldCarry }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })

    const outcome = await capturePromoterRef('?code=VIP&ref=OLD', 'copa', {
      eventId: null,
      carried: oldCarry,
      apiClient,
    })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(outcome).toMatchObject({ status: 'expired', carried: true, ref: 'OLD', code: null })
    expect(resolvePromoterRef('?code=VIP&ref=OLD', { slug: 'copa', eventId: null }, null, outcome)).toBeNull()

    // Unrelated event slug carry must NOT suppress genuine arrival on another event
    expect(isExpiredPartnerRefCarry(oldCarry, { slug: 'other-event', eventId: null }, 'OLD')).toBe(false)
    const externalOutcome = await capturePromoterRef('?code=VIP&ref=OLD', 'other-event', {
      eventId: null,
      carried: oldCarry,
      apiClient,
    })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(externalOutcome).toMatchObject({ status: 'valid', code: 'OLD' })
  })

  it.each([
    ['newer', 5 * 60 * 1000],
    ['same-millisecond', 0],
  ])('preserves %s cross-tab credit after a settled referral handoff', async (_scenario, offset) => {
    const capturedAt = new Date(Date.now() - 10 * 60 * 1000).toISOString()
    const currentAt = new Date(Date.parse(capturedAt) + offset).toISOString()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'TAB1_OLD', capturedAt })
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'TAB2_NEWER', event_id: 9, captured_at: currentAt },
    }))
    const oldCarry = createPartnerRefCarry({ eventId: 9, slug: 'copa', ref: 'TAB1_OLD', capturedAt, validated: true })
    const apiClient = { post: vi.fn().mockResolvedValue({ data: { valid: true, event_id: 9 } }) }

    const outcome = await capturePromoterRef('?ref=TAB1_OLD', 'copa', {
      eventId: 9,
      carried: oldCarry,
      apiClient,
    })
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(outcome).toMatchObject({ status: 'superseded', carried: true, ref: 'TAB1_OLD', code: null })
    expect(resolvePromoterRef('?ref=TAB1_OLD', 'copa', 9, outcome)).toBe('TAB2_NEWER')
    expect(resolvePartnerNavigation('?code=VIP&ref=TAB1_OLD', { slug: 'copa', eventId: 9 }, outcome, { eventId: 9, carried: oldCarry }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })
    expect(resolvePartnerNavigation('?code=VIP&ref=TAB1_OLD', { slug: 'copa', eventId: 9 }, null, { eventId: 9, carried: oldCarry }))
      .toEqual({ ref: null, dropInvalidRef: true, carry: null })
  })

  it('prevents an older in-flight landing from overwriting newer cross-tab credit and resolves deterministically in both request-start-versus-store orders', async () => {
    let nowMs = Date.parse('2026-12-04T10:00:00.000Z')
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    try {
      const t1 = new Date(nowMs).toISOString()
      const t5Ms = nowMs + 5_000
      const t5 = new Date(t5Ms).toISOString()
      const t6Ms = nowMs + 6_000

      // Order 1: store time (T5) is newer than request-start time (T1)
      let finishTab1Old
      const apiClient = {
        post: vi.fn((_path, body) => {
          if (body.referral_code === 'TAB1_OLD') return new Promise(resolve => { finishTab1Old = resolve })
          return Promise.resolve({
            data: { valid: true, event_id: body.event_id, event_slug: 'copa', referral_code: body.referral_code, recorded: true },
          })
        }),
      }

      // Unrelated event credit must remain untouched
      saveValidatedPromoterRef({ eventId: 10, slug: 'other', code: 'OTHER_EVT', capturedAt: t1 })

      const tab1Promise = capturePromoterRef('?ref=TAB1_OLD', 'copa', { eventId: 9, apiClient })

      // Another tab validates TAB2_NEWER at T5 > T1 and writes to shared attribution storage
      nowMs = t5Ms
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        ...JSON.parse(localStorage.getItem('hafapass_promoter_ref') || '{}'),
        'event:9': { code: 'TAB2_NEWER', event_id: 9, captured_at: t5 },
      }))

      // TAB1_OLD settles at T6 with valid:true
      nowMs = t6Ms
      finishTab1Old({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TAB1_OLD', recorded: true } })
      const tab1Outcome = await tab1Promise

      expect(tab1Outcome).toMatchObject({
        status: 'valid',
        ref: 'TAB1_OLD',
        code: 'TAB2_NEWER',
        eventId: 9,
        capturedAt: t5,
        stale: true,
      })
      const storedAfterTab1 = JSON.parse(localStorage.getItem('hafapass_promoter_ref'))
      expect(storedAfterTab1['event:9']).toEqual({ code: 'TAB2_NEWER', event_id: 9, captured_at: t5 })
      expect(storedAfterTab1['event:10']).toEqual({ code: 'OTHER_EVT', event_id: 10, captured_at: t1 })
      expect(promoterRefFor('copa', 9)).toBe('TAB2_NEWER')
      expect(resolvePromoterRef('?ref=TAB1_OLD', 'copa', 9, tab1Outcome)).toBe('TAB2_NEWER')
      expect(resolvePartnerNavigation('?code=VIP&ref=TAB1_OLD', { slug: 'copa', eventId: 9 }, tab1Outcome, { eventId: 9 }))
        .toEqual({ ref: null, dropInvalidRef: true, carry: null })

      // Order 2: request-start time (T10) is newer than cross-tab store time (T8 written while T10 is in flight)
      resetMemoryAttribution()
      localStorage.clear()
      const t8Ms = t6Ms + 2_000
      const t8 = new Date(t8Ms).toISOString()
      const t10Ms = t6Ms + 4_000
      const t10 = new Date(t10Ms).toISOString()
      const t12Ms = t6Ms + 6_000

      let finishTab1Newer
      const apiClient2 = {
        post: vi.fn(() => new Promise(resolve => { finishTab1Newer = resolve })),
      }

      nowMs = t10Ms
      const tab1NewerPromise = capturePromoterRef('?ref=TAB1_NEWER', 'copa', { eventId: 9, apiClient: apiClient2 })

      // Another tab writes an earlier-arrived credit (T8 < T10) while TAB1_NEWER is still in flight
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'TAB2_OLDER', event_id: 9, captured_at: t8 },
      }))

      // TAB1_NEWER settles at T12; it must win and keep its exact T10 request-start timestamp
      nowMs = t12Ms
      finishTab1Newer({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TAB1_NEWER', recorded: true } })
      const newerOutcome = await tab1NewerPromise

      expect(newerOutcome).toMatchObject({
        status: 'valid',
        ref: 'TAB1_NEWER',
        code: 'TAB1_NEWER',
        eventId: 9,
        capturedAt: t10,
      })
      expect(newerOutcome.stale).toBeUndefined()
      expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
        code: 'TAB1_NEWER',
        event_id: 9,
        captured_at: t10,
      })
      expect(promoterRefFor('copa', 9)).toBe('TAB1_NEWER')
      expect(resolvePromoterRef('?ref=TAB1_NEWER', 'copa', 9, newerOutcome)).toBe('TAB1_NEWER')

      // Blocked storage writes while read returns a strictly newer cross-tab entry still respects the newer credit
      const t15Ms = t12Ms + 3_000
      const t20Ms = t12Ms + 8_000
      const t20 = new Date(t20Ms).toISOString()
      let finishBlockedOld
      const apiClient3 = {
        post: vi.fn(() => new Promise(resolve => { finishBlockedOld = resolve })),
      }
      nowMs = t15Ms
      const blockedOldPromise = capturePromoterRef('?ref=BLOCKED_OLD', 'copa', { eventId: 9, apiClient: apiClient3 })
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'TAB2_LATEST', event_id: 9, captured_at: t20 },
      }))
      const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
        throw new DOMException('Blocked', 'QuotaExceededError')
      })
      nowMs = t20Ms + 1_000
      finishBlockedOld({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'BLOCKED_OLD', recorded: true } })
      const blockedOutcome = await blockedOldPromise
      expect(blockedOutcome).toMatchObject({ status: 'valid', ref: 'BLOCKED_OLD', code: 'TAB2_LATEST', capturedAt: t20, stale: true })
      expect(promoterRefFor('copa', 9)).toBe('TAB2_LATEST')
      setItemSpy.mockRestore()
    } finally {
      dateSpy.mockRestore()
    }
  })

  it('preserves a different equal-millisecond cross-tab winner without blocking genuine fresh same-event references or same-tab sequence ordering', async () => {
    const fixedMs = Date.parse('2026-12-04T15:00:00.000Z')
    const fixedIso = new Date(fixedMs).toISOString()
    const dateSpy = vi.spyOn(Date, 'now').mockReturnValue(fixedMs)
    try {
      // 1. Cross-tab same-ms tie: OLD starts when storage is empty, Tab 2 persists NEWER at the exact same ms, OLD settles
      let finishOld
      const apiClient = {
        post: vi.fn((_path, body) => {
          if (body.referral_code === 'OLD') return new Promise(resolve => { finishOld = resolve })
          return Promise.resolve({
            data: { valid: true, event_id: body.event_id, event_slug: 'copa', referral_code: body.referral_code, recorded: true },
          })
        }),
      }
      const oldPromise = capturePromoterRef('?ref=OLD', 'copa', { eventId: 9, apiClient })

      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'NEWER', event_id: 9, captured_at: fixedIso },
      }))

      finishOld({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      const oldOutcome = await oldPromise

      expect(oldOutcome).toMatchObject({
        status: 'valid',
        ref: 'OLD',
        code: 'NEWER',
        eventId: 9,
        capturedAt: fixedIso,
        stale: true,
      })
      expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
        code: 'NEWER',
        event_id: 9,
        captured_at: fixedIso,
      })
      expect(promoterRefFor('copa', 9)).toBe('NEWER')
      expect(resolvePromoterRef('?ref=OLD', 'copa', 9, oldOutcome)).toBe('NEWER')
      expect(resolvePartnerNavigation('?code=VIP&ref=OLD', { slug: 'copa', eventId: 9 }, oldOutcome, { eventId: 9 }))
        .toEqual({ ref: null, dropInvalidRef: true, carry: null })

      // 2. Cross-tab same-ms tie when Tab 1 already had PRIOR@T in memory + localStorage before OLD started
      resetMemoryAttribution()
      localStorage.clear()
      saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR', capturedAt: fixedIso })
      let finishOldWithPrior
      const apiClientPrior = {
        post: vi.fn(() => new Promise(resolve => { finishOldWithPrior = resolve })),
      }
      const oldWithPriorPromise = capturePromoterRef('?ref=OLD', 'copa', { eventId: 9, apiClient: apiClientPrior })
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'NEWER', event_id: 9, captured_at: fixedIso },
      }))
      finishOldWithPrior({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      const oldWithPriorOutcome = await oldWithPriorPromise

      expect(oldWithPriorOutcome).toMatchObject({
        status: 'valid',
        ref: 'OLD',
        code: 'NEWER',
        capturedAt: fixedIso,
        stale: true,
      })
      expect(promoterRefFor('copa', 9)).toBe('NEWER')
      expect(resolvePromoterRef('?ref=OLD', 'copa', 9, oldWithPriorOutcome)).toBe('NEWER')

      // 3. Genuine fresh valid same-event reference arriving at the exact same millisecond after PRIOR@T already existed
      resetMemoryAttribution()
      localStorage.clear()
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'PRIOR', event_id: 9, captured_at: fixedIso },
      }))
      const freshOutcome = await capturePromoterRef('?ref=FRESH_VALID', 'copa', { eventId: 9, apiClient })
      expect(freshOutcome).toMatchObject({
        status: 'valid',
        ref: 'FRESH_VALID',
        code: 'FRESH_VALID',
        capturedAt: fixedIso,
      })
      expect(freshOutcome.stale).toBeUndefined()
      expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref'))['event:9']).toEqual({
        code: 'FRESH_VALID',
        event_id: 9,
        captured_at: fixedIso,
      })
      expect(promoterRefFor('copa', 9)).toBe('FRESH_VALID')
      expect(resolvePromoterRef('?ref=FRESH_VALID', 'copa', 9, freshOutcome)).toBe('FRESH_VALID')

      // 4. Same-tab concurrent requests at equal millisecond: FIRST settles first, then later SECOND settles and wins by sequence
      resetMemoryAttribution()
      localStorage.clear()
      let finishFirst
      let finishSecond
      const seqApi = {
        post: vi.fn((_path, body) => {
          if (body.referral_code === 'FIRST') return new Promise(resolve => { finishFirst = resolve })
          return new Promise(resolve => { finishSecond = resolve })
        }),
      }
      const firstPromise = capturePromoterRef('?ref=FIRST', 'copa', { eventId: 9, apiClient: seqApi })
      const secondPromise = capturePromoterRef('?ref=SECOND', 'copa', { eventId: 9, apiClient: seqApi })
      finishFirst({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'FIRST', recorded: true } })
      await firstPromise
      expect(promoterRefFor('copa', 9)).toBe('FIRST')

      finishSecond({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'SECOND', recorded: true } })
      const secondOutcome = await secondPromise
      expect(secondOutcome).toMatchObject({ status: 'valid', ref: 'SECOND', code: 'SECOND', capturedAt: fixedIso })
      expect(secondOutcome.stale).toBeUndefined()
      expect(promoterRefFor('copa', 9)).toBe('SECOND')
      expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref'))['event:9'].code).toBe('SECOND')

      // 5. Blocked storage writes while read sees an equal-ms cross-tab winner still honors NEWER
      resetMemoryAttribution()
      localStorage.clear()
      let finishBlockedTie
      const blockedTieApi = {
        post: vi.fn(() => new Promise(resolve => { finishBlockedTie = resolve })),
      }
      const blockedTiePromise = capturePromoterRef('?ref=BLOCKED_TIE_OLD', 'copa', { eventId: 9, apiClient: blockedTieApi })
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'TAB2_TIE_WINNER', event_id: 9, captured_at: fixedIso },
      }))
      const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
        throw new DOMException('Blocked', 'QuotaExceededError')
      })
      finishBlockedTie({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'BLOCKED_TIE_OLD', recorded: true } })
      const blockedTieOutcome = await blockedTiePromise
      expect(blockedTieOutcome).toMatchObject({
        status: 'valid',
        ref: 'BLOCKED_TIE_OLD',
        code: 'TAB2_TIE_WINNER',
        capturedAt: fixedIso,
        stale: true,
      })
      expect(promoterRefFor('copa', 9)).toBe('TAB2_TIE_WINNER')
      expect(resolvePromoterRef('?ref=BLOCKED_TIE_OLD', 'copa', 9, blockedTieOutcome)).toBe('TAB2_TIE_WINNER')
      setItemSpy.mockRestore()
    } finally {
      dateSpy.mockRestore()
    }
  })

  it('bounds registered partner handoff operations and enforces exact event, alias, ref, and runtime reset boundaries', async () => {
    confirmApiEventIdentity({ event_id: 9, slug: 'copa-2027', previous_slugs: ['Copa-Old'] })
    const pending = new Promise(() => {})
    const op = registerPartnerRefOperation({
      ref: 'OLD',
      eventId: null,
      eventSlug: 'Copa-Old',
      routeSlug: 'Copa-Old',
      promise: pending,
    })
    const token = createPartnerRefHandoff({ id: op.id, ref: 'OLD', eventId: null, slug: 'Copa-Old' })

    // Exact-case alias boundary matches Copa-Old -> event 9 (copa-2027), rejects wrong case, wrong event, and wrong ref
    expect(resolvePartnerRefHandoff(token, { slug: 'copa-2027', eventId: 9, previousSlugs: ['Copa-Old'] }, 'OLD')).toBe(op)
    expect(resolvePartnerRefHandoff(token, { slug: 'copa-other', eventId: 11, previousSlugs: ['copa-old'] }, 'OLD')).toBeNull()
    expect(resolvePartnerRefHandoff(token, { slug: 'copa-old', eventId: null }, 'OLD')).toBeNull()
    expect(resolvePartnerRefHandoff(token, { slug: 'other', eventId: 10 }, 'OLD')).toBeNull()
    expect(resolvePartnerRefHandoff(token, { slug: 'copa-2027', eventId: 9 }, 'DIFFERENT')).toBeNull()

    const newlyBound = createPartnerRefHandoff({ id: op.id, ref: 'OLD', eventId: 9, slug: 'Copa-Old' })
    expect(resolvePartnerRefHandoff(newlyBound, { slug: 'Copa-Old', eventId: 9 }, 'OLD')).toBe(op)
    expect(resolvePartnerRefHandoff(newlyBound, { slug: 'Copa-Old', eventId: 10 }, 'OLD')).toBeNull()

    // Event-ID-bound operation strictly rejects another event ID even if slug matches
    const idBound = registerPartnerRefOperation({
      ref: 'OLD',
      eventId: 9,
      eventSlug: 'copa-2027',
      promise: pending,
    })
    const idToken = createPartnerRefHandoff({ id: idBound.id, ref: 'OLD', eventId: 9, slug: 'copa-2027' })
    expect(resolvePartnerRefHandoff(idToken, { slug: 'copa-2027', eventId: 9 }, 'OLD')).toBe(idBound)
    expect(resolvePartnerRefHandoff(idToken, { slug: 'copa-2027', eventId: 999 }, 'OLD')).toBeNull()

    // Bounded registry evicts oldest operations past the 20-entry cap
    const extras = []
    for (let i = 0; i < 20; i += 1) {
      extras.push(registerPartnerRefOperation({ ref: `REF_${i}`, eventId: 100 + i, eventSlug: `evt-${i}`, promise: pending }))
    }
    expect(resolvePartnerRefHandoff(token, { slug: 'copa-2027', eventId: 9 }, 'OLD')).toBeNull()
    expect(resolvePartnerRefHandoff(idToken, { slug: 'copa-2027', eventId: 9 }, 'OLD')).toBeNull()
    const newest = extras[extras.length - 1]
    const newestToken = createPartnerRefHandoff({ id: newest.id, ref: newest.ref, eventId: newest.eventId, slug: newest.eventSlug })
    expect(resolvePartnerRefHandoff(newestToken, { slug: newest.eventSlug, eventId: newest.eventId }, newest.ref)).toBe(newest)

    // Runtime reset / reload invalidates previous handoff tokens
    resetMemoryAttribution()
    expect(resolvePartnerRefHandoff(newestToken, { slug: newest.eventSlug, eventId: newest.eventId }, newest.ref)).toBeNull()
  })
})
