const VISITOR_KEY = 'hafapass_anonymous_id'
const ATTRIBUTION_KEY = 'hafapass_attribution'
const VISITOR_ID_FORMAT = /^[A-Za-z0-9_-]{16,128}$/

let memoryAnonymousId = null
const memoryPromoterRefs = new Map()
const knownEventSlugs = new Map()
const confirmedEventIdentities = new Map()
let promoterCaptureSeq = 0
const latestAcceptedSeqByEvent = new Map()
const latestCaptureSeqByEvent = new Map()
const PARTNER_REF_HANDOFF_MAX_ENTRIES = 20
let partnerRefHandoffNonce = generateVisitorId()
let partnerRefHandoffSeq = 0
const partnerRefHandoffOperations = new Map()

function generateVisitorId() {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID()
  }
  return `visitor_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 14)}`
}

export function resetMemoryAttribution() {
  memoryAnonymousId = null
  memoryPromoterRefs.clear()
  knownEventSlugs.clear()
  confirmedEventIdentities.clear()
  promoterCaptureSeq = 0
  latestAcceptedSeqByEvent.clear()
  latestCaptureSeqByEvent.clear()
  partnerRefHandoffNonce = generateVisitorId()
  partnerRefHandoffSeq = 0
  partnerRefHandoffOperations.clear()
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
// Match Promoter model's accepted format (/\A[A-Z0-9_-]+\z/) without silently
// narrowing existing partner codes over 40 characters before server validation.
const PROMOTER_REF_FORMAT = /^[A-Za-z0-9_-]+$/
const PROMOTER_REF_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000
const PROMOTER_REF_MAX_EVENTS = 20

function normalizePromoterRef(value) {
  const ref = String(value || '').trim()
  if (!ref || !PROMOTER_REF_FORMAT.test(ref)) return null
  return ref.toUpperCase()
}

function isFreshTimestamp(timestamp) {
  const capturedMs = Date.parse(timestamp)
  return Number.isFinite(capturedMs) && Date.now() - capturedMs <= PROMOTER_REF_MAX_AGE_MS
}

const freshPromoterRef = entry => {
  if (typeof entry?.code !== 'string' || !PROMOTER_REF_FORMAT.test(entry.code)) return false
  return isFreshTimestamp(entry.captured_at)
}

export function parsePromoterRef(search) {
  return normalizePromoterRef(new URLSearchParams(search || '').get('ref'))
}

function promoterEventKey(eventId) {
  if (eventId === null || eventId === undefined) return null
  const normalized = String(eventId).trim()
  return normalized ? `event:${normalized}` : null
}

function collectAliasSlugs(slug, redirectedFrom = null, previousSlugs = null) {
  const aliases = [slug, redirectedFrom, ...(Array.isArray(previousSlugs) ? previousSlugs : [])]
  return [...new Set(aliases.filter(value => typeof value === 'string' && value.trim()))]
}

function recordEventSlugs(eventKey, slugs) {
  if (!eventKey || !slugs?.length) return
  let known = knownEventSlugs.get(eventKey)
  if (!known) {
    known = new Set()
    knownEventSlugs.set(eventKey, known)
  }
  for (const s of slugs) known.add(s)
}

function normalizePromoterTarget(eventSlugOrTarget, eventId = null) {
  if (typeof eventSlugOrTarget === 'object' && eventSlugOrTarget !== null) {
    const slug = typeof eventSlugOrTarget.slug === 'string' && eventSlugOrTarget.slug.trim()
      ? eventSlugOrTarget.slug.trim()
      : null
    const resolvedEventId = eventSlugOrTarget.eventId ?? eventSlugOrTarget.id ?? eventId ?? null
    const aliases = collectAliasSlugs(
      slug,
      eventSlugOrTarget.redirectedFrom ?? eventSlugOrTarget.redirected_from,
      [
        ...(Array.isArray(eventSlugOrTarget.previousSlugs) ? eventSlugOrTarget.previousSlugs : []),
        ...(Array.isArray(eventSlugOrTarget.previous_slugs) ? eventSlugOrTarget.previous_slugs : []),
        ...(Array.isArray(eventSlugOrTarget.aliases) ? eventSlugOrTarget.aliases : []),
      ],
    )
    return { slug, eventId: resolvedEventId, aliases }
  }
  const slug = typeof eventSlugOrTarget === 'string' && eventSlugOrTarget.trim()
    ? eventSlugOrTarget.trim()
    : null
  return { slug, eventId, aliases: collectAliasSlugs(slug) }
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

function persistedPromoterRefEntryFrom(stored, target) {
  if (!stored || typeof stored !== 'object') return null
  const key = promoterEventKey(target.eventId)
  const candidates = []
  if (key) {
    const storedIdEntry = stored[key]
    if (freshPromoterRef(storedIdEntry)) {
      candidates.push({ entry: storedIdEntry, capturedMs: Date.parse(storedIdEntry.captured_at), sourceRank: 1 })
    }
  }
  const lookupSlugs = new Set(target.aliases)
  if (key && knownEventSlugs.has(key)) {
    for (const knownSlug of knownEventSlugs.get(key)) lookupSlugs.add(knownSlug)
  }
  for (const candidateSlug of lookupSlugs) {
    const legacyEntry = stored[candidateSlug]
    if (freshPromoterRef(legacyEntry)) {
      candidates.push({ entry: legacyEntry, capturedMs: Date.parse(legacyEntry.captured_at), sourceRank: 0 })
    }
  }
  if (candidates.length === 0) return null
  candidates.sort((a, b) => (
    b.capturedMs - a.capturedMs
    || b.sourceRank - a.sourceRank
  ))
  const best = candidates[0].entry
  return {
    code: best.code.toUpperCase(),
    captured_at: best.captured_at,
    ...(best.event_id != null ? { event_id: best.event_id } : {}),
  }
}

function samePersistedRefEntry(a, b) {
  if (!a && !b) return true
  if (!a || !b) return false
  return a.code === b.code && a.captured_at === b.captured_at
}

export function rememberEventPartnerSlugs({ eventId = null, slug = null, previousSlugs = null, redirectedFrom = null } = {}) {
  const key = promoterEventKey(eventId)
  const aliases = collectAliasSlugs(slug, redirectedFrom, previousSlugs)
  if (key && aliases.length > 0) recordEventSlugs(key, aliases)
}

export function confirmApiEventIdentity(apiEvent) {
  if (!apiEvent || typeof apiEvent !== 'object') return null
  const rawEventId = apiEvent.eventId ?? apiEvent.event_id ?? apiEvent.id ?? null
  if (rawEventId === null || rawEventId === undefined || String(rawEventId).trim() === '') return null
  const eventId = Number.isFinite(Number(rawEventId)) ? Number(rawEventId) : rawEventId
  const eventKey = promoterEventKey(eventId)
  const slug = typeof apiEvent.slug === 'string' && apiEvent.slug.trim() ? apiEvent.slug.trim() : null
  const redirectedFromRaw = apiEvent.redirectedFrom ?? apiEvent.redirected_from
  const redirectedFrom = typeof redirectedFromRaw === 'string' && redirectedFromRaw.trim() ? redirectedFromRaw.trim() : null
  const previousRaw = apiEvent.previousSlugs ?? apiEvent.previous_slugs
  const previousList = Array.isArray(previousRaw)
    ? previousRaw.filter(value => typeof value === 'string' && value.trim())
    : []
  const existingForSlug = slug ? confirmedEventIdentities.get(slug) : null
  const existingSameEvent = existingForSlug && String(existingForSlug.eventId) === String(eventId)
    ? existingForSlug
    : null
  const mergedPrevious = [...new Set([
    ...(existingSameEvent?.previousSlugs || []),
    ...previousList,
  ])]
  const mergedRedirectedFrom = redirectedFrom || existingSameEvent?.redirectedFrom || null
  const aliases = collectAliasSlugs(slug, mergedRedirectedFrom, mergedPrevious)
  if (eventKey && aliases.length > 0) recordEventSlugs(eventKey, aliases)
  const record = {
    eventId,
    slug,
    previousSlugs: mergedPrevious.length > 0 ? mergedPrevious : null,
    redirectedFrom: mergedRedirectedFrom,
  }
  for (const candidateSlug of aliases) {
    confirmedEventIdentities.set(candidateSlug, record)
  }
  return record
}

export function getConfirmedApiEventIdentity(slug) {
  if (typeof slug !== 'string' || !slug.trim()) return null
  return confirmedEventIdentities.get(slug.trim()) || null
}

export function hasAnyFreshPromoterRef() {
  for (const entry of memoryPromoterRefs.values()) {
    if (freshPromoterRef(entry)) return true
  }
  return Object.keys(storedPromoterRefs()).length > 0
}

export function createPartnerRefCarry({ eventId, slug = null, ref, capturedAt = null, validated = true } = {}) {
  const normalizedRef = normalizePromoterRef(ref)
  if (!normalizedRef || eventId == null || !validated) return null
  const timestamp = capturedAt || new Date(Date.now()).toISOString()
  if (!isFreshTimestamp(timestamp)) return null
  return {
    eventId,
    slug: slug || null,
    ref: normalizedRef,
    capturedAt: timestamp,
    validated: true,
  }
}

export function createPartnerRefHandoff({ id, ref, eventId = null, slug = null } = {}) {
  const normalizedRef = normalizePromoterRef(ref)
  if (!id || typeof id !== 'string' || !normalizedRef) return null
  return {
    id,
    ref: normalizedRef,
    eventId: eventId ?? null,
    slug: typeof slug === 'string' && slug.trim() ? slug.trim() : null,
  }
}

export function registerPartnerRefOperation({
  ref,
  eventId = null,
  eventSlug = null,
  routeSlug = null,
  previousSlugs = null,
  redirectedFrom = null,
  promise,
} = {}) {
  const normalizedRef = normalizePromoterRef(ref)
  if (!normalizedRef || !promise) return null
  const id = `${partnerRefHandoffNonce}:${++partnerRefHandoffSeq}`
  const aliases = collectAliasSlugs(eventSlug || routeSlug, redirectedFrom, [
    ...(routeSlug ? [routeSlug] : []),
    ...(Array.isArray(previousSlugs) ? previousSlugs : []),
  ])
  const record = {
    id,
    ref: normalizedRef,
    eventId: eventId ?? null,
    eventSlug: eventSlug || routeSlug || null,
    routeSlug: routeSlug || null,
    aliases,
    promise: null,
    settled: false,
    outcome: null,
  }
  record.promise = Promise.resolve(promise).then(outcome => {
    record.settled = true
    record.outcome = outcome
    if (outcome?.eventId != null && record.eventId == null) {
      record.eventId = outcome.eventId
    }
    if (outcome?.eventSlug) {
      record.eventSlug = outcome.eventSlug
      if (!record.aliases.includes(outcome.eventSlug)) {
        record.aliases = [...record.aliases, outcome.eventSlug]
      }
    }
    return outcome
  })
  partnerRefHandoffOperations.set(id, record)
  while (partnerRefHandoffOperations.size > PARTNER_REF_HANDOFF_MAX_ENTRIES) {
    const oldestKey = partnerRefHandoffOperations.keys().next().value
    if (oldestKey === undefined) break
    partnerRefHandoffOperations.delete(oldestKey)
  }
  return record
}

export function resolvePartnerRefHandoff(handoff, eventSlugOrTarget, urlRef, eventId = null) {
  if (!handoff || typeof handoff !== 'object' || typeof handoff.id !== 'string') return null
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(handoff.ref) !== normalizedRef) return null
  const record = partnerRefHandoffOperations.get(handoff.id)
  if (!record || record.ref !== normalizedRef) return null

  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  const recordEventId = record.eventId ?? (record.settled ? record.outcome?.eventId ?? null : null)
  // The route marker can rule out reuse, but only the registry and API can confirm it.
  if (handoff.eventId != null) {
    if (target.eventId != null && String(target.eventId) !== String(handoff.eventId)) return null
    if (recordEventId != null && String(recordEventId) !== String(handoff.eventId)) return null
  }
  if (target.eventId != null && recordEventId != null) {
    return String(target.eventId) === String(recordEventId) ? record : null
  }
  if (target.eventId != null && recordEventId == null) {
    const targetAliases = new Set(target.aliases)
    const targetKey = promoterEventKey(target.eventId)
    if (targetKey && knownEventSlugs.has(targetKey)) {
      for (const knownSlug of knownEventSlugs.get(targetKey)) targetAliases.add(knownSlug)
    }
    if (targetAliases.size === 0) return null
    return record.aliases.some(alias => targetAliases.has(alias)) ? record : null
  }
  if (target.eventId == null && recordEventId != null) {
    const recordAliases = new Set(record.aliases)
    const recordKey = promoterEventKey(recordEventId)
    if (recordKey && knownEventSlugs.has(recordKey)) {
      for (const knownSlug of knownEventSlugs.get(recordKey)) recordAliases.add(knownSlug)
    }
    if (target.aliases.length === 0) return null
    return target.aliases.some(alias => recordAliases.has(alias)) ? record : null
  }
  if (target.aliases.length === 0 || record.aliases.length === 0) return null
  return target.aliases.some(alias => record.aliases.includes(alias)) ? record : null
}

function isLostPartnerRefHandoff(handoff, target, urlRef) {
  if (typeof handoff?.id !== 'string' || !handoff.id || partnerRefHandoffOperations.has(handoff.id)) return false
  if (normalizePromoterRef(handoff.ref) !== urlRef) return false
  if (target.eventId != null && handoff.eventId != null) return String(target.eventId) === String(handoff.eventId)
  return target.aliases.includes(handoff.slug)
}

function carryMatchesTarget(carry, target) {
  if (target.eventId != null && carry.eventId != null) {
    return String(carry.eventId) === String(target.eventId)
  }
  if (target.eventId != null) return false
  const carrySlugs = new Set()
  if (typeof carry.slug === 'string' && carry.slug.trim()) carrySlugs.add(carry.slug.trim())
  const carryKey = promoterEventKey(carry.eventId)
  if (carryKey && knownEventSlugs.has(carryKey)) {
    for (const knownSlug of knownEventSlugs.get(carryKey)) carrySlugs.add(knownSlug)
  }
  return target.aliases.some(alias => carrySlugs.has(alias))
}

export function isExpiredPartnerRefCarry(carry, eventSlugOrTarget, urlRef, eventId = null) {
  if (!carry || typeof carry !== 'object' || carry.validated !== true) return false
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(carry.ref) !== normalizedRef) return false
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  if (!carryMatchesTarget(carry, target)) return false
  const capturedMs = typeof carry.capturedAt === 'string' ? Date.parse(carry.capturedAt) : NaN
  return Number.isFinite(capturedMs) && Date.now() - capturedMs > PROMOTER_REF_MAX_AGE_MS
}

