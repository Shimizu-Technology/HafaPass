#!/usr/bin/env node
// Offline self-check for load_tests/fd_championship_rush.js and load_tests/copa_scanners.js.
// No network, no k6 required.
//
// It loads both scripts against stub k6 modules under different environments and
// asserts (1) the scenario/executor shapes and thresholds, and (2) that
// setup() refuses unsafe targets before it makes a single HTTP call (plus config/fixture refusals).
//
//   node scripts/rush_test/check_k6_script.mjs
//
// If k6 is installed it also runs `k6 inspect` on both scripts (see run below).
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { spawnSync } from 'node:child_process'

const here = dirname(fileURLToPath(import.meta.url))
const scriptPath = resolve(here, '../../load_tests/fd_championship_rush.js')
const scannerScriptPath = resolve(here, '../../load_tests/copa_scanners.js')
const source = readFileSync(scriptPath, 'utf8')
const scannerSource = readFileSync(scannerScriptPath, 'utf8')
const ACK = 'I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT'

const tmp = mkdtempSync(join(tmpdir(), 'rush-k6-check-'))
let failures = 0
const results = []
let networkCalls = 0

function record(name, ok, detail = '') {
  results.push({ name, ok, detail })
  if (!ok) failures += 1
}

// k6 module stubs. `fail` throws like k6's fail() aborts the run.
const stubSource = `
export const calls = { get: 0, post: 0 }
export const http = {
  get(url) {
    globalThis.__networkCalls = (globalThis.__networkCalls || 0) + 1
    if (typeof globalThis.__mockGet === 'function') return globalThis.__mockGet(url)
    throw new Error('NETWORK_CALL_ATTEMPTED')
  },
  post(url, body) {
    globalThis.__networkCalls = (globalThis.__networkCalls || 0) + 1
    if (typeof globalThis.__mockPost === 'function') return globalThis.__mockPost(url, body)
    throw new Error('NETWORK_CALL_ATTEMPTED')
  },
  expectedStatuses() { return () => true },
}
export function check() { return true }
export function fail(message) { throw new Error('K6_FAIL: ' + message) }
export function sleep() {}
class Metric {
  constructor(name) { this.name = name }
  add(val, tags) {
    globalThis.__metrics = globalThis.__metrics || {}
    globalThis.__metrics[this.name] = globalThis.__metrics[this.name] || []
    globalThis.__metrics[this.name].push(val)
    if (tags) {
      globalThis.__metricTags = globalThis.__metricTags || {}
      globalThis.__metricTags[this.name] = globalThis.__metricTags[this.name] || []
      globalThis.__metricTags[this.name].push(tags)
    }
  }
}
export class Counter extends Metric {}
export class Rate extends Metric {}
export class Trend extends Metric {}
`
const stubPath = join(tmp, 'k6-stubs.mjs')
writeFileSync(stubPath, stubSource)
const stubUrl = pathToFileURL(stubPath).href

function patchScript(raw, label) {
  const out = raw
    .replace("import http from 'k6/http'", `import { http } from '${stubUrl}'`)
    .replace("import { check, fail } from 'k6'", `import { check, fail } from '${stubUrl}'`)
    .replace("import { check, fail, sleep } from 'k6'", `import { check, fail, sleep } from '${stubUrl}'`)
    .replace("import { Counter, Rate, Trend } from 'k6/metrics'", `import { Counter, Rate, Trend } from '${stubUrl}'`)
  if (out === raw || out.includes("from 'k6")) {
    console.error(`Could not stub the k6 imports for ${label}; the script header changed. Update this check.`)
    process.exit(2)
  }
  return out
}

const patched = patchScript(source, 'fd_championship_rush.js')
const patchedScanner = patchScript(scannerSource, 'copa_scanners.js')

let counter = 0
async function loadPatched(code, env, mocks = {}) {
  counter += 1
  const file = join(tmp, `script-${counter}.mjs`)
  writeFileSync(file, code)
  globalThis.__ENV = { ...env }
  globalThis.__VU = 1
  globalThis.__ITER = 0
  globalThis.__networkCalls = 0
  globalThis.__metrics = {}
  globalThis.__metricTags = {}
  globalThis.__mockGet = mocks.get || null
  globalThis.__mockPost = mocks.post || null
  return import(`${pathToFileURL(file).href}?c=${counter}`)
}

function load(env, mocks = {}) {
  return loadPatched(patched, env, mocks)
}

function loadScanner(env, mocks = {}) {
  return loadPatched(patchedScanner, env, mocks)
}

async function expectRefusal(label, env, pattern) {
  const mod = await load(env)
  let message = ''
  try {
    mod.setup()
    message = 'setup() did not refuse'
  } catch (error) {
    message = String(error.message)
  }
  const refused = pattern.test(message) && !message.includes('NETWORK_CALL_ATTEMPTED')
  networkCalls += globalThis.__networkCalls
  record(label, refused && globalThis.__networkCalls === 0, refused ? '' : message)
}

const base = { ISOLATED_LOAD_TARGET_ACK: ACK, BASE_URL: 'https://rush-copy.onrender.com', EVENT_SLUG: 'x', TICKET_TYPE_ID: '1' }

