// Keeps a door phone's signed ticket list current while it is online. Tickets
// sold after the last download cannot be verified offline (credentials are
// hash-only), so lists are refreshed quietly in the background instead of only
// when staff tap Sync now.

export const MANIFEST_REFRESH_INTERVAL_MS = 4 * 60_000
// Phones prepared together should not all ask for a list at the same moment.
export const MANIFEST_REFRESH_JITTER_MS = 60_000
// A scan, verification or sync in progress is never interrupted; try again shortly.
export const MANIFEST_REFRESH_BUSY_RETRY_MS = 15_000
// A list older than two missed refreshes is shown as out of date.
export const MANIFEST_STALE_AFTER_MS = 2 * MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS

export function nextRefreshDelay(random = Math.random) {
  return MANIFEST_REFRESH_INTERVAL_MS - MANIFEST_REFRESH_JITTER_MS / 2 + Math.floor(random() * MANIFEST_REFRESH_JITTER_MS)
}

// canRefresh: online, visible and holding a usable list. isBusy: a scan,
// verification, sync or setup is in progress. pausedUntil: the earliest time
// another manifest request is allowed (unknown-code pause, Retry-After).
// lastCheckedAt: when the list was last confirmed with the server, by this
// scheduler or by any foreground download. refresh resolves to
// { retryAfterMs } when the server asked the phone to back off.
export function createManifestRefreshScheduler({
  refresh, canRefresh, isBusy = () => false, pausedUntil = () => 0, lastCheckedAt = () => null,
  now = () => Date.now(), random = Math.random,
}) {
  let timer = null
  let inFlight = false
  let stopped = false
  // A failed refresh or a Retry-After holds every later attempt, including
  // ones triggered by the screen becoming visible again.
  let backoffUntil = 0
  const dueAfter = MANIFEST_REFRESH_INTERVAL_MS - MANIFEST_REFRESH_JITTER_MS / 2

  const schedule = delay => {
    window.clearTimeout(timer)
    timer = stopped ? null : window.setTimeout(tick, Math.max(0, delay))
  }

  async function tick() {
    timer = null
    if (stopped || inFlight) return
    const backoff = backoffUntil - now()
    if (backoff > 0) return schedule(backoff)
    if (!canRefresh()) return schedule(nextRefreshDelay(random))
    // Sync now, an unknown-code check or device setup may have just refreshed it.
    const checked = lastCheckedAt()
    const age = Number.isFinite(checked) ? now() - checked : Infinity
    if (age < dueAfter) return schedule(nextRefreshDelay(random) - age)
    if (isBusy()) return schedule(MANIFEST_REFRESH_BUSY_RETRY_MS)
    const wait = pausedUntil() - now()
    if (wait > 0) return schedule(wait)
    inFlight = true
    let outcome = null
    try { outcome = await refresh() } catch { outcome = null } finally { inFlight = false }
    if (stopped) return
    const retryAfterMs = outcome?.retryAfterMs || 0
    backoffUntil = retryAfterMs > 0 ? now() + retryAfterMs : 0
    schedule(Math.max(nextRefreshDelay(random), retryAfterMs))
  }

  return {
    // Checks right away; a list that is not yet due waits for its turn.
    start() { stopped = false; schedule(0) },
    // Returning to a visible screen refreshes a list that is due, unless the
    // server asked this phone to back off.
    trigger() { if (!stopped && !inFlight) schedule(0) },
    stop() {
      stopped = true
      window.clearTimeout(timer)
      timer = null
    },
  }
}

// Stale lists also say so in words; colour alone is not enough.
export const LIST_OUT_OF_DATE = 'Out of date'

export function formatListAge(checkedAt, now = Date.now()) {
  if (!Number.isFinite(checkedAt)) return 'List update time unknown'
  const minutes = Math.max(0, Math.floor((now - checkedAt) / 60_000))
  if (minutes < 1) return 'List updated just now'
  if (minutes < 60) return `List updated ${minutes} min ago`
  const hours = Math.floor(minutes / 60)
  const rest = minutes % 60
  return `List updated ${hours} hr${rest ? ` ${rest} min` : ''} ago`
}

export function isListStale(checkedAt, now = Date.now()) {
  return !Number.isFinite(checkedAt) || now - checkedAt > MANIFEST_STALE_AFTER_MS
}
