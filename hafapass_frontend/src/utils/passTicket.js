import i18next from 'i18next'
import { DEFAULT_EVENT_TIME_ZONE } from './eventTime'
import { doorCloses } from './eventEnd'
import { getServerNow } from './serverClock'
import { activeIntlLocale, DEFAULT_LANGUAGE, normalizeLanguage } from './locale'

const NIGHT_STATUS_STYLES = {
  cancelled: 'bg-red-100 text-red-800',
  refund_pending: 'bg-amber-100 text-amber-900',
  postponed: 'bg-amber-100 text-amber-900',
  checked_in: 'bg-emerald-100 text-emerald-800',
  transferred: 'bg-amber-100 text-amber-900',
  access_paused: 'bg-amber-100 text-amber-900',
  tonight: 'bg-brand-100 text-brand-900',
  upcoming: 'bg-brand-50 text-brand-800',
  past: 'bg-neutral-100 text-neutral-700',
}

function nightStatus(code, locale) {
  return {
    code,
    label: i18next.t(`passTicket.nightStatus.${code}`, { lng: normalizeLanguage(locale) || DEFAULT_LANGUAGE }),
    className: NIGHT_STATUS_STYLES[code],
  }
}

function localDateKey(value, timeZone = DEFAULT_EVENT_TIME_ZONE) {
  if (!value) return null
  const date = value instanceof Date ? value : new Date(value)
  if (Number.isNaN(date.valueOf())) return null
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: timeZone || DEFAULT_EVENT_TIME_ZONE,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date)
  const part = type => parts.find(item => item.type === type)?.value
  return `${part('year')}-${part('month')}-${part('day')}`
}

export function sortedChildTickets(childTickets = []) {
  return [...childTickets].sort((a, b) => {
    const aTime = a.event?.starts_at ? new Date(a.event.starts_at).getTime() : 0
    const bTime = b.event?.starts_at ? new Date(b.event.starts_at).getTime() : 0
    if (aTime !== bTime) return aTime - bTime
    return (a.id || 0) - (b.id || 0)
  })
}

/** A night goes by its own door, never the pass's last night. A postponed night
 *  is waiting for its new date, so it is not over. */
function nightIsOver(child, now) {
  const { event } = child
  if (event?.status === 'postponed') return false
  if (event?.status === 'completed') return true
  const end = doorCloses(event)
  return end !== null && end <= new Date(now).getTime()
}

/** When each night of these passes ends, for a page that stays open. */
export const nightEnds = tickets => tickets.flatMap(ticket => (ticket.child_tickets || []).map(child => doorCloses(child.event) ?? NaN))

export function getChildNightStatus(child, now = new Date(), { locale = activeIntlLocale() } = {}) {
  const tz = child.event?.timezone || DEFAULT_EVENT_TIME_ZONE
  const eventStatus = child.event?.status
  const blockReason = (child.admission_block_reason || '').toLowerCase()

  if (child.status === 'cancelled' || eventStatus === 'cancelled') {
    return nightStatus('cancelled', locale)
  }
  if (child.refund_pending || blockReason.includes('refund')) {
    return nightStatus('refund_pending', locale)
  }
  if (eventStatus === 'postponed') {
    return nightStatus('postponed', locale)
  }
  if (child.status === 'checked_in') {
    return nightStatus('checked_in', locale)
  }
  if (child.status === 'transferred') {
    return nightStatus('transferred', locale)
  }
  if (child.status === 'issued' && child.admission_allowed === false) {
    return nightStatus('access_paused', locale)
  }
  if (nightIsOver(child, now)) return nightStatus('past', locale)

  const startKey = localDateKey(child.event?.starts_at, tz)
  const nowKey = localDateKey(now, tz)
  const startMs = child.event?.starts_at ? new Date(child.event.starts_at).getTime() : null
  const endMs = doorCloses(child.event)
  const nowMs = now instanceof Date ? now.getTime() : new Date(now).getTime()

  if (child.status === 'issued' && (
    (startKey && nowKey && startKey === nowKey) ||
    (startMs !== null && endMs !== null && startMs <= nowMs && endMs >= nowMs)
  )) {
    return nightStatus('tonight', locale)
  }
  if (child.status === 'issued' && ((startKey && nowKey && startKey > nowKey) || (startMs !== null && startMs > nowMs))) {
    return nightStatus('upcoming', locale)
  }
  return nightStatus('past', locale)
}