// --- options shape ---------------------------------------------------------
{
  const { options } = await load({ ...base })
  const s = options.scenarios.free_saturation
  record('default profile is burst: per-vu-iterations, 150 VUs, 1 iteration',
    Object.keys(options.scenarios).join() === 'free_saturation' && s.executor === 'per-vu-iterations' && s.vus === 150 && s.iterations === 1,
    JSON.stringify(s))
}
{
  const { options } = await load({ ...base, SCENARIO: 'paid_holds', PROFILE: 'burst', PAID_VUS: '300', PAID_EVENT_SLUG: 'p', PAID_TICKET_TYPE_ID: '2' })
  const s = options.scenarios.paid_holds
  record('paid_holds burst honours PAID_VUS', s.executor === 'per-vu-iterations' && s.vus === 300 && s.startTime === '0s', JSON.stringify(s))
}
{
  const { options } = await load({ ...base, SCENARIO: 'free_saturation', PROFILE: 'ramp', RAMP_PEAK_RATE: '80', RAMP_UP: '20s', RAMP_HOLD: '40s' })
  const s = options.scenarios.free_saturation
  const ok = s.executor === 'ramping-arrival-rate' && s.exec === 'freeSaturation' && s.stages.length === 3 &&
    s.stages[0].target === 80 && s.stages[0].duration === '20s' && s.stages[1].duration === '40s' && s.stages[2].target === 0 &&
    s.maxVUs >= s.preAllocatedVUs
  record('free ramp: ramping-arrival-rate up to RAMP_PEAK_RATE, hold, down', ok, JSON.stringify(s))
}
{
  const { options } = await load({ ...base, SCENARIO: 'both', PROFILE: 'ramp', PAID_EVENT_SLUG: 'p', PAID_TICKET_TYPE_ID: '2' })
  const free = options.scenarios.free_saturation
  const paid = options.scenarios.paid_holds
  record('both + ramp: both ramp, paid staggered by 5s',
    free.executor === 'ramping-arrival-rate' && paid.executor === 'ramping-arrival-rate' && paid.startTime === '5s' && paid.exec === 'paidHolds',
    JSON.stringify({ free, paid }))
}
{
  const { options } = await load({ ...base, SCENARIO: 'paid_holds', PROFILE: 'ramp', PAID_EVENT_SLUG: 'p', PAID_TICKET_TYPE_ID: '2' })
  const t = options.thresholds
  record('thresholds enforce zero 429/5xx/network/unexpected 422, order p95 <= 1500, listing p95 <= 300 when free runs',
    t.rush_throttled_429[0] === 'count==0' && t.rush_server_errors_5xx[0] === 'count==0' &&
      t.rush_network_errors[0] === 'count==0' && t.rush_unexpected_422[0] === 'count==0' &&
      t.rush_paid_hold_latency[0] === 'p(95)<=1500' && !('rush_events_index_latency' in t),
    JSON.stringify(t))
}

{
  const ramp = await load({ ...base, SCENARIO: 'free_saturation', PROFILE: 'ramp' })
  const burst = await load({ ...base, SCENARIO: 'free_saturation', PROFILE: 'burst' })
  record('ramp fails on dropped iterations (arrivals k6 could not start)',
    JSON.stringify(ramp.options.thresholds.dropped_iterations) === JSON.stringify(['count==0']), JSON.stringify(ramp.options.thresholds))
  record('burst thresholds are unchanged (no dropped_iterations threshold)', !('dropped_iterations' in burst.options.thresholds),
    JSON.stringify(burst.options.thresholds))
}

// --- safety rails: refuse before any HTTP call --------------------------------
await expectRefusal('refuses without the acknowledgement', { ...base, ISOLATED_LOAD_TARGET_ACK: '' }, /ISOLATED_LOAD_TARGET_ACK/)
await expectRefusal('refuses an empty BASE_URL', { ...base, BASE_URL: '' }, /BASE_URL is required/)
await expectRefusal('refuses hafapass-api.onrender.com', { ...base, BASE_URL: 'https://hafapass-api.onrender.com' }, /production host/)
await expectRefusal('refuses userinfo trick on production host', { ...base, BASE_URL: 'https://rush-copy.onrender.com@hafapass-api.onrender.com' }, /production host/)
await expectRefusal('refuses a trailing-dot production host', { ...base, BASE_URL: 'https://hafapass-api.onrender.com./' }, /production host/)
await expectRefusal('refuses *.hafapass.com', { ...base, BASE_URL: 'https://api.hafapass.com' }, /production host/)
await expectRefusal('refuses *.shimizu-technology.com (production site/custom API domain)', { ...base, BASE_URL: 'https://hafapass.shimizu-technology.com' }, /production host/)
await expectRefusal('refuses hafapass.netlify.app', { ...base, BASE_URL: 'https://hafapass.netlify.app' }, /production host/)
await expectRefusal('refuses a host listed in HAFAPASS_PRODUCTION_HOSTS', { ...base, BASE_URL: 'https://api.example.org', HAFAPASS_PRODUCTION_HOSTS: 'api.example.org' }, /production host/)
await expectRefusal('refuses when HAFAPASS_RUSH_TARGET does not match the host', { ...base, HAFAPASS_RUSH_TARGET: 'some-other-copy.onrender.com' }, /HAFAPASS_RUSH_TARGET/)
await expectRefusal('refuses an unknown SCENARIO', { ...base, SCENARIO: 'everything' }, /SCENARIO must be/)
await expectRefusal('refuses an unknown PROFILE', { ...base, PROFILE: 'spike' }, /PROFILE must be/)

// An allowed host passes the guards and reaches the first HTTP call (the /config lookup).
{
  const mod = await load({ ...base, HAFAPASS_RUSH_TARGET: 'rush-copy.onrender.com' })
  let message = ''
  try { mod.setup() } catch (error) { message = String(error.message) }
  record('allowed isolated host + matching HAFAPASS_RUSH_TARGET gets past every guard to the /config call',
    message.includes('NETWORK_CALL_ATTEMPTED'), message)
}