export function isMatchingUnresolvedPartnerRefCarry(carry, eventSlugOrTarget, urlRef, eventId = null) {
  if (!carry || typeof carry !== 'object' || carry.validated !== true) return false
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(carry.ref) !== normalizedRef) return false
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  if (target.eventId != null) return false
  return carryMatchesTarget(carry, target)
}

function isSupersededPartnerRefCarry(carry, eventSlugOrTarget, urlRef, eventId = null) {
  if (!carry || typeof carry !== 'object' || carry.validated !== true) return false
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(carry.ref) !== normalizedRef) return false
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  if (target.eventId == null || carry.eventId == null || String(carry.eventId) !== String(target.eventId)) return false
  const carryMs = typeof carry.capturedAt === 'string' ? Date.parse(carry.capturedAt) : NaN
  if (!Number.isFinite(carryMs)) return false
  const trusted = promoterRefEntryFor(target)
  if (!trusted || !isFreshTimestamp(trusted.captured_at) || trusted.code === normalizedRef) return false
  return Date.parse(trusted.captured_at) >= carryMs
}

function resolveTrustedPartnerRefCarry(carry, eventSlugOrTarget, urlRef, eventId = null) {
  if (!carry || typeof carry !== 'object' || carry.validated !== true) return null
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(carry.ref) !== normalizedRef) return null
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  if (target.eventId == null || carry.eventId == null || String(carry.eventId) !== String(target.eventId)) return null
  if (!isFreshTimestamp(carry.capturedAt)) return null

  // History/router state is navigation context only: skipping validation or
  // accepting passive credit requires matching fresh stored or session-memory
  // credit for this exact event and candidate.
  const trusted = promoterRefEntryFor(target)
  if (!trusted || trusted.code !== normalizedRef || !isFreshTimestamp(trusted.captured_at)) return null
  return trusted
}

