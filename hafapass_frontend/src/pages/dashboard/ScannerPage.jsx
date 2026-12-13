import { OFFLINE_SCANNER_ACCESS_NOTE } from '../../utils/roles'
import useOperationalListing from '../../hooks/useOperationalListing'
import OperationalSearch from '../../components/OperationalSearch'
import OperationalPagination from '../../components/OperationalPagination'
import JournalRecovery from '../../components/admissions/JournalRecovery'
import SavedJournalExports from '../../components/admissions/SavedJournalExports'
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react'
import { flushSync } from 'react-dom'
import {
  AlertTriangle, Camera, CheckCircle2, CloudOff, Download, Filter, Loader2, LogIn, LogOut, RefreshCw,
  RotateCcw, Search, ShieldCheck, Smartphone, StopCircle, Users, Volume2, VolumeX, XCircle,
} from 'lucide-react'
import { Link, useLocation, useSearchParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import { WORKSPACE_WIDTHS } from '../../utils/workspace'
import apiClient, { getApiAuthContext, subscribeApiAuthContext } from '../../api/client'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDateTime } from '../../utils/eventTime'
import { AGE_RULE_FORMAT, SCANNER_CLOCK_SKEW_LIMIT, coversIdScope, hasCurrentAgeRules, offlineIdScope } from '../../utils/scannerAgeRules'
import {
  acknowledgeScanRejections, unacknowledgedScanRejections, applySyncResults, captureAdmissionAccessContext, captureOrganizationAdmissionContexts, currentScannerOwner, clearEventAdmissionData, loadAuthorizedScanner, loadPendingDeviceIdentity, localDenialReceipt, localScanState, queueAdmission, queueExit,
  queuedActions, queueReversal, loadDevice, invalidateManifestAccess, saveDevice, saveVerifiedManifest, sha256Hex, purgeExpiredAdmissionAccess, verifyLegacyJournalOwner,
  manifestDownloadedAt, purgeRefusedAdmissionAccess, verifyManifestCandidate,
} from '../../utils/admissionStore'
import { LIST_OUT_OF_DATE, createManifestRefreshScheduler, formatListAge, isListStale } from '../../utils/manifestRefresh'
import { MANIFEST_STATUS_LABELS, manifestAdmissionAvailable, searchManifestTickets } from '../../utils/offlineAttendeeSearch'
import { evaluateLocalReEntry, formatGateTime, formatReEntryFeedback, serviceDayString } from '../../utils/reEntryRules'
import { scannerBindingRevision, scannerWithdrawalRevision, subscribeScannerBinding } from '../../utils/scannerAccountBinding'
import {
  availableLanes, clearGateFilter, filterIsActive, isAllowedLane, loadGateFilter, sanitizeFilter, saveGateFilter, ticketLane,
} from '../../utils/scannerGateFilter'
import useScreenWakeLock from '../../hooks/useScreenWakeLock'
import useCameraRecovery from '../../hooks/useCameraRecovery'
import useScanSound from '../../hooks/useScanSound'
import DoorScanCard from '../../components/admissions/DoorScanCard'
import VerificationOverlay from '../../components/admissions/VerificationOverlay'
import ReEntryLeadOverride from '../../components/admissions/ReEntryLeadOverride'

const LOOKUP_STATUS_LABELS = {
  issued: 'Issued', checked_in: 'Already checked in', cancelled: 'Cancelled',
  transferred: 'Transferred', refund_pending: 'Refund pending', payment_blocked: 'Payment blocked',
}

const browserIdentifier = () => {
  const key = 'hafapass_scanner_browser_id'
  let identifier = window.localStorage.getItem(key)
  if (!identifier) {
    identifier = `browser-${crypto.randomUUID()}`
    window.localStorage.setItem(key, identifier)
  }
  return identifier
}

const credentialValue = raw => {
  const value = raw.trim()
  try {
    const parsed = new URL(value)
    return parsed.pathname.split('/').filter(Boolean).at(-1) || value
  } catch {
    return value
  }
}

const refusalStorageKey = (owner, eventId) => `hafapass:scanner-refusal:v1:${encodeURIComponent(owner || 'guest')}:${eventId}`
const refusalStores = () => [() => window.localStorage, () => window.sessionStorage]
function hasStoredRefusal(owner, eventId) {
  return refusalStores().some(storage => {
    try { return storage().getItem(refusalStorageKey(owner, eventId)) !== null }
    catch { return true } // Unreadable refusal evidence cannot authorize offline entry.
  })
}
function saveStoredRefusal(owner, eventId, token) {
  let saved = false
  for (const storage of refusalStores()) {
    try { storage().setItem(refusalStorageKey(owner, eventId), token); saved = true } catch { /* Try the other storage. */ }
  }
  if (!saved) {
    // Quota failures may still permit deletion. Remove only this event's restore
    // pointer so an offline remount cannot rediscover its unquarantined cache.
    try {
      if (window.localStorage.getItem('hafapass_scanner_event_id') === String(eventId)) window.localStorage.removeItem('hafapass_scanner_event_id')
    } catch { /* Unreadable storage is blocked by hasStoredRefusal. */ }
  }
  return saved
}
function storedRefusalTokens(owner, eventId) {
  const tokens = []
  for (const storage of refusalStores()) {
    try {
      const token = storage().getItem(refusalStorageKey(owner, eventId))
      if (token !== null) tokens.push(token)
    } catch { /* hasStoredRefusal keeps unreadable storage blocked. */ }
  }
  return tokens
}
function clearStoredRefusal(owner, eventId, tokens) {
  const allowed = new Set(Array.isArray(tokens) ? tokens : [tokens])
  for (const storage of refusalStores()) {
    try {
      const key = refusalStorageKey(owner, eventId)
      if (allowed.has(storage().getItem(key))) storage().removeItem(key)
    } catch { /* Keep entry paused if refusal evidence cannot be cleared. */ }
  }
  return !hasStoredRefusal(owner, eventId)
}
function canPersistRefusal(owner, eventId) {
  // A readable but unwritable store cannot remember a later denial. Probe an
  // exclusively owned key; never replace or clear the actual refusal key.
  const token = crypto.randomUUID()
  const key = `${refusalStorageKey(owner, eventId)}:probe:${token}`
  let available = false
  for (const storage of refusalStores()) {
    let verified = false
    try {
      const target = storage()
      target.setItem(key, token)
      verified = target.getItem(key) === token
      if (target.getItem(key) === token) target.removeItem(key)
      verified = verified && target.getItem(key) === null
    } catch { verified = false /* Try the other store; unreadable stores remain quarantined. */ }
    available ||= verified
  }
  return available
}

const localDay = (value, timeZone) => {
  try { return new Intl.DateTimeFormat('en-CA', { timeZone: timeZone || DEFAULT_EVENT_TIME_ZONE, year: 'numeric', month: '2-digit', day: '2-digit' }).format(value) }
  catch { return new Intl.DateTimeFormat('en-CA', { timeZone: DEFAULT_EVENT_TIME_ZONE, year: 'numeric', month: '2-digit', day: '2-digit' }).format(value) }
}

// Only published events can issue scanner manifests, so drafts and other
// states are never chosen automatically. Prefer what is on today (live first,
// then later today, then earlier today), then the soonest upcoming event, then
// the most recent past one. Returns null when no published event is listed,
// leaving the selection empty rather than preparing a draft or cancelled event.
function defaultScannerEvent(events, now = Date.now()) {
  const ranked = events.filter(event => event.status === 'published').map(event => {
    const start = Date.parse(event.starts_at || '')
    const parsedEnd = Date.parse(event.ends_at || '')
    const end = Number.isFinite(parsedEnd) ? parsedEnd : start
    if (!Number.isFinite(start)) return { event, rank: [4, 0] }
    const today = localDay(now, event.timezone)
    const onToday = (start <= now && now < end) || localDay(start, event.timezone) === today || localDay(end, event.timezone) === today
    if (onToday) return { event, rank: end > now ? [0, start] : [1, -end] }
    return { event, rank: start > now ? [2, start] : [3, -end] }
  })
  ranked.sort((first, second) => first.rank[0] - second.rank[0] || first.rank[1] - second.rank[1])
  return ranked[0]?.event || null
}

// Bounded lookups through the same scan-scoped list: everything published that
// ended within the last day or is still to come (soonest first), and only if
// none exists, the latest published events. A failed or slow lookup falls back
// to the visible page after the deadline; it never blocks device preparation or
// widens event selection. Abandoning the page aborts it immediately.
const SCANNER_DEFAULT_LOOKUP_DEADLINE_MS = 4000
const SCAN_PREVIEW_TIMEOUT_MS = 3000
const UNKNOWN_REFRESH_INTERVAL_MS = 5000
const REAR_CAMERA_CONSTRAINTS = { video: { facingMode: { ideal: 'environment' } } }
const scannerPolicyMessages = {
  refused: 'Reconnect and verify scanner access before scanning.',
  authorizationExpired: 'This scanner authorization expired. Reconnect before scanning.',
  manifestExpired: 'The saved ticket list is missing or expired. Reconnect before scanning.',
}
const scannerPolicyError = policy => Object.assign(new Error(scannerPolicyMessages[policy]), { scannerPolicy: policy })

function retryDelayMs(error) {
  const value = error.response?.headers?.['retry-after'] ?? error.response?.data?.retry_after
  const seconds = value == null || value === '' ? NaN : Number(value)
  const date = typeof value === 'string' && !Number.isFinite(seconds) ? Date.parse(value) : NaN
  const delay = Number.isFinite(seconds) ? seconds * 1000 : Number.isFinite(date) ? date - Date.now() : 15_000
  return Math.min(300_000, Math.max(5000, delay))
}

async function scannerDefaultCandidates(config, q) {
  const parent = config.signal
  if (parent?.aborted) throw new DOMException('Scanner context changed', 'AbortError')
  const controller = new AbortController()
  let timer
  let abandon
  const deadline = new Promise((resolve, reject) => {
    timer = window.setTimeout(() => { controller.abort(); resolve([]) }, SCANNER_DEFAULT_LOOKUP_DEADLINE_MS)
    abandon = () => { controller.abort(); reject(new DOMException('Scanner context changed', 'AbortError')) }
  })
  parent?.addEventListener('abort', abandon, { once: true })
  const lookup = async params => {
    const response = await apiClient.get('/organizer/events', { ...config, signal: controller.signal, params: { purpose: 'scan', status: 'published', q, ...params } })
    return (response.data.events || []).filter(event => event.permissions?.scan !== false)
  }
  const candidates = (async () => {
    const current = await lookup({ ends_after: new Date(Date.now() - 86_400_000).toISOString(), order: 'starts_at', per_page: 50 })
    return current.length ? current : await lookup({ order: '-starts_at', per_page: 20 })
  })()
  // Whichever promise loses the race must not surface as an unhandled rejection.
  candidates.catch(() => {})
  deadline.catch(() => {})
  try {
    return await Promise.race([candidates, deadline])
  } catch (lookupError) {
    if (parent?.aborted) throw lookupError
    return []
  } finally {
    window.clearTimeout(timer)
    parent?.removeEventListener('abort', abandon)
  }
}

const ageStatusKey = (owner, eventId) => `hafapass:scanner-age:v2:${encodeURIComponent(owner)}:${eventId}`

function savedAgeStatus(key) {
  try { return JSON.parse(window.sessionStorage.getItem(key)) || {} }
  catch { return {} }
}

function observedScanTime({ clock, skewMs }) {
  return clock ? clock.serverTime + performance.now() - clock.sampledAt : Date.now() + (Number(skewMs) || 0)
}

const HEADCOUNT_FORMAT = new Intl.NumberFormat('en-US')

const SYNC_REJECTION_MESSAGES = {
  already_admitted: 'Already admitted on another device',
  cancelled: 'Cancelled ticket',
  refunded: 'Refunded ticket',
  revoked: 'Revoked ticket',
  credential_revoked: 'Ticket code replaced or revoked',
  credential_not_in_manifest: 'Ticket code not on event list',
  transferred: 'Transferred ticket',
  disputed: 'Payment disputed',
  payment_blocked: 'Payment blocked',
  inventory_retained: 'Ticket held after cancellation or refund',
  unfulfilled: 'Unfulfilled ticket',
  wrong_event: 'Wrong event ticket',
  event_unavailable: 'Event check-in unavailable',
  pass_container: 'Scan the ticket for this night',
  ticket_not_found: 'Ticket not found',
  not_admissible: 'Ticket is not valid for entry',
  device_authorization_expired: 'Scanner access expired',
  manifest_not_active: 'Ticket list out of date',
  manifest_not_found: 'Ticket list out of date',
  scan_time_invalid: 'Device clock out of sync',
}

function trustedLocalPriorScanAt(state) {
  if (!state) return null
  if (['conflict', 'rejected'].includes(state.status) || state.reason_code === 'already_admitted') {
    if (state.prior_time_authoritative === true) {
      return state.last_entry_at || state.occurred_at || null
    }
    return state.reason_code === 'already_admitted' ? (state.details?.prior_entry_at || null) : null
  }
  return state.last_entry_at || state.occurred_at || null
}

function authoritativePriorScanAt(state, ticket, manifestGeneratedAt = null) {
  const manifestTime = ticket?.checked_in_at || ticket?.last_entry_at || null
  const localTime = trustedLocalPriorScanAt(state)
  if (['conflict', 'rejected'].includes(state?.status) || state?.reason_code === 'already_admitted') {
    if (!localTime) return manifestTime || null
    if (!manifestTime) return localTime
    const reconciledMs = Date.parse(state?.reconciled_at || '')
    const manifestGeneratedMs = Date.parse(manifestGeneratedAt || '')
    if (Number.isFinite(reconciledMs)) {
      if (Number.isFinite(manifestGeneratedMs) && manifestGeneratedMs > reconciledMs) {
        return manifestTime
      }
      return localTime
    }
    const localTimeMs = Date.parse(localTime)
    if (Number.isFinite(manifestGeneratedMs) && Number.isFinite(localTimeMs) && manifestGeneratedMs < localTimeMs) {
      return localTime
    }
    return manifestTime
  }
  return localTime || manifestTime || null
}

function admissionAcknowledgement(current, receipt, timezone = DEFAULT_EVENT_TIME_ZONE) {
  const result = receipt.result || receipt.status
  const { buyer_name: _cachedBuyer, ...priorTicket } = current.ticket || {}
  const mergedTicket = receipt.ticket ? { ...priorTicket, ...receipt.ticket } : current.ticket
  let next
  if (receipt.kind === 'id_denied') {
    next = result === 'accepted'
      ? { type: 'error', message: 'ID denied — do not admit', detail: 'Denial recorded. Occupancy is unchanged.', ticket: mergedTicket }
      : { type: 'warning', message: 'ID denial could not be recorded', detail: 'Scan again to use the current ID requirements.', ticket: mergedTicket }
  } else if (receipt.kind === 'exit') {
    if (result === 'accepted') {
      next = {
        type: 'exit_success',
        soundKind: 'exit',
        message: 'Exit confirmed',
        detail: 'The server recorded this guest’s exit.',
        ticket: mergedTicket,
      }
    } else {
      const formatted = formatReEntryFeedback(receipt.reason_code, receipt.details, timezone)
      next = formatted
        ? { ...formatted, ticket: mergedTicket }
        : { type: result === 'conflict' ? 'warning' : 'error', message: 'Exit not recorded', detail: 'Ask a door manager to check the ticket status.', ticket: mergedTicket }
    }
  } else if (result === 'accepted') {
    const isReEntry = receipt.reason_code === 're_entered' || receipt.details?.re_entry === true
    const reEntryNum = receipt.details?.re_entry_number
    next = {
      type: 'success',
      badge: isReEntry ? (reEntryNum ? `Re-entered (#${reEntryNum})` : 'Re-entered') : null,
      message: isReEntry ? 'Re-entry confirmed' : 'Admission confirmed',
      detail: isReEntry ? 'The server confirmed this re-entry.' : 'The server confirmed this entry.',
      ticket: mergedTicket,
    }
  } else if (receipt.reason_code === 'verification_required') {
    next = { type: 'warning', message: 'This ticket needs door verification', detail: 'Scan the ticket again to review the current door instructions.', ticket: mergedTicket }
  } else if (receipt.reason_code === 'refund_pending') {
    next = { type: 'error', message: 'Refund pending — do not admit', detail: 'Entry is paused while this ticket’s refund is unresolved. Ask a door manager to check its current status.', ticket: mergedTicket }
  } else if (receipt.details?.winner_by_occurred_at === true) {
    const winningTime = formatGateTime(receipt.occurred_at, timezone)
    next = {
      type: 'warning',
      soundKind: 'already_inside',
      headline: 'Earlier scan recorded',
      message: winningTime ? `Earlier scan recorded — ${winningTime}` : 'Earlier scan recorded',
      detail: 'Another gate also scanned this ticket while offline. This device’s earlier scan was kept as the entry time and flagged for door lead review.',
      ticket: mergedTicket,
      overridable: true,
      priorScanAt: null,
    }
  } else {
    const formatted = formatReEntryFeedback(receipt.reason_code, receipt.details, timezone)
    next = formatted
      ? { ...formatted, ticket: mergedTicket, priorScanAt: receipt.details?.prior_entry_at || null }
      : {
          type: result === 'conflict' ? 'warning' : 'error',
          message: SYNC_REJECTION_MESSAGES[receipt.reason_code] || 'Do not admit — scan rejected',
          detail: 'The server refused this entry. Ask a door manager to check the ticket and saved scan.',
          ticket: mergedTicket,
          priorScanAt: receipt.reason_code === 'already_admitted'
            ? (receipt.details?.prior_entry_at || receipt.checked_in_at || mergedTicket?.checked_in_at || mergedTicket?.last_entry_at || null)
            : null,
        }
  }
  // A verdict that arrives while the guest waits is the door decision. Later
  // receipts for an already-decided scan update the panel, not the overlay,
  // except a confirmation: an amber "Already scanned" overlay must not keep
  // contradicting a panel that now says "Admission confirmed", so it clears.
  // Explicitly clear priorScanAt before applying next so a superseded duplicate
  // timestamp never leaks onto a later confirmed admit, refusal, or exit.
  const isSuccess = next.type === 'success' || next.type === 'exit_success'
  if (current.type === 'pending') return { ...current, priorScanAt: null, ...next, alertType: next.type }
  return { ...current, priorScanAt: null, ...next, alertType: isSuccess && current.alertType !== next.type ? undefined : current.alertType }
}

function overlaySubtext(headline, message) {
  if (!message) return null
  const normalizedHeadline = headline.trim().toLowerCase()
  let text = message.trim()
  if (text.toLowerCase() === normalizedHeadline) return null
  const escapedHeadline = headline.trim().replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  text = text
    .replace(new RegExp(`^${escapedHeadline}\\s*[—–-]\\s*`, 'i'), '')
    .replace(new RegExp(`\\s*[—–-]\\s*${escapedHeadline}$`, 'i'), '')
    .trim()
  if (!text || text.toLowerCase() === normalizedHeadline) return null
  return text.charAt(0).toUpperCase() + text.slice(1)
}

// Full-screen door feedback, readable at arm's length in a dark, loud venue.
// The result panel stays the live announcement; a held refusal is also a modal
// alert dialog so keyboard and screen-reader users meet the verdict first.
const OVERLAY_STYLES = {
  warning: ['bg-amber-500 text-neutral-950', AlertTriangle, 'Check ticket'],
  error: ['bg-red-700 text-white', XCircle, 'Do not admit'],
}
export const ADMITTED_OVERLAY_MS = 1200
const SCAN_VIBRATION_PATTERNS = {
  admit: 80,
  exit: [50, 40, 50],
  verify: [180],
  already_inside: [120, 50, 120, 50, 180],
  refuse: [100, 60, 100],
}
// Camera reads of a code that was just decided are ignored this long after its
// result (and while it stays in view), so a guest who keeps holding up an
// admitted ticket does not trigger "Already scanned on this device".
export const SAME_CREDENTIAL_QUIET_MS = 5000
// A tap or key meant for the previous result must not clear the one that just
// replaced it, so a newly shown overlay ignores dismissal this long.
export const OVERLAY_TAP_GUARD_MS = 400
export const SCAN_RESULT_MESSAGE_ID = 'scan-result-message'

// How current this phone's saved ticket list is. It re-renders itself every
// half minute so the age stays true without re-rendering the whole scanner.
// Inside live regions and dialogs pass `at` (when the guest was checked or the
// search ran) so screen readers do not re-announce a verdict as it ages.
function ListAge({ checkedAt, at, id, className = '', staleClassName = '', staleLabel = LIST_OUT_OF_DATE, testId = 'scanner-list-age' }) {
  const [tickNow, setNow] = useState(() => Date.now())
  const frozen = at !== undefined
  useEffect(() => {
    if (frozen) return undefined
    setNow(Date.now())
    const timer = window.setInterval(() => setNow(Date.now()), 30_000)
    return () => window.clearInterval(timer)
  }, [checkedAt, frozen])
  const now = frozen ? at : tickNow
  const stale = isListStale(checkedAt, now)
  return <span id={id} data-testid={testId} data-stale={stale} className={`${className} ${stale ? staleClassName : ''}`}>
    {formatListAge(checkedAt, now)}{stale && staleLabel && Number.isFinite(checkedAt) ? ` · ${staleLabel}` : ''}
  </span>
}

// A code missing from a list that may be out of date is not proof the ticket is
// invalid: credentials are hash-only, so a ticket sold after this phone's last
// download cannot be checked here. Hold the guest rather than refusing them.
function unverifiableTicketResult(listCheckedAt, latency) {
  return {
    type: 'warning',
    headline: 'Can’t verify on this phone',
    message: 'Don’t admit yet. Send the guest to the help table, or reconnect and scan again.',
    detail: 'This ticket may be newer than this phone’s ticket list.',
    listCheckedAt,
    listAgeAt: Date.now(),
    latency,
  }
}

// The signed list keeps recent codes a ticket no longer uses: cancellations,
// refunds and transfers replace the code, and so does a buyer refreshing it.
// That is proof, so the old code is refused in red, never held as unknown.
const REPLACED_CODE_LABELS = { cancelled: 'Cancelled ticket', transferred: 'Transferred ticket',
  payment_blocked: 'Payment blocked', refund_pending: 'Refund pending — do not admit' }