// REQUIRE_STAGING_TARGET (set by the distributed GitHub workflow) refuses any
// /config answer other than staging with a simulate or test payment mode.
async function strictConfigOutcome(config) {
  const mod = await load({ ...base, REQUIRE_STAGING_TARGET: 'true' }, {
    get: url => url.endsWith('/api/v1/config')
      ? { status: 200, json: () => config }
      : (() => { throw new Error('NETWORK_CALL_ATTEMPTED') })(),
  })
  try { mod.setup(); return 'passed' } catch (error) { return String(error.message) }
}
for (const [label, config] of [
  ['missing environment', { payment_mode: 'simulate' }],
  ['environment "development"', { environment: 'development', payment_mode: 'simulate' }],
  ['missing payment_mode', { environment: 'staging' }],
  ['payment_mode "live"', { environment: 'staging', payment_mode: 'live' }],
]) {
  const message = await strictConfigOutcome(config)
  record(`REQUIRE_STAGING_TARGET refuses ${label}`, /REQUIRE_STAGING_TARGET|live payment_mode/.test(message), message)
}
for (const mode of ['simulate', 'test']) {
  const message = await strictConfigOutcome({ environment: 'staging', payment_mode: mode })
  record(`REQUIRE_STAGING_TARGET accepts staging + ${mode} (reaches the next request)`,
    message.includes('NETWORK_CALL_ATTEMPTED'), message)
}

// --- copa_scanners.js: options, thresholds, and safety rails -------------------
async function expectScannerRefusal(label, env, pattern, mocks = {}, expectZeroCalls = true) {
  const mod = await loadScanner(env, mocks)
  let message = ''
  try {
    mod.setup()
    message = 'setup() did not refuse'
  } catch (error) {
    message = String(error.message)
  }
  const refused = pattern.test(message) && !message.includes('NETWORK_CALL_ATTEMPTED')
  if (expectZeroCalls) networkCalls += globalThis.__networkCalls
  const callsOk = expectZeroCalls ? globalThis.__networkCalls === 0 : globalThis.__networkCalls > 0
  record(`scanners: ${label}`, refused && callsOk, refused ? (callsOk ? '' : `calls=${globalThis.__networkCalls}`) : message)
}

const scannerBase = {
  ISOLATED_LOAD_TARGET_ACK: ACK,
  BASE_URL: 'https://rush-copy.onrender.com',
  HAFAPASS_RUSH_TARGET: 'rush-copy.onrender.com',
  CLERK_SECRET_KEY: 'sk_test_0123456789abcdef',
  SCANNER_EVENT_SLUG: 'load-test-copa-rush-free-r1',
  SCANNER_SESSIONS: 'sess_1,sess_2,sess_3,sess_4,sess_5',
  SCANNER_VUS: '5',
  SCANNER_DURATION: '90s',
}

{
  const { options } = await loadScanner({ ...scannerBase })
  const s = options.scenarios.copa_scanners
  const t = options.thresholds
  record('scanners: constant-vus executor honours SCANNER_VUS and SCANNER_DURATION',
    s.executor === 'constant-vus' && s.exec === 'scannerLoop' && s.vus === 5 && s.duration === '90s',
    JSON.stringify(s))
  record('scanners: thresholds enforce zero unexpected 4xx/5xx/network, zero double admissions, zero unexpected scan/sync outcomes, zero endpoint failures',
    t.http_req_failed[0] === 'rate==0' &&
      t.scanner_unexpected_4xx[0] === 'count==0' &&
      t.scanner_server_errors_5xx[0] === 'count==0' &&
      t.scanner_network_errors[0] === 'count==0' &&
      t.scanner_double_admissions[0] === 'count==0' &&
      t.scanner_unexpected_scan_outcomes[0] === 'count==0' &&
      t.scanner_unexpected_sync_outcomes[0] === 'count==0' &&
      t.scanner_manifest_failed[0] === 'rate==0' &&
      t.scanner_scan_failed[0] === 'rate==0' &&
      t.scanner_sync_failed[0] === 'rate==0' &&
      t.scanner_exit_success[0] === 'count>0' &&
      t.scanner_re_entry_success[0] === 'count>0',
    JSON.stringify(t))
}

await expectScannerRefusal('refuses without acknowledgement', { ...scannerBase, ISOLATED_LOAD_TARGET_ACK: '' }, /ISOLATED_LOAD_TARGET_ACK/)
await expectScannerRefusal('refuses hafapass-api.onrender.com', { ...scannerBase, BASE_URL: 'https://hafapass-api.onrender.com', HAFAPASS_RUSH_TARGET: 'hafapass-api.onrender.com' }, /production host/)
await expectScannerRefusal('refuses hafapass.shimizu-technology.com', { ...scannerBase, BASE_URL: 'https://hafapass.shimizu-technology.com', HAFAPASS_RUSH_TARGET: 'hafapass.shimizu-technology.com' }, /production host/)
await expectScannerRefusal('refuses HAFAPASS_PRODUCTION_HOSTS entry', { ...scannerBase, BASE_URL: 'https://api.example.org', HAFAPASS_RUSH_TARGET: 'api.example.org', HAFAPASS_PRODUCTION_HOSTS: 'api.example.org' }, /production host/)
await expectScannerRefusal('refuses HAFAPASS_RUSH_TARGET mismatch', { ...scannerBase, HAFAPASS_RUSH_TARGET: 'other-copy.onrender.com' }, /HAFAPASS_RUSH_TARGET/)
await expectScannerRefusal('refuses sk_live_ Clerk secret key', { ...scannerBase, CLERK_SECRET_KEY: 'sk_live_prodsecret' }, /sk_live_/)
await expectScannerRefusal('refuses missing Clerk secret key', { ...scannerBase, CLERK_SECRET_KEY: '' }, /CLERK_SECRET_KEY is required/)
await expectScannerRefusal('refuses fewer sessions than SCANNER_VUS', { ...scannerBase, SCANNER_SESSIONS: 'sess_1,sess_2', SCANNER_VUS: '5' }, /Need at least 5/)
await expectScannerRefusal('refuses missing event slug', { ...scannerBase, SCANNER_EVENT_SLUG: '' }, /SCANNER_EVENT_SLUG/)

