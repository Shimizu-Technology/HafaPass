import http from 'k6/http'
import { check, fail, sleep } from 'k6'
import { Counter, Rate, Trend } from 'k6/metrics'

const ACKNOWLEDGEMENT = 'I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT'
const PRODUCTION_HOST_PATTERNS = [
  /(^|\.)hafapass\.com$/i,
  /^hafapass-api\.onrender\.com$/i,
  // Production site and any API custom domain live under this zone.
  /(^|\.)shimizu-technology\.com$/i,
  /^hafapass\.netlify\.app$/i,
]
const EXTRA_PRODUCTION_HOSTS = String(__ENV.HAFAPASS_PRODUCTION_HOSTS || '')
  .split(',').map(item => item.trim().toLowerCase()).filter(Boolean)
const rushTarget = (__ENV.HAFAPASS_RUSH_TARGET || '').trim().toLowerCase()

const baseUrl = (__ENV.BASE_URL || '').replace(/\/$/, '')
const eventSlug = (__ENV.SCANNER_EVENT_SLUG || __ENV.EVENT_SLUG || '').trim()
const configuredOrgId = (__ENV.ORGANIZATION_ID || '').trim()
const clerkApiUrl = (__ENV.CLERK_API_URL || 'https://api.clerk.com/v1').replace(/\/$/, '')
const clerkSecretKey = (__ENV.CLERK_SECRET_KEY || '').trim()

const configuredSessions = String(__ENV.SCANNER_SESSIONS || '')
  .split(',').map(item => item.trim()).filter(Boolean)
const configuredUserIds = String(__ENV.CLERK_USER_IDS || '')
  .split(',').map(item => item.trim()).filter(Boolean)

const defaultVus = configuredSessions.length || configuredUserIds.length || 5
const scannerVus = Number(__ENV.SCANNER_VUS || defaultVus)
const scannerDuration = (__ENV.SCANNER_DURATION || '90s').trim()
const scanIntervalMinS = Number(__ENV.SCAN_INTERVAL_MIN_S || 3)
const scanIntervalMaxS = Number(__ENV.SCAN_INTERVAL_MAX_S || 5)
const tokenRefreshSeconds = Number(__ENV.TOKEN_REFRESH_SECONDS || 40)
const manifestRefreshSeconds = Math.max(6, Number(__ENV.MANIFEST_REFRESH_SECONDS || 15))
const offlineBatchSize = Math.max(2, Number(__ENV.OFFLINE_BATCH_SIZE || 3))
const expectReEntry = String(__ENV.EXPECT_RE_ENTRY || 'true').trim().toLowerCase() !== 'false'

const forwardedProto = (__ENV.FORWARDED_PROTO || '').trim().toLowerCase()
const summaryOut = (__ENV.SUMMARY_OUT || 'copa-scanners-summary.json').trim()
const runId = `${Date.now().toString(16)}${Math.floor(Math.random() * 0xffff).toString(16).padStart(4, '0')}`

// Separate latency trends (milliseconds)
const registerLatency = new Trend('scanner_register_latency', true)
const manifestLatency = new Trend('scanner_manifest_latency', true)
const scanLatency = new Trend('scanner_scan_latency', true)
const syncLatency = new Trend('scanner_sync_latency', true)
const offlineSyncLatency = new Trend('scanner_offline_sync_latency', true)
const tokenMintLatency = new Trend('scanner_token_mint_latency', true)

// Separate failure rates
const registerFailed = new Rate('scanner_register_failed')
const manifestFailed = new Rate('scanner_manifest_failed')
const scanFailed = new Rate('scanner_scan_failed')
const syncFailed = new Rate('scanner_sync_failed')
const tokenMintFailed = new Rate('scanner_token_mint_failed')

// Outcome & integrity counters
const unexpected4xx = new Counter('scanner_unexpected_4xx')
const throttled429 = new Counter('scanner_throttled_429')
const serverErrors5xx = new Counter('scanner_server_errors_5xx')
const networkErrors = new Counter('scanner_network_errors')
const doubleAdmissions = new Counter('scanner_double_admissions')
const unexpectedScanOutcomes = new Counter('scanner_unexpected_scan_outcomes')
const unexpectedSyncOutcomes = new Counter('scanner_unexpected_sync_outcomes')
const manifestFetches = new Counter('scanner_manifest_fetches')
const admitSuccess = new Counter('scanner_admit_success')
const duplicateBlocked = new Counter('scanner_duplicate_blocked')
const exitSuccess = new Counter('scanner_exit_success')
const reEntrySuccess = new Counter('scanner_re_entry_success')
const offlineBatches = new Counter('scanner_offline_batches')
const offlineActions = new Counter('scanner_offline_actions')
const offlineActionsBuffered = new Counter('scanner_offline_actions_buffered')
const tokenRefreshes = new Counter('scanner_token_refreshes')

const DUPLICATE_REASON_CODES = new Set(['already_inside', 'already_admitted'])

