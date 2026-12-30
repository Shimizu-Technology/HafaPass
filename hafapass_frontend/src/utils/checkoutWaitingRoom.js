const visitorKey = 'hafapass.waiting-room.visitor'
const admissions = new Map()
const bestPositions = new Map()
let visitorId

export const waitingRoomPath = slug => `/events/${encodeURIComponent(slug)}/waiting-room`
export const waitingRoomRequired = error => error?.response?.status === 409 && error.response.data?.code === 'waiting_room_required'

export function waitingRoomVisitorId() {
  if (visitorId) return visitorId

  try { visitorId = sessionStorage.getItem(visitorKey) } catch { /* storage can be blocked */ }
  if (!visitorId) {
    try { visitorId = localStorage.getItem(visitorKey) } catch { /* storage can be blocked */ }
  }
  if (!/^[0-9a-f]{64}$/.test(visitorId || '')) {
    visitorId = Array.from(crypto.getRandomValues(new Uint8Array(32)), byte => byte.toString(16).padStart(2, '0')).join('')
    try { localStorage.setItem(visitorKey, visitorId) } catch { /* keep the ID in memory */ }
  }
  // The tab keeps its original ID if a second tab generates another one.
  try { sessionStorage.setItem(visitorKey, visitorId) } catch { /* keep the ID in memory */ }
  return visitorId
}

function admissionKey(slug) {
  return `hafapass.waiting-room.admission.${slug}`
}

export function getWaitingRoomAdmission(slug) {
  let admission = admissions.get(slug)
  if (!admission) {
    try { admission = JSON.parse(sessionStorage.getItem(admissionKey(slug))) } catch { /* no saved admission */ }
  }
  return typeof admission?.token === 'string' && admission.expiresAt > Date.now()
    ? admission.token
    : null
}

export function saveWaitingRoomAdmission(slug, { admission_token, expires_at, expires_in_seconds }) {
  const expiresAt = Number.isFinite(expires_in_seconds)
    ? Date.now() + expires_in_seconds * 1_000
    : Date.parse(expires_at)
  const admission = { token: admission_token, expiresAt }
  admissions.set(slug, admission)
  try { sessionStorage.setItem(admissionKey(slug), JSON.stringify(admission)) } catch { /* keep admission in memory */ }
}

/** An event that got a new link keeps the place someone already has in its line. */
export function carryWaitingRoomAdmission(from, to) {
  if (!getWaitingRoomAdmission(from) || getWaitingRoomAdmission(to)) return
  let admission = admissions.get(from)
  if (!admission) admission = JSON.parse(sessionStorage.getItem(admissionKey(from)))
  saveWaitingRoomAdmission(to, { admission_token: admission.token, expires_at: new Date(admission.expiresAt).toISOString() })
}

export function clearWaitingRoomAdmission(slug) {
  admissions.delete(slug)
  try { sessionStorage.removeItem(admissionKey(slug)) } catch { /* storage can be blocked */ }
}

function bestPositionKey(slug) {
  return `hafapass.waiting-room.best-position.${slug}`
}

function progressScope(generation, entryId) {
  const validGeneration = Number.isInteger(generation) && generation >= 1
  const validEntryId = Number.isInteger(entryId) && entryId >= 1
  return validGeneration && validEntryId ? `${generation}:${entryId}` : null
}

function normalizeBand(band) {
  if (!band || typeof band !== 'object') return null
  const min = band.min
  const max = band.max ?? null
  if (!Number.isInteger(min) || min < 1) return null
  if (max !== null && (!Number.isInteger(max) || max < min)) return null
  return { min, max }
}

function isBetterBand(candidate, current) {
  if (!candidate) return false
  if (!current) return true
  if (candidate.min !== current.min) return candidate.min < current.min
  return (candidate.max ?? Infinity) < (current.max ?? Infinity)
}

function parseStoredProgress(raw) {
  if (raw === null || raw === undefined) return null
  const asNum = Number(raw)
  if (Number.isInteger(asNum) && asNum >= 1) {
    return { scope: null, position: asNum, band: null }
  }
  try {
    const parsed = JSON.parse(raw)
    if (!parsed || typeof parsed !== 'object') return null
    const scope = typeof parsed.scope === 'string' && parsed.scope.length > 0 ? parsed.scope : null
    const position = Number.isInteger(parsed.position) && parsed.position >= 1 ? parsed.position : null
    const band = normalizeBand(parsed.band)
    if (position === null && band === null) return null
    return { scope, position, band }
  } catch {
    return null
  }
}

export function getWaitingRoomProgress(slug) {
  try {
    const raw = sessionStorage.getItem(bestPositionKey(slug))
    if (raw === null) return null
    return parseStoredProgress(raw)
  } catch { /* fall back to in-memory map when storage is blocked */ }
  return bestPositions.get(slug) || null
}

export function updateWaitingRoomProgress(slug, { generation, entry_id: entryId, position, position_band: positionBand } = {}) {
  const incomingScope = progressScope(generation, entryId)
  const stored = getWaitingRoomProgress(slug)
  const sameEntry = !stored || !incomingScope || stored.scope === incomingScope
  const current = sameEntry ? stored : null

  const validPosition = Number.isInteger(position) && position >= 1 ? position : null
  const validBand = normalizeBand(positionBand)

  let nextPosition = current?.position ?? null
  let nextBand = current?.band ?? null

  if (validPosition !== null) {
    nextPosition = nextPosition === null ? validPosition : Math.min(nextPosition, validPosition)
    nextBand = null
  } else if (nextPosition === null && validBand && isBetterBand(validBand, nextBand)) {
    nextBand = validBand
  }

  const next = nextPosition !== null || nextBand !== null
    ? { scope: incomingScope ?? current?.scope ?? null, position: nextPosition, band: nextBand }
    : null

  if (next) {
    bestPositions.set(slug, next)
    try { sessionStorage.setItem(bestPositionKey(slug), JSON.stringify(next)) } catch { /* keep progress in memory */ }
  } else if (!sameEntry) {
    clearWaitingRoomBestPosition(slug)
  }

  return { position: next?.position ?? null, position_band: next?.band ?? null }
}

export function getWaitingRoomBestPosition(slug) {
  return getWaitingRoomProgress(slug)?.position ?? null
}

export function updateWaitingRoomBestPosition(slug, position) {
  return updateWaitingRoomProgress(slug, { position }).position
}

export function clearWaitingRoomBestPosition(slug) {
  bestPositions.delete(slug)
  try { sessionStorage.removeItem(bestPositionKey(slug)) } catch { /* storage can be blocked */ }
}