export function isValidPartnerRefCarry(carry, { eventId = null, slug = null, previousSlugs = null, redirectedFrom = null, ref = null } = {}) {
  return Boolean(resolveTrustedPartnerRefCarry(carry, { slug, eventId, previousSlugs, redirectedFrom }, ref))
}

export function validationMatchesTarget(validation, eventSlugOrTarget, urlRef, eventId = null) {
  if (!validation || typeof validation !== 'object') return false
  const normalizedRef = normalizePromoterRef(urlRef)
  if (!normalizedRef || normalizePromoterRef(validation.ref) !== normalizedRef) return false
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  if (target.eventId != null && validation.eventId != null) {
    return String(target.eventId) === String(validation.eventId)
  }
  const validationSlugs = collectAliasSlugs(validation.eventSlug, validation.requestedSlug)
  if (validationSlugs.length === 0) return false
  const targetAliases = new Set(target.aliases)
  const key = promoterEventKey(target.eventId)
  if (key && knownEventSlugs.has(key)) {
    for (const knownSlug of knownEventSlugs.get(key)) targetAliases.add(knownSlug)
  }
  if (targetAliases.size === 0) return false
  return validationSlugs.some(candidate => targetAliases.has(candidate))
}

export function saveValidatedPromoterRef({
  eventId,
  slug = null,
  previousSlugs = null,
  redirectedFrom = null,
  code,
  capturedAt = new Date(Date.now()).toISOString(),
  seq = null,
}) {
  const normalizedCode = normalizePromoterRef(code)
  const key = promoterEventKey(eventId)
  if (!key || !normalizedCode) return null

  const aliases = collectAliasSlugs(slug, redirectedFrom, previousSlugs)
  if (aliases.length > 0) recordEventSlugs(key, aliases)

  const acceptedSeq = latestAcceptedSeqByEvent.get(key) || 0
  const currentAuthoritative = promoterRefEntryFor({ slug, eventId, previousSlugs, redirectedFrom })
  if (seq != null && seq < acceptedSeq) {
    return currentAuthoritative?.code || null
  }
  const capturedMs = Date.parse(capturedAt)
  if (
    currentAuthoritative
    && isFreshTimestamp(currentAuthoritative.captured_at)
    && Number.isFinite(capturedMs)
    && Date.parse(currentAuthoritative.captured_at) > capturedMs
  ) {
    return currentAuthoritative.code
  }

  const writeSeq = seq ?? ++promoterCaptureSeq
  const storedBeforeWrite = persistedPromoterRefEntryFrom(
    storedPromoterRefs(),
    normalizePromoterTarget({ slug, eventId, previousSlugs, redirectedFrom }),
  )

  const entry = {
    code: normalizedCode,
    event_id: Number.isFinite(Number(eventId)) ? Number(eventId) : eventId,
    captured_at: capturedAt,
    seq: writeSeq,
    persisted: false,
    storedAtSave: storedBeforeWrite,
  }
  memoryPromoterRefs.set(key, entry)
  const prevAccepted = latestAcceptedSeqByEvent.get(key) || 0
  if (writeSeq > prevAccepted) latestAcceptedSeqByEvent.set(key, writeSeq)

  try {
    const refs = { ...storedPromoterRefs() }
    const slugsToClear = new Set(aliases)
    if (knownEventSlugs.has(key)) {
      for (const known of knownEventSlugs.get(key)) slugsToClear.add(known)
    }
    for (const candidateSlug of slugsToClear) {
      if (candidateSlug && candidateSlug !== key) delete refs[candidateSlug]
    }
    refs[key] = {
      code: entry.code,
      event_id: entry.event_id,
      captured_at: entry.captured_at,
    }
    const newest = Object.entries(refs)
      .sort(([, a], [, b]) => Date.parse(b.captured_at) - Date.parse(a.captured_at))
      .slice(0, PROMOTER_REF_MAX_EVENTS)
    localStorage.setItem(PROMOTER_REF_KEY, JSON.stringify(Object.fromEntries(newest)))
    entry.persisted = true
    entry.storedAtSave = { code: entry.code, captured_at: entry.captured_at }
  } catch {
    // Storage can be unavailable (private mode); the ref still travels in memory and URL.
  }
  return normalizedCode
}

