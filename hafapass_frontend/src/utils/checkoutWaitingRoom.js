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

export function clearWaitingRoomAdmission(slug) {
  admissions.delete(slug)
  try { sessionStorage.removeItem(admissionKey(slug)) } catch { /* storage can be blocked */ }
}

function bestPositionKey(slug) {
  return `hafapass.waiting-room.best-position.${slug}`
}

export function getWaitingRoomBestPosition(slug) {
  try {
    const raw = sessionStorage.getItem(bestPositionKey(slug))
    const stored = raw === null ? null : Number(raw)
    if (Number.isInteger(stored) && stored >= 1) return stored
    if (raw === null) return null
  } catch { /* fall back to in-memory map when storage is blocked */ }
  const cached = bestPositions.get(slug)
  return Number.isInteger(cached) && cached >= 1 ? cached : null
}

export function updateWaitingRoomBestPosition(slug, position) {
  const current = getWaitingRoomBestPosition(slug)
  const valid = Number.isInteger(position) && position >= 1
  if (!valid) return current
  const next = current === null ? position : Math.min(current, position)
  bestPositions.set(slug, next)
  try { sessionStorage.setItem(bestPositionKey(slug), String(next)) } catch { /* keep position in memory */ }
  return next
}

export function clearWaitingRoomBestPosition(slug) {
  bestPositions.delete(slug)
  try { sessionStorage.removeItem(bestPositionKey(slug)) } catch { /* storage can be blocked */ }
}