/** The night to put on top: tonight's, else the next one, else the latest that
 *  is not over. A night that is over is never on top; it stays in the list. */
export function selectSpotlightNight(childTickets = [], now = new Date()) {
  const ordered = sortedChildTickets(childTickets)
  if (ordered.length === 0) return { kind: null, ticket: null, ordered }

  const nowMs = now instanceof Date ? now.getTime() : new Date(now).getTime()
  const isActiveIssued = child => child.status === 'issued' && child.event?.status === 'published' && child.admission_allowed !== false && !nightIsOver(child, now)

  const tonight = ordered.find(child => {
    if (!isActiveIssued(child)) return false
    const tz = child.event?.timezone || DEFAULT_EVENT_TIME_ZONE
    const startKey = localDateKey(child.event?.starts_at, tz)
    const nowKey = localDateKey(now, tz)
    const startMs = child.event?.starts_at ? new Date(child.event.starts_at).getTime() : null
    const endMs = doorCloses(child.event)
    return (startKey && nowKey && startKey === nowKey) || (startMs !== null && endMs !== null && startMs <= nowMs && endMs >= nowMs)
  })
  if (tonight) return { kind: 'tonight', ticket: tonight, ordered }

  const upcoming = ordered.find(child => {
    if (!isActiveIssued(child)) return false
    const tz = child.event?.timezone || DEFAULT_EVENT_TIME_ZONE
    const startKey = localDateKey(child.event?.starts_at, tz)
    const nowKey = localDateKey(now, tz)
    const startMs = child.event?.starts_at ? new Date(child.event.starts_at).getTime() : null
    return (startKey && nowKey && startKey > nowKey) || (startMs !== null && startMs > nowMs)
  })
  if (upcoming) return { kind: 'next', ticket: upcoming, ordered }

  const left = ordered.filter(child => !nightIsOver(child, now)).reverse()
  const ticket = left.find(child => child.status !== 'cancelled' && child.event?.status !== 'cancelled') || left[0] || null
  return { kind: ticket ? 'recent' : null, ticket, ordered }
}

/** The one ticket "Show my ticket" can open without guessing, or null when the
 *  holder has to choose from their tickets. An ordinary order opens its first
 *  ticket. A single pass opens the night that is on, or the next one, never a
 *  night that is over. Several passes, a pass for a family, or a pass bought
 *  with other tickets all lead to the list. */
export function ticketToShow(tickets, admits, now = getServerNow()) {
  const isPass = ticket => ticket.pass_parent || (ticket.is_pass && !ticket.pass_child)
  if (!tickets.some(isPass)) return tickets.find(admits) || null
  const [pass] = tickets
  if (tickets.length > 1 || pass.admissions_per_night > 1) return null
  const nights = (pass.child_tickets || []).filter(admits)
  const { kind, ticket } = selectSpotlightNight(nights, new Date(now))
  return kind === 'tonight' || kind === 'next' ? ticket : null
}

export function childTicketHref(child, orderId) {
  const rawUrl = child.ticket_url || (
    (child.display_credential || child.display_token)
      ? `/tickets/${encodeURIComponent(child.display_credential || child.display_token)}`
      : null
  )
  if (!rawUrl) return null
  if (!orderId) return rawUrl
  const separator = rawUrl.includes('?') ? '&' : '?'
  return `${rawUrl}${separator}order=${encodeURIComponent(orderId)}`
}