export function capturePromoterRef(search, eventSlug, options = {}) {
  const {
    eventId = null,
    previousSlugs = null,
    redirectedFrom = null,
    carried = null,
    handoff = null,
    apiClient = null,
    onValidated = null,
  } = options || {}
  const urlRef = parsePromoterRef(search)
  const eventKey = promoterEventKey(eventId)
  const aliases = collectAliasSlugs(eventSlug, redirectedFrom, previousSlugs)
  if (eventKey && aliases.length > 0) recordEventSlugs(eventKey, aliases)

  if (!urlRef) {
    const outcome = { status: 'none', ref: null, code: null, eventId, eventSlug: eventSlug || null, requestedSlug: eventSlug || null }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  const target = { slug: eventSlug, eventId, previousSlugs, redirectedFrom }
  if (!carried && isLostPartnerRefHandoff(handoff, normalizePromoterTarget(target), urlRef)) {
    const outcome = {
      status: 'carried_unresolved',
      ref: urlRef,
      code: null,
      eventId,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
    }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  // Passive carry across event -> waiting room -> checkout creates zero new
  // visits and never refreshes the original attribution timestamp, but only
  // when backed by actual fresh stored or session-memory credit for this event.
  const trustedCarry = resolveTrustedPartnerRefCarry(
    carried,
    { slug: eventSlug, eventId, previousSlugs, redirectedFrom },
    urlRef,
  )
  if (trustedCarry) {
    const outcome = {
      status: 'valid',
      carried: true,
      ref: urlRef,
      code: trustedCarry.code,
      eventId,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
      capturedAt: trustedCarry.captured_at,
    }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  // An expired internal history carry (e.g. day-31 back/reload) must never be
  // promoted into a fresh external landing or attribute the expired ref.
  if (isExpiredPartnerRefCarry(carried, { slug: eventSlug, eventId, previousSlugs, redirectedFrom }, urlRef)) {
    const outcome = {
      status: 'expired',
      carried: true,
      ref: urlRef,
      code: null,
      eventId,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
      capturedAt: carried.capturedAt,
    }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  // If another tab accepted a strictly newer valid partner for this same event,
  // do not promote an older internal carry into a fresh landing that clobbers it.
  if (isSupersededPartnerRefCarry(carried, { slug: eventSlug, eventId, previousSlugs, redirectedFrom }, urlRef)) {
    const outcome = {
      status: 'superseded',
      carried: true,
      ref: urlRef,
      code: null,
      eventId,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
      capturedAt: carried.capturedAt,
    }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  // A tagged internal history carry whose event ID is still unresolved (e.g.
  // failed identity lookup or outgoing API without event_id) must never be
  // revalidated by slug as a fresh external landing.
  if (isMatchingUnresolvedPartnerRefCarry(carried, { slug: eventSlug, eventId, previousSlugs, redirectedFrom }, urlRef)) {
    const outcome = {
      status: 'carried_unresolved',
      carried: true,
      ref: urlRef,
      code: null,
      eventId: null,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
      capturedAt: carried.capturedAt || null,
    }
    onValidated?.(outcome)
    return Promise.resolve(outcome)
  }

  if (!apiClient || (eventId == null && !eventSlug)) {
    return Promise.resolve({
      status: 'pending',
      ref: urlRef,
      code: null,
      eventId,
      eventSlug: eventSlug || null,
      requestedSlug: eventSlug || null,
    })
  }

  const captureSeq = ++promoterCaptureSeq
  const capturedAt = new Date(Date.now()).toISOString()
  const storedAtStart = storedPromoterRefs()
  if (eventKey) latestCaptureSeqByEvent.set(eventKey, captureSeq)

  const payload = {
    referral_code: urlRef,
    anonymous_id: anonymousId(),
    ...(eventId != null ? { event_id: eventId } : { event_slug: eventSlug }),
  }

  return Promise.resolve(apiClient.post('/partner_landings', payload))
    .then(response => {
      const data = response?.data
      const resolvedEventId = data?.event_id ?? eventId
      const resolvedSlug = data?.event_slug || eventSlug || null
      const resolvedKey = promoterEventKey(resolvedEventId)

      if (eventId != null && data?.event_id != null && String(data.event_id) !== String(eventId)) {
        const outcome = {
          status: 'unavailable',
          fallbackToUrlRef: false,
          ref: urlRef,
          code: null,
          eventId,
          eventSlug: eventSlug || null,
          requestedSlug: eventSlug || null,
        }
        onValidated?.(outcome)
        return outcome
      }

      if (data?.valid === true) {
        const canonicalCode = normalizePromoterRef(data.referral_code || urlRef) || urlRef
        if (data?.event_id != null) {
          confirmApiEventIdentity({
            eventId: data.event_id,
            slug: data.event_slug || eventSlug || null,
            previousSlugs,
            redirectedFrom,
          })
        }
        const resolvedAliases = [...new Set([
          ...aliases,
          ...(resolvedSlug ? [resolvedSlug] : []),
          ...(Array.isArray(previousSlugs) ? previousSlugs : []),
        ])]
        const acceptedSeq = resolvedKey ? (latestAcceptedSeqByEvent.get(resolvedKey) || 0) : 0
        const staleBySeq = Boolean(resolvedKey && captureSeq < acceptedSeq)
        const resolvedTarget = {
          slug: resolvedSlug,
          eventId: resolvedEventId,
          previousSlugs: resolvedAliases,
          redirectedFrom,
        }
        const normalizedResolvedTarget = normalizePromoterTarget(resolvedTarget)
        const currentAuthoritative = resolvedEventId != null
          ? promoterRefEntryFor(resolvedTarget)
          : null
        const currentPersisted = resolvedEventId != null
          ? persistedPromoterRefEntryFrom(storedPromoterRefs(), normalizedResolvedTarget)
          : null
        const priorPersistedAtStart = resolvedEventId != null
          ? persistedPromoterRefEntryFrom(storedAtStart, normalizedResolvedTarget)
          : null
        const memEntry = resolvedKey ? memoryPromoterRefs.get(resolvedKey) : null
        const sameTabEarlierWrite = Boolean(
          memEntry
          && freshPromoterRef(memEntry)
          && currentPersisted
          && memEntry.code.toUpperCase() === currentPersisted.code
          && memEntry.captured_at === currentPersisted.captured_at
          && (memEntry.seq || 0) < captureSeq,
        )
        const capturedMs = Date.parse(capturedAt)
        const supersededByNewer = Boolean(
          currentAuthoritative
          && isFreshTimestamp(currentAuthoritative.captured_at)
          && Number.isFinite(capturedMs)
          && Date.parse(currentAuthoritative.captured_at) > capturedMs,
        )
        const supersededByCrossTabTie = Boolean(
          currentPersisted
          && isFreshTimestamp(currentPersisted.captured_at)
          && Number.isFinite(capturedMs)
          && Date.parse(currentPersisted.captured_at) === capturedMs
          && currentPersisted.code !== canonicalCode
          && !samePersistedRefEntry(currentPersisted, priorPersistedAtStart)
          && !sameTabEarlierWrite,
        )
        const stale = staleBySeq || supersededByNewer || supersededByCrossTabTie
        if (!stale && resolvedEventId != null) {
          saveValidatedPromoterRef({
            eventId: resolvedEventId,
            slug: resolvedSlug,
            previousSlugs: resolvedAliases,
            redirectedFrom,
            code: canonicalCode,
            capturedAt,
            seq: captureSeq,
          })
        }
        const winnerCandidate = supersededByCrossTabTie ? currentPersisted : currentAuthoritative
        const winningEntry = stale && winnerCandidate && isFreshTimestamp(winnerCandidate.captured_at)
          ? winnerCandidate
          : null
        const outcome = {
          status: 'valid',
          ref: urlRef,
          code: winningEntry ? winningEntry.code : canonicalCode,
          eventId: resolvedEventId,
          eventSlug: resolvedSlug,
          requestedSlug: eventSlug || null,
          capturedAt: winningEntry ? winningEntry.captured_at : capturedAt,
          ...(stale ? { stale: true } : {}),
        }
        if (!stale) onValidated?.(outcome)
        return outcome
      }

      if (data?.valid === false) {
        const outcome = {
          status: 'invalid',
          ref: urlRef,
          code: null,
          eventId: resolvedEventId,
          eventSlug: resolvedSlug,
          requestedSlug: eventSlug || null,
        }
        onValidated?.(outcome)
        return outcome
      }

      // A response without an explicit valid boolean (blank/proxy/older API)
      // must not reject the URL ref; preserve outgoing URL carry.
      const outcome = {
        status: 'unavailable',
        fallbackToUrlRef: true,
        ref: urlRef,
        code: null,
        eventId,
        eventSlug: eventSlug || null,
        requestedSlug: eventSlug || null,
      }
      onValidated?.(outcome)
      return outcome
    })
    .catch(error => {
      const data = error?.response?.data
      const responseStatus = error?.response?.status
      const isExplicitInvalid = data?.valid === false
      const resolvedEventId = data?.event_id ?? eventId
      const resolvedSlug = data?.event_slug || eventSlug || null
      if (eventId != null && data?.event_id != null && String(data.event_id) !== String(eventId)) {
        const outcome = {
          status: 'unavailable',
          fallbackToUrlRef: false,
          ref: urlRef,
          code: null,
          eventId,
          eventSlug: eventSlug || null,
          requestedSlug: eventSlug || null,
        }
        onValidated?.(outcome)
        return outcome
      }
      // Distinguish outgoing-API 404/bare-422 compatibility fallback from
      // transport/5xx failures so a transient failure never displaces valid
      // prior same-event credit.
      const fallbackToUrlRef = !isExplicitInvalid && (responseStatus === 404 || responseStatus === 422)
      const outcome = {
        status: isExplicitInvalid ? 'invalid' : 'unavailable',
        ...(isExplicitInvalid ? {} : { fallbackToUrlRef }),
        ref: urlRef,
        code: null,
        eventId: resolvedEventId,
        eventSlug: resolvedSlug,
        requestedSlug: eventSlug || null,
      }
      onValidated?.(outcome)
      return outcome
    })
}

export function promoterRefEntryFor(eventSlugOrTarget, eventId = null) {
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  const stored = storedPromoterRefs()
  const key = promoterEventKey(target.eventId)
  if (key && target.aliases.length > 0) recordEventSlugs(key, target.aliases)

  const candidates = []
  if (key) {
    const mem = memoryPromoterRefs.get(key)
    const storedIdEntry = stored[key]
    const freshMem = freshPromoterRef(mem)
    const freshStoredId = freshPromoterRef(storedIdEntry)
    const storedIdChangedAfterMem = Boolean(
      freshMem
      && freshStoredId
      && (
        mem.persisted
          ? (storedIdEntry.code.toUpperCase() !== mem.code.toUpperCase() || storedIdEntry.captured_at !== mem.captured_at)
          : !samePersistedRefEntry(
            { code: storedIdEntry.code.toUpperCase(), captured_at: storedIdEntry.captured_at },
            mem.storedAtSave,
          )
      ),
    )
    if (freshMem) {
      candidates.push({ entry: mem, capturedMs: Date.parse(mem.captured_at), sourceRank: 2, seq: mem.seq || 0 })
    }
    if (freshStoredId) {
      candidates.push({
        entry: storedIdEntry,
        capturedMs: Date.parse(storedIdEntry.captured_at),
        sourceRank: storedIdChangedAfterMem ? 3 : 1,
        seq: 0,
      })
    }
  }

  const lookupSlugs = new Set(target.aliases)
  if (key && knownEventSlugs.has(key)) {
    for (const knownSlug of knownEventSlugs.get(key)) lookupSlugs.add(knownSlug)
  }
  for (const candidateSlug of lookupSlugs) {
    const legacyEntry = stored[candidateSlug]
    if (freshPromoterRef(legacyEntry)) {
      candidates.push({ entry: legacyEntry, capturedMs: Date.parse(legacyEntry.captured_at), sourceRank: 0, seq: 0 })
    }
  }

  if (candidates.length === 0) return null
  candidates.sort((a, b) => (
    b.capturedMs - a.capturedMs
    || b.sourceRank - a.sourceRank
    || b.seq - a.seq
  ))
  const best = candidates[0].entry
  return {
    code: best.code.toUpperCase(),
    captured_at: best.captured_at,
    ...(best.event_id != null ? { event_id: best.event_id } : {}),
  }
}

export function promoterRefFor(eventSlugOrTarget, eventId = null) {
  return promoterRefEntryFor(eventSlugOrTarget, eventId)?.code || null
}

export function resolvePromoterRef(search, eventSlugOrTarget, eventId = null, validation = null) {
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  const urlRef = parsePromoterRef(search)
  const priorEntry = promoterRefEntryFor(target)
  const priorRef = priorEntry?.code || null

  if (urlRef) {
    if (validationMatchesTarget(validation, target, urlRef)) {
      if (validation.status === 'valid') {
        if (validation.stale) return priorRef
        const code = validation.code || urlRef
        if (validation.capturedAt && !isFreshTimestamp(validation.capturedAt)) return priorRef
        if (validation.carried) {
          if (!priorEntry || !isFreshTimestamp(priorEntry.captured_at)) return null
          return priorEntry.code
        }
        if (
          priorEntry
          && isFreshTimestamp(priorEntry.captured_at)
          && validation.capturedAt
          && (
            Date.parse(priorEntry.captured_at) > Date.parse(validation.capturedAt)
            || (Date.parse(priorEntry.captured_at) === Date.parse(validation.capturedAt) && priorEntry.code !== code)
          )
        ) {
          return priorEntry.code
        }
        return code
      }
      if (
        validation.status === 'invalid'
        || validation.status === 'expired'
        || validation.status === 'superseded'
        || validation.status === 'carried_unresolved'
      ) {
        return priorRef
      }
      if (validation.status === 'unavailable') {
        return validation.fallbackToUrlRef ? urlRef : (priorRef || urlRef)
      }
      return priorRef || urlRef
    }
    // While validation for this event + candidate is pending, retain prior good
    // credit when available instead of substituting an unvalidated URL candidate.
    return priorRef || urlRef
  }
  return priorRef
}

// Resolves URL ?ref= carry and internal navigation context for transitions
// between EventDetailPage, CheckoutWaitingRoomPage, and CheckoutPage.
// Passive prior attribution is NEVER synthesized into URL ?ref= parameters, so
// expiry, missing router state, or browser Back/Forward can never promote a
// passive stored referral into a fresh tagged landing.
export function resolvePartnerNavigation(search, eventSlugOrTarget, validation = null, { eventId = null, carried = null, handoff = null } = {}) {
  const target = normalizePromoterTarget(eventSlugOrTarget, eventId)
  const urlRef = parsePromoterRef(search)
  if (!urlRef) {
    return { ref: null, dropInvalidRef: false, carry: null }
  }
  // A reload or registry eviction must not turn an internal visit into a new landing.
  if (!carried && isLostPartnerRefHandoff(handoff, target, urlRef)) {
    return { ref: null, dropInvalidRef: true, carry: null }
  }

  if (validationMatchesTarget(validation, target, urlRef)) {
    if (validation.status === 'valid') {
      const code = validation.code || urlRef
      if (validation.capturedAt && !isFreshTimestamp(validation.capturedAt)) {
        return { ref: null, dropInvalidRef: true, carry: null }
      }
      const trusted = promoterRefEntryFor(target)
      if (validation.stale) {
        if (trusted && trusted.code === urlRef && isFreshTimestamp(trusted.captured_at)) {
          return {
            ref: urlRef,
            dropInvalidRef: false,
            carry: createPartnerRefCarry({
              eventId: target.eventId ?? validation.eventId,
              slug: target.slug,
              ref: urlRef,
              capturedAt: trusted.captured_at,
              validated: true,
            }),
          }
        }
        return { ref: null, dropInvalidRef: true, carry: null }
      }
      if (validation.carried) {
        if (!trusted || trusted.code !== code || !isFreshTimestamp(trusted.captured_at)) {
          return { ref: null, dropInvalidRef: true, carry: null }
        }
        return {
          ref: code,
          dropInvalidRef: false,
          carry: createPartnerRefCarry({
            eventId: target.eventId ?? validation.eventId,
            slug: target.slug,
            ref: code,
            capturedAt: trusted.captured_at,
            validated: true,
          }),
        }
      }
      if (
        trusted
        && isFreshTimestamp(trusted.captured_at)
        && validation.capturedAt
        && Date.parse(trusted.captured_at) >= Date.parse(validation.capturedAt)
        && trusted.code !== code
      ) {
        return { ref: null, dropInvalidRef: true, carry: null }
      }
      return {
        ref: code,
        dropInvalidRef: false,
        carry: createPartnerRefCarry({
          eventId: target.eventId ?? validation.eventId,
          slug: target.slug,
          ref: code,
          capturedAt: validation.capturedAt,
          validated: true,
        }),
      }
    }
    if (validation.status === 'invalid' || validation.status === 'expired' || validation.status === 'superseded') {
      return { ref: null, dropInvalidRef: true, carry: null }
    }
    if (validation.status === 'carried_unresolved') {
      return { ref: urlRef, dropInvalidRef: false, carry: carried }
    }
    if (validation.status === 'unavailable') {
      return { ref: urlRef, dropInvalidRef: false, carry: null }
    }
  }

  const trustedCarry = resolveTrustedPartnerRefCarry(carried, target, urlRef)
  if (trustedCarry) {
    return {
      ref: trustedCarry.code,
      dropInvalidRef: false,
      carry: createPartnerRefCarry({
        eventId: target.eventId,
        slug: target.slug,
        ref: trustedCarry.code,
        capturedAt: trustedCarry.captured_at,
        validated: true,
      }),
    }
  }

  if (isExpiredPartnerRefCarry(carried, target, urlRef) || isSupersededPartnerRefCarry(carried, target, urlRef)) {
    return { ref: null, dropInvalidRef: true, carry: null }
  }

  // Preserve internal carry provenance across redirects when event ID is not
  // yet resolved so the destination cannot promote it to a fresh external landing.
  if (
    target.eventId == null
    && carried
    && typeof carried === 'object'
    && carried.validated === true
    && normalizePromoterRef(carried.ref) === urlRef
    && (carryMatchesTarget(carried, target) || !carried.slug)
  ) {
    return { ref: urlRef, dropInvalidRef: false, carry: carried }
  }

  return { ref: urlRef, dropInvalidRef: false, carry: null }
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
  if (params.has('code')) params.set('code', params.get('code'))
  const carriedRef = ref || (dropInvalidRef ? null : normalizePromoterRef(params.get('ref')))
  if (carriedRef) params.set('ref', carriedRef)
  else params.delete('ref')
  return params.size ? `?${params}` : ''
}
