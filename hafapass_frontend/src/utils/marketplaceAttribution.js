const VISITOR_KEY = 'hafapass_anonymous_id'
const ATTRIBUTION_KEY = 'hafapass_attribution'
const VISITOR_ID_FORMAT = /^[A-Za-z0-9_-]{16,128}$/

let memoryAnonymousId = null
const memoryPromoterRefs = new Map()

function generateVisitorId() {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID()
  }
  return `visitor_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 14)}`
}

export function resetMemoryAttribution() {
  memoryAnonymousId = null
  memoryPromoterRefs.clear()
}

export function anonymousId() {
  let value = null
  try {
    const stored = localStorage.getItem(VISITOR_KEY)
    if (stored && VISITOR_ID_FORMAT.test(stored)) value = stored
  } catch {
    // Storage can be unavailable (private mode); fall back to session memory.
  }
  if (!value) {
    value = memoryAnonymousId || generateVisitorId()
    try {
      localStorage.setItem(VISITOR_KEY, value)
    } catch {
      // Keep the in-memory visitor ID when storage writes fail.
    }
  }
  memoryAnonymousId = value
  return value
}

export function saveAttribution(attribution) {
  const values = Object.fromEntries(Object.entries(attribution).filter(([, value]) => value))
  const next = { ...currentAttribution(), ...values }
  if (values.event_referral_code) delete next.distribution_code
  else if (values.distribution_code) delete next.event_referral_code
  else if (values.source || values.medium || values.campaign) {
    delete next.distribution_code
    delete next.event_referral_code
  }
  try {
    localStorage.setItem(ATTRIBUTION_KEY, JSON.stringify({ ...next, captured_at: new Date().toISOString() }))
  } catch {
    // Storage can be unavailable; attribution still rides on URL/query when present.
  }
}

export function currentAttribution() {
  try {
    const stored = JSON.parse(localStorage.getItem(ATTRIBUTION_KEY) || 'null')
    if (!stored) return {}
    const capturedAt = Date.parse(stored.captured_at)
    if (!Number.isFinite(capturedAt) || Date.now() - capturedAt > 30 * 24 * 60 * 60 * 1000) return {}
    return stored
  } catch {
    return {}
  }
}

export function captureQueryAttribution(search) {
  const params = new URLSearchParams(search)
  const values = {
    source: params.get('utm_source'), medium: params.get('utm_medium'), campaign: params.get('utm_campaign'),
    distribution_code: params.get('distribution_code'), event_referral_code: params.get('event_referral_code'),
  }
  if (Object.values(values).some(Boolean)) saveAttribution(values)
}

export function trackFunnel(apiClient, eventId, stage) {
  const attribution = currentAttribution()
  return apiClient.post('/marketplace_funnel_events', {
    event_id: eventId, stage, anonymous_id: anonymousId(), ...attribution,
  }).catch(() => {})
}

// A partner's ?ref= code belongs to one event. New validated attributions are
// keyed by server event ID (`event:<id>`), while historic slug-keyed shapes
// remain readable with their original 30-day capture timestamp.
const PROMOTER_REF_KEY = 'hafapass_promoter_ref'
const PROMOTER_REF_FORMAT = /^[A-Za-z0-9_-]{1,40}$/
const PROMOTER_REF_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000
const PROMOTER_REF_MAX_EVENTS = 20

const freshPromoterRef = entry => {
  if (!entry || typeof entry !== 'object' || !PROMOTER_REF_FORMAT.test(entry.code || '')) return false
  const capturedMs = Date.parse(entry.captured_at)
  return Number.isFinite(capturedMs) && Date.now() - capturedMs <= PROMOTER_REF_MAX_AGE_MS
}

export function parsePromoterRef(search) {
  const ref = new URLSearchParams(search || '').get('ref')?.trim()
  if (!ref || !PROMOTER_REF_FORMAT.test(ref)) return null
  return ref.toUpperCase()
}

function promoterEventKey(eventId) {
  if (eventId === null || eventId === undefined) return null
  const normalized = String(eventId).trim()
  return normalized ? `event:${normalized}` : null
}

function storedPromoterRefs() {
  try {
    const stored = JSON.parse(localStorage.getItem(PROMOTER_REF_KEY) || 'null')
    if (!stored || typeof stored !== 'object' || Array.isArray(stored)) return {}
    // Earlier builds kept a single { code, event_slug, captured_at } entry.
    const byEvent = typeof stored.event_slug === 'string'
      ? { [stored.event_slug]: { code: stored.code, captured_at: stored.captured_at } }
      : stored
    return Object.fromEntries(Object.entries(byEvent).filter(([, entry]) => freshPromoterRef(entry)))
  } catch {
    return {}
  }
}

