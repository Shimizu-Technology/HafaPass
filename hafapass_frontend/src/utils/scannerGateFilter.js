// Per-scanner gate filter: lets one phone admit only certain ticket-type lanes
// at its door (Athlete Check-In vs Spectator vs VIP) without reaching the
// server. A ticket outside the active filter never admits, never queues, and
// never burns its QR.
//
// Filter state is persisted per (scanner owner, event) under
// `hafapass:scanner-gate-filter:v1:<owner>:<eventId>`. Every read and write is
// wrapped in try/catch so a browser that blocks storage (private mode, quota)
// still runs; the UI then falls back to an in-memory filter and says so.

export const GATE_FILTER_STORAGE_PREFIX = 'hafapass:scanner-gate-filter:v1'

const stores = () => [() => window.localStorage, () => window.sessionStorage]

const filterStorageKey = (owner, eventId) =>
  `${GATE_FILTER_STORAGE_PREFIX}:${encodeURIComponent(owner || 'guest')}:${eventId}`

const UNLABELED_LANE = 'Unlabeled ticket'

// The lane is the ticket type's own name. Manifests carry it as
// `ticket_type_name`; older payloads only have the display label
// `ticket_type` ("<name> · <seat>"), so strip exactly the known seat suffix and
// never split on " · " (type names such as "VIP · Ringside" contain it).
export function ticketLane(ticket) {
  const name = typeof ticket?.ticket_type_name === 'string' ? ticket.ticket_type_name.trim() : ''
  if (name) return name
  const label = typeof ticket?.ticket_type === 'string' ? ticket.ticket_type.trim() : ''
  if (!label) return UNLABELED_LANE
  const seat = typeof ticket?.seat === 'string' ? ticket.seat.trim() : ''
  const suffix = seat ? ` · ${seat}` : ''
  if (suffix && label.endsWith(suffix) && label.length > suffix.length) return label.slice(0, -suffix.length).trim() || label
  return label
}

// Lanes offered by the manifest in a stable alphabetical order.
export function availableLanes(manifestPayload) {
  const seen = new Set()
  for (const ticket of manifestPayload?.tickets || []) seen.add(ticketLane(ticket))
  return [...seen].sort((a, b) => a.localeCompare(b, 'en', { sensitivity: 'base' }))
}

// Normalized filter: `null` means "no filter, every lane admits". An empty set
// becomes `null` so a volunteer cannot save a filter that admits nobody.
export function sanitizeFilter(input) {
  const lanes = Array.isArray(input?.lanes) ? input.lanes : null
  if (!lanes) return null
  const cleaned = []
  for (const lane of lanes) {
    const value = typeof lane === 'string' ? lane.trim() : ''
    if (value && !cleaned.includes(value)) cleaned.push(value)
  }
  return cleaned.length ? { lanes: cleaned } : null
}

export function filterIsActive(filter) {
  return sanitizeFilter(filter) !== null
}

export function isAllowedLane(filter, lane) {
  const sanitized = sanitizeFilter(filter)
  return !sanitized || sanitized.lanes.includes(lane)
}

// Read the saved filter without throwing on blocked storage. Each store is
// probed independently; the first store holding a valid value wins.
export function loadGateFilter(owner, eventId) {
  if (!eventId) return null
  const key = filterStorageKey(owner, eventId)
  for (const storage of stores()) {
    let raw
    try { raw = storage().getItem(key) } catch { continue }
    if (!raw) continue
    try { return sanitizeFilter(JSON.parse(raw)) } catch { /* Corrupt value; try the other store. */ }
  }
  return null
}

// Persist a filter and report where it landed: 'device' (localStorage, survives
// closing the browser), 'session' (this tab only), or 'none' (memory only).
// When localStorage rejects the write, its old entry is removed so a stale
// value cannot shadow the newer session value on reload; if that removal fails
// too, the result is 'none' because a reload would resurrect the old filter.
export function saveGateFilter(owner, eventId, filter) {
  const sanitized = sanitizeFilter(filter)
  if (!eventId || !sanitized) return 'none'
  const key = filterStorageKey(owner, eventId)
  const value = JSON.stringify(sanitized)
  const [local, session] = stores()
  let sessionSaved = false
  try { session().setItem(key, value); sessionSaved = true } catch { /* Memory-only fallback. */ }
  try {
    local().setItem(key, value)
    return 'device'
  } catch {
    try { local().removeItem(key) } catch { /* Verified below. */ }
    let shadowed = false
    try { shadowed = local().getItem(key) !== null } catch { /* An unreadable store cannot shadow the session value. */ }
    return sessionSaved && !shadowed ? 'session' : 'none'
  }
}

// Returns true only when no saved filter can come back after a reload.
export function clearGateFilter(owner, eventId) {
  if (!eventId) return true
  const key = filterStorageKey(owner, eventId)
  for (const storage of stores()) {
    try { storage().removeItem(key) } catch { /* Verified below. */ }
  }
  return loadGateFilter(owner, eventId) === null
}
