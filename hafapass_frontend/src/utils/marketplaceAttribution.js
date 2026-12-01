const VISITOR_KEY = 'hafapass_anonymous_id'
const ATTRIBUTION_KEY = 'hafapass_attribution'

export function anonymousId() {
  let value = localStorage.getItem(VISITOR_KEY)
  if (!value) {
    value = crypto.randomUUID()
    localStorage.setItem(VISITOR_KEY, value)
  }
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
  localStorage.setItem(ATTRIBUTION_KEY, JSON.stringify({ ...next, captured_at: new Date().toISOString() }))
}

export function currentAttribution() {
  try {
    const stored = JSON.parse(localStorage.getItem(ATTRIBUTION_KEY) || 'null')
    if (!stored) return {}
    if (Date.now() - new Date(stored.captured_at).getTime() > 30 * 24 * 60 * 60 * 1000) return {}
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

// A promoter's ?ref= code belongs to one event, so refs are kept in one
// record keyed by event slug (apart from the campaign data posted with funnel
// events) and only offered back to checkout for that same event.
const PROMOTER_REF_KEY = 'hafapass_promoter_ref'
const PROMOTER_REF_FORMAT = /^[A-Za-z0-9_-]{1,40}$/
const PROMOTER_REF_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000
const PROMOTER_REF_MAX_EVENTS = 20

const freshPromoterRef = entry => entry && PROMOTER_REF_FORMAT.test(entry.code || '')
  && Date.now() - new Date(entry.captured_at).getTime() <= PROMOTER_REF_MAX_AGE_MS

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

export function capturePromoterRef(search, eventSlug) {
  const ref = new URLSearchParams(search).get('ref')?.trim()
  if (!eventSlug || !ref || !PROMOTER_REF_FORMAT.test(ref)) return
  try {
    const refs = { ...storedPromoterRefs(), [eventSlug]: { code: ref, captured_at: new Date().toISOString() } }
    const newest = Object.entries(refs)
      .sort(([, a], [, b]) => new Date(b.captured_at) - new Date(a.captured_at))
      .slice(0, PROMOTER_REF_MAX_EVENTS)
    localStorage.setItem(PROMOTER_REF_KEY, JSON.stringify(Object.fromEntries(newest)))
  } catch {
    // Storage can be unavailable (private mode); the ref still travels in the URL.
  }
}

export function promoterRefFor(eventSlug) {
  if (!eventSlug) return null
  return storedPromoterRefs()[eventSlug]?.code || null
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