export function saveValidatedPromoterRef({ eventId, slug, code, capturedAt = new Date().toISOString() }) {
  const normalizedCode = String(code || '').trim().toUpperCase()
  const key = promoterEventKey(eventId)
  if (!key || !PROMOTER_REF_FORMAT.test(normalizedCode)) return null

  const entry = {
    code: normalizedCode,
    event_id: Number.isFinite(Number(eventId)) ? Number(eventId) : eventId,
    captured_at: capturedAt,
  }
  memoryPromoterRefs.set(key, entry)

  try {
    const refs = { ...storedPromoterRefs() }
    if (slug && slug !== key) delete refs[slug]
    refs[key] = entry
    const newest = Object.entries(refs)
      .sort(([, a], [, b]) => Date.parse(b.captured_at) - Date.parse(a.captured_at))
      .slice(0, PROMOTER_REF_MAX_EVENTS)
    localStorage.setItem(PROMOTER_REF_KEY, JSON.stringify(Object.fromEntries(newest)))
  } catch {
    // Storage can be unavailable (private mode); the ref still travels in memory and URL.
  }
  return normalizedCode
}

export function capturePromoterRef(search, eventSlug, options = {}) {
  const { eventId = null, apiClient = null, onValidated = null } = options || {}
  const urlRef = parsePromoterRef(search)
  if (!urlRef) {
    const outcome = { status: 'none', ref: null, code: null }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }
  if (!apiClient || (eventId == null && !eventSlug)) {
    return Promise.resolve({ status: 'pending', ref: urlRef, code: null })
  }

  const payload = {
    referral_code: urlRef,
    anonymous_id: anonymousId(),
    ...(eventId != null ? { event_id: eventId } : { event_slug: eventSlug }),
  }

  return Promise.resolve(apiClient.post('/partner_landings', payload))
    .then(response => {
      const data = response?.data
      if (data?.valid === true) {
        const resolvedEventId = data.event_id ?? eventId
        const resolvedSlug = data.event_slug || eventSlug
        const canonicalCode = (data.referral_code || urlRef).trim().toUpperCase()
        if (resolvedEventId != null) {
          saveValidatedPromoterRef({ eventId: resolvedEventId, slug: resolvedSlug, code: canonicalCode })
        }
        const outcome = { status: 'valid', ref: urlRef, code: canonicalCode, eventId: resolvedEventId }
        onValidated?.(outcome)
        return outcome
      }
      const outcome = { status: 'invalid', ref: urlRef, code: null }
      onValidated?.(outcome)
      return outcome
    })
    .catch(error => {
      const status = error?.response?.status
      const outcome = status === 404 || status === 422
        ? { status: 'invalid', ref: urlRef, code: null }
        : { status: 'error', ref: urlRef, code: null }
      onValidated?.(outcome)
      return outcome
    })
}

export function promoterRefFor(eventSlugOrTarget, eventId = null) {
  const slug = typeof eventSlugOrTarget === 'object' && eventSlugOrTarget !== null
    ? eventSlugOrTarget.slug
    : eventSlugOrTarget
  const resolvedEventId = typeof eventSlugOrTarget === 'object' && eventSlugOrTarget !== null
    ? (eventSlugOrTarget.eventId ?? eventSlugOrTarget.id ?? null)
    : eventId

  const stored = storedPromoterRefs()
  const key = promoterEventKey(resolvedEventId)
  if (key) {
    if (stored[key]?.code) return stored[key].code.toUpperCase()
    const mem = memoryPromoterRefs.get(key)
    if (freshPromoterRef(mem)) return mem.code.toUpperCase()
  }
  if (slug && stored[slug]?.code) {
    return stored[slug].code.toUpperCase()
  }
  return null
}

export function resolvePromoterRef(search, eventSlug, eventId = null, validation = null) {
  const urlRef = parsePromoterRef(search)
  if (urlRef) {
    if (validation && validation.ref === urlRef) {
      if (validation.status === 'valid') return validation.code || urlRef
      if (validation.status === 'invalid') return promoterRefFor(eventSlug, eventId)
    }
    return urlRef
  }
  return promoterRefFor(eventSlug, eventId)
}

// New codes are at most 40 characters, but codes made before that limit can
// be longer and must still resolve from a link or the code box.
export const MAX_LOOKUP_CODE_LENGTH = 255

// The query string that carries a code and promoter ref from the event page
// to checkout (and through the waiting room).
export function checkoutCarrySearch({ code, ref }) {
  const params = new URLSearchParams()
  if (code) params.set('code', code)
  if (ref) params.set('ref', ref)
  return params.size ? `?${params}` : ''
}

// Preserves URL-only `code` and any unrelated parameters while carrying the
// validated/resolved partner `ref` across waiting-room redirects.
export function waitingRoomCarrySearch(search, { ref = null, dropInvalidRef = false } = {}) {
  const params = new URLSearchParams(search || '')
  if (ref) params.set('ref', ref)
  else if (dropInvalidRef) params.delete('ref')
  return params.size ? `?${params}` : ''
}