await expectScannerRefusal(
  'refuses /api/v1/config with payment_mode=live',
  { ...scannerBase },
  /live payment_mode/,
  { get: () => ({ status: 200, json: () => ({ payment_mode: 'live', environment: 'staging' }) }) },
  false,
)
await expectScannerRefusal(
  'refuses /api/v1/config with environment=production',
  { ...scannerBase },
  /production environment/,
  { get: () => ({ status: 200, json: () => ({ payment_mode: 'simulate', environment: 'production' }) }) },
  false,
)
await expectScannerRefusal(
  'refuses /api/v1/config when environment is missing',
  { ...scannerBase },
  /environment "staging"/,
  { get: () => ({ status: 200, json: () => ({ payment_mode: 'simulate' }) }) },
  false,
)
await expectScannerRefusal(
  'refuses /api/v1/config when environment is empty',
  { ...scannerBase },
  /environment "staging"/,
  { get: () => ({ status: 200, json: () => ({ payment_mode: 'simulate', environment: '' }) }) },
  false,
)
await expectScannerRefusal(
  'refuses /api/v1/config when environment is development',
  { ...scannerBase },
  /environment "staging"/,
  { get: () => ({ status: 200, json: () => ({ payment_mode: 'simulate', environment: 'development' }) }) },
  false,
)
await expectScannerRefusal(
  'refuses event without [LOAD TEST] title prefix',
  { ...scannerBase },
  /\[LOAD TEST\]/,
  {
    get: url => (url.endsWith('/config')
      ? { status: 200, json: () => ({ payment_mode: 'simulate', environment: 'staging' }) }
      : { status: 200, json: () => ({ id: 9, title: 'Real Copa Event', status: 'published', organizer: { id: 1 } }) }),
  },
  false,
)
{
  const mod = await loadScanner({ ...scannerBase }, {
    get: url => (url.endsWith('/config')
      ? { status: 200, json: () => ({ payment_mode: 'simulate', environment: 'staging' }) }
      : { status: 200, json: () => ({ id: 9, title: '[LOAD TEST] Copa Rush Free r1', status: 'published', organizer: { id: 42 } }) }),
  })
  const data = mod.setup()
  record('scanners: valid staging config + [LOAD TEST] event passes setup()',
    data.eventId === 9 && data.organizationId === '42' && data.sessions.length === 5,
    JSON.stringify(data))
}

// --- copa_scanners.js: sync outcome accounting, interleaving, errors & offline flush ---
function makeScannerMockServer({
  ticketCount = 20,
  overrideScan = null,
  overrideSync = null,
  failScanOnceAt = null,
  failSyncOnceAt = null,
  manifestProvider = null,
} = {}) {
  let nextDeviceId = 100
  const deviceLastSeq = new Map()
  let seqViolation = null
  let scanCalls = 0
  let syncCalls = 0
  const ticketStates = new Map()
  const tickets = []
  for (let i = 1; i <= ticketCount; i += 1) {
    const hash = String(i).padStart(64, 'a')
    tickets.push({ ticket_id: i, credential_hash: hash, state: 'valid', occupancy_state: 'outside' })
    ticketStates.set(i, 'valid')
  }
  const syncLog = []
  const scanLog = []

  function deviceIdFromUrl(url) {
    const match = String(url).match(/\/scanner_devices\/(\d+)\//)
    return match ? Number(match[1]) : 101
  }

  const mocks = {
    get(url) {
      if (url.endsWith('/config')) {
        return { status: 200, timings: { duration: 1 }, json: () => ({ payment_mode: 'simulate', environment: 'staging' }) }
      }
      if (url.endsWith('/manifest')) {
        const list = manifestProvider ? manifestProvider(tickets, ticketStates) : tickets.map(t => ({
          ...t,
          state: ticketStates.get(t.ticket_id) === 'valid' ? 'valid' : 'admitted',
          occupancy_state: ticketStates.get(t.ticket_id) === 'inside' ? 'inside' : 'outside',
        }))
        return {
          status: 200,
          timings: { duration: 1 },
          json: () => ({
            payload: {
              version: 1,
              generated_at: new Date(Date.now() - 1000).toISOString(),
              event: { re_entry_mode: 'exit_scan' },
              tickets: list,
            },
          }),
        }
      }
      if (url.includes('/events/')) {
        return { status: 200, timings: { duration: 1 }, json: () => ({ id: 9, title: '[LOAD TEST] Copa Rush Free r1', status: 'published', organizer: { id: 1 } }) }
      }
      return { status: 404, timings: { duration: 1 }, json: () => ({}) }
    },
    post(url, bodyStr) {
      const body = bodyStr ? JSON.parse(bodyStr) : {}
      if (url.includes('/tokens')) {
        return { status: 200, timings: { duration: 1 }, json: () => ({ jwt: 'eyJ.stub.jwt' }) }
      }
      if (url.endsWith('/scanner_devices')) {
        nextDeviceId += 1
        deviceLastSeq.set(nextDeviceId, 0)
        return { status: 201, timings: { duration: 1 }, json: () => ({ id: nextDeviceId, last_sequence: 0 }) }
      }
      if (url.endsWith('/scan')) {
        scanCalls += 1
        const devId = deviceIdFromUrl(url)
        scanLog.push({ call: scanCalls, deviceId: devId, ticket_id: body.ticket_id, kind: body.kind })
        if (failScanOnceAt && scanCalls === failScanOnceAt.at) {
          return failScanOnceAt.response
        }
        if (overrideScan) {
          const custom = overrideScan({ call: scanCalls, deviceId: devId, body, ticketStates })
          if (custom) return { status: 200, timings: { duration: 1 }, json: () => custom }
        }
        const st = ticketStates.get(body.ticket_id) || 'valid'
        if (body.kind === 'exit') {
          return {
            status: 200,
            timings: { duration: 1 },
            json: () => (st === 'inside'
              ? { status: 'ready', verification_required: false, action_kind: 'exit' }
              : { status: 'rejected', reason_code: 'not_inside' }),
          }
        }
        if (st === 'inside') {
          return { status: 200, timings: { duration: 1 }, json: () => ({ status: 'rejected', reason_code: 'already_inside' }) }
        }
        if (st === 'exited') {
          return { status: 200, timings: { duration: 1 }, json: () => ({ status: 'ready', verification_required: false, re_entry: true, re_entry_number: 1 }) }
        }
        return { status: 200, timings: { duration: 1 }, json: () => ({ status: 'ready', verification_required: false, re_entry: false, re_entry_number: 0 }) }
      }
      if (url.endsWith('/sync')) {
        syncCalls += 1
        const devId = deviceIdFromUrl(url)
        if (failSyncOnceAt) {
          const triggerAt = typeof failSyncOnceAt === 'number' ? failSyncOnceAt : failSyncOnceAt.at
          if (syncCalls === triggerAt) {
            return typeof failSyncOnceAt === 'number'
              ? { status: 503, timings: { duration: 1 }, json: () => ({ error: 'transient unavailable' }) }
              : failSyncOnceAt.response
          }
        }
        const actions = body.actions || []
        const seqs = actions.map(a => a.sequence)
        const serverLastSeq = deviceLastSeq.get(devId) || 0
        syncLog.push({ call: syncCalls, deviceId: devId, sequences: seqs, sources: actions.map(a => a.source), ticketIds: actions.map(a => a.ticket_id), lastBefore: serverLastSeq })
        for (const seq of seqs) {
          if (seq <= serverLastSeq) {
            seqViolation = `device ${devId}: sequence ${seq} <= server last_sequence ${serverLastSeq} on sync #${syncCalls}`
            return { status: 422, timings: { duration: 1 }, json: () => ({ error: 'Device sequence has already been synchronized' }) }
          }
        }
        deviceLastSeq.set(devId, Math.max(serverLastSeq, ...seqs))
        const results = actions.map(a => {
          if (overrideSync) {
            const custom = overrideSync(a, ticketStates, syncCalls)
            if (custom) return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, ...custom }
          }
          const st = ticketStates.get(a.ticket_id) || 'valid'
          if (a.kind === 'exit') {
            if (st === 'inside') {
              ticketStates.set(a.ticket_id, 'exited')
              return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, result: 'accepted', reason_code: 'exited' }
            }
            return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, result: 'conflict', reason_code: 'not_inside' }
          }
          if (st === 'valid') {
            ticketStates.set(a.ticket_id, 'inside')
            return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, result: 'accepted', reason_code: 'admitted' }
          }
          if (st === 'exited') {
            ticketStates.set(a.ticket_id, 'inside')
            return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, result: 'accepted', reason_code: 're_entered' }
          }
          return { action_uuid: a.action_uuid, ticket_id: a.ticket_id, kind: a.kind, result: 'conflict', reason_code: 'already_inside' }
        })
        return { status: 200, timings: { duration: 1 }, json: () => ({ results }) }
      }
      return { status: 404, timings: { duration: 1 }, json: () => ({}) }
    },
  }
  return { mocks, getSeqViolation: () => seqViolation, syncLog, scanLog, ticketStates }
}