const thresholds = {
  http_req_failed: ['rate==0'],
  scanner_register_failed: ['rate==0'],
  scanner_manifest_failed: ['rate==0'],
  scanner_scan_failed: ['rate==0'],
  scanner_sync_failed: ['rate==0'],
  scanner_token_mint_failed: ['rate==0'],
  scanner_unexpected_4xx: ['count==0'],
  scanner_throttled_429: ['count==0'],
  scanner_server_errors_5xx: ['count==0'],
  scanner_network_errors: ['count==0'],
  scanner_double_admissions: ['count==0'],
  scanner_unexpected_scan_outcomes: ['count==0'],
  scanner_unexpected_sync_outcomes: ['count==0'],
  scanner_manifest_fetches: ['count>0'],
  scanner_admit_success: ['count>0'],
  scanner_duplicate_blocked: ['count>0'],
  scanner_offline_batches: ['count>0'],
}
if (expectReEntry) {
  thresholds.scanner_exit_success = ['count>0']
  thresholds.scanner_re_entry_success = ['count>0']
}

export const options = {
  scenarios: {
    copa_scanners: {
      executor: 'constant-vus',
      exec: 'scannerLoop',
      vus: Number.isFinite(scannerVus) && scannerVus > 0 ? scannerVus : 1,
      duration: scannerDuration,
      gracefulStop: '15s',
    },
  },
  thresholds,
  summaryTrendStats: ['min', 'avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
}

function extractHost(url) {
  const match = String(url).trim().match(/^https?:\/\/([^/?#]+)/i)
  if (!match) return ''
  const authority = match[1]
  const hostPort = authority.includes('@') ? authority.slice(authority.lastIndexOf('@') + 1) : authority
  const host = hostPort.startsWith('[')
    ? hostPort.slice(0, hostPort.indexOf(']') + 1)
    : hostPort.split(':')[0]
  return host.replace(/\.+$/, '').toLowerCase()
}

function buildApiHeaders(token, orgId, extra = {}) {
  const headers = Object.assign({ Accept: 'application/json' }, extra)
  if (forwardedProto === 'https') headers['X-Forwarded-Proto'] = 'https'
  if (token) headers.Authorization = `Bearer ${token}`
  if (orgId) headers['X-Organization-Id'] = String(orgId)
  return headers
}

function clerkHeaders() {
  return {
    Authorization: `Bearer ${clerkSecretKey}`,
    'Content-Type': 'application/json',
    Accept: 'application/json',
  }
}

function validateClerkSecretKey(key) {
  if (!key) fail('CLERK_SECRET_KEY is required (use the Clerk development instance sk_test_... key).')
  if (/^sk_live_/i.test(key)) {
    fail('Refusing live Clerk secret key (sk_live_). Scanners may only run against a Clerk development instance.')
  }
  if (!/^sk_test_[A-Za-z0-9]+$/.test(key)) {
    fail('CLERK_SECRET_KEY must be a Clerk development secret key (sk_test_...).')
  }
}

function validateClerkApiUrl(url) {
  const host = extractHost(url)
  if (!host) fail(`CLERK_API_URL "${url}" is not a valid http(s) URL.`)
  const allowed = host === 'api.clerk.com' || host === 'localhost' || host === '127.0.0.1'
  if (!allowed) fail(`Refusing unexpected CLERK_API_URL host "${host}".`)
}

function recordHttpStatus(response, expectedStatuses) {
  const ok = expectedStatuses.includes(response.status)
  if (response.status === 429) throttled429.add(1)
  if (!ok && response.status >= 400 && response.status < 500) unexpected4xx.add(1)
  if (response.status === 0) {
    const errorCode = response.error_code !== undefined && response.error_code !== null && String(response.error_code) !== ''
      ? String(response.error_code)
      : 'unknown'
    networkErrors.add(1, { error_code: errorCode })
  } else if (response.status >= 500 && response.status < 600) {
    serverErrors5xx.add(1)
  }
  return ok
}

function safeJson(response) {
  try {
    return response.json()
  } catch (_err) {
    return null
  }
}

function createClerkSession(userId) {
  const res = http.post(
    `${clerkApiUrl}/sessions`,
    JSON.stringify({ user_id: userId }),
    { headers: clerkHeaders(), tags: { operation: 'clerk_session', target: 'clerk' } },
  )
  if (res.status < 200 || res.status >= 300) {
    fail(`Clerk POST /v1/sessions failed for user "${userId}" with HTTP ${res.status}.`)
  }
  const body = res.json()
  if (!body || !body.id) fail(`Clerk POST /v1/sessions returned no session id for user "${userId}".`)
  return body.id
}

function mintClerkToken(sessionId) {
  const res = http.post(
    `${clerkApiUrl}/sessions/${encodeURIComponent(sessionId)}/tokens`,
    '{}',
    { headers: clerkHeaders(), tags: { operation: 'clerk_token', target: 'clerk' } },
  )
  tokenMintLatency.add(res.timings.duration)
  const ok = res.status >= 200 && res.status < 300
  let jwt = ''
  if (ok) {
    try {
      jwt = String((res.json() || {}).jwt || '')
    } catch (_err) {
      jwt = ''
    }
  }
  const minted = ok && jwt.length > 0
  tokenMintFailed.add(!minted)
  if (minted) tokenRefreshes.add(1)
  check(res, { 'clerk session token minted': () => minted })
  return minted ? jwt : null
}

export function setup() {
  if (__ENV.ISOLATED_LOAD_TARGET_ACK !== ACKNOWLEDGEMENT) {
    fail(`Set ISOLATED_LOAD_TARGET_ACK=${ACKNOWLEDGEMENT} before running against staging.`)
  }
  if (!baseUrl) fail('BASE_URL is required and must point to an isolated staging API.')

  const host = extractHost(baseUrl)
  if (!host) fail(`BASE_URL "${baseUrl}" is not a valid http(s) URL.`)
  if (PRODUCTION_HOST_PATTERNS.some(pattern => pattern.test(host)) || EXTRA_PRODUCTION_HOSTS.includes(host)) {
    fail(`Refusing to run load test against production host "${host}". Use an isolated staging URL.`)
  }
  if (rushTarget && rushTarget !== host) {
    fail(`HAFAPASS_RUSH_TARGET "${rushTarget}" does not match the BASE_URL host "${host}".`)
  }
  if (forwardedProto && forwardedProto !== 'https') fail('FORWARDED_PROTO may only be "https".')

  validateClerkSecretKey(clerkSecretKey)
  validateClerkApiUrl(clerkApiUrl)

  if (!eventSlug) fail('SCANNER_EVENT_SLUG (or EVENT_SLUG) is required.')
  if (!Number.isInteger(scannerVus) || scannerVus < 1 || scannerVus > 25) {
    fail(`SCANNER_VUS must be an integer between 1 and 25 (got "${__ENV.SCANNER_VUS}").`)
  }
  if (!Number.isFinite(scanIntervalMinS) || !Number.isFinite(scanIntervalMaxS) || scanIntervalMinS < 0.1 || scanIntervalMaxS < scanIntervalMinS) {
    fail('SCAN_INTERVAL_MIN_S and SCAN_INTERVAL_MAX_S must be positive numbers with min <= max.')
  }
  if (!Number.isFinite(tokenRefreshSeconds) || tokenRefreshSeconds < 10 || tokenRefreshSeconds > 55) {
    fail('TOKEN_REFRESH_SECONDS must be between 10 and 55 (Clerk JWTs expire in ~60s).')
  }

  const credentialCount = configuredSessions.length || configuredUserIds.length
  if (credentialCount === 0) {
    fail('SCANNER_SESSIONS (comma-separated sess_... IDs from seed_scanners.rb) or CLERK_USER_IDS is required.')
  }
  if (credentialCount < scannerVus) {
    fail(`Need at least ${scannerVus} scanner sessions/users for SCANNER_VUS=${scannerVus} (got ${credentialCount}).`)
  }

  const configRes = http.get(`${baseUrl}/api/v1/config`, { headers: buildApiHeaders(null, null) })
  if (configRes.status !== 200) fail(`GET /api/v1/config failed with ${configRes.status}.`)
  const config = configRes.json()
  if (String(config.payment_mode || '').toLowerCase() === 'live') {
    fail('Refusing to run load test against an environment in live payment_mode.')
  }
  const reportedEnv = String(config.environment || '').trim().toLowerCase()
  if (reportedEnv === 'production') {
    fail('Refusing to run load test against production environment.')
  }
  if (reportedEnv !== 'staging') {
    fail(`Refusing to run load test unless /api/v1/config reports environment "staging" (got "${reportedEnv || 'missing'}").`)
  }

  const eventRes = http.get(`${baseUrl}/api/v1/events/${encodeURIComponent(eventSlug)}`, {
    headers: buildApiHeaders(null, null),
  })
  if (eventRes.status !== 200) fail(`Event lookup failed (${eventRes.status}) for slug "${eventSlug}".`)
  const event = eventRes.json()
  if (!String(event.title || '').startsWith('[LOAD TEST]')) {
    fail(`Scanner event title must start with "[LOAD TEST]". Got: "${event.title}".`)
  }
  if (event.status !== 'published') fail(`Scanner event "${eventSlug}" must be published.`)

  const organizationId = configuredOrgId || (event.organizer && event.organizer.id ? String(event.organizer.id) : '')
  if (!organizationId) fail('Could not determine ORGANIZATION_ID from env or event.organizer.id.')

  const sessions = configuredSessions.length >= scannerVus
    ? configuredSessions.slice(0, scannerVus)
    : configuredUserIds.slice(0, scannerVus).map(uid => createClerkSession(uid))

  return {
    eventId: event.id,
    eventSlug,
    organizationId,
    sessions,
    scannerVus,
  }
}

// Per-VU persistent state across constant-vus iterations (keyed by __VU so multi-VU harnesses stay isolated too).
const vuStates = {}

function isReentryReservedTicket(ticketId, vus) {
  if (vus <= 1) return true
  return Math.floor((ticketId - 1) / vus) % 2 === 0
}

function initVuState(data) {
  const vuIndex = (__VU - 1) % data.sessions.length
  return {
    vuIndex,
    sessionId: data.sessions[vuIndex],
    token: null,
    tokenMintedAtMs: 0,
    deviceId: null,
    sequence: 0,
    lastSyncedSequence: 0,
    manifestVersion: 0,
    manifestGeneratedAtMs: 0,
    manifestFetchedAtMs: 0,
    reEntryMode: 'off',
    laneTickets: [],
    overflowTickets: [],
    claimedIds: new Set(),
    reentryAdmitted: [],
    admittedLane: [],
    knownInside: [],
    exitedPendingReentry: null,
    offlineBuffer: [],
    step: 0,
    lastOccurredAtMs: 0,
  }
}

function ensureToken(state) {
  const now = Date.now()
  if (state.token && (now - state.tokenMintedAtMs) < tokenRefreshSeconds * 1000) {
    return state.token
  }
  const jwt = mintClerkToken(state.sessionId)
  if (!jwt) return null
  state.token = jwt
  state.tokenMintedAtMs = Date.now()
  return state.token
}

function nextOccurredAtIso(state) {
  const floor = Math.max(Date.now(), state.manifestGeneratedAtMs + 100, state.lastOccurredAtMs + 5)
  state.lastOccurredAtMs = floor
  return new Date(floor).toISOString()
}

function nextActionUuid(prefix, seq) {
  return `load-${runId}-vu${__VU}-${prefix}-${seq}`
}

function registerDevice(data, state) {
  const token = ensureToken(state)
  if (!token) return false
  const payload = JSON.stringify({
    identifier: `load-scanner-${runId}-vu-${__VU}`,
    name: `Load Gate ${__VU}`,
  })
  const res = http.post(
    `${baseUrl}/api/v1/organizer/events/${data.eventId}/scanner_devices`,
    payload,
    {
      headers: buildApiHeaders(token, data.organizationId, { 'Content-Type': 'application/json' }),
      tags: { operation: 'scanner_register', target: 'api' },
    },
  )
  registerLatency.add(res.timings.duration)
  const httpOk = recordHttpStatus(res, [201])
  const body = httpOk ? safeJson(res) : null
  const valid = Boolean(httpOk && body && Number.isInteger(Number(body.id)) && Number(body.id) > 0)
  registerFailed.add(!valid)
  check(res, { 'scanner device registered (201)': () => valid })
  if (!valid) return false

  state.deviceId = body.id
  state.sequence = Number(body.last_sequence || 0)
  state.lastSyncedSequence = state.sequence
  return true
}

function fetchManifest(data, state) {
  const token = ensureToken(state)
  if (!token) return false
  const res = http.get(
    `${baseUrl}/api/v1/organizer/events/${data.eventId}/scanner_devices/${state.deviceId}/manifest`,
    {
      headers: buildApiHeaders(token, data.organizationId),
      tags: { operation: 'scanner_manifest', target: 'api' },
    },
  )
  manifestLatency.add(res.timings.duration)
  const httpOk = recordHttpStatus(res, [200])
  const envelope = httpOk ? safeJson(res) : null
  const payload = envelope && envelope.payload
  const valid = Boolean(httpOk && payload && Number(payload.version) > 0 && Array.isArray(payload.tickets))
  manifestFailed.add(!valid)
  check(res, { 'scanner manifest fetched (200)': () => valid })
  if (!valid) return false

  manifestFetches.add(1)
  state.manifestVersion = Number(payload.version || 0)
  const generatedMs = Date.parse(payload.generated_at || '')
  state.manifestGeneratedAtMs = Number.isFinite(generatedMs) ? generatedMs : Date.now()
  state.manifestFetchedAtMs = Date.now()
  state.reEntryMode = (payload.event && payload.event.re_entry_mode) || 'off'

  const tickets = payload.tickets
  const reentryLane = []
  const regularLane = []
  const overflow = []
  const inside = []

  for (let i = 0; i < tickets.length; i += 1) {
    const t = tickets[i]
    const ticketId = Number(t.ticket_id)
    const credentialHash = String(t.credential_hash || '')
    if (!ticketId || !credentialHash) continue

    const reentryReserved = isReentryReservedTicket(ticketId, data.scannerVus)
    const entry = { ticket_id: ticketId, credential_hash: credentialHash, reentryReserved }

    const isInside = t.occupancy_state === 'inside' || t.state === 'admitted'
    if (isInside && state.admittedLane.every(item => item.ticket_id !== entry.ticket_id)) {
      inside.push(entry)
    }
    if (t.state === 'valid' && !state.claimedIds.has(entry.ticket_id)) {
      if (entry.ticket_id % data.scannerVus === state.vuIndex) {
        if (reentryReserved) {
          reentryLane.push(entry)
        } else {
          regularLane.push(entry)
        }
      } else if (!reentryReserved) {
        // Reserve re-entry exercise tickets exclusively for their owning VU so another
        // VU on a stale manifest can never steal a re-entry or trigger false failures.
        overflow.push(entry)
      }
    }
  }

  state.laneTickets = reentryLane.concat(regularLane)
  state.overflowTickets = overflow
  if (inside.length > 0) {
    state.knownInside = state.admittedLane.concat(inside.slice(0, 20))
  }
  return true
}

function classifyPreviewResponse(body, expectedMode) {
  if (!body || typeof body !== 'object' || typeof body.status !== 'string') {
    return { valid: false, outcome: 'malformed', doubleAdmission: false }
  }
  const status = body.status
  const reasonCode = String(body.reason_code || '')

  if (expectedMode === 'fresh_admit') {
    if (status === 'ready') {
      if (body.re_entry === true) return { valid: false, outcome: 'unexpected_re_entry', doubleAdmission: false }
      return { valid: true, outcome: 'ready', doubleAdmission: false }
    }
    if (status === 'verification_required') {
      return { valid: true, outcome: 'verification_required', doubleAdmission: false }
    }
    if (status === 'rejected' && DUPLICATE_REASON_CODES.has(reasonCode)) {
      return { valid: true, outcome: 'duplicate', doubleAdmission: false }
    }
    return { valid: false, outcome: status, doubleAdmission: false }
  }

  if (expectedMode === 'duplicate') {
    if (status === 'rejected' && DUPLICATE_REASON_CODES.has(reasonCode)) {
      return { valid: true, outcome: 'duplicate', doubleAdmission: false }
    }
    if (status === 'ready' || status === 'verification_required') {
      return { valid: false, outcome: status, doubleAdmission: true }
    }
    return { valid: false, outcome: status, doubleAdmission: false }
  }

  if (expectedMode === 'exit') {
    if (status === 'ready' && (!body.action_kind || body.action_kind === 'exit')) {
      return { valid: true, outcome: 'ready', doubleAdmission: false }
    }
    return { valid: false, outcome: status, doubleAdmission: false }
  }

  if (expectedMode === 're_entry') {
    if (status === 'ready' && body.re_entry !== false) {
      return { valid: true, outcome: 'ready', doubleAdmission: false }
    }
    return { valid: false, outcome: status, doubleAdmission: false }
  }

  return { valid: false, outcome: status, doubleAdmission: false }
}

function previewScan(data, state, ticket, kind, expectedMode) {
  const token = ensureToken(state)
  if (!token) return null
  const payload = JSON.stringify({
    ticket_id: ticket.ticket_id,
    credential_hash: ticket.credential_hash,
    manifest_version: state.manifestVersion,
    kind,
  })
  const res = http.post(
    `${baseUrl}/api/v1/organizer/events/${data.eventId}/scanner_devices/${state.deviceId}/scan`,
    payload,
    {
      headers: buildApiHeaders(token, data.organizationId, { 'Content-Type': 'application/json' }),
      tags: { operation: 'scanner_scan', target: 'api' },
    },
  )
  scanLatency.add(res.timings.duration)
  const httpOk = recordHttpStatus(res, [200])
  if (!httpOk) {
    scanFailed.add(true)
    check(res, { 'scanner preview scan returns expected outcome': () => false })
    return null
  }

  const body = safeJson(res)
  const classification = classifyPreviewResponse(body, expectedMode)
  if (!classification.valid) {
    if (classification.doubleAdmission) doubleAdmissions.add(1)
    unexpectedScanOutcomes.add(1, {
      mode: expectedMode,
      status: String((body && body.status) || 'malformed'),
      reason_code: String((body && body.reason_code) || 'none'),
    })
    scanFailed.add(true)
    check(res, { 'scanner preview scan returns expected outcome': () => false })
    return null
  }

  scanFailed.add(false)
  check(res, { 'scanner preview scan returns expected outcome': () => true })
  return { outcome: classification.outcome, body }
}

function postSync(data, state, actions, isOfflineBatch) {
  if (!isOfflineBatch && state.offlineBuffer.length > 0) {
    fail(`Invariant violation: attempted online sync while ${state.offlineBuffer.length} offline actions remain buffered.`)
  }
  let maxSeq = state.lastSyncedSequence
  for (let i = 0; i < actions.length; i += 1) {
    const seq = actions[i].sequence
    if (seq <= state.lastSyncedSequence) {
      fail(`Invariant violation: action sequence ${seq} is not greater than lastSyncedSequence ${state.lastSyncedSequence}.`)
    }
    if (seq > maxSeq) maxSeq = seq
  }

  const token = ensureToken(state)
  if (!token) return { httpOk: false, allValid: false }

  const wireActions = actions.map(item => ({
    action_uuid: item.action_uuid,
    kind: item.kind,
    source: item.source,
    sequence: item.sequence,
    manifest_version: item.manifest_version,
    occurred_at: item.occurred_at,
    ticket_id: item.ticket_id,
    credential_hash: item.credential_hash,
    ...(item.confirmed ? { confirmed: true } : {}),
  }))

  const res = http.post(
    `${baseUrl}/api/v1/organizer/events/${data.eventId}/scanner_devices/${state.deviceId}/sync`,
    JSON.stringify({ actions: wireActions }),
    {
      headers: buildApiHeaders(token, data.organizationId, { 'Content-Type': 'application/json' }),
      tags: { operation: isOfflineBatch ? 'scanner_offline_sync' : 'scanner_sync', target: 'api' },
    },
  )
  syncLatency.add(res.timings.duration)
  if (isOfflineBatch) offlineSyncLatency.add(res.timings.duration)
  const httpOk = recordHttpStatus(res, [200])
  if (!httpOk) {
    syncFailed.add(true)
    check(res, { 'scanner sync returns expected outcomes': () => false })
    return { httpOk: false, allValid: false }
  }

  state.lastSyncedSequence = Math.max(state.lastSyncedSequence, maxSeq)
  const body = safeJson(res)
  if (!body || !Array.isArray(body.results)) {
    unexpectedSyncOutcomes.add(1, { reason_code: 'malformed_sync_body' })
    syncFailed.add(true)
    check(res, { 'scanner sync returns expected outcomes': () => false })
    return { httpOk: true, allValid: false }
  }

  if (isOfflineBatch) {
    offlineBatches.add(1)
    offlineActions.add(wireActions.length)
  }

  const allValid = handleSyncResults(state, actions, body.results)
  syncFailed.add(!allValid)
  check(res, { 'scanner sync returns expected outcomes': () => allValid })
  return { httpOk: true, allValid }
}

function popFreshTicket(state) {
  if (state.laneTickets.length > 0) {
    const ticket = state.laneTickets.shift()
    state.claimedIds.add(ticket.ticket_id)
    return { ticket, ownLane: true, reentryReserved: Boolean(ticket.reentryReserved) }
  }
  if (state.overflowTickets.length > 0) {
    const ticket = state.overflowTickets.shift()
    state.claimedIds.add(ticket.ticket_id)
    return { ticket, ownLane: false, reentryReserved: false }
  }
  return null
}

function pickDuplicateTicket(state, offset = 0) {
  if (state.admittedLane.length > 0) {
    return state.admittedLane[(state.step + offset) % state.admittedLane.length]
  }
  return null
}

function handleSyncResults(state, sentActions, results) {
  let allValid = true
  const byUuid = {}
  const expectedUuids = new Set(sentActions.map(item => item.action_uuid))

  for (let i = 0; i < results.length; i += 1) {
    const item = results[i]
    const uuid = item && item.action_uuid
    if (!uuid || !expectedUuids.has(uuid) || Object.prototype.hasOwnProperty.call(byUuid, uuid)) {
      unexpectedSyncOutcomes.add(1, { reason_code: 'unexpected_result_entry' })
      allValid = false
      continue
    }
    byUuid[uuid] = item
  }

  for (let i = 0; i < sentActions.length; i += 1) {
    const sent = sentActions[i]
    const outcome = byUuid[sent.action_uuid]
    if (!outcome || typeof outcome !== 'object') {
      unexpectedSyncOutcomes.add(1, { reason_code: 'missing_result' })
      allValid = false
      continue
    }
    if (outcome.ticket_id !== undefined && outcome.ticket_id !== null && Number(outcome.ticket_id) !== sent.ticket_id) {
      unexpectedSyncOutcomes.add(1, { reason_code: 'ticket_id_mismatch' })
      allValid = false
      continue
    }
    if (outcome.kind !== undefined && outcome.kind !== null && outcome.kind !== sent.kind) {
      unexpectedSyncOutcomes.add(1, { reason_code: 'kind_mismatch' })
      allValid = false
      continue
    }

    const resultTag = String(outcome.result || 'missing')
    const reasonTag = String(outcome.reason_code || 'none')

    if (sent._expectDuplicate) {
      if (outcome.result === 'accepted') {
        doubleAdmissions.add(1)
        unexpectedSyncOutcomes.add(1, { result: resultTag, reason_code: reasonTag })
        allValid = false
      } else if (outcome.result === 'conflict' && DUPLICATE_REASON_CODES.has(outcome.reason_code)) {
        duplicateBlocked.add(1)
      } else {
        unexpectedSyncOutcomes.add(1, { result: resultTag, reason_code: reasonTag })
        allValid = false
      }
      continue
    }

    if (sent.kind === 'exit') {
      if (outcome.result === 'accepted' && outcome.reason_code === 'exited') {
        exitSuccess.add(1)
        state.reentryAdmitted = state.reentryAdmitted.filter(item => item.ticket_id !== sent._ticket.ticket_id)
        state.admittedLane = state.admittedLane.filter(item => item.ticket_id !== sent._ticket.ticket_id)
        state.knownInside = state.knownInside.filter(item => item.ticket_id !== sent._ticket.ticket_id)
        state.exitedPendingReentry = sent._ticket
      } else {
        unexpectedSyncOutcomes.add(1, { result: resultTag, reason_code: reasonTag })
        allValid = false
      }
      continue
    }

    if (sent._expectReEntry) {
      if (outcome.result === 'accepted' && outcome.reason_code === 're_entered') {
        reEntrySuccess.add(1)
        state.exitedPendingReentry = null
        if (sent._reentryReserved) state.reentryAdmitted.push(sent._ticket)
        state.admittedLane.push(sent._ticket)
        state.knownInside.push(sent._ticket)
      } else {
        state.exitedPendingReentry = null
        unexpectedSyncOutcomes.add(1, { result: resultTag, reason_code: reasonTag })
        allValid = false
      }
      continue
    }

    // Normal admit (online or offline)
    if (outcome.result === 'accepted' && outcome.reason_code === 'admitted') {
      admitSuccess.add(1)
      if (sent._reentryReserved) state.reentryAdmitted.push(sent._ticket)
      if (sent._ownLane) state.admittedLane.push(sent._ticket)
      state.knownInside.push(sent._ticket)
    } else if (outcome.result === 'conflict' && DUPLICATE_REASON_CODES.has(outcome.reason_code)) {
      duplicateBlocked.add(1)
      state.knownInside.push(sent._ticket)
    } else {
      unexpectedSyncOutcomes.add(1, { result: resultTag, reason_code: reasonTag })
      allValid = false
    }
  }

  return allValid
}

function flushOfflineBuffer(data, state) {
  if (state.offlineBuffer.length === 0) return true
  const batch = state.offlineBuffer
  const res = postSync(data, state, batch, true)
  if (!res.httpOk) return false
  state.offlineBuffer = []
  return res.allValid
}

function buildAction(state, ticket, {
  kind,
  source,
  confirmed = false,
  expectDuplicate = false,
  expectReEntry = false,
  ownLane = false,
  reentryReserved = false,
}) {
  state.sequence += 1
  return {
    action_uuid: nextActionUuid(kind, state.sequence),
    kind,
    source,
    sequence: state.sequence,
    manifest_version: state.manifestVersion,
    occurred_at: nextOccurredAtIso(state),
    ticket_id: ticket.ticket_id,
    credential_hash: ticket.credential_hash,
    confirmed,
    _ticket: ticket,
    _expectDuplicate: expectDuplicate,
    _expectReEntry: expectReEntry,
    _ownLane: ownLane,
    _reentryReserved: reentryReserved,
  }
}

function sleepDoorCadence() {
  const span = Math.max(0, scanIntervalMaxS - scanIntervalMinS)
  const delay = scanIntervalMinS + Math.random() * span
  sleep(delay)
}

export function scannerLoop(data) {
  if (!vuStates[__VU]) vuStates[__VU] = initVuState(data)
  const state = vuStates[__VU]

  if (!state.deviceId) {
    if (!registerDevice(data, state)) {
      sleep(2)
      return
    }
    fetchManifest(data, state)
  }

  // Refresh manifest periodically (never while an offline batch awaits retry, and respecting >=6s cooldown).
  const now = Date.now()
  const manifestAgeMs = now - state.manifestFetchedAtMs
  const needsTickets = state.laneTickets.length === 0 && state.overflowTickets.length === 0
  if (state.offlineBuffer.length === 0 && (manifestAgeMs >= manifestRefreshSeconds * 1000 || (needsTickets && manifestAgeMs >= 6000))) {
    fetchManifest(data, state)
  }

  // Never send an online action while lower-sequence offline actions remain buffered (e.g. after a transient sync failure).
  if (state.offlineBuffer.length > 0) {
    flushOfflineBuffer(data, state)
    sleepDoorCadence()
    return
  }

  // If no tickets have been issued by buyers yet, wait politely and re-check manifest.
  if (state.laneTickets.length === 0 && state.overflowTickets.length === 0 && state.admittedLane.length === 0 && state.knownInside.length === 0 && !state.exitedPendingReentry) {
    sleep(Math.max(2, Math.min(scanIntervalMaxS, 6)))
    return
  }

  // Always finish a pending re-entry first so the ticket returns inside cleanly
  // without shifting the phase alignment.
  if (state.exitedPendingReentry) {
    const ticket = state.exitedPendingReentry
    const preview = previewScan(data, state, ticket, 'admit', 're_entry')
    if (preview && preview.outcome === 'ready') {
      const action = buildAction(state, ticket, {
        kind: 'admit',
        source: 'online',
        expectReEntry: true,
        ownLane: true,
        reentryReserved: true,
      })
      postSync(data, state, [action], false)
    } else {
      state.exitedPendingReentry = null
    }
    sleepDoorCadence()
    return
  }

  const cycleLength = 5
  const phase = state.step % cycleLength
  state.step += 1

  // Phase 4: complete an entire offline burst within one iteration so k6 gracefulStop
  // finishes the /sync flush cleanly and duration expiry never strands buffered actions.
  if (phase === 4) {
    for (let slot = 0; slot < offlineBatchSize; slot += 1) {
      const isLastOfflineSlot = slot === offlineBatchSize - 1
      let action = null
      if (isLastOfflineSlot) {
        const dup = pickDuplicateTicket(state, slot)
        if (dup) {
          action = buildAction(state, dup, { kind: 'admit', source: 'offline', expectDuplicate: true })
        }
      }
      if (!action) {
        const fresh = popFreshTicket(state)
        if (fresh) {
          action = buildAction(state, fresh.ticket, {
            kind: 'admit',
            source: 'offline',
            ownLane: fresh.ownLane,
            reentryReserved: fresh.reentryReserved,
          })
        } else {
          const dup = pickDuplicateTicket(state, slot)
          if (dup) {
            action = buildAction(state, dup, { kind: 'admit', source: 'offline', expectDuplicate: true })
          }
        }
      }

      if (action) {
        state.offlineBuffer.push(action)
        offlineActionsBuffered.add(1)
      }
    }
    if (state.offlineBuffer.length > 0) {
      flushOfflineBuffer(data, state)
    }
    sleepDoorCadence()
    return
  }

  // Phase 1: online duplicate check (once we have an inside ticket).
  if (phase === 1) {
    const dup = pickDuplicateTicket(state)
    if (dup) {
      previewScan(data, state, dup, 'admit', 'duplicate')
      const action = buildAction(state, dup, { kind: 'admit', source: 'online', expectDuplicate: true })
      postSync(data, state, [action], false)
      sleepDoorCadence()
      return
    }
  }

  // Phase 2: online exit (when re_entry_mode === 'exit_scan' and we have an admitted re-entry-reserved ticket).
  if (phase === 2 && state.reEntryMode === 'exit_scan' && state.reentryAdmitted.length > 0) {
    const ticket = state.reentryAdmitted[0]
    const preview = previewScan(data, state, ticket, 'exit', 'exit')
    if (preview && preview.outcome === 'ready') {
      const action = buildAction(state, ticket, {
        kind: 'exit',
        source: 'online',
        ownLane: true,
        reentryReserved: true,
      })
      postSync(data, state, [action], false)
    }
    sleepDoorCadence()
    return
  }

  // Default online admit (or duplicate fallback once all tickets in manifest have been admitted).
  const fresh = popFreshTicket(state)
  if (fresh) {
    const preview = previewScan(data, state, fresh.ticket, 'admit', 'fresh_admit')
    if (preview && (preview.outcome === 'ready' || preview.outcome === 'verification_required')) {
      const action = buildAction(state, fresh.ticket, {
        kind: 'admit',
        source: 'online',
        confirmed: preview.outcome === 'verification_required',
        ownLane: fresh.ownLane,
        reentryReserved: fresh.reentryReserved,
      })
      postSync(data, state, [action], false)
    } else if (preview && preview.outcome === 'duplicate') {
      duplicateBlocked.add(1)
      state.knownInside.push(fresh.ticket)
    }
  } else {
    const dup = pickDuplicateTicket(state)
    if (dup) {
      previewScan(data, state, dup, 'admit', 'duplicate')
      const action = buildAction(state, dup, { kind: 'admit', source: 'online', expectDuplicate: true })
      postSync(data, state, [action], false)
    }
  }

  sleepDoorCadence()
}

function metricCount(data, name) {
  const metric = data.metrics && data.metrics[name]
  return metric && metric.values && typeof metric.values.count === 'number' ? metric.values.count : 0
}

function metricRate(data, name) {
  const metric = data.metrics && data.metrics[name]
  return metric && metric.values && typeof metric.values.rate === 'number' ? Number(metric.values.rate.toFixed(6)) : 0
}

function metricLatency(data, name) {
  const metric = data.metrics && data.metrics[name]
  if (!metric || !metric.values) return null
  const values = metric.values
  return {
    p50_ms: Number((values.med || 0).toFixed(2)),
    p95_ms: Number((values['p(95)'] || 0).toFixed(2)),
    p99_ms: Number((values['p(99)'] || 0).toFixed(2)),
    max_ms: Number((values.max || 0).toFixed(2)),
  }
}

export function handleSummary(data) {
  const bufferedOfflineActions = metricCount(data, 'scanner_offline_actions_buffered')
  const syncedOfflineActions = metricCount(data, 'scanner_offline_actions')
  const summary = {
    scenario: 'copa_scanners',
    scanner_vus: scannerVus,
    duration: scannerDuration,
    expect_re_entry: expectReEntry,
    counts: {
      manifest_fetches: metricCount(data, 'scanner_manifest_fetches'),
      admit_success: metricCount(data, 'scanner_admit_success'),
      duplicate_blocked: metricCount(data, 'scanner_duplicate_blocked'),
      exit_success: metricCount(data, 'scanner_exit_success'),
      re_entry_success: metricCount(data, 'scanner_re_entry_success'),
      offline_batches: metricCount(data, 'scanner_offline_batches'),
      offline_actions: syncedOfflineActions,
      offline_actions_buffered: bufferedOfflineActions,
      unflushed_offline_actions: Math.max(0, bufferedOfflineActions - syncedOfflineActions),
      token_refreshes: metricCount(data, 'scanner_token_refreshes'),
      double_admissions: metricCount(data, 'scanner_double_admissions'),
      unexpected_scan_outcomes: metricCount(data, 'scanner_unexpected_scan_outcomes'),
      unexpected_sync_outcomes: metricCount(data, 'scanner_unexpected_sync_outcomes'),
      unexpected_4xx: metricCount(data, 'scanner_unexpected_4xx'),
      throttled_429: metricCount(data, 'scanner_throttled_429'),
      server_errors_5xx: metricCount(data, 'scanner_server_errors_5xx'),
      network_errors: metricCount(data, 'scanner_network_errors'),
    },
    rates: {
      register_failed: metricRate(data, 'scanner_register_failed'),
      manifest_failed: metricRate(data, 'scanner_manifest_failed'),
      scan_failed: metricRate(data, 'scanner_scan_failed'),
      sync_failed: metricRate(data, 'scanner_sync_failed'),
      token_mint_failed: metricRate(data, 'scanner_token_mint_failed'),
    },
    latencies_ms: {
      register: metricLatency(data, 'scanner_register_latency'),
      manifest: metricLatency(data, 'scanner_manifest_latency'),
      scan: metricLatency(data, 'scanner_scan_latency'),
      sync: metricLatency(data, 'scanner_sync_latency'),
      offline_sync: metricLatency(data, 'scanner_offline_sync_latency'),
      token_mint: metricLatency(data, 'scanner_token_mint_latency'),
    },
    thresholds_passed: Object.values(data.metrics || {}).every(metric => {
      if (!metric.thresholds) return true
      return Object.values(metric.thresholds).every(result => result.ok)
    }),
  }

  const formatted = JSON.stringify(summary, null, 2)
  const output = { stdout: `${formatted}\n` }
  if (summaryOut) output[summaryOut] = formatted
  return output
}
