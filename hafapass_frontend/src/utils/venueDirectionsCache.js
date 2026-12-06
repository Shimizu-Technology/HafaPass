import { extractVenueFields, hasDirections, normalizeCoordinates } from './directions'

// Minimal, non-sensitive offline cache for public event venue directions only.
// Keyed solely by event id with an explicit expiry (event end + 1 day by default).
// Never stores credentials, attendee names, emails, or order/ticket identifiers.
// Cleared on sign-out, account switch, and 401/404 responses.
export const VENUE_DIRECTIONS_PREFIX = 'hafapass:venue-directions:v1:'
const LEGACY_CACHE_PREFIXES = [
  'hafapass:buyer-tickets:v1:',
  'hafapass:buyer-ticket:v1:',
]
const MAX_CACHED_EVENTS = 50
const DAY_MS = 24 * 60 * 60 * 1000

function storage() {
  try {
    return typeof window !== 'undefined' ? window.localStorage : null
  } catch {
    return null
  }
}

function parseTimestamp(value) {
  if (!value) return null
  const ms = Date.parse(value)
  return Number.isFinite(ms) ? ms : null
}

function eventCacheKey(eventId) {
  const normalized = String(eventId ?? '').trim()
  return normalized ? `${VENUE_DIRECTIONS_PREFIX}${normalized}` : null
}

function computeExpiry(event, now) {
  const reference = parseTimestamp(event?.ends_at) ?? parseTimestamp(event?.starts_at)
  return reference !== null ? reference + DAY_MS : now + DAY_MS
}

function isValidEntry(entry, now) {
  if (!entry || typeof entry !== 'object') return false
  if (typeof entry.expires_at !== 'number' || !Number.isFinite(entry.expires_at)) return false
  if (entry.expires_at <= now) return false
  return hasDirections(entry)
}

function pruneOverflow(store, now) {
  const entries = []
  for (let i = 0; i < store.length; i += 1) {
    const key = store.key(i)
    if (!key || !key.startsWith(VENUE_DIRECTIONS_PREFIX)) continue
    try {
      const parsed = JSON.parse(store.getItem(key) || 'null')
      if (!isValidEntry(parsed, now)) {
        entries.push({ key, expired: true, savedAt: 0 })
      } else {
        entries.push({ key, expired: false, savedAt: Number(parsed.saved_at) || 0 })
      }
    } catch {
      entries.push({ key, expired: true, savedAt: 0 })
    }
  }
  entries.filter(item => item.expired).forEach(item => store.removeItem(item.key))
  const active = entries.filter(item => !item.expired).sort((a, b) => b.savedAt - a.savedAt)
  active.slice(MAX_CACHED_EVENTS).forEach(item => store.removeItem(item.key))
}

export function saveVenueDirections(event, { now = Date.now() } = {}) {
  const store = storage()
  const key = eventCacheKey(event?.id)
  if (!store || !key) return false

  try {
    if (!hasDirections(event)) {
      store.removeItem(key)
      return false
    }

    const expiresAt = computeExpiry(event, now)
    if (expiresAt <= now) {
      store.removeItem(key)
      return false
    }

    const { name, address, city } = extractVenueFields(event)
    const coords = normalizeCoordinates(event)
    const notes = typeof event.getting_there_notes === 'string'
      ? event.getting_there_notes.trim() || null
      : null

    // Strictly whitelist public venue fields; never persist credentials or PII.
    const record = {
      venue_name: name,
      venue_address: address,
      venue_city: city,
      latitude: coords ? coords.lat : null,
      longitude: coords ? coords.lng : null,
      getting_there_notes: notes,
      expires_at: expiresAt,
      saved_at: now,
    }

    store.setItem(key, JSON.stringify(record))
    pruneOverflow(store, now)
    return true
  } catch {
    return false
  }
}

export function readVenueDirections(eventId, { now = Date.now() } = {}) {
  const store = storage()
  const key = eventCacheKey(eventId)
  if (!store || !key) return null

  try {
    const raw = store.getItem(key)
    if (!raw) return null
    const parsed = JSON.parse(raw)
    if (!isValidEntry(parsed, now)) {
      store.removeItem(key)
      return null
    }
    return {
      event_id: String(eventId),
      venue_name: parsed.venue_name || '',
      venue_address: parsed.venue_address || '',
      venue_city: parsed.venue_city || '',
      latitude: parsed.latitude ?? null,
      longitude: parsed.longitude ?? null,
      getting_there_notes: parsed.getting_there_notes || null,
      expires_at: parsed.expires_at,
    }
  } catch {
    try { store.removeItem(key) } catch { /* ignore */ }
    return null
  }
}

export function listCachedVenueDirections({ now = Date.now() } = {}) {
  const store = storage()
  if (!store) return []

  const keys = []
  try {
    for (let i = 0; i < store.length; i += 1) {
      const key = store.key(i)
      if (key && key.startsWith(VENUE_DIRECTIONS_PREFIX)) keys.push(key)
    }
  } catch {
    return []
  }

  const results = []
  keys.forEach(key => {
    const eventId = key.slice(VENUE_DIRECTIONS_PREFIX.length)
    try {
      const raw = store.getItem(key)
      const parsed = raw ? JSON.parse(raw) : null
      if (!isValidEntry(parsed, now)) {
        store.removeItem(key)
        return
      }
      results.push({
        event_id: eventId,
        venue_name: parsed.venue_name || '',
        venue_address: parsed.venue_address || '',
        venue_city: parsed.venue_city || '',
        latitude: parsed.latitude ?? null,
        longitude: parsed.longitude ?? null,
        getting_there_notes: parsed.getting_there_notes || null,
        expires_at: parsed.expires_at,
        saved_at: Number(parsed.saved_at) || 0,
      })
    } catch {
      try { store.removeItem(key) } catch { /* ignore */ }
    }
  })

  return results
    .sort((a, b) => b.saved_at - a.saved_at)
    .map(({ saved_at: _savedAt, ...entry }) => entry)
}

export function clearAllVenueDirections() {
  const store = storage()
  if (!store) return
  try {
    const keysToRemove = []
    for (let i = 0; i < store.length; i += 1) {
      const key = store.key(i)
      if (!key) continue
      if (key.startsWith(VENUE_DIRECTIONS_PREFIX) || LEGACY_CACHE_PREFIXES.some(prefix => key.startsWith(prefix))) {
        keysToRemove.push(key)
      }
    }
    keysToRemove.forEach(key => store.removeItem(key))
  } catch {
    // Ignore storage removal errors.
  }
}