function metricSum(name) {
  return (globalThis.__metrics[name] || []).reduce((acc, v) => acc + Number(v || 0), 0)
}

function buildHandleSummaryData(metricsMap) {
  const metrics = {}
  for (const [name, vals] of Object.entries(metricsMap || {})) {
    const count = vals.reduce((acc, v) => acc + (typeof v === 'boolean' ? (v ? 1 : 0) : Number(v || 0)), 0)
    const rate = vals.length > 0 ? vals.filter(Boolean).length / vals.length : 0
    metrics[name] = { values: { count, rate } }
  }
  return { metrics }
}

{
  // Full multi-phase loop: admit, duplicate, exit, re-entry, offline batch with strict sequence order,
  // and zero stranded buffered offline actions at the end of every iteration.
  const srv = makeScannerMockServer({ ticketCount: 25 })
  const mod = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1', OFFLINE_BATCH_SIZE: '3' }, srv.mocks)
  const data = mod.setup()
  let strandedAfterIter = false
  for (let i = 0; i < 18; i += 1) {
    mod.scannerLoop(data)
    if (metricSum('scanner_offline_actions_buffered') !== metricSum('scanner_offline_actions')) {
      strandedAfterIter = true
    }
  }
  const m = globalThis.__metrics
  const scanFailures = (m.scanner_scan_failed || []).filter(Boolean).length
  const syncFailures = (m.scanner_sync_failed || []).filter(Boolean).length
  const unexpectedScan = (m.scanner_unexpected_scan_outcomes || []).length
  const unexpectedSync = (m.scanner_unexpected_sync_outcomes || []).length
  const ok = !srv.getSeqViolation() &&
    !strandedAfterIter &&
    scanFailures === 0 &&
    syncFailures === 0 &&
    unexpectedScan === 0 &&
    unexpectedSync === 0 &&
    metricSum('scanner_admit_success') > 0 &&
    metricSum('scanner_duplicate_blocked') > 0 &&
    metricSum('scanner_exit_success') > 0 &&
    metricSum('scanner_re_entry_success') > 0 &&
    metricSum('scanner_offline_batches') > 0 &&
    metricSum('scanner_offline_actions') === metricSum('scanner_offline_actions_buffered')
  record('scanners: multi-phase loop maintains strict sequence order, clean outcomes, and zero stranded offline actions', ok,
    srv.getSeqViolation() || JSON.stringify({ strandedAfterIter, scanFailures, syncFailures, unexpectedScan, unexpectedSync }))
}