function replacedCredentialResult(ticket, latency) {
  if (['valid', 'admitted'].includes(ticket.state)) {
    // The ticket now has a newer code, possibly held by a new owner. Name no one.
    return { type: 'error', message: 'Old ticket code',
      detail: 'This QR code was replaced. Ask the guest to open their current ticket, or send them to the help table.', latency }
  }
  return { type: 'error', message: REPLACED_CODE_LABELS[ticket.state] || 'Ticket is not valid',
    detail: 'This QR code is no longer valid. Ask a door manager before admitting.', ticket, latency }
}

function ScanResultOverlay({ id, type, ticket, headline: customHeadline, subtext, badge, priorScanAt, timezone, listCheckedAt, listAgeAt, onDismiss, onGesture }) {
  const dialogRef = useRef(null)
  const buttonRef = useRef(null)
  const headlineId = useId()
  const listAgeId = useId()
  const armedRef = useRef(false)
  const [armed, setArmed] = useState(false)
  const isTransient = type === 'success' || type === 'exit_success'
  const persistent = !isTransient
  const dismiss = useCallback(() => {
    if (!armedRef.current) return
    // Each dismissal is a tap or key press, which lets iOS resume audio.
    onGesture?.()
    onDismiss(id)
  }, [id, onDismiss, onGesture])
  useEffect(() => {
    const timer = window.setTimeout(() => { armedRef.current = true; setArmed(true) }, OVERLAY_TAP_GUARD_MS)
    return () => window.clearTimeout(timer)
  }, [])
  useEffect(() => {
    if (!persistent) {
      const timer = window.setTimeout(() => onDismiss(id), ADMITTED_OVERLAY_MS)
      return () => window.clearTimeout(timer)
    }
    // Refusals wait for a tap. Keep focus inside the dialog so Enter, Space or
    // Escape dismisses it, then return focus to where staff were working.
    const button = buttonRef.current
    const previous = document.activeElement
    button?.focus({ preventScroll: true })
    const onKey = event => {
      if (event.key === 'Escape') { event.preventDefault(); dismiss() }
      else if (event.key === 'Tab') { event.preventDefault(); button?.focus({ preventScroll: true }) }
    }
    const onFocusIn = event => { if (!dialogRef.current?.contains(event.target)) button?.focus({ preventScroll: true }) }
    document.addEventListener('keydown', onKey)
    document.addEventListener('focusin', onFocusIn)
    return () => {
      document.removeEventListener('keydown', onKey)
      document.removeEventListener('focusin', onFocusIn)
      const active = document.activeElement
      if ((active === button || active === document.body || !active) && previous instanceof HTMLElement && previous.isConnected) {
        previous.focus({ preventScroll: true })
      }
    }
  }, [dismiss, id, onDismiss, persistent])
  const layout = 'flex flex-col items-center justify-center gap-4 overflow-y-auto px-6 py-8 text-center [overflow-wrap:anywhere]'
  if (!persistent) {
    const isExit = type === 'exit_success'
    // The admitted/exited flash is visual only (the panel announces it) and clears itself.
    return (
      <div aria-hidden="true" onClick={dismiss} data-testid="scan-result-overlay" data-result={type} data-armed={armed}
        className={`fixed inset-0 z-[60] overflow-y-auto ${isExit ? 'bg-sky-800' : 'bg-emerald-800'}`}>
        <div className="flex min-h-full items-center justify-center">
          <DoorScanCard ticket={ticket} exitMode={isExit} badge={badge} />
        </div>
      </div>
    )
  }
  const [classes, Icon, defaultHeadline] = OVERLAY_STYLES[type]
  const headline = customHeadline || defaultHeadline
  const displaySubtext = overlaySubtext(headline, subtext)
  const formattedPriorTime = priorScanAt ? formatGateTime(priorScanAt, timezone) : null
  const showPriorTime = Boolean(formattedPriorTime && (!displaySubtext || !displaySubtext.includes(formattedPriorTime)))
  return (
    <div ref={dialogRef} role="alertdialog" aria-modal="true" aria-labelledby={headlineId} aria-describedby={SCAN_RESULT_MESSAGE_ID}
      data-testid="scan-result-overlay" data-result={type} data-armed={armed}
      className={`fixed inset-0 z-[60] ${classes}`}>
      <button ref={buttonRef} type="button" onClick={dismiss} aria-label={`${headline}. Dismiss scan result`}
        aria-describedby={listCheckedAt !== undefined ? listAgeId : undefined}
        className={`h-full w-full focus:outline-none ${layout}`}>
        <Icon aria-hidden="true" className="h-20 w-20 shrink-0 sm:h-24 sm:w-24" strokeWidth={2.5} />
        <span id={headlineId} className="font-display text-4xl font-bold sm:text-6xl">{headline}</span>
        {displaySubtext && <span data-testid="scan-result-overlay-reason" className="max-w-lg text-xl font-bold sm:text-2xl">{displaySubtext}</span>}
        {ticket?.attendee_name && <span data-testid="scan-result-overlay-attendee" className="max-w-lg text-xl font-semibold opacity-95 sm:text-2xl">{ticket.attendee_name}</span>}
        {showPriorTime && (
          <span data-testid="scan-result-overlay-prior-time" className="rounded-full bg-neutral-950/15 px-4 py-1 text-lg font-bold">
            Prior scan · {formattedPriorTime}
          </span>
        )}
        {listCheckedAt !== undefined && <ListAge id={listAgeId} checkedAt={listCheckedAt} at={listAgeAt} className="rounded-full bg-neutral-950/10 px-4 py-1 text-lg font-bold" />}
        <span aria-hidden="true" className="text-lg font-semibold">Tap to continue</span>
      </button>
    </div>
  )
}

function ResultPanel({ result, timezone, className = '', panelRef, canOverride = false, online = false, overrideBusy = false, onOverride }) {
  if (!result) return null
  const formattedPriorTime = result.priorScanAt ? formatGateTime(result.priorScanAt, timezone) : null
  const showPriorTime = Boolean(formattedPriorTime && (!result.message || !result.message.includes(formattedPriorTime)))
  const styles = {
    pending: ['bg-neutral-50 border-neutral-300 text-neutral-900', Loader2],
    success: ['bg-emerald-50 border-emerald-300 text-emerald-900', CheckCircle2],
    exit_success: ['bg-sky-50 border-sky-300 text-sky-950', LogOut],
    warning: ['bg-amber-50 border-amber-300 text-amber-900', AlertTriangle],
    verify: ['bg-amber-50 border-amber-300 text-amber-900', AlertTriangle],
    error: ['bg-red-50 border-red-300 text-red-900', XCircle],
  }
  const [classes, Icon] = styles[result.type] || styles.warning
  return (
    <div ref={panelRef} className={`rounded-2xl border-2 p-5 ${classes} ${className}`} role="status" aria-live="assertive" aria-atomic="true">
      <div className="flex gap-3">
        <Icon aria-hidden="true" className="h-7 w-7 shrink-0" />
        <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
          <p id={SCAN_RESULT_MESSAGE_ID} className="text-lg font-bold">{result.message}</p>
          {result.detail && <p className="mt-1 text-sm">{result.detail}</p>}
          {showPriorTime && <p className="mt-1 text-sm font-semibold">Prior scan · {formattedPriorTime}</p>}
          {result.listCheckedAt !== undefined && <p className="mt-1 text-sm font-semibold"><ListAge checkedAt={result.listCheckedAt} at={result.listAgeAt} /></p>}
          {result.ticket && (
            <p className="mt-2 text-sm font-medium">
              {result.ticket.attendee_name} · {result.ticket.ticket_type} · {result.ticket.code}
            </p>
          )}
          {result.ticket?.waiver_signed === false && (
            <p className="mt-2 inline-flex items-center rounded-full border border-amber-300 bg-amber-100 px-2.5 py-0.5 text-xs font-bold text-amber-950">
              Waiver missing: verify
            </p>
          )}
          {result.type === 'success' && result.ticket?.door_fields?.length > 0 && (
            <dl className="mt-2 text-base">
              {result.ticket.door_fields.map(({ label, value }, index) => <div key={index}><dt className="inline">{label}: </dt><dd className="inline font-semibold">{value}</dd></div>)}
            </dl>
          )}
          {result.type === 'success' && result.ticket?.buyer_name && <p className="mt-2">Bought by {result.ticket.buyer_name}</p>}
          {result.type === 'success' && result.ticket?.door_instructions && <p className="mt-2">{result.ticket.door_instructions}</p>}
          {canOverride && online && result.overridable && result.ticket && onOverride && (
            <ReEntryLeadOverride
              key={result.feedbackId}
              ticket={result.ticket}
              busy={overrideBusy}
              onSubmit={onOverride}
              defaultAction="admit"
            />
          )}
          {result.latency != null && <details className="mt-3 text-xs">
            <summary className="flex min-h-11 cursor-pointer items-center font-medium">Scan details</summary>
            <p className="pb-2">Local response: {Math.round(result.latency)}ms</p>
          </details>}
        </div>
      </div>
    </div>
  )
}

