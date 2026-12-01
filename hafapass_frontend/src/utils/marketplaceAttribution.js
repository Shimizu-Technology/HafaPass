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

// A promoter's ?ref= code belongs to one event, so it is kept per event slug
// (apart from the campaign data posted with funnel events) and only offered
// back to checkout for that same event.
const PROMOTER_REF_KEY = 'hafapass_promoter_ref'
const PROMOTER_REF_FORMAT = /^[A-Za-z0-9_-]{1,40}$/

export function capturePromoterRef(search, eventSlug) {
  const ref = new URLSearchParams(search).get('ref')?.trim()
  if (!eventSlug || !ref || !PROMOTER_REF_FORMAT.test(ref)) return
  try {
    localStorage.setItem(PROMOTER_REF_KEY, JSON.stringify({ code: ref, event_slug: eventSlug, captured_at: new Date().toISOString() }))
  } catch {
    // Storage can be unavailable (private mode); the ref still travels in the URL.
  }
}

export function promoterRefFor(eventSlug) {
  try {
    const stored = JSON.parse(localStorage.getItem(PROMOTER_REF_KEY) || 'null')
    if (!stored || stored.event_slug !== eventSlug || !PROMOTER_REF_FORMAT.test(stored.code || '')) return null
    if (Date.now() - new Date(stored.captured_at).getTime() > 30 * 24 * 60 * 60 * 1000) return null
    return stored.code
  } catch {
    return null
  }
}

// The query string that carries a code and promoter ref from the event page
// to checkout (and through the waiting room).
export function checkoutCarrySearch({ code, ref }) {
  const params = new URLSearchParams()
  if (code) params.set('code', code)
  if (ref) params.set('ref', ref)
  return params.size ? `?${params}` : ''
}