{
  // Offline batch flush failure (503) leaves buffered actions reported as unflushed until retry succeeds,
  // and retry never violates device sequence order.
  const srv = makeScannerMockServer({
    ticketCount: 12,
    failSyncOnceAt: 6, // sync #6 is the first offline batch flush (iter 6: phase 4)
  })
  const mod = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1', OFFLINE_BATCH_SIZE: '3' }, srv.mocks)
  const data = mod.setup()
  for (let i = 0; i < 6; i += 1) mod.scannerLoop(data)
  const midSummary = JSON.parse(mod.handleSummary(buildHandleSummaryData(globalThis.__metrics)).stdout)
  const unflushedBeforeRetry = midSummary.counts.unflushed_offline_actions
  for (let i = 0; i < 6; i += 1) mod.scannerLoop(data)
  const endSummary = JSON.parse(mod.handleSummary(buildHandleSummaryData(globalThis.__metrics)).stdout)
  record('scanners: failed offline flush reports unflushed_offline_actions and retries without sequence violation',
    !srv.getSeqViolation() && unflushedBeforeRetry === 3 && endSummary.counts.unflushed_offline_actions === 0 && srv.syncLog.length >= 7,
    srv.getSeqViolation() || JSON.stringify({ unflushedBeforeRetry, endCounts: endSummary.counts, syncCalls: srv.syncLog.length }))
}

{
  // Finding 1 regression: HTTP-200 business rejections AFTER an initially successful cycle must still fail.
  // First 6 iterations complete a full successful cycle (admit, dup, exit, re-entry, admit, offline batch).
  const lateRejectionCases = [
    {
      name: 'late /scan fresh admit manifest_not_found',
      injectAfterIters: 6,
      extraIters: 1,
      overrideScan: ({ body }) => (body.kind === 'admit' ? { status: 'rejected', reason_code: 'manifest_not_found' } : null),
      expectScanFail: true,
    },
    {
      name: 'late /scan duplicate manifest_not_found',
      injectAfterIters: 7,
      extraIters: 1,
      overrideScan: ({ body }) => (body.kind === 'admit' ? { status: 'rejected', reason_code: 'manifest_not_found' } : null),
      expectScanFail: true,
    },
    {
      name: 'late /scan duplicate returns ready (double admission)',
      injectAfterIters: 7,
      extraIters: 1,
      overrideScan: ({ body }) => (body.kind === 'admit' ? { status: 'ready' } : null),
      expectScanFail: true,
      expectDoubleAdmission: true,
    },
    {
      name: 'late /scan exit manifest_not_found',
      injectAfterIters: 8,
      extraIters: 1,
      overrideScan: ({ body }) => (body.kind === 'exit' ? { status: 'rejected', reason_code: 'manifest_not_found' } : null),
      expectScanFail: true,
    },
    {
      name: 'late /scan pending re-entry manifest_not_found',
      injectAfterIters: 9,
      extraIters: 1,
      overrideScan: ({ body }) => (body.kind === 'admit' ? { status: 'rejected', reason_code: 'manifest_not_found' } : null),
      expectScanFail: true,
    },
    {
      name: 'late /sync online manifest_not_found',
      injectAfterIters: 6,
      extraIters: 1,
      overrideSync: () => ({ result: 'rejected', reason_code: 'manifest_not_found' }),
      expectSyncFail: true,
    },
    {
      name: 'late /sync offline batch manifest_not_found',
      injectAfterIters: 11,
      extraIters: 1,
      overrideSync: a => (a.source === 'offline' ? { result: 'rejected', reason_code: 'manifest_not_found' } : null),
      expectSyncFail: true,
    },
  ]

  for (const tc of lateRejectionCases) {
    let active = false
    const srv = makeScannerMockServer({
      ticketCount: 30,
      overrideScan: tc.overrideScan ? ctx => (active ? tc.overrideScan(ctx) : null) : null,
      overrideSync: tc.overrideSync ? (a, states, n) => (active ? tc.overrideSync(a, states, n) : null) : null,
    })
    const mod = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1', OFFLINE_BATCH_SIZE: '3' }, srv.mocks)
    const data = mod.setup()
    for (let i = 0; i < tc.injectAfterIters; i += 1) mod.scannerLoop(data)
    const cleanBefore =
      (globalThis.__metrics.scanner_scan_failed || []).filter(Boolean).length === 0 &&
      (globalThis.__metrics.scanner_sync_failed || []).filter(Boolean).length === 0 &&
      metricSum('scanner_admit_success') > 0 &&
      metricSum('scanner_duplicate_blocked') > 0 &&
      metricSum('scanner_exit_success') > 0 &&
      metricSum('scanner_re_entry_success') > 0 &&
      metricSum('scanner_offline_batches') > 0
    active = true
    for (let i = 0; i < tc.extraIters; i += 1) mod.scannerLoop(data)

    const m = globalThis.__metrics
    const scanFailCount = (m.scanner_scan_failed || []).filter(Boolean).length
    const syncFailCount = (m.scanner_sync_failed || []).filter(Boolean).length
    const unexpectedScan = metricSum('scanner_unexpected_scan_outcomes')
    const unexpectedSync = metricSum('scanner_unexpected_sync_outcomes')
    const doubles = metricSum('scanner_double_admissions')
    const ok = cleanBefore &&
      (!tc.expectScanFail || (scanFailCount > 0 && unexpectedScan > 0)) &&
      (!tc.expectSyncFail || (syncFailCount > 0 && unexpectedSync > 0)) &&
      (!tc.expectDoubleAdmission || doubles > 0)
    record(`scanners: post-cycle HTTP-200 rejection fails (${tc.name})`, ok,
      JSON.stringify({ cleanBefore, scanFailCount, syncFailCount, unexpectedScan, unexpectedSync, doubles }))
  }
}

