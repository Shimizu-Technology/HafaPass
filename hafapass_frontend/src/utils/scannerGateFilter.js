// Per-scanner gate filter: lets one phone admit only certain ticket-type lanes
// at its door (Athlete Check-In vs Spectator vs VIP) without reaching the
// server. Each manifest ticket carries a "ticket_type" label of the form
// "<Type name> · <optional seat label>"; the gate lane is the type name alone,
// so seat-assigned tickets of the same type share their filter row. A ticket
// outside the active filter never admits, never queues, and never burns its QR.
//
// Filter state is persisted per (scanner owner, event) under
// `hafapass:scanner-gate-filter:v1:<owner>:<eventId>`. We probe localStorage
// first and then sessionStorage so a browser that blocks persistent storage
// (private mode, Safari Lockdown, over quota) still runs — every read and
// write is wrapped in try/catch and the UI falls back to "no filter saved"
// without crashing.

export const GATE_FILTER_STORAGE_PREFIX = 'hafapass:scanner-gate-filter:v1'

const stores = () => [() => window.localStorage, () => window.sessionStorage]

const filterStorageKey = (owner, eventId) =>
  `${GATE_FILTER_STORAGE_PREFIX}:${encodeURIComponent(owner || 'guest')}:${eventId}`

// A manifest "ticket_type" label is "<type name> · <seat label>", joined by
// `manifest_builder.rb`. The lane is the type name alone, so a reserved-seat
// type and its general-admission twin share one row. An entry missing the
// label falls back to a stable placeholder so it still shows up in the UI.
export function laneForTicketType(ticketTypeLabel) {
  const raw = typeof ticketTypeLabel === 'string' ? ticketTypeLabel.trim() : ''
  if (!raw) return 'Unlabeled ticket'
  const [lane] = raw.split(' · ')
  return (lane || raw).trim() || 'Unlabeled ticket'
}

export function ticketLane(ticket) {
  return laneForTicketType(ticket?.ticket_type)
}

// Collect the lanes offered by the manifest in a stable alphabetical order so
// the filter chooser reads the same way each time a volunteer opens it.
export function availableLanes(manifestPayload) {
  const seen = new Map()
  for (const ticket of manifestPayload?.tickets || []) {
    const lane = ticketLane(ticket)
    if (!seen.has(lane)) seen.set(lane, lane)
  }
  const list = [...seen.values()]
  list.sort((a, b) => a.localeCompare(b, 'en', { sensitivity: 'base' }))
  return list
}

// Normalized filter: `null` means "no filter active, all lanes allowed".
// A set of allowed lanes means only those lanes admit. An empty set is
// intentionally rejected by sanitize and replaced with `null` so a volunteer
// cannot silently save a filter that admits nobody.
export function sanitizeFilter(input) {
  if (!input) return null
  const lanes = Array.isArray(input.lanes) ? input.lanes : null
  if (!lanes) return null
  const cleaned = []
  const seen = new Set()
  for (const lane of lanes) {
    const value = typeof lane === 'string' ? lane.trim() : ''
    if (!value || seen.has(value)) continue
    seen.add(value)
    cleaned.push(value)
  }
  if (!cleaned.length) return null
  return { lanes: cleaned }
}

export function filterIsActive(filter) {
  const sanitized = sanitizeFilter(filter)
  return Boolean(sanitized && sanitized.lanes.length > 0)
}

export function isAllowedLane(filter, lane) {
  const sanitized = sanitizeFilter(filter)
  if (!sanitized) return true
  return sanitized.lanes.includes(lane)
}

// Read the saved filter without throwing on blocked storage. Each store is
// probed independently so a readable sessionStorage can still answer when
// localStorage is denied. The first store with a saved value wins.
export function loadGateFilter(owner, eventId) {
  if (!eventId) return null
  const key = filterStorageKey(owner, eventId)
  for (const storage of stores()) {
    let raw
    try { raw = storage().getItem(key) } catch { continue }
    if (!raw) continue
    try {
      const parsed = JSON.parse(raw)
      return sanitizeFilter(parsed)
    } catch { /* Corrupt value; try the other store, then fall through. */ }
  }
  return null
}

// Persist the filter to whichever stores accept it. Returns `true` when at
// least one store took the write, so the UI can warn volunteers in a browser
// that cannot remember a filter across reloads. A `null` filter is saved as
// a cleared entry (removed, not an empty object) in every reachable store.
export function saveGateFilter(owner, eventId, filter) {
  if (!eventId) return false
  const key = filterStorageKey(owner, eventId)
  const sanitized = sanitizeFilter(filter)
  let saved = false
  for (const storage of stores()) {
    try {
      const target = storage()
      if (sanitized) target.setItem(key, JSON.stringify(sanitized))
      else target.removeItem(key)
      saved = true
    } catch { /* Blocked storage; try the other store. */ }
  }
  return saved
}

export function clearGateFilter(owner, eventId) {
  return saveGateFilter(owner, eventId, null)
}