export default function ScannerPage({ offlineOnly = false, offlineEventId = null }) {
  const bindingRevision = useSyncExternalStore(subscribeScannerBinding, scannerBindingRevision)
  const bindingOwnerRef = useRef(currentScannerOwner())
  const withdrawalRef = useRef(scannerWithdrawalRevision())
  const { t } = useTranslation()
  const [searchParams, setSearchParams] = useSearchParams()
  const location = useLocation()
  const [joinBannerDismissed, setJoinBannerDismissed] = useState(false)
  const joinInviteBanner = !joinBannerDismissed ? location.state?.joinedViaScannerInvite : null
  const requestedEventId = searchParams.get('event')
  // Attendees page "Check in" hands over a ticket number (HP-T123). The scanner
  // only runs the lookup; staff still press Admit so the admission goes through
  // this device's signed manifest, offline queue and Undo like any other scan.
  const requestedLookup = searchParams.get('lookup')?.trim().slice(0, 80) || ''
  const routeScope = JSON.stringify([location.key, location.search, offlineOnly ? offlineEventId : null])
  const selectionVisitRef = useRef({ route: routeScope, generation: 0 })
  if (selectionVisitRef.current.route !== routeScope) {
    selectionVisitRef.current = { route: routeScope, generation: selectionVisitRef.current.generation + 1 }
  }
  const selectionVisit = selectionVisitRef.current.generation
  const [events, setEvents] = useState([])
  const listing = useOperationalListing(`scanner-events:${currentScannerOwner()}:${window.localStorage.getItem('hafapass_organization_id')}`)
  const [eventMeta, setEventMeta] = useState(null)
  const [resolvedEvent, setResolvedEvent] = useState(null)
  const [eventListError, setEventListError] = useState('')
  const [eventListLoading, setEventListLoading] = useState(false)
  const [eventListRetry, setEventListRetry] = useState(0)
  const [eventSelection, setEventSelection] = useState(null)
  const eventId = eventSelection?.route === routeScope && eventSelection?.visit === selectionVisit ? eventSelection.id : ''
  const setEventId = useCallback(id => setEventSelection({ route: routeScope, visit: selectionVisit, id: String(id) }), [routeScope, selectionVisit])
  const [device, setDevice] = useState(null)
  const [recoveryDevice, setRecoveryDevice] = useState(null)
  const [manifest, setManifest] = useState(null)
  const [dashboard, setDashboard] = useState(null)
  const ageObservationsRef = useRef(new Map())
  const [, setAgeObservation] = useState(0)
  const readAgeStatus = useCallback(id => {
    const owner = currentScannerOwner()
    if (!owner || !id) return {}
    const key = ageStatusKey(owner, id)
    return ageObservationsRef.current.get(key) || savedAgeStatus(key)
  }, [])
  const observeAgeServer = useCallback((id, markers, serverNow) => {
    const owner = currentScannerOwner()
    if (!owner || !id) return
    const key = ageStatusKey(owner, id)
    const previous = readAgeStatus(id)
    const revision = markers?.age_rule_format === AGE_RULE_FORMAT && Number.isSafeInteger(markers.age_rule_revision)
      ? Math.max(previous.revision || 0, markers.age_rule_revision) : previous.revision
    const serverTime = Date.parse(serverNow)
    const freshClock = Number.isFinite(serverTime) && (!previous.clock || serverTime >= previous.clock.serverTime)
    if (!freshClock && revision === previous.revision) return
    const skewMs = freshClock ? serverTime - Date.now() : previous.skewMs
    const clock = freshClock ? { serverTime, sampledAt: performance.now() } : previous.clock
    ageObservationsRef.current.set(key, { revision, skewMs, clock })
    try { window.sessionStorage.setItem(key, JSON.stringify({ revision, skewMs })) } catch { /* Keep the current tab's reading. */ }
    setAgeObservation(value => value + 1)
  }, [readAgeStatus])
  const [pendingCount, setPendingCount] = useState(0)
  // Each phone remembers its own gate filter per (owner, event). `null` means
  // every lane admits; a sanitized `{ lanes: [...] }` means only those lanes do.
  const [gateFilter, setGateFilter] = useState(null)
  const [gateFilterOpen, setGateFilterOpen] = useState(false)
  const [gateFilterPersist, setGateFilterPersist] = useState(null)
  const [rejectionNotice, setRejectionNotice] = useState(null)
  const [rejectionLoadAttempt, setRejectionLoadAttempt] = useState(0)
  const [syncing, setSyncing] = useState(false)
  const scannerOwner = currentScannerOwner()
  // Load the saved gate filter when the event (or signed-in staff) changes;
  // a reload must never leak the previous event's or user's filter here.
  useEffect(() => {
    if (!eventId || !scannerOwner) { setGateFilter(null); setGateFilterOpen(false); setGateFilterPersist(null); return }
    setGateFilter(loadGateFilter(scannerOwner, eventId))
    setGateFilterOpen(false)
    setGateFilterPersist(null)
  }, [eventId, scannerOwner])
  const gateFilterRef = useRef(gateFilter)
  gateFilterRef.current = gateFilter
  useEffect(() => {
    if (!eventId || !scannerOwner || syncing) return undefined
    let current = true
    unacknowledgedScanRejections(eventId, scannerOwner).then(records => {
      if (current && scannerOwner === currentScannerOwner()) setRejectionNotice({ eventId, owner: scannerOwner, records })
    }).catch(() => {
      if (!current || scannerOwner !== currentScannerOwner()) return
      setRejectionNotice(previous => ({
        eventId, owner: scannerOwner, failed: true,
        records: previous?.eventId === eventId && previous.owner === scannerOwner ? previous.records : [],
      }))
    })
    return () => { current = false }
  }, [eventId, scannerOwner, syncing, rejectionLoadAttempt])
  const [acknowledgeBusy, setAcknowledgeBusy] = useState(false)
  const [scanDirection, setScanDirection] = useState('admit')
  const [overrideBusy, setOverrideBusy] = useState(false)
  const [online, setOnline] = useState(navigator.onLine && !offlineOnly)
  const [setupBusy, setSetupBusy] = useState(true)
  const [error, setError] = useState(null)
  const [scanResult, setScanResult] = useState(null)
  const [manualCode, setManualCode] = useState('')
  const [searchQuery, setSearchQuery] = useState(requestedLookup)
  const [searchResults, setSearchResults] = useState([])
  // When the shown results came from this phone's saved list: { at, checkedAt }
  // snapshotted at that search, so its status line does not change as lists refresh.
  const [searchFromSavedList, setSearchFromSavedList] = useState(false)
  const [listCheckedAt, setListCheckedAt] = useState(null)
  const [searching, setSearching] = useState(false)
  const [downloading, setDownloading] = useState(false)
  const [scanning, setScanning] = useState(false)
  const [credentialBusy, setCredentialBusy] = useState(false)
  const [deferredManifestTick, setDeferredManifestTick] = useState(0)
  const [cameraError, setCameraError] = useState(null)
  const [sessionCount, setSessionCount] = useState(0)
  const [dismissedFeedback, setDismissedFeedback] = useState(0)
  const wakeLock = useScreenWakeLock(scanning)
  const { soundOn, toggleSound, primeSound, playScanSound } = useScanSound()

  const videoRef = useRef(null)
  const streamRef = useRef(null)
  const detectorTimerRef = useRef(null)
  const zxingControlsRef = useRef(null)
  const scanCooldownRef = useRef(false)
  // The camera read the guest is still holding up, and until when a repeat read
  // of it is ignored (Infinity while it is being checked).
  const lastDecodedRef = useRef({ code: null, until: 0 })
  const decodePausedRef = useRef(false)
  const resultPanelRef = useRef(null)
  const scanningRef = useRef(false)
  const feedbackSequenceRef = useRef(0)
  const syncingRef = useRef(false)
  const credentialInFlightRef = useRef(false)
  const unknownRefreshRef = useRef({ scope: null, after: 0 })
  const syncRetryAfterRef = useRef(0)
  const syncRetryTimerRef = useRef(null)
  const syncQueueRef = useRef(null)
  const onlineRef = useRef(online)
  onlineRef.current = online
  const setupGenerationRef = useRef(0)
  const mountedRef = useRef(false)
  const presentationRef = useRef(0)
  const resultContextRef = useRef(null)
  const eventIdRef = useRef(eventId)
  eventIdRef.current = eventId
  const processCredentialRef = useRef(null)
  const cameraGenerationRef = useRef(0)
  const currentManifestRef = useRef(manifest)
  currentManifestRef.current = manifest
  const deviceRef = useRef(device)
  deviceRef.current = device
  const setupBusyRef = useRef(setupBusy)
  setupBusyRef.current = setupBusy
  const listCheckedAtRef = useRef(listCheckedAt)
  listCheckedAtRef.current = listCheckedAt
  // A verified background list waits here, unsaved, until no guest is being
  // checked. While it is being saved, manifestApplyRef holds that work and new
  // scans wait for it, so a scan never sees the saved list change under it.
  const deferredManifestRef = useRef(null)
  const manifestApplyRef = useRef(null)
  // Manifest requests in flight, each with its own AbortController.
  const manifestFlightsRef = useRef(new Set())
  const abortManifestDownloads = useCallback(() => {
    for (const flight of manifestFlightsRef.current) flight.controller.abort()
    deferredManifestRef.current = null
  }, [])
  const visitRef = useRef(location.key)
  visitRef.current = location.key
  const searchRequestRef = useRef(null)
  const scanRequestRef = useRef(null)
  const verificationRef = useRef(null)
  const downloadRequestRef = useRef(null)
  const dashboardRequestRef = useRef(null)
  const eventListAccessRef = useRef(null)
  const directEventAccessRef = useRef(null)
  const privateReadGenerationRef = useRef(0)
  const refusedAccessRef = useRef(new Set())
  const routeScopeRef = useRef(null)
  routeScopeRef.current = JSON.stringify([routeScope, selectionVisit])
  const cancelSyncRetry = useCallback(() => {
    window.clearTimeout(syncRetryTimerRef.current)
    syncRetryTimerRef.current = null
    syncRetryAfterRef.current = 0
  }, [])

  useEffect(() => {
    const abortReads = () => {
      cancelSyncRetry()
      ++privateReadGenerationRef.current
      searchRequestRef.current?.abort()
      scanRequestRef.current?.abort()
      downloadRequestRef.current?.abort()
      dashboardRequestRef.current?.abort()
      eventListAccessRef.current?.abort()
      directEventAccessRef.current?.abort()
      abortManifestDownloads()
      setSearching(false)
      setDownloading(false)
    }
    abortReads()
    const unsubscribe = subscribeApiAuthContext(abortReads)
    return () => { unsubscribe(); abortReads() }
  }, [eventId, location.key, cancelSyncRetry, abortManifestDownloads])

  useEffect(() => {
    mountedRef.current = true
    return () => { mountedRef.current = false; setupGenerationRef.current += 1; cancelSyncRetry() }
  }, [cancelSyncRetry])

  useEffect(() => cancelSyncRetry, [eventId, device?.id, online, cancelSyncRetry])

  const ticketsByHash = useMemo(
    () => new Map((manifest?.payload?.tickets || []).map(ticket => [ticket.credential_hash, ticket])),
    [manifest],
  )
  const gateLanes = useMemo(() => availableLanes(manifest?.payload), [manifest])
  const gateFilterActive = filterIsActive(gateFilter)
  const gateFilterLabel = gateFilterActive ? gateFilter.lanes.join(', ') : 'All lanes'
  // Codes these tickets used before (signed `prior_credential_hashes`); never admitted.
  const replacedTicketsByHash = useMemo(() => {
    const replaced = new Map()
    for (const ticket of manifest?.payload?.tickets || []) {
      for (const hash of Array.isArray(ticket.prior_credential_hashes) ? ticket.prior_credential_hashes : []) {
        if (typeof hash === 'string' && !replaced.has(hash)) replaced.set(hash, ticket)
      }
    }
    return replaced
  }, [manifest])
  const ticketsById = useMemo(
    () => new Map((manifest?.payload?.tickets || []).map(ticket => [Number(ticket.ticket_id), ticket])),
    [manifest],
  )

  const refreshPending = useCallback(async (selectedEventId, selectedDevice) => {
    if (!selectedEventId || !selectedDevice) {
      setPendingCount(0)
      return
    }
    const items = await queuedActions(selectedEventId, selectedDevice.id)
    if (eventIdRef.current === String(selectedEventId)) {
      setPendingCount(items.length)
    }
  }, [])

  const stopCamera = useCallback(() => {
    cameraGenerationRef.current += 1
    if (detectorTimerRef.current) clearInterval(detectorTimerRef.current)
    detectorTimerRef.current = null
    zxingControlsRef.current?.stop()
    zxingControlsRef.current = null
    streamRef.current?.getTracks().forEach(track => track.stop())
    streamRef.current = null
    if (videoRef.current) videoRef.current.srcObject = null
    setScanning(false)
  }, [])

  const withdrawPresentation = useCallback(() => {
    cancelSyncRetry()
    credentialInFlightRef.current = false
    setCredentialBusy(false)
    ++setupGenerationRef.current
    ++presentationRef.current
    ++privateReadGenerationRef.current
    searchRequestRef.current?.abort()
    scanRequestRef.current?.abort()
    verificationRef.current = null
    downloadRequestRef.current?.abort()
    dashboardRequestRef.current?.abort()
    eventListAccessRef.current?.abort()
    directEventAccessRef.current?.abort()
    abortManifestDownloads()
    currentManifestRef.current = null
    resultContextRef.current = null
    stopCamera()
    setEventSelection(null)
    setRejectionNotice(null)
    setEvents([])
    setResolvedEvent(null)
    setDevice(null)
    setRecoveryDevice(null)
    setManifest(null)
    setDashboard(null)
    setScanResult(null)
    setManualCode('')
    setSearchQuery('')
    setSearchResults([])
    setSearchFromSavedList(false)
    setPendingCount(0)
    setScanDirection('admit')
    setError(null)
    setSetupBusy(true)
  }, [stopCamera, cancelSyncRetry, abortManifestDownloads])

  useLayoutEffect(() => {
    // Withdraw private presentation before the next paint, keeping the journal.
    withdrawPresentation()
  }, [routeScope, selectionVisit, withdrawPresentation])

  useLayoutEffect(() => {
    const owner = currentScannerOwner()
    if (owner === bindingOwnerRef.current && withdrawalRef.current === scannerWithdrawalRevision()) return
    bindingOwnerRef.current = owner
    withdrawalRef.current = scannerWithdrawalRevision()
    withdrawPresentation()
    setSetupBusy(false)
    setError('Saved event access changed. Sign in and prepare this scanner again.')
  }, [bindingRevision, withdrawPresentation])

  const beginPrivateRead = useCallback((requestRef, selectedEventId) => {
    requestRef.current?.abort()
    const controller = new AbortController()
    requestRef.current = controller
    const owner = currentScannerOwner()
    const generation = setupGenerationRef.current
    const visit = visitRef.current
    const readGeneration = privateReadGenerationRef.current
    const authContext = getApiAuthContext()
    const organizationId = window.localStorage.getItem('hafapass_organization_id')
    const scopeCurrent = () => mountedRef.current && !controller.signal.aborted && requestRef.current === controller
      && owner === currentScannerOwner() && selectedEventId === eventIdRef.current
      && visit === visitRef.current
      && readGeneration === privateReadGenerationRef.current && authContext === getApiAuthContext()
      && organizationId === window.localStorage.getItem('hafapass_organization_id')
    const current = () => scopeCurrent() && generation === setupGenerationRef.current
    return { selectedEventId, current, scopeCurrent, controller, config: { signal: controller.signal, authContext, organizationId } }
  }, [])

  const handlePrivateReadError = useCallback(async (readError, request, context, fallback) => {
    if (!request.current() || readError.manifestContextChanged) return
    if ([401, 403].includes(readError.response?.status) && context) {
      const owner = currentScannerOwner()
      const refusedKey = JSON.stringify([owner, String(request.selectedEventId)])
      const token = crypto.randomUUID()
      const stored = saveStoredRefusal(owner, request.selectedEventId, token)
      refusedAccessRef.current.add(refusedKey)
      const deniedGeneration = ++setupGenerationRef.current
      const denialCurrent = () => request.scopeCurrent() && deniedGeneration === setupGenerationRef.current
      // Pause entry before yielding to IndexedDB. A late setup continuation or
      // camera callback must not admit during the refusal's storage transaction.
      ++presentationRef.current
      currentManifestRef.current = null
      stopCamera()
      for (const ref of [searchRequestRef, scanRequestRef, downloadRequestRef, dashboardRequestRef, eventListAccessRef, directEventAccessRef]) {
        if (ref.current !== request.controller) ref.current?.abort()
      }
      abortManifestDownloads()
      setDevice(null); setManifest(null); setRecoveryDevice(null); setDashboard(null)
      setSearchResults([]); setSearchFromSavedList(false); setSearchQuery(''); setManualCode(''); setScanResult(null)
      setSearching(false); setDownloading(false); setSetupBusy(false)
      setError('Scanner access is being checked. Admission is paused; saved scans remain on this device.')
      let removed = false
      const message = readError.response?.data?.error || 'Scanner access was refused. Reload while connected to verify access. Saved scans remain on this device.'
      try { removed = await purgeRefusedAdmissionAccess(request.selectedEventId, { context: { ...context, isCurrent: denialCurrent } }) }
      catch {
        if (denialCurrent()) setError(stored
          ? 'Saved scanner access could not be removed. Stay connected and verify access before admitting more guests. Saved scans remain on this device.'
          : 'Saved scanner access could not be removed or locked. Stay online and ask the door manager for help. Do not reload this device offline.')
        return
      }
      // A peer renewal or a later visit owns its own access. An old refusal must
      // never erase that newer grant or its attendee records.
      if (!denialCurrent()) return
      if (!removed) {
        const renewed = await loadAuthorizedScanner(request.selectedEventId).catch(() => null)
        if (!denialCurrent()) return
        if (renewed && clearStoredRefusal(owner, request.selectedEventId, token)) {
          refusedAccessRef.current.delete(refusedKey)
          currentManifestRef.current = renewed.manifest
          setDevice(renewed.device); setManifest(renewed.manifest); setError(null)
          return
        }
      }
      setError(message)
      return
    }
    setError(readError.response?.data?.error || fallback)
  }, [stopCamera, abortManifestDownloads])

  const handleEventListRefusal = useCallback(async (readError, request, contexts) => {
    if (!request.current()) return
    const owner = currentScannerOwner()
    const generation = ++setupGenerationRef.current
    const denialCurrent = () => request.scopeCurrent() && generation === setupGenerationRef.current
    ++presentationRef.current
    currentManifestRef.current = null
    stopCamera()
    for (const ref of [searchRequestRef, scanRequestRef, downloadRequestRef, dashboardRequestRef, directEventAccessRef]) ref.current?.abort()
    abortManifestDownloads()
    setDevice(null); setManifest(null); setRecoveryDevice(null); setDashboard(null)
    setEvents([]); setResolvedEvent(null); setEventMeta(null)
    setSearchResults([]); setSearchFromSavedList(false); setSearchQuery(''); setManualCode(''); setScanResult(null)
    setSearching(false); setDownloading(false); setSetupBusy(false)
    // Persist every refusal before the first storage yield. The journals and
    // their device identities remain available for authorized recovery.
    const refusals = contexts.map(context => {
      const token = crypto.randomUUID()
      refusedAccessRef.current.add(JSON.stringify([owner, String(context.eventId)]))
      saveStoredRefusal(owner, context.eventId, token)
      return { context, token }
    })
    setError(readError.response?.data?.error || 'Scanner access was refused. Sign in and verify your event assignments while connected. Saved scans remain on this device.')
    for (const { context, token } of refusals) {
      try {
        const removed = await purgeRefusedAdmissionAccess(context.eventId, { context: { ...context, isCurrent: denialCurrent } })
        if (!denialCurrent()) return
        if (!removed) {
          const renewed = await loadAuthorizedScanner(context.eventId).catch(() => null)
          if (!denialCurrent()) return
          if (renewed && clearStoredRefusal(owner, context.eventId, token)) {
            refusedAccessRef.current.delete(JSON.stringify([owner, String(context.eventId)]))
            if (String(context.eventId) === request.preparedEventId) {
              currentManifestRef.current = renewed.manifest
              setDevice(renewed.device); setManifest(renewed.manifest)
              setResolvedEvent(renewed.manifest.payload.event); setError(null)
            }
          }
        }
      } catch {
        if (denialCurrent()) setError('Saved scanner access could not be removed. Stay connected and verify access before admitting more guests. Saved scans remain on this device.')
      }
    }
  }, [stopCamera, abortManifestDownloads])

  const fetchDashboard = useCallback(async selectedEventId => {
    if (!selectedEventId || !online) return
    const request = beginPrivateRead(dashboardRequestRef, String(selectedEventId))
    let context
    try {
      context = await captureAdmissionAccessContext(request.selectedEventId, { isCurrent: request.current })
      if (!request.current()) return
      const response = await apiClient.get(`/organizer/events/${request.selectedEventId}/admissions`, request.config)
      if (request.current()) setDashboard(response.data)
    } catch (dashboardError) {
      await handlePrivateReadError(dashboardError, request, context, 'Door totals could not be loaded. Please retry while connected.')
      throw dashboardError
    }
  }, [online, beginPrivateRead, handlePrivateReadError])

  // One request per phone at a time for background polls. Setup, Sync now and
  // unknown-code checks are exact downloads: they cancel a background poll for
  // the same phone, and a background poll never starts beside any download.
  // Every request is aborted when the event, account or visit changes.
  const downloadManifest = useCallback(async (selectedEventId, selectedDevice, { background = false } = {}) => {
    const owner = currentScannerOwner()
    const generation = setupGenerationRef.current
    const current = () => mountedRef.current && owner === currentScannerOwner()
      && eventIdRef.current === String(selectedEventId) && generation === setupGenerationRef.current
    const key = JSON.stringify([String(selectedEventId), selectedDevice.id])
    const flights = manifestFlightsRef.current
    const samePhone = [...flights].filter(flight => flight.key === key)
    if (background && samePhone.length) return null
    if (!background) samePhone.filter(flight => flight.background).forEach(flight => flight.controller.abort())
    const flight = { key, background, controller: new AbortController() }
    flights.add(flight)
    const aborted = () => flight.controller.signal.aborted
    try {
      const context = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current })
      const known = currentManifestRef.current
      const knownDigest = known?.digest
      const reuseAgeRules = hasCurrentAgeRules(known?.payload, readAgeStatus(selectedEventId).revision)
      let response
      try {
        if (aborted()) throw Object.assign(new Error('Manifest download cancelled'), { code: 'ERR_CANCELED' })
        response = await apiClient.get(`/organizer/events/${selectedEventId}/scanner_devices/${selectedDevice.id}/manifest`, {
          timeout: 8000, signal: flight.controller.signal,
          ...(background ? { params: {
            id_check_capable: true,
            ...(reuseAgeRules ? { background: 1, known_digest: knownDigest,
              age_rule_format: known.payload.age_rule_format, age_rule_revision: known.payload.age_rule_revision } : {}),
          } } : {}),
        })
      } catch (manifestError) {
        // A cancelled request belongs to a context that no longer exists.
        if (aborted()) { manifestError.manifestContextChanged = true; throw manifestError }
        manifestError.manifestUnavailable = manifestError.response?.status === 422
        if ([401, 403, 404, 410].includes(manifestError.response?.status)) {
          const removed = await purgeRefusedAdmissionAccess(selectedEventId, { context })
          manifestError.scannerAccessRefused = true
          manifestError.scannerAccessPurged = removed && current()
          if (manifestError.scannerAccessPurged) { currentManifestRef.current = null; setDevice(null); setManifest(null); setRecoveryDevice(null) }
        }
        throw manifestError
      }
      if (!current() || aborted() || selectedDevice.owner_user_id !== currentScannerOwner()) return null
      if (background && response.data?.unchanged) {
        // The server confirmed the list this phone already holds.
        if (reuseAgeRules && response.data.digest === knownDigest && currentManifestRef.current?.digest === knownDigest) {
          observeAgeServer(selectedEventId, known.payload, response.data.server_now)
          setListCheckedAt(Date.now())
        }
        return null
      }
      let verified
      try {
        if (Number(response.data?.payload?.event?.id) !== Number(selectedEventId)) throw new Error('The downloaded ticket list belongs to a different event.')
        // A background list is only checked here; it is saved once no guest is mid-scan.
        verified = background ? await verifyManifestCandidate(response.data) : await saveVerifiedManifest(response.data)
      } catch (verificationError) {
        // A stale callback must block its UI without erasing a newer context's access.
        if (!verificationError.manifestContextChanged) await invalidateManifestAccess(selectedEventId, { context })
        verificationError.manifestInvalid = true
        throw verificationError
      }
      if (!current() || aborted()) return null
      observeAgeServer(selectedEventId, verified.payload, response.data?.server_now)
      if (background) {
        deferredManifestRef.current = { envelope: verified, owner, eventId: String(selectedEventId), deviceId: selectedDevice.id, generation }
        setDeferredManifestTick(tick => tick + 1)
        return null
      }
      // The store may retain a newer signed manifest over a delayed network response.
      if (current()) { currentManifestRef.current = verified; setManifest(verified) }
      return verified
    } finally {
      flights.delete(flight)
    }
  }, [observeAgeServer, readAgeStatus])

  const reconcileStoredResult = useCallback(async selectedEventId => {
    const context = resultContextRef.current
    const current = () => context && mountedRef.current && resultContextRef.current === context
      && context.owner === currentScannerOwner() && context.eventId === String(selectedEventId)
      && eventIdRef.current === context.eventId && context.generation === setupGenerationRef.current
      && context.presentation === presentationRef.current
    if (!current()) return
    const activeDevice = await loadDevice(selectedEventId)
    if (!current() || activeDevice?.id !== context.deviceId) return
    if (context.kind === 'reverse') {
      const pending = await queuedActions(selectedEventId, context.deviceId)
      if (current() && !pending.some(item => item.action_uuid === context.uuid)) setScanResult(existing => current()
        && existing?.actionUuid === context.uuid && existing.actionKind === 'reverse' && existing.type === 'pending'
        ? { ...existing, message: 'Undo is no longer queued', detail: 'Refresh admissions to check its result.' } : existing)
      return
    }
    if (!['admit', 'exit', 'id_denied'].includes(context.kind) || !context.ticketId) return
    // Queue deletion and the terminal receipt commit atomically. Re-read
    // after observing empty, including an ACK from a different browser tab.
    const receipt = context.kind === 'id_denied'
      ? await localDenialReceipt(selectedEventId, context.deviceId, context.ticketId, context.uuid, context.owner)
      : await localScanState(selectedEventId, context.ticketId)
    if (!current() || receipt?.action_uuid !== context.uuid || !['accepted', 'exited', 'conflict', 'rejected'].includes(receipt.result || receipt.status)) return
    const normalized = receipt.status === 'exited' ? { ...receipt, status: 'accepted', kind: 'exit' } : { ...receipt, kind: context.kind }
    const tz = currentManifestRef.current?.payload?.event?.timezone || DEFAULT_EVENT_TIME_ZONE
    setScanResult(existing => current() && existing?.actionUuid === context.uuid && existing.actionKind === context.kind
      ? admissionAcknowledgement(existing, normalized, tz) : existing)
  }, [])

  const syncQueue = useCallback(async ({ selectedEventId = eventId, selectedDevice = device, quiet = false, automaticRetry = false } = {}) => {
    if (!selectedEventId || !selectedDevice || selectedDevice.owner_user_id !== currentScannerOwner() || !online || syncingRef.current || (quiet && Date.now() < syncRetryAfterRef.current)) return
    const owner = currentScannerOwner()
    const generation = setupGenerationRef.current
    const auth = getApiAuthContext()
    const organizationId = window.localStorage.getItem('hafapass_organization_id')
    const current = () => mountedRef.current && owner === currentScannerOwner() && eventIdRef.current === String(selectedEventId)
      && generation === setupGenerationRef.current && auth === getApiAuthContext()
      && organizationId === window.localStorage.getItem('hafapass_organization_id')
    const ownsJournal = async () => {
      const identity = await loadPendingDeviceIdentity(selectedEventId)
      return current() && identity?.device_id === selectedDevice.id
    }
    syncingRef.current = true
    setSyncing(true)
    let failureContext
    try {
      // No background list save starts while syncing; finish one already
      // running so this sync's access snapshots include it.
      await manifestApplyRef.current
      if (!await ownsJournal()) return
      failureContext = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current })
      let remaining = await queuedActions(selectedEventId, selectedDevice.id)
      if (!remaining.length) {
        if (current()) setPendingCount(0)
        await reconcileStoredResult(selectedEventId)
        if (!current()) return
        if (!quiet) await Promise.all([downloadManifest(selectedEventId, selectedDevice), fetchDashboard(selectedEventId)])
        return
      }
      let currentDevice = selectedDevice
      let refreshRequired = false
      while (remaining.length) {
        if (!await ownsJournal()) return
        const batch = remaining.slice(0, 500)
        refreshRequired ||= batch.some(action => action.kind === 'reverse')
        failureContext = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current })
        const response = await apiClient.post(
          `/organizer/events/${selectedEventId}/scanner_devices/${currentDevice.id}/sync`,
          { actions: batch.map(({ event_id: _eventId, device_id: _deviceId, owner_user_id: _ownerId, ...action }) => action) },
        )
        if (!await ownsJournal()) return
        const results = response.data?.results
        if (response.data?.device?.id !== currentDevice.id || !Array.isArray(results) || batch.some(action => !results.some(result => result.action_uuid === action.action_uuid && result.kind === action.kind && ['accepted', 'conflict', 'rejected'].includes(result.result)))) {
          throw new Error('The server did not confirm every saved scan. They remain on this device; please retry synchronization.')
        }
        await applySyncResults(selectedEventId, response.data.device, response.data.results, owner, {
          context: failureContext,
          syncedAt: response.data?.server_now,
        })
        if (!current()) return
        const pendingAfterSync = await queuedActions(selectedEventId, currentDevice.id)
        if (!current()) return
        if (batch.some(action => pendingAfterSync.some(pending => pending.action_uuid === action.action_uuid))) {
          throw new Error('Saved scans could not be acknowledged on this device. They remain saved; reconnect and retry synchronization.')
        }
        observeAgeServer(selectedEventId, response.data, response.data?.server_now)
        refreshRequired ||= !hasCurrentAgeRules(currentManifestRef.current?.payload, readAgeStatus(selectedEventId).revision)
          && response.data?.age_rule_format === AGE_RULE_FORMAT
        refreshRequired ||= results.some(result => result.result === 'rejected' && result.reason_code === 'verification_required')
        if (eventIdRef.current === String(selectedEventId)) setScanResult(current => {
          if (!current) return current
          const result = current.actionUuid && results.find(item => item.action_uuid === current.actionUuid
            && item.kind === current.actionKind)
          if (!result) return current
          if (result.kind === 'reverse') {
            if (result.result === 'accepted') return { ...current, type: 'success', message: 'Admission reversal confirmed', detail: 'The server confirmed the Undo. Current ticket status determines whether it can be admitted again.' }
            if (result.reason_code === 'already_reversed') return { ...current, type: 'warning', message: 'Admission already reversed', detail: 'The original Undo was already confirmed. This saved request has been acknowledged.' }
            return { ...current, type: 'error', message: 'Admission reversal refused', detail: 'The server did not confirm this Undo. Ask a door manager to check the ticket status.' }
          }
          const tz = currentManifestRef.current?.payload?.event?.timezone || DEFAULT_EVENT_TIME_ZONE
          return admissionAcknowledgement(current, result, tz)
        })
        // Receipt reconciliation may retain a newer peer's authorization. Never
        // reapply the old response's lease over the store's retained device.
        const retainedDevice = await loadDevice(selectedEventId)
        if (!current()) return
        if (retainedDevice?.id === currentDevice.id) {
          currentDevice = retainedDevice
          if (retainedDevice.status === 'revoked') {
            try {
              const context = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current, expectedDevice: retainedDevice })
              if (await purgeRefusedAdmissionAccess(selectedEventId, { context }) && current()) {
                const revokedDevice = await loadDevice(selectedEventId)
                if (current() && revokedDevice?.id === retainedDevice.id && revokedDevice.status === 'revoked') {
                  setDevice(null)
                  setManifest(null)
                  setRecoveryDevice(revokedDevice)
                  setError('This scanner device was revoked. Ask the event manager for help. Saved scans remain on this device.')
                }
              }
            } catch (revocationError) {
              if (!revocationError.manifestContextChanged) throw revocationError
            }
          } else setDevice(retainedDevice)
        }
        if (eventIdRef.current === String(selectedEventId)) setDashboard(current => {
          if (!current) return current
          const reversed = new Set(batch.filter(action => action.kind === 'reverse' && results.some(result =>
            result.action_uuid === action.action_uuid && (result.result === 'accepted' || result.reason_code === 'already_reversed')))
            .map(action => action.reverses_action_uuid))
          const recent = new Map((current.recent_actions || []).map(action => [action.action_uuid,
            reversed.has(action.action_uuid) ? { ...action, reversed: true } : action]))
          for (const result of results) recent.set(result.action_uuid, { ...recent.get(result.action_uuid), ...result, device_name: currentDevice.name })
          const rejected = new Map((current.recent_offline_rejections || []).map(action => [action.action_uuid, action]))
          if (current.permissions?.can_reverse) {
            for (const result of results) {
              if (result.source === 'offline' && result.result === 'rejected') rejected.set(result.action_uuid, result)
            }
          }
          return { ...current, counts: response.data.summary,
            recent_offline_rejections: [...rejected.values()].sort((a, b) => String(b.received_at || '').localeCompare(String(a.received_at || ''))).slice(0, 50),
            recent_actions: [...recent.values()].sort((a, b) => String(b.received_at || '').localeCompare(String(a.received_at || ''))).slice(0, 50) }
        })
        remaining = pendingAfterSync
      }
      if (!await ownsJournal()) return
      cancelSyncRetry()
      await refreshPending(selectedEventId, currentDevice)
      const retainedAccess = await loadDevice(selectedEventId)
      if (!current()) return
      if (retainedAccess?.id === currentDevice.id && retainedAccess.status === 'revoked') return
      if (!retainedAccess || retainedAccess.id !== currentDevice.id) {
        setDevice(null)
        setManifest(null)
        setRecoveryDevice(currentDevice)
        setError('Saved scans synchronized. Reload while connected to renew scanner access before admitting more guests.')
        return
      }
      setDevice(currentDevice)
      if (!quiet || refreshRequired) await Promise.all([downloadManifest(selectedEventId, currentDevice), fetchDashboard(selectedEventId)])
    } catch (syncError) {
      if (!current()) return
      if (syncError.response?.status === 429 || !syncError.response || syncError.response.status >= 500) {
        const delay = retryDelayMs(syncError)
        window.clearTimeout(syncRetryTimerRef.current)
        syncRetryTimerRef.current = null
        syncRetryAfterRef.current = Date.now() + delay
        // One automatic follow-up per user/connectivity attempt. A continuing
        // outage retains the journal for manual retry rather than polling.
        if (!automaticRetry) syncRetryTimerRef.current = window.setTimeout(async () => {
          syncRetryTimerRef.current = null
          if (!current() || !onlineRef.current || hasStoredRefusal(owner, selectedEventId)) return
          try {
            const access = await loadAuthorizedScanner(selectedEventId)
            if (!current() || !onlineRef.current || access?.device.id !== selectedDevice.id) return
            void syncQueueRef.current?.({ selectedEventId, selectedDevice: access.device, quiet: true, automaticRetry: true })
          } catch { /* Keep the journal if storage or access cannot be verified. */ }
        }, delay)
      }
      try {
        if (!await ownsJournal()) return
      } catch {
        // Storage failure is not an authorization verdict. Keep both access and the
        // pending journal untouched rather than throwing again from recovery.
        if (current()) setError('Saved scanner data could not be read. Reload this device and retry; saved scans have not been removed.')
        return
      }
      if (syncError.scannerAccessRefused) {
        if (syncError.scannerAccessPurged) setError(syncError.response?.data?.error || 'Scanner authorization was refused. Saved scans remain available to the original staff account after access is restored.')
      } else if ([401, 403, 404, 410, 422].includes(syncError.response?.status) && !syncError.manifestUnavailable) {
        if (!await purgeRefusedAdmissionAccess(selectedEventId, { context: failureContext }) || !current()) return
        if (eventIdRef.current === String(selectedEventId)) { setDevice(null); setManifest(null); setRecoveryDevice(null) }
        setError(syncError.response?.data?.error || 'Scanner authorization was refused. Saved scans remain available to the original staff account after access is restored.')
      } else if (syncError.manifestInvalid) {
        setDevice(null)
        setManifest(null)
        setError(syncError.message)
      } else if (!quiet) setError(syncError.response?.data?.error || syncError.message || 'Queued scans could not be synchronized. They remain saved on this device; reconnect and retry.')
    } finally {
      // A new scan can be acknowledged by a peer while this tab's older sync is
      // busy. Resolve its own receipt even when the loop ends without another RPC.
      try {
        if (current()) await reconcileStoredResult(selectedEventId)
      } catch {
        if (current()) setError('Saved scanner data could not be read. Reload this device and retry; saved scans have not been removed.')
      }
      syncingRef.current = false
      setSyncing(false)
    }
  }, [device, downloadManifest, eventId, fetchDashboard, refreshPending, online, reconcileStoredResult, cancelSyncRetry, observeAgeServer, readAgeStatus])
  syncQueueRef.current = syncQueue

  const configureEvent = useCallback(async selectedEventId => {
    if (!selectedEventId) return
    const generation = ++setupGenerationRef.current
    const owner = currentScannerOwner()
    const organizationId = window.localStorage.getItem('hafapass_organization_id')
    const route = routeScopeRef.current
    const current = () => mountedRef.current && route === routeScopeRef.current
      && generation === setupGenerationRef.current && eventIdRef.current === String(selectedEventId) && owner === currentScannerOwner() && organizationId === window.localStorage.getItem('hafapass_organization_id')
    const refusedKey = JSON.stringify([owner, String(selectedEventId)])
    const priorRefusalTokens = storedRefusalTokens(owner, selectedEventId)
    const accessRefused = refusedAccessRef.current.has(refusedKey) || hasStoredRefusal(owner, selectedEventId)
    const safetyStorageReady = canPersistRefusal(owner, selectedEventId)
    setSetupBusy(true)
    setError(null)
    setScanResult(null)
    setDevice(null)
    setRecoveryDevice(null)
    setManifest(null)
    setDashboard(null)
    setSearchResults([])
    setSearchFromSavedList(false)
    try {
      // A background list save that began before this setup stands down (its
      // generation is gone); wait for it so setup's access snapshots are final.
      await manifestApplyRef.current
      if (!current()) return
      const pendingIdentity = await loadPendingDeviceIdentity(selectedEventId)
      await refreshPending(selectedEventId, pendingIdentity ? { id: pendingIdentity.device_id } : null)
      if (!current()) return
      if (!online && !safetyStorageReady) throw new Error('This browser cannot save scanner safety checks. Stay connected and ask the door manager for help before admitting guests.')
      if (!online && (accessRefused || hasStoredRefusal(owner, selectedEventId))) throw new Error('Scanner access was refused. Reconnect to verify access before admitting more guests.')
      let cached = await loadAuthorizedScanner(selectedEventId)
      if (!current()) return
      if (online) {
        let networkPhase = true
        let manifestRequest = false
        let failureContext = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current })
        try {
          if (!current()) return
          let previousIdentity = await loadPendingDeviceIdentity(selectedEventId)
          if (!current()) return
          if (!previousIdentity) {
            await verifyLegacyJournalOwner({ isCurrent: current })
            if (!current()) return
            previousIdentity = await loadPendingDeviceIdentity(selectedEventId)
          }
          if (!current()) return
          const registration = await apiClient.post(`/organizer/events/${selectedEventId}/scanner_devices`, {
            identifier: previousIdentity?.identifier || browserIdentifier(),
            name: `Scanner · ${navigator.platform || 'browser'}`,
          })
          networkPhase = false
          if (!current()) return
          await saveDevice(selectedEventId, { ...registration.data, organization_id: organizationId }, { isCurrent: current, context: failureContext })
          if (!current()) return
          const registeredDevice = await loadDevice(selectedEventId)
          if (current()) setRecoveryDevice(registeredDevice)
          await refreshPending(selectedEventId, registeredDevice)
          networkPhase = true
          manifestRequest = true
          failureContext = await captureAdmissionAccessContext(selectedEventId, { isCurrent: current })
          const downloaded = await apiClient.get(`/organizer/events/${selectedEventId}/scanner_devices/${registration.data.id}/manifest`)
          networkPhase = false
          if (!current()) return
          try {
            if (Number(downloaded.data?.payload?.event?.id) !== Number(selectedEventId)) throw new Error('The downloaded ticket list belongs to a different event. Ask a manager to check this device.')
            const verified = await saveVerifiedManifest(downloaded.data)
            if (current()) observeAgeServer(selectedEventId, verified.payload, downloaded.data?.server_now)
          } catch (verificationError) {
            if (!verificationError.manifestContextChanged) await invalidateManifestAccess(selectedEventId, { context: failureContext })
            throw verificationError
          }
          cached = await loadAuthorizedScanner(selectedEventId)
          if (current()) await fetchDashboard(selectedEventId).catch(() => {})
        } catch (connectionError) {
          // Explicit authorization failures invalidate local trust. Dependency outages do not.
          if ([401, 403, 404, 410].includes(connectionError.response?.status)
            || (connectionError.response?.status === 422 && !manifestRequest)) {
            if (!await purgeRefusedAdmissionAccess(selectedEventId, { context: failureContext }) || !current()) return
            if (current()) setRecoveryDevice(null)
            throw connectionError
          }
          if (!cached || !networkPhase || accessRefused || !safetyStorageReady) throw connectionError
          if (current()) setError('Connection unavailable. Using saved access; scans remain on this device until sync succeeds.')
        }
      }
      if (!cached) {
        if ((await loadDevice(selectedEventId))?.status === 'revoked') {
          throw new Error('This scanner device was revoked. Ask the event manager for help. Saved scans remain on this device.')
        }
        throw new Error('Connect once to authorize this scanner and download the event list. Expired saved access is removed from this device.')
      }
      if (!current()) return
      if (accessRefused || hasStoredRefusal(owner, selectedEventId)) {
        if (!online || !clearStoredRefusal(owner, selectedEventId, priorRefusalTokens)) throw new Error('Stay connected to verify scanner access. Saved refusal evidence could not be cleared.')
        refusedAccessRef.current.delete(refusedKey)
      }
      setDevice(cached.device)
      setManifest(cached.manifest)
      await refreshPending(selectedEventId, cached.device)
    } catch (setupError) {
      if (current()) {
        setDevice(null)
        setManifest(null)
        setError(setupError.response?.data?.error || setupError.message || 'Scanner setup failed.')
      }
    } finally {
      if (current()) setSetupBusy(false)
    }
  }, [fetchDashboard, refreshPending, online, observeAgeServer])

  useEffect(() => {
    const handleOnline = () => setOnline(!offlineOnly)
    const handleOffline = () => setOnline(false)
    window.addEventListener('online', handleOnline)
    window.addEventListener('offline', handleOffline)
    return () => {
      window.removeEventListener('online', handleOnline)
      window.removeEventListener('offline', handleOffline)
    }
  }, [offlineOnly])

  useEffect(() => {
    let active = true
    const restoreSaved = async () => {
      let saved = requestedEventId ?? offlineEventId
      try { saved ??= window.localStorage.getItem('hafapass_scanner_event_id') } catch { /* Missing storage cannot select another event. */ }
      const cached = saved ? await loadAuthorizedScanner(saved).catch(() => null) : null
      if (!active) return
      if (cached && Number(cached.manifest?.payload?.event?.id) === Number(saved)) {
        setEvents([{ ...cached.manifest.payload.event, id: Number(saved) }])
        setEventId(saved)
      } else {
        setError(requestedEventId !== null || offlineEventId !== null
          ? 'This event is not saved on this device. Connect to verify access and download its ticket list.'
          : 'Could not load assigned events. Connect once to authorize this scanner and download an event list.')
        setSetupBusy(false)
      }
    }
    if (offlineOnly) { void restoreSaved(); return () => { active = false } }
    const controller = new AbortController()
    const owner = currentScannerOwner()
    const authContext = getApiAuthContext()
    const organizationId = window.localStorage.getItem('hafapass_organization_id')
    const current = () => active && owner === currentScannerOwner() && authContext === getApiAuthContext()
      && organizationId === window.localStorage.getItem('hafapass_organization_id')
    const config = { signal: controller.signal, organizationId, ...(authContext ? { authContext } : {}) }
    setEventListLoading(true)
    setEventListError('')
    const preparedEventId = eventIdRef.current
    const generation = setupGenerationRef.current
    const readGeneration = privateReadGenerationRef.current
    eventListAccessRef.current?.abort()
    directEventAccessRef.current?.abort()
    eventListAccessRef.current = controller
    const scopeCurrent = () => current() && !controller.signal.aborted && eventListAccessRef.current === controller
      && preparedEventId === eventIdRef.current && readGeneration === privateReadGenerationRef.current
    const listAccess = { preparedEventId, scopeCurrent, current: () => scopeCurrent() && generation === setupGenerationRef.current }
    let listContexts = []
    let verification = null
    Promise.resolve().then(async () => {
      listContexts = await captureOrganizationAdmissionContexts(organizationId, { isCurrent: listAccess.current })
      if (!listAccess.current()) throw new DOMException('Scanner context changed', 'AbortError')
      return apiClient.get('/organizer/events', { ...config, params: { q: listing.q, page: listing.page, purpose: 'scan' } })
    }).then(async response => {
      if (!current()) return
      const accessible = (response.data.events || []).filter(event => event.permissions?.scan !== false)
      setEvents(accessible)
      setEventMeta(response.data.meta || null)
      const saved = window.localStorage.getItem('hafapass_scanner_event_id')
      // A saved draft only exists from the earlier first-in-list default; drafts
      // never issue manifests, so it cannot hold scans and should not win.
      const savedDraft = accessible.some(event => String(event.id) === String(saved) && event.status === 'draft')
      const fromSaved = !eventIdRef.current && requestedEventId === null
      const preferred = eventIdRef.current || (requestedEventId !== null ? requestedEventId : (savedDraft ? null : saved))
      let selected = accessible.find(event => String(event.id) === String(preferred))
      if (!selected && preferred) {
        // A page boundary is not an authorization decision. Resolve the exact
        // event through the authorized endpoint before preparing this device.
        verification = String(preferred) === eventIdRef.current ? beginPrivateRead(directEventAccessRef, String(preferred)) : null
        const accessContext = verification ? await captureAdmissionAccessContext(String(preferred), { isCurrent: verification.current }) : null
        if (!current() || (verification && !verification.current())) return
        try {
          const direct = await apiClient.get(`/organizer/events/${encodeURIComponent(preferred)}`, verification?.config || config)
          if (!current() || (verification && !verification.current())) return
          if (String(direct.data.id) === String(preferred) && direct.data.permissions?.scan === true
            && (organizationId == null || String(direct.data.organization_id) === organizationId)
            && !(fromSaved && direct.data.status === 'draft')) selected = direct.data
          else if (verification) { const refusal = new Error('Scanner permission was refused'); refusal.response = { status: 403 }; throw refusal }
        } catch (directError) {
          if (!current()) return
          if (![401, 403, 404].includes(directError.response?.status)) throw directError
          if (String(preferred) === eventIdRef.current) {
            if (!verification?.current()) return
            await handlePrivateReadError({ response: { status: 403, data: { error: 'This event is no longer available for scanning. Saved scans remain on this device.' } } }, verification, accessContext, 'Scanner access could not be verified.')
            return
          }
        }
      }
      if (!current()) return
      if (!selected && requestedEventId === null && !eventIdRef.current) {
        // The visible page is ordered by creation, so look up the best
        // published candidates across every page before choosing a default.
        const candidates = await scannerDefaultCandidates(config, listing.q)
        if (!current()) return
        selected = defaultScannerEvent([...candidates, ...accessible])
      }
      if (selected) {
        setResolvedEvent(selected)
        setEventId(String(selected.id))
      } else {
        if (requestedEventId !== null) setError('This event is not assigned to your account. Choose an assigned event or ask the event manager for access.')
        setSetupBusy(false)
      }
    }).catch(async listError => {
      if (!current()) return
      if ([401, 403].includes(listError.response?.status)) {
        await handleEventListRefusal(listError, listAccess, listContexts)
        return
      }
      setEventListError('Events could not be loaded. Retry while connected.')
      if (!eventIdRef.current) void restoreSaved()
    }).finally(() => { if (current()) setEventListLoading(false) })
    return () => { active = false; controller.abort(); verification?.controller.abort() }
  }, [offlineOnly, offlineEventId, requestedEventId, routeScope, setEventId, listing.q, listing.page, eventListRetry, bindingRevision, beginPrivateRead, handlePrivateReadError, handleEventListRefusal])

  useEffect(() => {
    if (!eventId) return
    window.localStorage.setItem('hafapass_scanner_event_id', eventId)
    configureEvent(eventId)
  }, [configureEvent, eventId])

  useEffect(() => {
    if (online && eventId && device && device.owner_user_id === currentScannerOwner()) syncQueue({ quiet: true })
  }, [device, eventId, online, syncQueue])

  const showResult = useCallback(result => {
    verificationRef.current = result.verification || null
    // Record ownership synchronously; a peer ACK need not wait for React to render.
    resultContextRef.current = result.actionUuid ? { uuid: result.actionUuid, kind: result.actionKind,
      ticketId: result.ticket?.ticket_id, deviceId: result.deviceId, owner: currentScannerOwner(), eventId: eventIdRef.current,
      generation: setupGenerationRef.current, presentation: presentationRef.current } : null
    // Every shown result is a new door decision; a pending admission gets its
    // alert when the verdict arrives (admissionAcknowledgement).
    const alertType = result.type !== 'pending' && result.actionKind !== 'reverse' ? result.type : undefined
    setScanResult({ ...result, feedbackId: ++feedbackSequenceRef.current, alertType })
    if (result.type === 'success' || result.type === 'exit_success' || (result.type === 'pending' && ['admit', 'exit'].includes(result.actionKind))) setSessionCount(count => count + 1)
  }, [])

  // Sound and vibration fire once per door decision (iOS has no vibration).
  const alertKey = scanResult?.alertType ? `${scanResult.feedbackId}:${scanResult.alertType}:${scanResult.soundKind || ''}` : null
  useEffect(() => {
    if (!alertKey) return
    const soundKind = scanResult?.soundKind
    let feedbackKind = 'refuse'
    if (soundKind === 'already_inside') feedbackKind = 'already_inside'
    else if (soundKind === 'exit' || scanResult?.alertType === 'exit_success') feedbackKind = 'exit'
    else if (scanResult?.alertType === 'success') feedbackKind = 'admit'
    else if (scanResult?.alertType === 'verify') feedbackKind = 'verify'
    playScanSound(feedbackKind)
    if (navigator.vibrate) navigator.vibrate(SCAN_VIBRATION_PATTERNS[feedbackKind])
  }, [alertKey, playScanSound, scanResult?.alertType, scanResult?.soundKind])
  const overlay = scanResult?.alertType && scanResult.feedbackId !== dismissedFeedback
    ? {
        id: scanResult.feedbackId,
        type: scanResult.alertType,
        headline: scanResult.headline,
        subtext: scanResult.message && scanResult.message !== scanResult.headline ? scanResult.message : null,
        badge: scanResult.badge,
        priorScanAt: scanResult.priorScanAt || null,
        listCheckedAt: scanResult.listCheckedAt,
        listAgeAt: scanResult.listAgeAt,
      }
    : null
  const verification = scanResult?.verification
  useLayoutEffect(() => {
    if (!verification || !device || !manifest) verificationRef.current = null
    if (verification && (!device || !manifest)) setScanResult(null)
  }, [verification, device, manifest])

  // While a refusal or warning holds the screen, the camera stops deciding, so
  // the next guest cannot be admitted unseen behind it. If the held result came
  // from a code still in front of the camera, it stays ignored for a few
  // seconds after the dismissal tap too.
  const holdsDoor = Boolean(overlay && overlay.type !== 'success' && overlay.type !== 'exit_success')
  useEffect(() => {
    if (!holdsDoor) return undefined
    decodePausedRef.current = true
    const recent = lastDecodedRef.current
    const live = Boolean(recent.code) && recent.until > Date.now()
    return () => {
      decodePausedRef.current = false
      if (live && lastDecodedRef.current === recent) recent.until = Math.max(recent.until, Date.now() + SAME_CREDENTIAL_QUIET_MS)
    }
  }, [holdsDoor])

  // In landscape the result panel can sit below the camera; bring it into view
  // when a camera scan produces a result.
  scanningRef.current = scanning
  const feedbackId = scanResult?.feedbackId
  useEffect(() => {
    if (!feedbackId || !scanningRef.current) return
    resultPanelRef.current?.scrollIntoView?.({ block: 'nearest', behavior: 'instant' })
  }, [feedbackId])

  const admitEntry = useCallback(async (ticket, hash, startedAt, clientStatus, presentation, scanManifest, { confirmed = false, forceOffline = false, held = null, idDenied = false } = {}) => {
    if (!device || !scanManifest || eventIdRef.current !== eventId || currentManifestRef.current?.digest !== scanManifest.digest) return
    const owner = currentScannerOwner()
    if (!owner || device.owner_user_id !== owner) return
    const accessRefused = () => refusedAccessRef.current.has(JSON.stringify([owner, String(eventId)])) || hasStoredRefusal(owner, eventId)
    if (accessRefused()) {
      showResult({ type: 'error', message: 'Scanner access needs verification', detail: 'Reconnect and verify access before admitting another guest.' })
      return
    }
    const generation = setupGenerationRef.current
    const current = () => mountedRef.current && owner && device.owner_user_id === owner && owner === currentScannerOwner()
      && eventIdRef.current === eventId && generation === setupGenerationRef.current && presentation === presentationRef.current
    const accessExpired = () => !device.effective || Date.parse(device.authorization_expires_at) <= Date.now()
      || Date.parse(scanManifest.payload.expires_at) <= Date.now()
    if (accessExpired()) {
      try {
        const context = await captureAdmissionAccessContext(eventId, { isCurrent: current,
          expectedDevice: device, expectedManifest: scanManifest })
        if (!await purgeExpiredAdmissionAccess(eventId, { context }) || !current()) return
      } catch (expiryError) {
        if (expiryError.manifestContextChanged) return
        throw expiryError
      }
      showResult({ type: 'error', message: 'Scanner access expired', detail: 'Reconnect before admitting another ticket.' })
      setDevice(null)
      setManifest(null)
      return
    }
    const savedDevice = await loadDevice(eventId)
    if (!current() || savedDevice?.id !== device.id || savedDevice.owner_user_id !== owner || !savedDevice.effective) return
    const localState = await localScanState(eventId, ticket.ticket_id)
    if (!current() || accessRefused()) return

    const manifestEvent = scanManifest.payload?.event || {}
    const reEntryMode = manifestEvent.re_entry_mode || 'off'
    const tz = manifestEvent.timezone || DEFAULT_EVENT_TIME_ZONE
    const effectiveKind = reEntryMode === 'exit_scan' && scanDirection === 'exit' ? 'exit' : 'admit'

    if (reEntryMode === 'off' && ['pending', 'accepted', 'conflict', 'pending_reverse'].includes(localState?.status)) {
      showResult({ type: 'warning', message: 'Already scanned on this device', detail: 'This ticket is already admitted or waiting to sync.', ticket,
        priorScanAt: authoritativePriorScanAt(localState, ticket, scanManifest.payload?.generated_at),
        ...(localState.status === 'pending' ? { actionUuid: localState.action_uuid, actionKind: 'admit', deviceId: device.id } : {}),
        latency: performance.now() - startedAt })
      return
    }
    if (reEntryMode !== 'off' && localState?.status === 'pending_reverse') {
      showResult({ type: 'warning', message: 'Undo pending on this device', detail: 'Wait for the pending Undo to sync before scanning this ticket again.', ticket,
        latency: performance.now() - startedAt })
      return
    }

    // Per-device lane filter. It runs after access and duplicate checks and
    // skips tickets the list does not mark admissible (they keep their refusal),
    // exit scans and an already-confirmed verification. A wrong-lane ticket is
    // held in amber and is never admitted, queued or burned, online or offline.
    // It is checked again against the server's ticket after an online preview,
    // because a hold that cleared there may have skipped the first check.
    const holdWrongGate = candidate => {
      const activeFilter = gateFilterRef.current
      const lane = ticketLane(candidate)
      if (effectiveKind !== 'admit' || confirmed || !filterIsActive(activeFilter) || isAllowedLane(activeFilter, lane)) return false
      showResult({
        type: 'warning',
        headline: 'Wrong gate',
        message: `Ticket type: ${lane}. This phone admits ${activeFilter.lanes.join(', ')}.`,
        detail: 'Do not admit here. Send the guest to the correct lane, or change this phone’s gate filter.',
        ticket: candidate,
        latency: performance.now() - startedAt,
      })
      return true
    }
    const nonAdmissibleState = Boolean(ticket.state && !['valid', 'admitted'].includes(ticket.state))
    if (!nonAdmissibleState && holdWrongGate(ticket)) return

    const scanTime = held?.scanTime ?? observedScanTime(readAgeStatus(eventId))
    let doorTicket = ticket
    let source = online && !forceOffline ? 'online' : 'offline'
    let needsManifestState = !confirmed || source === 'offline'
    let isReEntry = held?.isReEntry || false
    let reEntryNumber = held?.reEntryNumber || 0
    if (source === 'online' && !confirmed && scanManifest.payload.schema_version === 2) {
      const request = beginPrivateRead(scanRequestRef, eventId)
      const accessOptions = {
        isCurrent: request.current, expectedDevice: device, expectedManifest: scanManifest,
      }
      const context = await captureAdmissionAccessContext(eventId, accessOptions)
      if (!current() || !request.current()) return
      let preview
      try {
        const response = await apiClient.post(`/organizer/events/${eventId}/scanner_devices/${device.id}/scan`, {
          ticket_id: ticket.ticket_id,
          credential_hash: hash,
          manifest_version: scanManifest.payload.version,
          id_check_capable: true,
          ...(effectiveKind === 'exit' ? { kind: 'exit' } : {}),
        }, { ...request.config, timeout: SCAN_PREVIEW_TIMEOUT_MS })
        preview = response.data
      } catch (scanError) {
        if (!current() || !request.current() || scanError.code === 'ERR_CANCELED' || scanError.name === 'AbortError') return
        const status = scanError.response?.status
        if (status >= 400 && status < 500 && status !== 408 && status !== 429) {
          await handlePrivateReadError(scanError, request, context, 'The server refused this scan. Ask a door manager to check the ticket.')
          throw scanError
        }
        // Error responses can refuse a scan, but only a successful response can
        // supply an online approval or verification instruction.
        if (scanError.response?.data?.status === 'rejected') preview = scanError.response.data
      }
      if (!current() || !request.current()) return
      observeAgeServer(eventId, preview)
      if (preview?.status === 'rejected') {
        const reason = preview.reason_code
        const reEntryFeedback = formatReEntryFeedback(reason, preview.details, tz)
        if (reEntryFeedback) {
          showResult({ ...reEntryFeedback, ticket: preview.ticket || ticket, priorScanAt: preview.details?.prior_entry_at || null, latency: performance.now() - startedAt })
          return
        }
        const labels = { already_admitted: 'Already admitted', cancelled: 'Cancelled ticket', credential_revoked: 'Ticket credential is no longer valid',
          transferred: 'Transferred ticket', payment_blocked: 'Payment blocked', refund_pending: 'Refund pending — do not admit' }
        const rejectedTicket = preview.ticket || ticket
        const priorScanAt = reason === 'already_admitted'
          ? (preview.details?.prior_entry_at || preview.checked_in_at || preview.ticket?.checked_in_at || preview.ticket?.last_entry_at || authoritativePriorScanAt(localState, ticket, scanManifest.payload?.generated_at))
          : null
        showResult({ type: reason === 'already_admitted' ? 'warning' : 'error', message: labels[reason] || 'Invalid ticket',
          detail: 'Ask a door manager to check the ticket before admitting.', ticket: rejectedTicket, priorScanAt, latency: performance.now() - startedAt })
        return
      }
      const modeByStatus = { ready: 'instant', verification_required: 'verify' }
      const mode = modeByStatus[preview?.status]
      if (mode && preview.ticket?.ticket_id === ticket.ticket_id && (effectiveKind === 'exit' || preview.ticket.door_check_mode === mode)) {
        doorTicket = preview.ticket
        if (holdWrongGate({ ...ticket, ...preview.ticket })) return
        needsManifestState = false
        isReEntry = preview.re_entry === true
        reEntryNumber = Number(preview.re_entry_number || 0)
      } else {
        // Re-check the same grant and signed list after the network wait.
        await captureAdmissionAccessContext(eventId, accessOptions)
        if (!request.current()) return
        source = 'offline'
      }
    }
    if (!current() || accessRefused()) return
    if (source === 'offline' && accessExpired()) throw scannerPolicyError('manifestExpired')

    if (needsManifestState) {
      if (reEntryMode === 'off') {
        if (ticket.state !== 'valid') {
          const labels = { admitted: 'Already admitted', cancelled: 'Cancelled ticket', transferred: 'Transferred ticket', payment_blocked: 'Payment blocked', refund_pending: 'Refund pending — do not admit' }
          const priorScanAt = ticket.state === 'admitted'
            ? authoritativePriorScanAt(localState, ticket, scanManifest.payload?.generated_at)
            : null
          showResult({ type: ticket.state === 'admitted' ? 'warning' : 'error', message: labels[ticket.state] || 'Ticket is not valid',
            detail: 'Sync the latest ticket list or ask a door manager for help.', ticket, priorScanAt, latency: performance.now() - startedAt })
          return
        }
      } else {
        const localEval = evaluateLocalReEntry({
          kind: effectiveKind,
          manifestTicket: ticket,
          localState,
          eventMeta: manifestEvent,
          manifestMeta: {
            digest: scanManifest.digest,
            version: scanManifest.payload?.version,
            generated_at: scanManifest.payload?.generated_at,
          },
          nowMs: scanTime,
        })
        if (!localEval.allowed) {
          const formatted = formatReEntryFeedback(localEval.reasonCode, localEval.details, tz)
          if (formatted) {
            showResult({ ...formatted, ticket, priorScanAt: localEval.details?.prior_entry_at || null, latency: performance.now() - startedAt })
            return
          }
          const labels = { cancelled: 'Cancelled ticket', transferred: 'Transferred ticket', payment_blocked: 'Payment blocked', refund_pending: 'Refund pending — do not admit' }
          showResult({ type: 'error', message: labels[localEval.reasonCode] || 'Ticket is not valid',
            detail: 'Sync the latest ticket list or ask a door manager for help.', ticket, latency: performance.now() - startedAt })
          return
        }
        isReEntry = localEval.isReEntry
        reEntryNumber = localEval.reEntryNumber
      }
    }

    if (currentManifestRef.current?.digest !== scanManifest.digest) {
      showResult({ type: 'warning', message: 'Ticket list updated', detail: 'Scan this ticket again to use the updated event list.' })
      return
    }
    const ageRulesLoaded = hasCurrentAgeRules(scanManifest.payload, readAgeStatus(eventId).revision)
    const presented = source === 'online' ? doorTicket.id_check_scope
      : ageRulesLoaded ? offlineIdScope(ticket, scanManifest.payload, scanTime) : null
    const wristband = isReEntry && (source === 'online' ? doorTicket.id_check_covered === true
      : coversIdScope(localState?.id_check_coverage, presented) || coversIdScope(ticket.id_check_coverage, presented))
    const idRequired = Boolean(presented && (source === 'online' ? doorTicket.id_check_required : !wristband))
    const manualId = source === 'offline' && !ageRulesLoaded && Boolean(doorTicket.id_check)
    const storedVerify = (doorTicket.stored_door_check_mode ?? doorTicket.door_check_mode) === 'verify'
    const localDenials = [localState?.last_id_denial, localState?.pending_id_denial]
      .filter(denial => denial?.credential_hash === hash)
    const lastDenial = [doorTicket.last_id_denial, ...localDenials]
      .filter(Boolean).sort((left, right) => Date.parse(right.occurred_at) - Date.parse(left.occurred_at))[0]
    doorTicket = { ...doorTicket, last_id_denial: lastDenial, id_check_scope: presented,
      id_check_required: idRequired, id_check_covered: wristband, re_entry: isReEntry, manual_id_check: manualId }

    const changedCheck = held && (held.ticket.id_check_required !== idRequired ||
      (idRequired && ['credential_hash', 'min_age', 'rule_version', 'service_day']
        .some(field => held.ticket.id_check_scope[field] !== presented[field])))
    if (changedCheck || (idDenied && !idRequired)) {
      showResult({ type: 'warning', message: 'Scan the ticket again', detail: 'The ID requirements changed during the check.', ticket: doorTicket })
      return
    }

    if (effectiveKind === 'admit' && !confirmed && (idRequired || wristband || manualId
      || (!isReEntry && (storedVerify || doorTicket.waiver_signed === false)))) {
      const verifyMessage = idRequired || manualId ? 'Check photo ID'
        : wristband ? 'Re-entry · check wristband'
          : doorTicket.waiver_signed === false ? t('waivers.scanner.waiverMissingVerify') : 'Verify this ticket before admitting'
      showResult({ type: 'verify', message: verifyMessage, ticket: doorTicket,
        verification: { ticket: { ...doorTicket, state: ticket.state }, hash, clientStatus, presentation, scanManifest,
          source, isReEntry, reEntryNumber, scanTime } })
      return
    }

    if (effectiveKind === 'exit') {
      const action = await queueExit({
        eventId,
        deviceId: device.id,
        manifestVersion: scanManifest.payload.version,
        ticket,
        credentialHash: hash,
        source,
        clientStatus: source === 'online' ? 'online_exit' : 'locally_exited',
        eventTimezone: tz,
        eventMeta: scanManifest.payload.event,
        scannedAt: source === 'offline' ? scanTime : observedScanTime(readAgeStatus(eventId)),
        reEntryCount: Number(ticket.re_entry_count || 0),
      })
      if (!current()) return
      showResult({
        type: source === 'online' ? 'pending' : 'exit_success',
        soundKind: source === 'online' ? undefined : 'exit',
        message: source === 'online' ? 'Recording exit…' : 'Exited offline',
        actionUuid: action.action_uuid,
        actionKind: 'exit',
        deviceId: device.id,
        detail: source === 'online'
          ? 'Saved on this device. Waiting for server confirmation.'
          : 'Saved on this device. Sync when connected so other gates see this exit.',
        ticket: doorTicket,
        latency: performance.now() - startedAt,
      })
      await refreshPending(eventId, device)
      if (!current()) return
      const receipt = await localScanState(eventId, ticket.ticket_id)
      if (!current()) return
      if (receipt?.action_uuid === action.action_uuid && ['exited', 'conflict', 'rejected'].includes(receipt.status)) {
        const normalized = receipt.status === 'exited' ? { ...receipt, status: 'accepted', kind: 'exit' } : { ...receipt, kind: 'exit' }
        setScanResult(existing => current() && existing?.actionUuid === action.action_uuid && existing.actionKind === 'exit'
          ? admissionAcknowledgement(existing, normalized, tz) : existing)
      }
      if (online && current()) syncQueue({ quiet: true })
      return
    }

    const action = await queueAdmission({
      eventId,
      deviceId: device.id,
      manifestVersion: scanManifest.payload.version,
      ticket,
      credentialHash: hash,
      source,
      clientStatus,
      reEntryMode,
      eventTimezone: tz,
      eventMeta: scanManifest.payload.event,
      isReEntry,
      reEntryNumber,
      ...(confirmed && !idDenied ? { confirmed: true } : {}),
      idDenied,
      idEvidence: { id_check_capable: true, manifest_digest: scanManifest.digest,
        ...(confirmed && idRequired ? { id_check_outcome: idDenied ? 'denied' : 'ok', id_check: presented } : {}) },
      scannedAt: source === 'offline' ? scanTime : observedScanTime(readAgeStatus(eventId)),
    })
    if (!current()) return
    if (idDenied) {
      showResult({ type: 'error', message: 'ID denied — do not admit', ticket: doorTicket,
        detail: source === 'offline' ? 'Denial saved on this device. Sync when connected.' : 'Sending the denial to the server.',
        actionUuid: action.action_uuid, actionKind: 'id_denied', deviceId: device.id })
      await refreshPending(eventId, device)
      if (current()) await reconcileStoredResult(eventId)
      if (online && current()) syncQueue({ quiet: true })
      return
    }
    if (!action) {
      const existingState = await localScanState(eventId, ticket.ticket_id).catch(() => null)
      if (!current() || accessRefused() || accessExpired() || currentManifestRef.current?.digest !== scanManifest.digest) return
      if (['pending', 'accepted', 'conflict', 'pending_reverse'].includes(existingState?.status)) {
        showResult({
          type: 'warning',
          message: 'Already scanned on this device',
          detail: 'This ticket is already admitted or waiting to sync.',
          ticket: doorTicket,
          priorScanAt: authoritativePriorScanAt(existingState, ticket, scanManifest.payload?.generated_at),
        })
      } else if (existingState?.status === 'rejected') {
        const reason = existingState.reason_code
        const formatted = formatReEntryFeedback(reason, existingState.details, tz)
        if (reason === 'verification_required') {
          showResult({
            type: 'warning',
            message: 'This ticket needs door verification',
            detail: 'Scan the ticket again to review the current door instructions.',
            ticket: doorTicket,
          })
        } else if (reason === 'refund_pending') {
          showResult({
            type: 'error',
            message: 'Refund pending — do not admit',
            detail: 'Entry is paused while this ticket’s refund is unresolved. Ask a door manager to check its current status.',
            ticket: doorTicket,
          })
        } else if (formatted) {
          showResult({
            ...formatted,
            ticket: doorTicket,
            priorScanAt: existingState.details?.prior_entry_at || null,
          })
        } else {
          showResult({
            type: reason === 'already_admitted' ? 'warning' : 'error',
            message: SYNC_REJECTION_MESSAGES[reason] || 'Do not admit — scan rejected',
            detail: 'The server refused this entry. Ask a door manager to check the ticket and saved scan.',
            ticket: doorTicket,
            priorScanAt: reason === 'already_admitted'
              ? authoritativePriorScanAt(existingState, ticket, scanManifest.payload?.generated_at)
              : null,
          })
        }
      } else {
        showResult({
          type: 'warning',
          message: 'Scan could not be saved — try again',
          detail: 'The ticket status changed on this device. Scan the ticket again to check its current status.',
          ticket: doorTicket,
        })
      }
      return
    }
    // Own the result before count refresh yields to an already-running sync.
    showResult({
      type: source === 'online' ? 'pending' : 'success',
      badge: isReEntry ? (reEntryNumber ? `Re-entered (#${reEntryNumber})` : 'Re-entered') : null,
      message: source === 'online' ? 'Waiting for server confirmation' : (isReEntry ? 'Re-entered offline' : 'Admitted offline'),
      actionUuid: action.action_uuid,
      actionKind: 'admit',
      deviceId: device.id,
      detail: source === 'online' ? 'Saved on this device. Entry is not confirmed until the server responds.' : 'Saved on this device. Other offline scanners cannot see this admission until they sync.',
      ticket: doorTicket,
      latency: performance.now() - startedAt,
    })
    await refreshPending(eventId, device)
    if (!current()) return
    // Another tab can acknowledge the transaction before queueAdmission returns.
    // Only this command's durable terminal receipt can resolve its presentation.
    const receipt = await localScanState(eventId, ticket.ticket_id)
    if (!current()) return
    if (receipt?.action_uuid === action.action_uuid && ['accepted', 'conflict', 'rejected'].includes(receipt.status)) {
      setScanResult(existing => current() && existing?.actionUuid === action.action_uuid && existing.actionKind === 'admit'
        ? admissionAcknowledgement(existing, receipt, tz) : existing)
    }
    if (online && current()) syncQueue({ quiet: true })
  }, [device, eventId, refreshPending, showResult, syncQueue, online, beginPrivateRead, handlePrivateReadError, observeAgeServer, readAgeStatus, reconcileStoredResult, scanDirection, t])

  const processCredential = useCallback(async (raw, lookupTicket) => {
    // A background list is being saved: check this guest against it once it lands.
    const applying = manifestApplyRef.current
    if (applying) {
      await applying
      return processCredentialRef.current?.(raw, lookupTicket)
    }
    if (credentialInFlightRef.current || verificationRef.current) return
    const startedAt = performance.now()
    const presentation = ++presentationRef.current
    const owner = currentScannerOwner()
    if (!owner || device?.owner_user_id !== owner) return
    const generation = setupGenerationRef.current
    const current = () => mountedRef.current && owner && device?.owner_user_id === owner && owner === currentScannerOwner()
      && eventIdRef.current === eventId && generation === setupGenerationRef.current && presentation === presentationRef.current
    const credentialOwner = Symbol('credential')
    credentialInFlightRef.current = credentialOwner
    setCredentialBusy(true)
    try {
      if (lookupTicket) {
        // The row may be older than the list now on this phone (a background
        // list can be saved while this tap waited). Admit only the ticket as the
        // current list has it.
        if (!manifest || currentManifestRef.current?.digest !== manifest.digest) return
        const listed = ticketsById.get(Number(lookupTicket.ticket_id))
        if (!listed) {
          showResult({ type: 'error', message: 'Ticket not on the list', detail: 'This ticket is no longer in the verified ticket list. Search again or ask a door manager.',
            latency: performance.now() - startedAt })
          return
        }
        if (listed.credential_hash !== lookupTicket.credential_hash) {
          showResult(replacedCredentialResult(listed, performance.now() - startedAt))
          return
        }
        await admitEntry(listed, listed.credential_hash, startedAt, 'manual_lookup', presentation, manifest)
        return
      }
      if (refusedAccessRef.current.has(JSON.stringify([owner, String(eventId)])) || hasStoredRefusal(owner, eventId)) throw scannerPolicyError('refused')
      if (!device?.effective || new Date(device.authorization_expires_at).getTime() <= Date.now()) {
        throw scannerPolicyError('authorizationExpired')
      }
      if (!manifest || new Date(manifest.payload.expires_at).getTime() <= Date.now()) {
        throw scannerPolicyError('manifestExpired')
      }
      const hash = await sha256Hex(credentialValue(raw))
      if (!current() || currentManifestRef.current?.digest !== manifest.digest) return
      let ticket = ticketsByHash.get(hash)
      const replaced = !ticket && replacedTicketsByHash.get(hash)
      if (replaced) {
        showResult(replacedCredentialResult(replaced, performance.now() - startedAt))
        return
      }
      let scanManifest = manifest
      let listJustChecked = false
      if (!ticket && online) {
        const scope = JSON.stringify([owner, eventId, device.id])
        if (unknownRefreshRef.current.scope === scope && Date.now() < unknownRefreshRef.current.after) {
          showResult({ type: 'warning', message: 'Ticket not verified yet', detail: 'Ticket-list refresh is paused briefly. Wait a few seconds and retry, or use Sync now. Do not admit until verified.' })
          return
        }
        unknownRefreshRef.current = { scope, after: Date.now() + UNKNOWN_REFRESH_INTERVAL_MS }
        showResult({ type: 'pending', message: 'Checking the latest ticket list', detail: 'Keep this guest at the gate while this ticket is verified.' })
        try {
          scanManifest = await downloadManifest(eventId, device)
        } catch (refreshError) {
          unknownRefreshRef.current.after = Date.now() + retryDelayMs(refreshError)
          // A weak signal is not a verdict on the ticket; refusals and bad lists still are.
          const status = refreshError.response?.status
          const unreachable = !refreshError.response || status >= 500 || status === 408 || status === 429
          if (unreachable && !refreshError.scannerAccessRefused && !refreshError.manifestInvalid && !refreshError.manifestContextChanged) {
            if (current()) showResult(unverifiableTicketResult(listCheckedAtRef.current, performance.now() - startedAt))
            return
          }
          throw refreshError
        }
        if (!current() || !scanManifest || currentManifestRef.current?.digest !== scanManifest.digest) return
        listJustChecked = true
        ticket = scanManifest.payload.tickets.find(entry => entry.credential_hash === hash)
        const replacedNow = !ticket && scanManifest.payload.tickets.find(entry =>
          Array.isArray(entry.prior_credential_hashes) && entry.prior_credential_hashes.includes(hash))
        if (replacedNow) {
          showResult(replacedCredentialResult(replacedNow, performance.now() - startedAt))
          return
        }
      }
      if (!ticket && !listJustChecked) {
        showResult(unverifiableTicketResult(listCheckedAtRef.current, performance.now() - startedAt))
        return
      }
      if (!ticket) {
        showResult({ type: 'error', message: 'Invalid ticket', detail: 'This QR code is not in the verified ticket list for this event.',
          latency: performance.now() - startedAt })
        return
      }
      await admitEntry(ticket, hash, startedAt, 'locally_accepted', presentation, scanManifest)
    } catch (scanError) {
      const policyMessage = Object.hasOwn(scannerPolicyMessages, scanError.scannerPolicy) ? scannerPolicyMessages[scanError.scannerPolicy] : null
      if (current()) showResult({ type: 'error', message: policyMessage ? 'Scanner access needs verification' : 'Scanner unavailable', detail: policyMessage || 'Ticket could not be verified. Do not admit yet. Retry while connected or ask a door manager. Saved scans remain on this device.', latency: performance.now() - startedAt })
    } finally {
      if (credentialInFlightRef.current === credentialOwner) {
        credentialInFlightRef.current = false
        if (mountedRef.current) setCredentialBusy(false)
      }
    }
  }, [admitEntry, device, downloadManifest, eventId, manifest, online, replacedTicketsByHash, showResult, ticketsByHash, ticketsById])

  const cancelVerification = () => {
    if (!verificationRef.current || credentialInFlightRef.current) return
    verificationRef.current = null
    ++presentationRef.current
    setScanResult(null)
  }

  const confirmVerification = async (idDenied = false) => {
    const held = verificationRef.current
    if (!held || credentialInFlightRef.current) return
    primeSound()
    const credentialOwner = Symbol('confirmation')
    credentialInFlightRef.current = credentialOwner
    setCredentialBusy(true)
    try {
      await admitEntry(held.ticket, held.hash, performance.now(), held.clientStatus, held.presentation, held.scanManifest, {
        confirmed: true, forceOffline: held.source === 'offline', held, idDenied,
      })
      if (verificationRef.current === held) {
        showResult({ type: 'warning', message: 'Scan the ticket again', detail: 'The ticket list or scanner access changed during verification.' })
      }
    } catch {
      if (verificationRef.current === held) showResult({ type: 'error', message: 'Could not confirm entry', detail: 'Check the ticket status before trying again.' })
    } finally {
      if (credentialInFlightRef.current === credentialOwner) {
        credentialInFlightRef.current = false
        if (mountedRef.current) setCredentialBusy(false)
      }
    }
  }

  processCredentialRef.current = processCredential

  const handleDecoded = useCallback(code => {
    if (!code || decodePausedRef.current || verificationRef.current) return
    const recent = lastDecodedRef.current
    if (recent.code === code && Date.now() < recent.until) {
      // Same guest still holding the code up: keep ignoring it until it has
      // been out of view for SAME_CREDENTIAL_QUIET_MS. Manual entry is unaffected.
      if (recent.until !== Infinity) recent.until = Date.now() + SAME_CREDENTIAL_QUIET_MS
      return
    }
    if (scanCooldownRef.current) return
    scanCooldownRef.current = true
    const entry = { code, until: Infinity }
    lastDecodedRef.current = entry
    processCredentialRef.current(code).finally(() => {
      if (lastDecodedRef.current === entry) entry.until = Date.now() + SAME_CREDENTIAL_QUIET_MS
      setTimeout(() => { scanCooldownRef.current = false }, 1800)
    })
  }, [])

  const startCamera = useCallback(async () => {
    const generation = ++cameraGenerationRef.current
    lastDecodedRef.current = { code: null, until: 0 }
    setCameraError(null)
    setScanning(true)
    try {
      if ('BarcodeDetector' in window) {
        const stream = await navigator.mediaDevices.getUserMedia(REAR_CAMERA_CONSTRAINTS)
        if (generation !== cameraGenerationRef.current) { stream.getTracks().forEach(track => track.stop()); return }
        streamRef.current = stream
        videoRef.current.srcObject = stream
        await videoRef.current.play()
        const detector = new window.BarcodeDetector({ formats: ['qr_code'] })
        detectorTimerRef.current = setInterval(async () => {
          if (!videoRef.current || scanCooldownRef.current || decodePausedRef.current || verificationRef.current) return
          const codes = await detector.detect(videoRef.current).catch(() => [])
          if (generation === cameraGenerationRef.current) handleDecoded(codes[0]?.rawValue)
        }, 250)
      } else {
        const { BrowserQRCodeReader } = await import('@zxing/browser')
        const reader = new BrowserQRCodeReader()
        const onDecode = result => {
          if (result && generation === cameraGenerationRef.current) handleDecoded(result.getText())
        }
        let controls
        try {
          // Asking for no particular device opens the front camera on some
          // iPhones; prefer the rear camera like the BarcodeDetector path.
          controls = await reader.decodeFromConstraints(REAR_CAMERA_CONSTRAINTS, videoRef.current, onDecode)
        } catch (constraintFailure) {
          if (constraintFailure.name === 'NotAllowedError' || generation !== cameraGenerationRef.current) throw constraintFailure
          controls = await reader.decodeFromVideoDevice(undefined, videoRef.current, onDecode)
        }
        if (generation !== cameraGenerationRef.current) { controls.stop(); return }
        zxingControlsRef.current = controls
      }
    } catch (cameraFailure) {
      stopCamera()
      setCameraError(cameraFailure.name === 'NotAllowedError'
        ? 'Camera permission was denied. Allow it in browser settings or use manual entry.'
        : `Camera could not start: ${cameraFailure.message}`)
    }
  }, [handleDecoded, stopCamera])

  useCameraRecovery({
    scanning, videoRef,
    restart: () => { stopCamera(); startCamera() },
    onGiveUp: () => {
      stopCamera()
      setCameraError('The camera stopped. Tap Start camera to try again, or use manual entry.')
    },
  })

  // Keep the reader running across verified refreshes; its callback always reads current state.
  // Event/device changes and loss of authorization stop the old camera immediately.
  const manifestReady = Boolean(manifest)
  useEffect(() => { stopCamera(); return () => stopCamera() }, [eventId, device?.id, manifestReady, stopCamera])

  useEffect(() => {
    if (!device || !manifest) return
    const owner = currentScannerOwner()
    const generation = setupGenerationRef.current
    let active = true
    const current = () => active && mountedRef.current && owner === currentScannerOwner()
      && eventIdRef.current === eventId && generation === setupGenerationRef.current
      && currentManifestRef.current?.digest === manifest.digest
    const expiresAt = Math.min(new Date(device.authorization_expires_at).getTime(), new Date(manifest.payload.expires_at).getTime())
    const timer = window.setTimeout(async () => {
      try {
        const context = await captureAdmissionAccessContext(eventId, { isCurrent: current,
          expectedDevice: device, expectedManifest: manifest })
        if (!await purgeExpiredAdmissionAccess(eventId, { context }) || !current()) return
        stopCamera()
        setDevice(null)
        setManifest(null)
        setError('Saved scanner access has expired. Reconnect with the original staff account to renew access and sync saved scans.')
      } catch (expiryError) {
        if (current() && !expiryError.manifestContextChanged) setError('Saved scanner access could not be removed. Reload this device before admitting more guests.')
      }
    }, Math.max(0, expiresAt - Date.now()))
    return () => { active = false; window.clearTimeout(timer) }
  }, [device, eventId, manifest, stopCamera])

  // Each verified list (even an unchanged one) records when this phone last
  // confirmed it with the server. That time is what door staff see.
  useEffect(() => {
    if (!eventId || !manifest) { setListCheckedAt(null); return undefined }
    let active = true
    const generated = Date.parse(manifest.payload?.generated_at || '')
    const fallback = Number.isFinite(generated) ? generated : NaN
    manifestDownloadedAt(eventId, manifest.digest).catch(() => null)
      .then(downloadedAt => { if (active) setListCheckedAt(previous => downloadedAt ?? previous ?? fallback) })
    return () => { active = false }
  }, [eventId, manifest])

  // Save and show a verified background list once no scan, verification, sync
  // or setup is running, unless access or a newer list replaced it first. Scans
  // that start meanwhile wait for this (see processCredential), so the list a
  // scan checks and the list saved on the phone never differ mid-scan.
  const applyDeferredManifest = useCallback(async () => {
    const deferred = deferredManifestRef.current
    if (!deferred || manifestApplyRef.current || credentialInFlightRef.current || verificationRef.current
      || syncingRef.current || setupBusyRef.current) return
    deferredManifestRef.current = null
    const current = () => mountedRef.current && deferred.owner === currentScannerOwner()
      && deferred.eventId === eventIdRef.current && deferred.generation === setupGenerationRef.current
      && deviceRef.current?.id === deferred.deviceId
    const shown = currentManifestRef.current
    if (!current() || !shown || Number(shown.payload?.version) > Number(deferred.envelope.payload?.version)) return
    let finish
    manifestApplyRef.current = new Promise(resolve => { finish = resolve })
    try {
      const context = await captureAdmissionAccessContext(deferred.eventId, { isCurrent: current })
      let verified
      try {
        verified = await saveVerifiedManifest(deferred.envelope, { isCurrent: current })
      } catch (saveError) {
        if (saveError.manifestContextChanged || !current()) return
        await invalidateManifestAccess(deferred.eventId, { context })
        if (current()) { currentManifestRef.current = null; setDevice(null); setManifest(null); setError(saveError.message) }
        return
      }
      const latest = currentManifestRef.current
      if (!current() || !latest || Number(latest.payload?.version) > Number(verified.payload?.version)) return
      currentManifestRef.current = verified
      // Render now, so a scan waiting on this sees the new list.
      flushSync(() => setManifest(verified))
    } catch {
      // A changed scanner context drops the background list; the next poll retries.
    } finally {
      manifestApplyRef.current = null
      finish()
    }
  }, [])

  useEffect(() => {
    applyDeferredManifest()
  }, [applyDeferredManifest, deferredManifestTick, credentialBusy, verification, syncing, setupBusy])

  const refreshListInBackground = useCallback(async () => {
    const selectedEventId = eventIdRef.current
    const selectedDevice = deviceRef.current
    if (!selectedEventId || !selectedDevice || selectedDevice.owner_user_id !== currentScannerOwner()) return null
    try {
      await downloadManifest(selectedEventId, selectedDevice, { background: true })
      return null
    } catch (refreshError) {
      if (refreshError.manifestContextChanged || eventIdRef.current !== selectedEventId) return null
      if (refreshError.scannerAccessRefused) {
        if (refreshError.scannerAccessPurged) setError(refreshError.response?.data?.error || 'Scanner authorization was refused. Saved scans remain available to the original staff account after access is restored.')
        return null
      }
      if (refreshError.manifestInvalid) {
        setDevice(null)
        setManifest(null)
        setError(refreshError.message)
        return null
      }
      // Weak signal, rate limits and server trouble keep the saved list; its
      // growing age on screen is the signal, not an error banner.
      return { retryAfterMs: retryDelayMs(refreshError) }
    }
  }, [downloadManifest])

  // Refresh the saved list quietly while this screen is visible and online.
  // Reconnecting re-runs device setup, which downloads a fresh list first.
  const listCheckedKnown = listCheckedAt !== null
  useEffect(() => {
    if (!online || !eventId || !device?.id || !manifestReady || !listCheckedKnown) return undefined
    const scope = JSON.stringify([currentScannerOwner(), eventId, device.id])
    const scheduler = createManifestRefreshScheduler({
      refresh: refreshListInBackground,
      canRefresh: () => onlineRef.current && document.visibilityState !== 'hidden'
        && Boolean(currentManifestRef.current && deviceRef.current),
      isBusy: () => Boolean(credentialInFlightRef.current || verificationRef.current || syncingRef.current || setupBusyRef.current
        || manifestApplyRef.current),
      // The unknown-code pause and sync back-off also hold background requests.
      pausedUntil: () => Math.max(syncRetryAfterRef.current,
        unknownRefreshRef.current.scope === scope ? unknownRefreshRef.current.after : 0),
      lastCheckedAt: () => listCheckedAtRef.current,
    })
    scheduler.start()
    const onVisible = () => { if (document.visibilityState === 'visible') scheduler.trigger() }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      document.removeEventListener('visibilitychange', onVisible)
      scheduler.stop()
    }
  }, [online, eventId, device?.id, manifestReady, listCheckedKnown, refreshListInBackground])

  const runSearch = event => {
    event.preventDefault()
    searchAttendees(searchQuery)
  }

  // Offline, names and ticket numbers are found in this phone's signed list.
  // Results carry the list's status; Admit still runs every scan rule.
  const searchSavedList = query => {
    const savedList = currentManifestRef.current
    if (!savedList || String(savedList.payload?.event?.id) !== eventIdRef.current) return false
    const reEntryOn = (savedList.payload.event?.re_entry_mode || 'off') !== 'off'
    setSearchResults(searchManifestTickets(savedList.payload.tickets, query).map(ticket => ({
      id: ticket.ticket_id,
      attendee_name: ticket.attendee_name,
      code: ticket.code || `HP-T${ticket.ticket_id}`,
      ticket_type: ticket.ticket_type,
      status: ticket.state,
      status_label: MANIFEST_STATUS_LABELS[ticket.state],
      admission_allowed: manifestAdmissionAvailable(ticket, reEntryOn),
    })))
    setSearchFromSavedList({ at: Date.now(), checkedAt: listCheckedAtRef.current })
    return true
  }

  const searchAttendees = async query => {
    if (!eventId || query.trim().length < 2) return
    if (!online) {
      searchRequestRef.current?.abort()
      setError(null)
      if (!searchSavedList(query.trim())) setSearchResults([])
      return
    }
    const request = beginPrivateRead(searchRequestRef, eventId)
    setSearching(true)
    setError(null)
    let context
    try {
      context = await captureAdmissionAccessContext(request.selectedEventId, { isCurrent: request.current })
      if (!request.current()) return
      const response = await apiClient.get(`/organizer/events/${request.selectedEventId}/admissions/search`, { ...request.config, params: { q: query.trim() } })
      if (request.current()) { setSearchResults(response.data); setSearchFromSavedList(false) }
    } catch (searchError) {
      // A request lost to weak signal falls back to the saved list.
      if (!searchError.response && request.current() && searchSavedList(query.trim())) return
      await handlePrivateReadError(searchError, request, context, 'Attendee search failed. Please retry.')
    } finally {
      if (request.current()) setSearching(false)
    }
  }

  const reverseAdmission = async action => {
    if (!device || !manifest) return
    const owner = currentScannerOwner()
    const generation = setupGenerationRef.current
    const presentation = ++presentationRef.current
    const current = () => mountedRef.current && owner === currentScannerOwner()
      && eventIdRef.current === eventId && generation === setupGenerationRef.current && presentation === presentationRef.current
    try {
      const reversal = await queueReversal({ eventId, deviceId: device.id, manifestVersion: manifest.payload.version,
        ticketId: action.ticket_id, reversesActionUuid: action.action_uuid, source: online ? 'online' : 'offline' })
      if (!current()) return
      showResult({ type: 'pending', message: 'Reversal queued', actionUuid: reversal.action_uuid, actionKind: 'reverse', deviceId: device.id, detail: 'The admission reversal will be reconciled append-only.' })
      await refreshPending(eventId, device)
      if (!current()) return
      // Reversal deletion is not a success receipt; only offer a neutral refresh.
      await reconcileStoredResult(eventId)
      if (!current()) return
      if (online && current()) syncQueue()
    } catch (reversalError) {
      if (current()) setError(reversalError.message)
    }
  }

  const downloadDoorList = async () => {
    if (!eventId || !online || downloading) return
    const request = beginPrivateRead(downloadRequestRef, eventId)
    setDownloading(true)
    setError(null)
    let context
    try {
      context = await captureAdmissionAccessContext(request.selectedEventId, { isCurrent: request.current })
      if (!request.current()) return
      const response = await apiClient.get(`/organizer/events/${request.selectedEventId}/admissions/door_list`, { ...request.config, responseType: 'blob' })
      if (!request.current()) return
      const url = URL.createObjectURL(response.data)
      try {
        const link = document.createElement('a')
        link.href = url
        link.download = `hafapass-door-list-${request.selectedEventId}.pdf`
        if (request.current()) link.click()
      } finally { URL.revokeObjectURL(url) }
    } catch (downloadError) {
      await handlePrivateReadError(downloadError, request, context, 'Door list download failed. Please retry while connected.')
    } finally { if (request.current()) setDownloading(false) }
  }

  const resetScanner = async () => {
    if (!online) return setError('Reconnect before resetting this scanner.')
    if (syncingRef.current) return setError('Wait for synchronization to finish before resetting this scanner.')
    const identity = await loadPendingDeviceIdentity(eventId)
    const pending = identity ? await queuedActions(eventId, identity.device_id) : []
    if (pending.length) { setPendingCount(pending.length); return setError('Sync every queued action before resetting this scanner.') }
    if (!window.confirm('Reset this event scanner and trust a newly downloaded signing key?')) return
    stopCamera()
    currentManifestRef.current = null
    setDevice(null)
    setManifest(null)
    try {
      // The store checks inside the deletion transaction as well, so an overlapping scan is retained.
      await clearEventAdmissionData(eventId, { requireEmptyQueue: true })
      await configureEvent(eventId)
    } catch (resetError) {
      setError(resetError.message)
      const retainedIdentity = await loadPendingDeviceIdentity(eventId)
      await refreshPending(eventId, retainedIdentity ? { id: retainedIdentity.device_id } : null)
    }
  }

  const submitLeadOverride = async ({ ticketId, overrideAction, reason, idCheck, actionUuid }) => {
    if (!eventId || !online || overrideBusy) return false
    const owner = currentScannerOwner()
    setOverrideBusy(true)
    setError(null)
    try {
      const response = await apiClient.post(`/organizer/events/${eventId}/admissions/override`, {
        ticket_id: ticketId,
        override_action: overrideAction,
        reason,
        scanner_device_id: device?.id,
        action_uuid: actionUuid,
        ...(idCheck ? { id_check_capable: true, id_check_outcome: 'ok', id_check: idCheck } : {}),
      })
      const updatedSummary = response.data?.summary
      const updatedTicket = response.data?.ticket
      setDashboard(current => current ? {
        ...current,
        counts: updatedSummary || current.counts,
        flagged_conflicts: (current.flagged_conflicts || []).filter(item => Number(item.id) !== Number(ticketId)),
      } : current)
      if (device) await downloadManifest(eventId, device).catch(() => {})
      showResult({
        type: overrideAction === 'clear' ? 'exit_success' : 'success',
        soundKind: overrideAction === 'clear' ? 'exit' : undefined,
        badge: overrideAction === 'admit' ? 'Lead override' : null,
        message: overrideAction === 'admit' ? 'Lead override: admitted' : 'Lead override: inside status cleared',
        detail: `Recorded in audit log (${reason}).`,
        ticket: updatedTicket || scanResult?.ticket,
      })
      return true
    } catch (overrideError) {
      if (owner !== currentScannerOwner() || eventIdRef.current !== eventId) return false
      const data = overrideError.response?.data
      if (overrideError.response?.status === 422 && data?.reason_code === 'verification_required' && data.id_check_scope) {
        return { idCheckScope: data.id_check_scope, error: data.error }
      }
      setError(data?.error || 'Could not record lead override. Check your permissions and try again.')
      return false
    } finally {
      setOverrideBusy(false)
    }
  }

  const applyGateFilter = useCallback(nextFilter => {
    if (!scannerOwner || !eventId) return
    const sanitized = sanitizeFilter(nextFilter)
    setGateFilter(sanitized)
    if (sanitized) {
      const where = saveGateFilter(scannerOwner, eventId, sanitized)
      setGateFilterPersist(where === 'device' ? null : where)
    } else {
      setGateFilterPersist(clearGateFilter(scannerOwner, eventId) ? null : 'clear-failed')
    }
  }, [scannerOwner, eventId])

  const selectedEvent = events.find(event => String(event.id) === eventId) || (String(resolvedEvent?.id) === eventId ? resolvedEvent : null)
  const ageStatus = readAgeStatus(eventId)
  const ready = Boolean(eventId && device && manifest && Number(manifest.payload?.event?.id) === Number(eventId))
  const reEntryMode = manifest?.payload?.event?.re_entry_mode || dashboard?.event?.re_entry_mode || selectedEvent?.re_entry_mode || 'off'
  const reEntryEnabled = reEntryMode !== 'off'
  const isExitScanMode = reEntryMode === 'exit_scan'
  const isCooldownMode = reEntryMode === 'cooldown'
  const effectiveDirection = isExitScanMode ? scanDirection : 'admit'
  const canOverride = reEntryEnabled && dashboard?.permissions?.can_override === true
  const baseHeadcount = reEntryEnabled ? (dashboard?.counts?.live_headcount ?? dashboard?.counts?.currently_inside ?? null) : null
  const untrackedPreReEntry = reEntryEnabled ? Number(dashboard?.counts?.untracked_pre_re_entry_admits || 0) : 0
  const liveHeadcount = baseHeadcount != null ? Math.max(0, Number(baseHeadcount)) : null
  const headcountByDay = reEntryEnabled ? (dashboard?.counts?.headcount_by_day || []) : []
  const currentServiceDay = serviceDayString(Date.now(), manifest?.payload?.event || dashboard?.event || selectedEvent)
  const flaggedConflicts = reEntryEnabled ? (dashboard?.flagged_conflicts || []) : []
  useEffect(() => {
    if (!isExitScanMode && scanDirection !== 'admit') setScanDirection('admit')
  }, [isExitScanMode, scanDirection])
  const searchAttendeesRef = useRef(searchAttendees)
  searchAttendeesRef.current = searchAttendees
  const handedOffLookupRef = useRef(null)
  useEffect(() => {
    // Wait for the trusted ticket list so the matching Admit button is usable.
    if (!requestedLookup || !ready || !online || eventId !== String(requestedEventId) || handedOffLookupRef.current === routeScope) return
    handedOffLookupRef.current = routeScope
    setSearchQuery(requestedLookup)
    searchAttendeesRef.current(requestedLookup)
    // One-shot: drop the hand-off from the address bar so a reload, Back or a
    // copied link does not repeat it. Rewriting history directly keeps the
    // router location (and with it this device's setup) unchanged.
    const address = new URL(window.location.href)
    if (address.searchParams.has('lookup')) {
      address.searchParams.delete('lookup')
      window.history.replaceState(window.history.state, '', address)
    }
    document.getElementById('attendee-lookup')?.scrollIntoView?.({ block: 'start' })
  }, [eventId, online, ready, requestedEventId, requestedLookup, routeScope])
  const expiresAt = Math.min(Date.parse(device?.authorization_expires_at || ''), Date.parse(manifest?.payload.expires_at || ''))
  const eventTimezone = manifest?.payload.event?.timezone || selectedEvent?.timezone || 'Pacific/Guam'
  const currentRejectionNotice = rejectionNotice?.eventId === eventId && rejectionNotice.owner === scannerOwner ? rejectionNotice : null
  const rejections = currentRejectionNotice?.records || []
  const managerRejections = dashboard?.permissions?.can_reverse
    ? dashboard.recent_offline_rejections || []
    : []
  const acknowledgeRejections = async () => {
    setAcknowledgeBusy(true)
    try {
      const committed = await acknowledgeScanRejections(eventId, rejections, scannerOwner)
      if (!committed) return
      const dismissed = new Set(rejections.map(record => record.action_uuid))
      setRejectionNotice(notice => notice?.eventId === eventId && notice.owner === scannerOwner
        ? { ...notice, records: notice.records.filter(record => !dismissed.has(record.action_uuid)) } : notice)
    } catch {
      setError(t('scannerRejected.acknowledgeFailed'))
    } finally {
      setAcknowledgeBusy(false)
    }
  }
  const expiryLabel = Number.isFinite(expiresAt) ? formatEventDateTime(expiresAt, eventTimezone) : null
  // Only this exact API refusal describes missing team membership. Other
  // authorization failures remain errors, and still use the refusal path above.
  const membershipRequired = error === 'Organization membership required'
  const noAssignedEvents = !eventListLoading && !setupBusy && !error && !eventListError && !events.length && !eventId

  // This is presentation only: the refusal pipeline above still withdraws and
  // quarantines access. An event selection or verified offline grant must not be
  // hidden just because the current search page has no matching assignments.
  const noScanAuthority = !ready && !events.length && !resolvedEvent
    && (membershipRequired || (noAssignedEvents && !listing.q && !offlineOnly))

  if (noScanAuthority) return (
    <div className={`mx-auto w-full min-w-0 ${WORKSPACE_WIDTHS.standard} space-y-4 px-4 py-4 sm:px-6 sm:py-8 lg:px-8`}>
      <h1 className="font-display text-2xl font-bold text-neutral-950 sm:text-3xl">Check-in</h1>
      <section role="status" className="max-w-2xl rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700">
        <h2 className="font-semibold text-neutral-900">{membershipRequired ? 'Join the event’s door team' : 'No events are assigned to this account.'}</h2>
        <p className="mt-1">Scanning is for an organizer’s team and door staff.</p>
        <p className="mt-1">Ask the event’s organizer to add you as door staff. If they send an invitation, accept it using this account.</p>
        <Link to="/dashboard" className="mt-2 inline-flex min-h-11 items-center font-semibold text-brand-700 underline">Open organizer workspace</Link>
      </section>
      <SavedJournalExports owner={currentScannerOwner()} pendingCount={pendingCount} eventId={eventId} recovery />
      <p className="flex items-center gap-2 text-sm font-semibold text-neutral-700">{online ? <ShieldCheck aria-hidden="true" className="h-4 w-4" /> : <CloudOff aria-hidden="true" className="h-4 w-4" />}{online ? 'Online' : 'Offline mode'}</p>
    </div>
  )

  // The DOM follows phone reading order so Start camera and manual QR entry sit
  // above the fold without CSS reordering of focusable controls. From the sm
  // breakpoint explicit grid placement restores the two-column desktop layout
  // (rows 1-3 header, 4 join banner, 5-7 status, notices and readiness,
  // 8-14 the camera, manual entry, check-in tools, and side column).
  return (
    <div className={`mx-auto flex w-full min-w-0 ${WORKSPACE_WIDTHS.standard} flex-col gap-2 px-4 py-2.5 sm:grid sm:px-6 lg:px-8 sm:grid-cols-[minmax(0,1fr)_minmax(0,24rem)] sm:gap-x-4 sm:gap-y-0 sm:py-8 lg:grid-cols-[minmax(0,1.35fr)_minmax(0,.65fr)] lg:grid-rows-[repeat(10,auto)_1fr_auto] lg:gap-x-6`}>
      <div className="sm:col-start-1 sm:row-start-1 sm:min-w-0 sm:max-w-2xl sm:self-end">
        <div className="flex items-center justify-between gap-3 sm:flex-col-reverse sm:items-start sm:gap-0">
          <h1 className="font-display text-xl font-bold text-neutral-950 sm:text-3xl">Check-in</h1>
          <Link to="/dashboard" className="inline-flex min-h-11 items-center text-sm font-medium text-brand-800">All events</Link>
        </div>
        {selectedEvent && <p className="mt-2 hidden break-words text-base font-semibold text-neutral-900 sm:block">{selectedEvent.title}</p>}
      </div>
      {joinInviteBanner && (
        <div role="status" className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-emerald-200 bg-emerald-50 px-4 py-3 text-sm text-emerald-950 sm:col-start-1 sm:col-span-2 sm:row-start-4 sm:mt-3">
          <p className="flex items-center gap-2 font-medium">
            <CheckCircle2 aria-hidden="true" className="h-4 w-4 shrink-0 text-emerald-700" />
            {t(joinInviteBanner.alreadyJoined ? 'scannerInvites.joinAlreadyBanner' : 'scannerInvites.joinSuccessBanner', {
              event: joinInviteBanner.eventTitle || selectedEvent?.title || '',
              time: joinInviteBanner.expiresAt ? formatEventDateTime(joinInviteBanner.expiresAt, joinInviteBanner.timezone || eventTimezone) : '',
            })}
          </p>
          <button type="button" onClick={() => setJoinBannerDismissed(true)} className="min-h-11 px-2 text-xs font-semibold text-emerald-900 underline">
            {t('scannerInvites.dismiss')}
          </button>
        </div>
      )}
      <div className="sm:col-start-2 sm:row-start-2">
        {!offlineOnly && eventListLoading && <p role="status" className="mb-1 text-xs sm:mb-2 sm:text-sm">Loading events…</p>}
        {!offlineOnly && eventListError && <p role="alert" className="mb-1 text-xs text-red-800 sm:mb-2 sm:text-sm">{eventListError} <button type="button" className="min-h-11 underline" onClick={() => setEventListRetry(value => value + 1)}>Retry event search</button></p>}
        <label htmlFor="scanner-event" className="sr-only sm:not-sr-only sm:mb-1 sm:block sm:text-sm sm:font-medium sm:text-neutral-800">Event to scan</label>
        <select id="scanner-event" disabled={eventListLoading} value={eventId} onChange={event => setSearchParams(previous => { const next = new URLSearchParams(previous); next.set('event', event.target.value); next.delete('lookup'); return next })} className="input w-full py-2 text-base sm:py-2.5 sm:text-sm">
          {!eventId && <option value="">{events.length ? 'Choose an assigned event' : 'No assigned events'}</option>}
          {selectedEvent && !events.some(event => String(event.id) === eventId) && <option value={eventId}>{selectedEvent.title} (selected)</option>}
          {events.map(event => <option key={event.id} value={event.id}>{event.title}</option>)}
        </select>
      </div>

      <div className={`flex flex-wrap items-center gap-x-2 gap-y-1 rounded-xl border border-neutral-200 bg-white px-2.5 py-1.5 sm:grid sm:gap-2 sm:rounded-none sm:border-0 sm:bg-transparent sm:p-0 sm:col-span-2 sm:row-start-5 sm:mb-4 sm:mt-5 ${liveHeadcount != null ? 'sm:grid-cols-5' : 'sm:grid-cols-4'}`} aria-label="Check-in status">
        <div className={`min-w-0 inline-flex flex-wrap items-center gap-x-1.5 gap-y-0.5 sm:block sm:rounded-xl sm:border sm:p-3 ${online ? 'sm:border-emerald-200 sm:bg-emerald-50' : 'sm:border-amber-200 sm:bg-amber-50'}`}>
          <p className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-xs font-semibold sm:flex sm:rounded-none sm:bg-transparent sm:p-0 sm:gap-2 sm:text-sm ${online ? 'bg-emerald-50 text-emerald-900 sm:text-inherit' : 'bg-amber-100 text-amber-950 sm:text-inherit'}`}>
            {online ? <ShieldCheck className="h-3.5 w-3.5 shrink-0 sm:h-4 sm:w-4" /> : <CloudOff className="h-3.5 w-3.5 shrink-0 sm:h-4 sm:w-4" />}
            {online ? 'Online' : 'Offline mode'}
          </p>
          {ready && <p className="text-[11px] leading-tight text-neutral-700 sm:mt-1 sm:text-xs"><ListAge checkedAt={listCheckedAt} staleClassName="font-bold text-amber-950" /></p>}
        </div>
        {liveHeadcount != null && (
          <div className="flex flex-wrap items-baseline gap-x-1 text-xs sm:block sm:rounded-xl sm:border sm:border-brand-200 sm:bg-brand-50/70 sm:p-3">
            <p className="flex items-center gap-1 text-xs leading-tight font-medium text-brand-950 sm:text-sm">
              <Users aria-hidden="true" className="h-3.5 w-3.5 shrink-0" /> {isCooldownMode ? 'Entered' : 'Tickets inside'}
            </p>
            <p className="text-sm font-bold tabular-nums text-brand-950 sm:text-xl" data-testid="scanner-live-headcount">{HEADCOUNT_FORMAT.format(liveHeadcount)}</p>
            {(!online || pendingCount > 0 || untrackedPreReEntry > 0) && (
              <p className="text-[11px] leading-tight text-brand-900 sm:mt-0.5" data-testid="scanner-headcount-qualifier">
                <span aria-hidden="true" className="sm:hidden">· </span>
                {untrackedPreReEntry > 0 ? `+${HEADCOUNT_FORMAT.format(untrackedPreReEntry)} earlier check-ins` : 'At last sync'}
              </p>
            )}
          </div>
        )}
        <div className="flex items-baseline gap-1 text-xs sm:block sm:rounded-xl sm:border sm:border-neutral-200 sm:bg-white sm:p-3">
          <p className="text-xs leading-tight text-neutral-600 sm:text-sm sm:text-neutral-700">Waiting to sync</p>
          <p className={`text-sm font-bold sm:text-xl${pendingCount > 0 ? ' text-amber-800' : ' text-neutral-950'}${liveHeadcount != null ? ' tabular-nums' : ''}`} data-testid="scanner-pending-count">{liveHeadcount != null ? HEADCOUNT_FORMAT.format(pendingCount) : pendingCount}</p>
        </div>
        <div className="flex items-baseline gap-1 text-xs sm:block sm:rounded-xl sm:border sm:border-neutral-200 sm:bg-white sm:p-3">
          <p className="text-xs leading-tight text-neutral-600 sm:text-sm sm:text-neutral-700">Scans this session</p>
          <p className={`text-sm font-bold text-neutral-950 sm:text-xl${liveHeadcount != null ? ' tabular-nums' : ''}`}>{liveHeadcount != null ? HEADCOUNT_FORMAT.format(sessionCount) : sessionCount}</p>
        </div>
        <button onClick={() => syncQueue()} disabled={!ready || !online || syncing} className="ml-auto btn-secondary inline-flex min-h-10 shrink-0 items-center justify-center gap-1.5 !px-3 !py-1.5 text-xs disabled:opacity-50 sm:ml-0 sm:min-h-11 sm:flex-row sm:gap-2 sm:!px-6 sm:!py-3 sm:text-base">
          {syncing ? <Loader2 className="h-3.5 w-3.5 animate-spin sm:h-4 sm:w-4" /> : <RefreshCw className="h-3.5 w-3.5 sm:h-4 sm:w-4" />} Sync now
        </button>
      </div>

      <div className="flex flex-col gap-2 empty:hidden sm:col-span-2 sm:row-start-6 sm:block">
        {currentRejectionNotice?.failed && <div className="rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950 sm:mb-4">
          <p role="alert">{t('scannerRejected.loadFailed')}</p>
          <button type="button" onClick={() => setRejectionLoadAttempt(value => value + 1)} className="min-h-11 font-semibold underline">{t('scannerRejected.retryLoad')}</button>
        </div>}
        {rejections.length > 0 && <section role="alert" className="rounded-xl border-2 border-amber-400 bg-amber-50 p-4 text-sm text-amber-950 sm:mb-4">
          <h2 className="font-bold">{t('scannerRejected.heading', { count: rejections.length })}</h2>
          <p className="mt-1">{rejections.every(action => action.kind === 'admit')
            ? t('scannerRejected.checkInUnconfirmed') : t('scannerRejected.actionUnconfirmed')}</p>
          <RejectedScanList actions={rejections} timezone={eventTimezone} t={t} />
          {managerRejections.length > 0 && <a href="#rejected-offline-history" className="mr-3 inline-flex min-h-11 items-center font-semibold underline">{t('scannerRejected.history')}</a>}
          <button type="button" disabled={acknowledgeBusy} onClick={acknowledgeRejections} className="min-h-11 px-2 font-semibold underline disabled:opacity-50">{t('scannerRejected.acknowledge')}</button>
        </section>}
        {headcountByDay.length > 1 && (
          <div className="flex flex-wrap items-center gap-2 rounded-xl border border-neutral-200 bg-white px-3 py-2 text-xs sm:mb-4" aria-label="Tickets inside by day">
            <span className="font-semibold text-neutral-700">By day:</span>
            {headcountByDay.map(day => {
              const rowServiceDay = day.current_service_day || currentServiceDay
              const isPastDay = Boolean(day.day && rowServiceDay && day.day < rowServiceDay)
              const countText = isPastDay || isCooldownMode
                ? `${HEADCOUNT_FORMAT.format(day.entries ?? day.headcount ?? 0)} entered`
                : `${HEADCOUNT_FORMAT.format(day.headcount ?? 0)} tickets inside`
              return (
                <span key={`${day.event_id || 'e'}-${day.day}`} className="rounded-full bg-neutral-100 px-2.5 py-1 font-semibold tabular-nums text-neutral-900">
                  {day.event_title || day.label || day.day}: {countText}
                </span>
              )
            })}
          </div>
        )}
        {pendingCount > 0 && <p className="rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-xs leading-snug text-amber-950 sm:mb-4 sm:p-3 sm:text-sm">Sync saved scans before switching accounts or signing out. Unconfirmed scans need the original staff account to recover online.</p>}
        {!online && <p className="rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-xs leading-snug text-amber-950 sm:mb-4 sm:p-3 sm:text-sm">{ready ? (isExitScanMode ? 'Offline scans stay on this device. Offline exit scans keep tickets marked inside at other gates until this phone reconnects and syncs.' : 'Offline scans stay on this device. Other gates may have newer admissions. Sync when connected.') : 'Connect to prepare this device before scanning. Offline check-in needs saved event access and a verified ticket list.'}</p>}
        {ready && !online && !hasCurrentAgeRules(manifest.payload, ageStatus.revision) &&
          <p role="status" className="rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm font-semibold text-amber-950">Age rules not loaded · check ID manually</p>}
        {ready && Math.abs(ageStatus.skewMs) > SCANNER_CLOCK_SKEW_LIMIT &&
          <p role="status" className="rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm font-semibold text-amber-950">Device clock differed from the server by more than 5 minutes at last sync. Set the clock to automatic and sync again.</p>}
        {membershipRequired && <section role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700 sm:mb-5">
          <h2 className="font-semibold text-neutral-900">Join the event’s door team</h2>
          <p className="mt-1">Scanning is for an organizer’s team and door staff.</p>
          <p className="mt-1">Ask the event’s organizer to add you as door staff. If they send an invitation, accept it using this account.</p>
          <Link to="/dashboard" className="mt-2 inline-flex min-h-11 items-center font-semibold text-brand-700 underline">Open organizer workspace</Link>
        </section>}
        {noAssignedEvents && <section role="status" className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700 sm:mb-5">
          <h2 className="font-semibold text-neutral-900">No events are assigned to this account.</h2>
          <p className="mt-1">Ask the event’s organizer to assign you to the event as door staff. If you searched for an event, try clearing the search below.</p>
        </section>}
        {error && !membershipRequired && <div role="alert" className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800 sm:mb-5"><p>{error}</p>{!ready && eventId && online && <button type="button" disabled={setupBusy} onClick={() => configureEvent(eventId)} className="mt-2 min-h-11 font-semibold underline">Verify scanner access</button>}</div>}
        {setupBusy && <div role="status" className="flex items-center gap-2 rounded-xl border bg-white p-4 text-sm sm:mb-5"><Loader2 aria-hidden="true" className="h-4 w-4 animate-spin" /> Preparing this device and verifying its ticket list…</div>}
      </div>

      <div className="flex flex-col gap-2 sm:col-span-2 sm:row-start-8 sm:mb-5 sm:block sm:space-y-5 sm:self-start lg:col-span-1 lg:col-start-1 lg:row-span-3">
        {isExitScanMode && (
          <div
            data-testid="re-entry-mode-toggle"
            role="group"
            aria-label="Scan direction"
            className="grid grid-cols-2 gap-2 rounded-2xl border-2 border-neutral-300 bg-neutral-100 p-1.5"
          >
            <button
              type="button"
              aria-pressed={effectiveDirection === 'admit'}
              onClick={() => { primeSound(); setScanDirection('admit') }}
              className={`flex min-h-14 items-center justify-center gap-2 rounded-xl px-4 py-3 text-base font-extrabold tracking-wide transition-colors ${
                effectiveDirection === 'admit'
                  ? 'bg-emerald-800 text-white shadow-sm ring-2 ring-emerald-950'
                  : 'bg-white text-neutral-800 hover:bg-neutral-50'
              }`}
            >
              <LogIn aria-hidden="true" className="h-5 w-5 shrink-0" />
              <span>ENTRY</span>
            </button>
            <button
              type="button"
              aria-pressed={effectiveDirection === 'exit'}
              onClick={() => { primeSound(); setScanDirection('exit') }}
              className={`flex min-h-14 items-center justify-center gap-2 rounded-xl px-4 py-3 text-base font-extrabold tracking-wide transition-colors ${
                effectiveDirection === 'exit'
                  ? 'bg-sky-800 text-white shadow-sm ring-2 ring-sky-950'
                  : 'bg-white text-neutral-800 hover:bg-neutral-50'
              }`}
            >
              <LogOut aria-hidden="true" className="h-5 w-5 shrink-0" />
              <span>EXIT</span>
            </button>
          </div>
        )}
        {ready && (gateLanes.length > 0 || gateFilterActive) && <GateFilterCard
          lanes={gateLanes}
          filter={gateFilter}
          filterActive={gateFilterActive}
          filterLabel={gateFilterLabel}
          open={gateFilterOpen}
          persist={gateFilterPersist}
          onOpen={() => setGateFilterOpen(true)}
          onClose={() => setGateFilterOpen(false)}
          onSave={lanes => { applyGateFilter({ lanes }); setGateFilterOpen(false) }}
          onClear={() => { applyGateFilter(null); setGateFilterOpen(false) }}
        />}
        <section id="scanner-camera" className={`scroll-mt-24 overflow-hidden rounded-2xl bg-neutral-950 ${effectiveDirection === 'exit' ? 'ring-4 ring-sky-600' : ''}`}>
          <div className="flex">
            {/* The tap that starts the camera also unlocks audio on iOS. */}
            <button onClick={scanning ? stopCamera : () => { primeSound(); startCamera() }} disabled={!ready}
              className={`flex min-h-11 flex-1 items-center justify-center gap-2 px-4 py-3 font-semibold text-white disabled:cursor-not-allowed disabled:bg-neutral-700 sm:py-4 ${
                effectiveDirection === 'exit' ? 'bg-sky-800 enabled:hover:bg-sky-900' : 'bg-brand-800 enabled:hover:bg-brand-900'
              }`}>
              {scanning ? <><StopCircle className="h-5 w-5" /> Stop camera</> : <><Camera className="h-5 w-5" /> Start camera</>}
            </button>
            <button type="button" onClick={toggleSound} aria-pressed={soundOn}
              className={`flex min-h-11 shrink-0 items-center justify-center gap-2 border-l border-white/20 px-4 font-semibold text-white ${
                effectiveDirection === 'exit' ? 'bg-sky-800 hover:bg-sky-900' : 'bg-brand-800 hover:bg-brand-900'
              }`}>
              {soundOn ? <Volume2 aria-hidden="true" className="h-5 w-5" /> : <VolumeX aria-hidden="true" className="h-5 w-5" />} Sound
            </button>
          </div>
          <div className={`relative ${scanning ? 'aspect-[4/3]' : 'flex min-h-[3.25rem] flex-col items-center justify-center gap-1.5 py-2 sm:block sm:min-h-0 sm:py-0 sm:aspect-[4/3]'} max-h-[60dvh] landscape:max-h-[45dvh]`}>
            {effectiveDirection === 'exit' && (
              <div className={`pointer-events-none z-10 inline-flex items-center gap-1.5 rounded-full bg-sky-800 px-3 py-1 text-xs font-extrabold tracking-wide text-white shadow ${scanning ? 'absolute top-3 left-3' : 'sm:absolute sm:top-3 sm:left-3'}`}>
                <LogOut aria-hidden="true" className="h-3.5 w-3.5" /> EXIT MODE
              </div>
            )}
            <video ref={videoRef} className={`h-full max-h-[60dvh] w-full object-cover landscape:max-h-[45dvh] ${scanning ? '' : 'hidden'}`} playsInline muted />
            {!scanning && (
              <div className="flex items-center justify-center gap-2.5 px-4 text-center text-neutral-200 sm:absolute sm:inset-0 sm:flex-col sm:gap-0">
                <Camera aria-hidden="true" className="h-6 w-6 shrink-0 sm:mb-3 sm:h-12 sm:w-12" /><p className="text-xs sm:text-sm">{ready ? (effectiveDirection === 'exit' ? 'Point the camera at the ticket QR code to scan EXIT' : 'Point the camera at the ticket QR code') : setupBusy ? 'Preparing this scanner…' : 'Choose an assigned event and prepare this device to enable the camera.'}</p>
              </div>
            )}
            {scanning && <div className="pointer-events-none absolute inset-0 m-auto h-52 max-h-[85%] w-52 max-w-[85%] rounded-3xl border-4 border-white/80 shadow-[0_0_0_9999px_rgba(0,0,0,.28)]" />}
          </div>

        </section>
        {scanning && (!wakeLock.supported || wakeLock.failed) && <p className="rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">This browser can’t keep the screen on. Set Auto-Lock or Screen timeout to Never while scanning.</p>}
        {cameraError && <p role="alert" className="rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">{cameraError} You can enter the ticket QR code below or find the attendee online.</p>}
      </div>

      <div className="flex flex-col gap-3 sm:col-span-2 sm:row-start-9 sm:mb-6 sm:block sm:space-y-5 sm:self-start lg:col-span-1 lg:col-start-1 lg:row-start-11 lg:mb-0">
        <section id="manual-ticket-entry" className="scroll-mt-24 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-5">
          <h2 className="mb-1.5 text-sm font-semibold text-neutral-950 sm:mb-0 sm:text-base">Enter a ticket QR code</h2>
          <p id="manual-ticket-help" className="sr-only sm:not-sr-only sm:mb-3 sm:mt-0 sm:text-sm sm:text-neutral-700">Paste the QR code or link from the ticket. Some tickets ask you to check details before admitting. For a ticket number such as HP-T123, use attendee lookup below.</p>
          <label htmlFor="manual-ticket-code" className="sr-only sm:not-sr-only sm:mb-1 sm:block sm:text-sm sm:font-medium sm:text-neutral-800">Ticket QR code</label>
          <form onSubmit={event => { event.preventDefault(); primeSound(); if (credentialInFlightRef.current) return; processCredential(manualCode); setManualCode('') }} className="flex flex-row gap-2">
            <input value={manualCode} onChange={event => setManualCode(event.target.value)} id="manual-ticket-code" className="input min-w-0 flex-1 text-base sm:text-sm" aria-describedby="manual-ticket-help" placeholder="Paste ticket QR code or link" disabled={!ready} />
            <button className="btn-primary shrink-0 !px-3.5 text-sm sm:!px-5 sm:text-base" disabled={!ready || !manualCode.trim() || credentialBusy || !!verification}>
              {credentialBusy ? 'Checking ticket…' : effectiveDirection === 'exit' ? 'Scan exit' : 'Check in ticket'}
            </button>
          </form>
        </section>

        <ResultPanel result={scanResult} timezone={eventTimezone} panelRef={resultPanelRef} canOverride={canOverride} online={online} overrideBusy={overrideBusy} onOverride={submitLeadOverride} />

        <section id="attendee-lookup" className="scroll-mt-24 rounded-2xl border border-neutral-200 bg-white p-5">
          <h2 className="font-semibold text-neutral-950">Find an attendee</h2>
          <p id="attendee-lookup-help" className="mb-3 text-sm text-neutral-700">{online
            ? 'Search online by name or HåfaPass ticket number. Email addresses stay private.'
            : ready ? 'Offline: searches names and ticket numbers in this phone’s saved ticket list. Email addresses stay private.'
              : 'Search by name or HåfaPass ticket number. Email addresses stay private. Reconnect to use this search.'}</p>
          <label htmlFor="attendee-query" className="mb-1 block text-sm font-medium text-neutral-800">Attendee name or ticket number</label>
          <form onSubmit={runSearch} className="flex flex-col gap-2 sm:flex-row">
            <input value={searchQuery} onChange={event => setSearchQuery(event.target.value)} id="attendee-query" className="input min-w-0 flex-1" aria-describedby="attendee-lookup-help" placeholder="Name or HP-T123" disabled={!online && !ready} />
            <button className="btn-secondary flex items-center gap-2" disabled={(!online && !ready) || searching || searchQuery.trim().length < 2}><Search className="h-4 w-4" /> Search</button>
          </form>
          {searchFromSavedList && <p role="status" className="mt-3 text-sm text-amber-950">
            {searchResults.length ? 'Results from this phone’s saved ticket list.' : 'No match in this phone’s saved ticket list. A newer ticket may not be on it yet; send the guest to the help table.'}{' '}
            <ListAge checkedAt={searchFromSavedList.checkedAt} at={searchFromSavedList.at} className="font-semibold" />
          </p>}
          <div className="mt-3 space-y-2">
            {searchResults.map(ticket => (
              <div key={ticket.id} className="flex flex-col items-start justify-between gap-3 rounded-xl bg-neutral-50 p-3 text-sm sm:flex-row sm:items-center">
                <div className="min-w-0 break-words"><p className="font-semibold text-neutral-950">{ticket.attendee_name || 'Guest'} · {ticket.code}</p><p className="text-neutral-700">{ticket.ticket_type} · {ticket.status_label || LOOKUP_STATUS_LABELS[ticket.status] || ticket.status?.replaceAll('_', ' ') || 'Status unavailable'}</p>
                  <p className="mt-1 text-neutral-700">{ticket.admission_allowed ? 'Available for check-in' : 'Entry unavailable — ask a door manager'}</p>
                  {ticket.admission_allowed && !ticketsById.has(Number(ticket.id)) && <p className="mt-1 text-amber-900">Sync the ticket list before admitting this guest.</p>}
                </div>
                <button className="btn-primary text-sm" disabled={!ticket.admission_allowed || !ticketsById.has(Number(ticket.id)) || credentialBusy || !!verification}
                  onClick={() => { primeSound(); processCredential(null, ticketsById.get(Number(ticket.id))) }}>Admit</button>
              </div>
            ))}
          </div>
        </section>
      </div>

      {ready && <section aria-label="Ticket list readiness" className="rounded-xl border border-neutral-200 bg-white p-3 sm:col-span-2 sm:row-start-7 sm:mb-5 sm:p-4">
        <p className="font-semibold text-neutral-950">Ticket list ready · {manifest.payload.tickets.length} {manifest.payload.tickets.length === 1 ? 'ticket' : 'tickets'}</p>
        <p className="mt-1 text-sm font-semibold text-neutral-800"><ListAge checkedAt={listCheckedAt} testId="scanner-list-age-detail" staleClassName="text-amber-950" staleLabel={online ? `${LIST_OUT_OF_DATE} — tap Sync now` : `${LIST_OUT_OF_DATE} — reconnect and tap Sync now`} />{online ? ' · refreshes automatically while online' : ''}</p>
        <p className="mt-1 text-sm text-neutral-700">{expiryLabel ? `Access expires ${expiryLabel} · ${eventTimezone}` : 'Reconnect to verify the access expiry.'}</p>
      </section>}

      <nav aria-label="Check-in tools" className="flex flex-wrap gap-x-5 gap-y-1 text-sm font-semibold text-brand-800 sm:col-span-2 sm:row-start-10 sm:mb-4 lg:col-span-1 lg:col-start-1 lg:row-start-12">
        <a href="#scanner-camera" className="inline-flex min-h-11 items-center underline underline-offset-4">Use camera</a>
        <a href="#manual-ticket-entry" className="inline-flex min-h-11 items-center underline underline-offset-4">Enter QR code</a>
        <a href="#attendee-lookup" className="inline-flex min-h-11 items-center underline underline-offset-4">Find attendee</a>
      </nav>

      {dashboard && (
        <section className="rounded-2xl border border-neutral-200 bg-white p-3 sm:col-span-2 sm:row-start-11 sm:mb-5 sm:self-start sm:p-5 lg:col-span-1 lg:col-start-2 lg:row-start-8">
          <div className="mb-1 flex items-center justify-between sm:mb-4"><h2 className="font-semibold">Door totals</h2><button onClick={downloadDoorList} disabled={!online || downloading} className="flex min-h-11 min-w-11 items-center justify-center rounded-lg text-brand-800 disabled:opacity-50" aria-label="Download emergency door list" title="Download emergency door list">{downloading ? <Loader2 className="h-5 w-5 animate-spin" /> : <Download className="h-5 w-5" />}</button></div>
          <p className="mb-3 text-xs text-neutral-600">Server totals at the last sync. Issued includes tickets blocked from entry. These totals do not measure saleable stock or tickets inside; offline scans are pending.</p>
          <div className="grid grid-cols-2 gap-2 sm:gap-3">
            {[['Server check-ins', dashboard.counts.admitted], ['Eligible, not checked in', dashboard.counts.eligible_unadmitted ?? '—'], ['Issued, not checked in', dashboard.counts.issued ?? dashboard.counts.remaining], ['Conflicts', dashboard.counts.conflicts], [t('scannerRejected.total'), dashboard.counts.rejected ?? '—']].map(([label, value]) => (
              <div key={label} className="rounded-xl bg-neutral-50 p-2 sm:p-3"><p className="text-xs text-neutral-500">{label}</p><p className="text-lg font-bold sm:text-2xl">{value}</p></div>
            ))}
          </div>
        </section>
      )}

      <div className="sm:col-start-1 sm:row-span-2 sm:row-start-2 sm:max-w-2xl sm:self-start">
        <p className="text-sm text-neutral-700 sm:mt-2">Scan a ticket, check the result, then welcome the guest.</p>
        <p className="mt-2 text-sm text-neutral-600">Prepare this device online before the event.</p>
      </div>
      {!offlineOnly && <div className="sm:col-start-2 sm:row-start-1">
        <OperationalSearch label="Find an event" buttonLabel="Search events" hint="Search by event name, venue or event ID." query={listing.q} onSearch={listing.search} busy={eventListLoading} />
        {!eventListLoading && listing.q && events.length === 0 && <p role="status" className="mb-2 text-sm">No matching events. Try another search. Your selected event stays ready.</p>}
      </div>}
      {!offlineOnly && <div className="empty:hidden sm:col-start-2 sm:row-start-3"><OperationalPagination meta={eventMeta} page={listing.page} onPage={listing.goToPage} busy={eventListLoading} label="Event pages" /></div>}

      <section className="rounded-xl border border-neutral-200 bg-white p-5 sm:col-span-2 sm:row-start-12 sm:mb-5 sm:self-start lg:col-span-1 lg:col-start-2 lg:row-start-9">
        <div className="flex items-start gap-3"><Smartphone aria-hidden="true" className="mt-1 h-5 w-5 shrink-0 text-brand-800" /><div className="min-w-0 break-words">
          <h2 className="font-semibold text-neutral-950">{device?.name || (ready ? 'Device ready' : 'Device not ready')}</h2>
          <p className="mt-2 text-sm text-neutral-700">{ready ? 'This device is ready to scan. Sync saved scans while connected.' : 'Connect and choose an assigned event to prepare this device for scanning.'}</p>
          <p className="mt-1 text-sm text-neutral-700">{selectedEvent?.title}</p>
          {!ready && pendingCount > 0 && <p className="mt-3 text-sm text-amber-950">Saved scans are safe on this device. Connect with the same staff account to sync them. Ask the door manager for help before resetting.</p>}
          {!ready && recoveryDevice && pendingCount > 0 && <button disabled={!online || syncing || setupBusy} onClick={() => syncQueue({ selectedDevice: recoveryDevice })} className="btn-secondary mt-3 text-sm">Sync saved scans</button>}
        </div></div>
        <details className="mt-3 border-t border-neutral-200 pt-1">
          <summary className="flex min-h-11 cursor-pointer items-center text-sm font-semibold text-neutral-700">Device details</summary>
          <p className="text-sm text-neutral-700">{OFFLINE_SCANNER_ACCESS_NOTE} Offline access lasts at most 24 hours and ends sooner when the event or your access ends.</p>
          <p className="mt-2 text-sm text-neutral-700">If this phone is lost or the account is compromised, ask an organizer to revoke its scanner registration, sign out its staff sessions, and remove its event and team access. Revoking a device alone does not prevent someone with scan access from registering another device.</p>
          <SavedJournalExports owner={currentScannerOwner()} pendingCount={pendingCount} eventId={eventId} />
          {dashboard?.permissions?.can_recover && <JournalRecovery key={eventId} eventId={eventId} onRecovered={counts => setDashboard(current => current ? { ...current, counts } : current)} />}
          {manifest && <p className="text-sm text-neutral-700">Saved ticket list · version {manifest.payload.version} · {manifest.payload.tickets.length} {manifest.payload.tickets.length === 1 ? 'ticket' : 'tickets'}</p>}
          <p className="mt-2 text-sm text-neutral-700">Signing out removes saved access and attendee details. Sync before signing out; unconfirmed scans need the original staff account to recover online.</p>
          <p className="mt-2 text-sm text-neutral-700">Only reset after saved scans are confirmed. Resetting replaces this device’s trusted ticket-list access.</p>
          {eventId && <button disabled={!online || syncing || setupBusy} onClick={resetScanner} className="mt-2 block min-h-11 text-sm font-semibold text-red-800 underline underline-offset-2 disabled:opacity-50">Reset trusted device</button>}
        </details>
      </section>


      {canOverride && flaggedConflicts.length > 0 && (
        <section className="rounded-2xl border-2 border-amber-300 bg-amber-50 p-5 sm:col-span-2 sm:row-start-13 lg:col-span-1 lg:col-start-2 lg:row-start-10">
          <h2 className="mb-2 font-semibold text-amber-950">Flagged offline conflicts ({flaggedConflicts.length})</h2>
          <p className="mb-3 text-xs text-amber-900">Two gates admitted these tickets while offline. Review and clear or override with a reason.</p>
          <div className="space-y-3">
            {flaggedConflicts.map(conflict => (
              <div key={conflict.id} className="rounded-xl border border-amber-200 bg-white p-3 text-xs">
                <p className="break-words font-bold text-neutral-950 [overflow-wrap:anywhere]">{conflict.attendee_name || 'Guest'} · {conflict.code}</p>
                <p className="mt-0.5 text-neutral-700">
                  {conflict.last_entry_gate ? `First gate: ${conflict.last_entry_gate}` : 'Conflict recorded'}
                  {conflict.last_entry_at ? ` at ${formatGateTime(conflict.last_entry_at, eventTimezone)}` : ''}
                </p>
                {online && (
                  <ReEntryLeadOverride
                    key={JSON.stringify(conflict.id_check_scope ?? null)}
                    ticket={conflict}
                    busy={overrideBusy}
                    onSubmit={submitLeadOverride}
                    defaultAction="clear"
                    compact
                  />
                )}
              </div>
            ))}
          </div>
        </section>
      )}
      {dashboard?.permissions?.can_reverse && (
        <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:col-span-2 sm:row-start-[14] sm:self-start lg:col-span-1 lg:col-start-2 lg:row-start-11 lg:row-span-2">
          <h2 className="mb-3 font-semibold">Recent admissions</h2>
          {managerRejections.length > 0 && <section id="rejected-offline-history" className="mb-4 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
            <h3 className="font-semibold">{t('scannerRejected.history')}</h3>
            <RejectedScanList actions={managerRejections} timezone={eventTimezone} t={t} />
          </section>}
          <div className="space-y-2">
            {dashboard.recent_actions.filter(action => action.kind === 'admit' && action.result === 'accepted').slice(0, 8).map(action => {
              const ticketCode = action.attendee?.code || `HP-T${action.ticket_id}`
              return (
                <div key={action.action_uuid} className="flex items-center justify-between gap-2 rounded-lg bg-neutral-50 p-2 text-xs">
                  <span className="min-w-0 break-words">
                    <span className="block">{action.attendee?.attendee_name || 'Attendee'}</span>
                    <span className="block font-semibold text-neutral-600">{ticketCode}</span>
                    {action.details?.waiver_unverified && (
                      <span className="mt-1 inline-flex rounded bg-amber-100 px-1.5 py-0.5 text-[11px] font-semibold text-amber-900">
                        {t('waivers.scanner.waiverUnverified')}
                      </span>
                    )}
                    {action.details?.waiver_verified_at_door && (
                      <span className="mt-1 inline-flex rounded bg-emerald-100 px-1.5 py-0.5 text-[11px] font-semibold text-emerald-900">
                        {t('waivers.scanner.waiverVerifiedAtDoor')}
                      </span>
                    )}
                  </span>
                  <button aria-label={`${action.reversed ? 'Reversed' : 'Undo'} admission for ${ticketCode}`} disabled={action.reversed} onClick={() => reverseAdmission(action)} className="flex min-h-11 min-w-11 shrink-0 items-center justify-center gap-1 rounded-lg px-3 font-semibold text-amber-700 disabled:cursor-default disabled:text-neutral-500"><RotateCcw className="h-3.5 w-3.5" /> {action.reversed ? 'Reversed' : 'Undo'}</button>
                </div>
              )
            })}
          </div>
        </section>
      )}
      {verification && ready && <VerificationOverlay ticket={scanResult.ticket} onConfirm={() => confirmVerification()} onDeny={() => confirmVerification(true)} onCancel={cancelVerification} busy={credentialBusy} />}
      {overlay && overlay.type !== 'verify' && (
        <ScanResultOverlay
          key={`${overlay.id}:${overlay.type}`}
          id={overlay.id}
          type={overlay.type}
          ticket={scanResult.ticket}
          headline={overlay.headline}
          subtext={overlay.subtext}
          badge={overlay.badge}
          priorScanAt={overlay.priorScanAt}
          timezone={eventTimezone}
          listCheckedAt={overlay.listCheckedAt}
          listAgeAt={overlay.listAgeAt}
          onDismiss={setDismissedFeedback}
          onGesture={primeSound}
        />
      )}
    </div>
  )
}


const GATE_FILTER_PERSIST_NOTICES = {
  session: 'This browser saved the gate filter for this tab only. It may reset when the browser closes.',
  none: 'This browser could not save the gate filter. It is active now but will reset on reload.',
  'clear-failed': 'This browser could not clear the saved gate filter. All lanes admit now, but the old filter may return after a reload.',
}

function GateFilterCard({ lanes, filter, filterActive, filterLabel, open, persist, onOpen, onClose, onSave, onClear }) {
  const [draft, setDraft] = useState([])
  const [confirmingClear, setConfirmingClear] = useState(false)
  const savedLanes = filterActive ? filter.lanes : []
  // A saved lane the current list no longer has stays visible so it can be unchecked.
  const staleLanes = savedLanes.filter(lane => !lanes.includes(lane))
  const pickerLanes = [...lanes, ...staleLanes]
  useEffect(() => {
    if (open) setDraft(filterActive ? [...filter.lanes] : [])
    setConfirmingClear(false)
  }, [open, filter, filterActive])
  const toggleLane = lane => setDraft(previous =>
    previous.includes(lane) ? previous.filter(value => value !== lane) : [...previous, lane])
  const canSave = draft.length > 0
  const saveDraft = event => { event.preventDefault(); if (canSave) onSave(draft) }
  const labelId = useId()
  const describedId = useId()
  const bannerClass = filterActive
    ? 'rounded-xl border-2 border-amber-500 bg-amber-100 text-amber-950'
    : 'rounded-xl border border-neutral-300 bg-neutral-50 text-neutral-900'
  return (
    <section aria-labelledby={labelId} data-testid="scanner-gate-filter" data-active={filterActive} className={bannerClass}>
      <div className="flex items-center justify-between gap-2 px-3 py-1.5 sm:items-start sm:gap-4 sm:p-4">
        <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
          <p id={labelId} className="text-sm font-extrabold sm:text-base">
            <Filter aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-text-bottom sm:mr-2 sm:h-5 sm:w-5" />
            Gate filter: <span data-testid="scanner-gate-filter-label">{filterLabel}</span>
          </p>
          <p id={describedId} className={filterActive || open ? 'mt-0.5 text-xs sm:mt-1 sm:text-sm' : 'sr-only sm:not-sr-only sm:mt-1 sm:text-sm'}>{filterActive
            ? 'Other ticket types shown on this phone will be held as "Wrong gate" and will not be admitted.'
            : 'All ticket types admit at this phone. Set a gate filter to admit only some lanes.'}</p>
          {persist && <p role="status" data-testid="scanner-gate-filter-persist" className="mt-1 text-xs font-bold text-amber-950 sm:text-sm">
            {GATE_FILTER_PERSIST_NOTICES[persist]}
          </p>}
        </div>
        {!open && <button type="button" onClick={onOpen} data-testid="scanner-gate-filter-change"
          className={`inline-flex min-h-10 shrink-0 items-center justify-center rounded-lg px-3 py-1.5 text-xs font-bold sm:min-h-11 sm:px-4 sm:py-2 sm:text-sm ${filterActive
            ? 'bg-amber-700 text-white hover:bg-amber-800'
            : 'border border-brand-800 text-brand-800 hover:bg-brand-50'}`}>
          {filterActive ? 'Change gate filter' : 'Set gate filter'}
        </button>}
      </div>
      {open && (
        <form onSubmit={saveDraft} data-testid="scanner-gate-filter-picker"
          aria-describedby={describedId} className="border-t border-amber-300/60 p-3 sm:p-4">
          <fieldset>
            <legend className="text-sm font-semibold text-neutral-900">Choose the lanes this phone admits</legend>
            <ul className="mt-2 space-y-1">
              {pickerLanes.map(lane => (
                <li key={lane}>
                  <label className="flex min-h-11 items-center gap-3 rounded-lg px-2 py-1 text-base font-medium text-neutral-900 hover:bg-neutral-100">
                    <input type="checkbox" className="h-5 w-5 shrink-0 rounded border-neutral-400"
                      checked={draft.includes(lane)} onChange={() => toggleLane(lane)}
                      data-testid={`scanner-gate-filter-option-${lane}`} />
                    <span className="min-w-0 break-words [overflow-wrap:anywhere]">
                      {lane}{staleLanes.includes(lane) && <span className="ml-1 text-sm font-semibold text-amber-900">(not in current list)</span>}
                    </span>
                  </label>
                </li>
              ))}
            </ul>
            {!canSave && <p role="status" className="mt-2 text-sm font-semibold text-amber-900">
              Choose at least one lane{filterActive ? ', or admit all lanes to turn the filter off' : ''}.
            </p>}
          </fieldset>
          <div className="mt-3 flex flex-col gap-2 sm:flex-row sm:flex-wrap">
            <button type="submit" disabled={!canSave} data-testid="scanner-gate-filter-save"
              className="btn-primary min-h-11 disabled:opacity-50">Save gate filter</button>
            {filterActive && !confirmingClear && <button type="button" onClick={() => setConfirmingClear(true)}
              data-testid="scanner-gate-filter-clear" className="btn-secondary min-h-11">Admit all lanes</button>}
            {filterActive && confirmingClear && <>
              <button type="button" onClick={onClear} data-testid="scanner-gate-filter-clear-confirm"
                className="inline-flex min-h-11 items-center justify-center rounded-lg bg-red-800 px-4 py-2 text-sm font-bold text-white hover:bg-red-900">
                Confirm: admit all lanes
              </button>
              <button type="button" onClick={() => setConfirmingClear(false)} data-testid="scanner-gate-filter-clear-keep"
                className="btn-secondary min-h-11">Keep filter</button>
            </>}
            <button type="button" onClick={onClose} data-testid="scanner-gate-filter-cancel"
              className="min-h-11 px-3 text-sm font-semibold text-neutral-700 underline underline-offset-2">Cancel</button>
          </div>
        </form>
      )}
    </section>
  )
}

function RejectedScanList({ actions, timezone, t }) {
  return <ul className="mt-2 max-h-48 space-y-2 overflow-auto break-words">
    {actions.map(action => <li key={action.action_uuid} className="border-t border-amber-200 pt-2">
      <p className="font-semibold">{action.attendee?.attendee_name || action.attendee?.code ||
        (action.ticket_id ? `HP-T${action.ticket_id}` : t('scannerRejected.unknownTicket'))}
        {' · '}{formatEventDateTime(action.occurred_at, timezone)}</p>
      <p>{t(`scannerRejected.reasons.${action.reason_code}`, {
        defaultValue: t('scannerRejected.otherReason'),
      })}</p>
    </li>)}
  </ul>
}