{
  // Finding 2 regression: two-VU interleaving with stale manifests and overflow consumption
  // must not cause cross-scanner re-entry false failures.
  const srv = makeScannerMockServer({
    ticketCount: 12,
    // Keep manifest permanently frozen at the initial snapshot (all valid) to maximize stale-manifest races!
    manifestProvider: tickets => tickets.map(t => ({ ...t, state: 'valid', occupancy_state: 'outside' })),
  })
  const mod = await loadScanner({
    ...scannerBase,
    SCANNER_VUS: '2',
    SCANNER_SESSIONS: 'sess_1,sess_2',
    OFFLINE_BATCH_SIZE: '3',
    MANIFEST_REFRESH_SECONDS: '999',
  }, srv.mocks)
  const data = mod.setup()

  // Interleave VU 1 and VU 2 aggressively: VU 2 runs ahead into overflow tickets right after VU 1 exits.
  const schedule = [1, 2, 1, 2, 1, 2, 2, 2, 2, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2]
  for (const vu of schedule) {
    globalThis.__VU = vu
    mod.scannerLoop(data)
  }
  globalThis.__VU = 1

  const m = globalThis.__metrics
  const scanFailures = (m.scanner_scan_failed || []).filter(Boolean).length
  const syncFailures = (m.scanner_sync_failed || []).filter(Boolean).length
  const unexpectedScan = metricSum('scanner_unexpected_scan_outcomes')
  const unexpectedSync = metricSum('scanner_unexpected_sync_outcomes')
  const doubles = metricSum('scanner_double_admissions')
  // Confirm VU 2 (device 102) actually touched overflow (even) tickets owned by VU 1 without touching reserved ones (2, 6, 10).
  const vu2TouchedTickets = new Set([
    ...srv.scanLog.filter(e => e.deviceId === 102).map(e => e.ticket_id),
    ...srv.syncLog.filter(e => e.deviceId === 102).flatMap(e => e.ticketIds),
  ])
  const vu2TouchedReservedVu1 = [2, 6, 10].some(id => vu2TouchedTickets.has(id))
  const vu2TouchedOverflowVu1 = [4, 8, 12].some(id => vu2TouchedTickets.has(id))
  const ok = !srv.getSeqViolation() &&
    scanFailures === 0 &&
    syncFailures === 0 &&
    unexpectedScan === 0 &&
    unexpectedSync === 0 &&
    doubles === 0 &&
    !vu2TouchedReservedVu1 &&
    vu2TouchedOverflowVu1 &&
    metricSum('scanner_admit_success') > 0 &&
    metricSum('scanner_duplicate_blocked') > 0 &&
    metricSum('scanner_exit_success') > 0 &&
    metricSum('scanner_re_entry_success') > 0 &&
    metricSum('scanner_offline_batches') > 0
  record('scanners: 2-VU interleaving with stale manifests reserves re-entry tickets and produces zero false failures', ok,
    srv.getSeqViolation() || JSON.stringify({
      scanFailures, syncFailures, unexpectedScan, unexpectedSync, doubles,
      vu2TouchedReservedVu1, vu2TouchedOverflowVu1, vu2Tickets: [...vu2TouchedTickets],
    }))
}

{
  // Finding 3 regression (scanners): status 0 records scanner_network_errors (with error_code tag) and NOT 5xx;
  // HTTP 502 records scanner_server_errors_5xx and NOT scanner_network_errors.
  const srvNet = makeScannerMockServer({
    ticketCount: 10,
    failScanOnceAt: { at: 1, response: { status: 0, error_code: 1050, timings: { duration: 1 }, json: () => null } },
  })
  const modNet = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1' }, srvNet.mocks)
  modNet.scannerLoop(modNet.setup())
  const netTags = globalThis.__metricTags.scanner_network_errors || []
  const netSummary = JSON.parse(modNet.handleSummary(buildHandleSummaryData(globalThis.__metrics)).stdout)
  record('scanners: status 0 increments scanner_network_errors with error_code tag, not scanner_server_errors_5xx',
    metricSum('scanner_network_errors') === 1 &&
      metricSum('scanner_server_errors_5xx') === 0 &&
      netTags.length === 1 && netTags[0].error_code === '1050' &&
      netSummary.counts.network_errors === 1 && netSummary.counts.server_errors_5xx === 0,
    JSON.stringify({ net: metricSum('scanner_network_errors'), s5xx: metricSum('scanner_server_errors_5xx'), netTags, counts: netSummary.counts }))

  const srv502 = makeScannerMockServer({
    ticketCount: 10,
    failScanOnceAt: { at: 1, response: { status: 502, timings: { duration: 1 }, json: () => ({ error: 'bad gateway' }) } },
  })
  const mod502 = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1' }, srv502.mocks)
  mod502.scannerLoop(mod502.setup())
  const s502Summary = JSON.parse(mod502.handleSummary(buildHandleSummaryData(globalThis.__metrics)).stdout)
  record('scanners: HTTP 502 increments scanner_server_errors_5xx, not scanner_network_errors',
    metricSum('scanner_server_errors_5xx') === 1 &&
      metricSum('scanner_network_errors') === 0 &&
      s502Summary.counts.server_errors_5xx === 1 && s502Summary.counts.network_errors === 0,
    JSON.stringify({ net: metricSum('scanner_network_errors'), s5xx: metricSum('scanner_server_errors_5xx'), counts: s502Summary.counts }))
}

{
  // Finding 3 regression (buyers): fd_championship_rush.js separates status 0 from HTTP 502.
  function makeBuyerMocks(orderResponse) {
    return {
      get: url => {
        if (url.endsWith('/config')) return { status: 200, timings: { duration: 1 }, json: () => ({ payment_mode: 'simulate', environment: 'staging', buyer_terms_version: 'v1' }) }
        if (url.includes('/api/v1/events?')) return { status: 200, timings: { duration: 1 }, json: () => ({ events: [] }) }
        return {
          status: 200,
          timings: { duration: 1 },
          json: () => ({
            id: 9,
            title: '[LOAD TEST] Rush',
            status: 'published',
            assigned_seating: false,
            organizer: { slug: 'rush-org' },
            ticket_types: [{ id: 1, price_cents: 0, current_price_cents: 0, on_sale: true }],
          }),
        }
      },
      post: () => orderResponse,
    }
  }

  const modNet = await load({ ...base }, makeBuyerMocks({ status: 0, error_code: 1211, timings: { duration: 1 }, json: () => null }))
  modNet.freeSaturation(modNet.setup())
  const buyerNetTags = globalThis.__metricTags.rush_network_errors || []
  record('buyers: status 0 increments rush_network_errors with error_code tag, not rush_server_errors_5xx',
    metricSum('rush_network_errors') === 1 && metricSum('rush_server_errors_5xx') === 0 &&
      buyerNetTags.length === 1 && buyerNetTags[0].error_code === '1211',
    JSON.stringify({ net: metricSum('rush_network_errors'), s5xx: metricSum('rush_server_errors_5xx'), buyerNetTags }))

  const mod502 = await load({ ...base }, makeBuyerMocks({ status: 502, timings: { duration: 1 }, json: () => ({ error: 'bad gateway' }) }))
  mod502.freeSaturation(mod502.setup())
  record('buyers: HTTP 502 increments rush_server_errors_5xx, not rush_network_errors',
    metricSum('rush_server_errors_5xx') === 1 && metricSum('rush_network_errors') === 0,
    JSON.stringify({ net: metricSum('rush_network_errors'), s5xx: metricSum('rush_server_errors_5xx') }))
}

{
  // Unexpected sync outcomes (normal admit, duplicate, exit, re-entry) must all increment failure metrics.
  const cases = [
    {
      name: 'normal admit rejected (verification_required)',
      steps: 1,
      overrideSync: () => ({ result: 'rejected', reason_code: 'verification_required' }),
    },
    {
      name: 'expected duplicate conflict with wrong reason (cooldown_active)',
      steps: 2,
      overrideSync: (a, states) => (states.get(a.ticket_id) === 'inside' ? { result: 'conflict', reason_code: 'cooldown_active' } : null),
    },
    {
      name: 'exit conflict (not_inside)',
      steps: 3,
      overrideSync: a => (a.kind === 'exit' ? { result: 'conflict', reason_code: 'not_inside' } : null),
    },
    {
      name: 're-entry rejected (re_entry_cutoff_passed)',
      steps: 4,
      overrideSync: (a, states) => (a.kind === 'admit' && states.get(a.ticket_id) === 'exited'
        ? { result: 'rejected', reason_code: 're_entry_cutoff_passed' } : null),
    },
  ]
  for (const tc of cases) {
    const srv = makeScannerMockServer({ ticketCount: 10, overrideSync: tc.overrideSync })
    const mod = await loadScanner({ ...scannerBase, SCANNER_VUS: '1', SCANNER_SESSIONS: 'sess_1' }, srv.mocks)
    const data = mod.setup()
    for (let i = 0; i < tc.steps; i += 1) mod.scannerLoop(data)
    const m = globalThis.__metrics
    const syncFailures = (m.scanner_sync_failed || []).filter(Boolean).length
    const unexpected = (m.scanner_unexpected_sync_outcomes || []).length
    record(`scanners: handleSyncResults flags ${tc.name}`,
      syncFailures > 0 && unexpected > 0,
      `syncFailures=${syncFailures} unexpected=${unexpected}`)
  }
}

// --- optional: k6 inspect ---------------------------------------------------------
const k6 = process.env.K6_BIN || 'k6'
const probe = spawnSync(k6, ['version'], { encoding: 'utf8' })
let k6Note = 'k6 not found; skipped `k6 inspect` (Node harness above still ran)'
if (probe.status === 0) {
  let inspectOk = true
  for (const profile of ['burst', 'ramp']) {
    const run = spawnSync(k6, ['inspect', '-e', `PROFILE=${profile}`, '-e', 'SCENARIO=both', '-e', 'BASE_URL=https://rush-copy.onrender.com', scriptPath], { encoding: 'utf8' })
    if (run.status !== 0) { inspectOk = false; record(`k6 inspect PROFILE=${profile}`, false, (run.stderr || run.stdout).slice(0, 400)); continue }
    const parsed = JSON.parse(run.stdout)
    const executor = parsed.scenarios.free_saturation.executor
    const expected = profile === 'ramp' ? 'ramping-arrival-rate' : 'per-vu-iterations'
    const ok = executor === expected
    inspectOk = inspectOk && ok
    record(`k6 inspect PROFILE=${profile} => ${expected}`, ok, executor)
  }
  const scannerRun = spawnSync(k6, ['inspect', '-e', 'SCANNER_VUS=5', '-e', 'SCANNER_DURATION=90s', '-e', 'BASE_URL=https://rush-copy.onrender.com', scannerScriptPath], { encoding: 'utf8' })
  if (scannerRun.status !== 0) {
    inspectOk = false
    record('k6 inspect copa_scanners.js', false, (scannerRun.stderr || scannerRun.stdout).slice(0, 400))
  } else {
    const parsed = JSON.parse(scannerRun.stdout)
    const ok = parsed.scenarios.copa_scanners.executor === 'constant-vus' && parsed.scenarios.copa_scanners.vus === 5
    inspectOk = inspectOk && ok
    record('k6 inspect copa_scanners.js => constant-vus (5 VUs)', ok, JSON.stringify(parsed.scenarios.copa_scanners))
  }
  k6Note = `${probe.stdout.trim()}: k6 inspect ${inspectOk ? 'passed' : 'FAILED'}`
}

rmSync(tmp, { recursive: true, force: true })
for (const { name, ok, detail } of results) console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${ok || !detail ? '' : `\n       ${detail}`}`)
console.log(`\n${k6Note}`)
console.log(`${results.length - failures}/${results.length} checks passed; network calls attempted before a guard: ${networkCalls}`)
process.exit(failures === 0 ? 0 : 1)
