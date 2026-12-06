#!/usr/bin/env node
// Cross-deployment revision and translation rollout-identity gate.
// Verifies Render public health, Render operator-only rollout status, and
// Netlify /release.json (+ HTML shell meta revision) against the exact
// expected commit SHA, per-host rollout IDs, locale posture, allowlist scope
// and exact event IDs/tokens, and pinned Netlify deploy ID before any rollout flip.
import process from 'node:process'
import { pathToFileURL } from 'node:url'

const SHA_PATTERN = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/i
const SUPPORTED_LOCALES = new Set(['en', 'ko', 'ja', 'zh-Hant', 'zh', 'tl', 'pt'])
const POSITIVE_INTEGER_PATTERN = /^[1-9]\d*$/
const ALLOWLIST_SCOPES = new Set(['all', 'allowlist'])

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

export function normalizeSha(value) {
  const raw = String(value || '').trim()
  return SHA_PATTERN.test(raw) ? raw.toLowerCase() : null
}

export function parseNullableToken(value) {
  if (value === null || value === undefined) return null
  const trimmed = String(value).trim()
  if (trimmed === '' || trimmed.toLowerCase() === 'null') return null
  return trimmed
}

export function parseBooleanFlag(value, name) {
  if (typeof value === 'boolean') return value
  const raw = String(value ?? '').trim().toLowerCase()
  if (raw === 'true') return true
  if (raw === 'false') return false
  throw new Error(`${name} must be "true" or "false" (got "${value}")`)
}

export function parseTimeoutMs(value) {
  const raw = value === undefined ? 15_000 : value
  const parsed = (typeof raw === 'string' && raw.trim() === '')
    || typeof raw === 'boolean'
    || raw === null
    ? Number.NaN
    : Number(raw)
  if (!Number.isInteger(parsed) || parsed <= 0) {
    throw new Error(`timeoutMs must be a finite positive integer (got "${value}")`)
  }
  return parsed
}

export function parseLocaleList(value, { name, allowEmpty = false } = {}) {
  const items = Array.isArray(value)
    ? value.map(item => String(item).trim()).filter(Boolean)
    : String(value ?? '').split(',').map(item => item.trim()).filter(Boolean)

  if (!allowEmpty && items.length === 0) {
    throw new Error(`${name || 'locales'} must include at least one locale`)
  }

  const unique = []
  const seen = new Set()
  for (const code of items) {
    if (!SUPPORTED_LOCALES.has(code)) {
      throw new Error(`${name || 'locales'} contains unsupported locale "${code}"`)
    }
    if (!seen.has(code)) {
      seen.add(code)
      unique.push(code)
    }
  }
  return unique.sort()
}

export function parseEventIdList(value, name = 'expectedAllowlistEventIds') {
  const items = Array.isArray(value)
    ? value.map(item => String(item).trim()).filter(Boolean)
    : String(value ?? '').split(',').map(item => item.trim()).filter(Boolean)

  const parsed = []
  const seen = new Set()
  for (const item of items) {
    if (!POSITIVE_INTEGER_PATTERN.test(item)) {
      throw new Error(`${name} contains invalid event ID "${item}" (must be a positive integer)`)
    }
    if (!seen.has(item)) {
      seen.add(item)
      parsed.push(item)
    }
  }
  return parsed.sort((a, b) => Number(a) - Number(b))
}

export function resolveExpectedAllowlistScope(rawScope, expectedTokens) {
  const inferred = expectedTokens.length === 0 ? 'all' : 'allowlist'
  if (rawScope === undefined || rawScope === null || String(rawScope).trim() === '') {
    return inferred
  }
  const normalized = String(rawScope).trim().toLowerCase()
  if (!ALLOWLIST_SCOPES.has(normalized)) {
    throw new Error(`expectedAllowlistScope must be "all" or "allowlist" (got "${rawScope}")`)
  }
  if (normalized === 'all' && expectedTokens.length > 0) {
    throw new Error('expectedAllowlistScope cannot be "all" when expectedAllowlistEventIds is non-empty')
  }
  if (normalized === 'allowlist' && expectedTokens.length === 0) {
    throw new Error('expectedAllowlistScope "allowlist" requires non-empty expectedAllowlistEventIds')
  }
  return normalized
}

function compareStringArrayExact(actual, expectedSorted, label, failures) {
  if (!Array.isArray(actual)) {
    failures.push(`${label}: expected array [${expectedSorted.join(', ')}], got ${typeof actual}`)
    return
  }
  if (!actual.every(item => typeof item === 'string')) {
    failures.push(`${label}: expected array of locale strings, got ${JSON.stringify(actual)}`)
    return
  }
  const actualSet = new Set(actual)
  if (actualSet.size !== actual.length) {
    failures.push(`${label}: contains duplicate locale entries ${JSON.stringify(actual)}`)
    return
  }
  const actualSorted = [...actual].sort()
  if (actualSorted.length !== expectedSorted.length || actualSorted.some((val, idx) => val !== expectedSorted[idx])) {
    failures.push(`${label}: expected [${expectedSorted.join(', ')}], got [${actualSorted.join(', ')}]`)
  }
}

function compareAllowlistTokenArrayExact(actual, expectedSorted, label, failures) {
  if (!Array.isArray(actual)) {
    failures.push(`${label}: expected token array [${expectedSorted.join(', ')}], got ${typeof actual}`)
    return
  }
  if (!actual.every(item => typeof item === 'string' && POSITIVE_INTEGER_PATTERN.test(item))) {
    failures.push(`${label}: expected positive integer string tokens, got ${JSON.stringify(actual)}`)
    return
  }
  const actualSet = new Set(actual)
  if (actualSet.size !== actual.length) {
    failures.push(`${label}: contains duplicate event ID tokens ${JSON.stringify(actual)}`)
    return
  }
  const actualSorted = [...actual].sort((a, b) => Number(a) - Number(b))
  if (actualSorted.length !== expectedSorted.length || actualSorted.some((val, idx) => val !== expectedSorted[idx])) {
    failures.push(`${label}: expected [${expectedSorted.join(', ')}], got [${actualSorted.join(', ')}]`)
  }
}

export function extractHtmlReleaseMetadata(html) {
  const source = String(html || '')
  const metaTags = source.matchAll(/<meta\b[^>]*>/gi)
  const rawByName = new Map()
  for (const match of metaTags) {
    const tag = match[0]
    const nameMatch = tag.match(/\bname\s*=\s*(?:"([^"]*)"|'([^']*)')/i)
    const name = (nameMatch?.[1] ?? nameMatch?.[2] ?? '').trim().toLowerCase()
    if (!name || rawByName.has(name)) continue
    const contentMatch = tag.match(/\bcontent\s*=\s*(?:"([^"]*)"|'([^']*)')/i)
    if (!contentMatch) continue
    rawByName.set(name, contentMatch[1] ?? contentMatch[2] ?? '')
  }

  const hasRevision = rawByName.has('hafapass-revision')
  const hasDeployId = rawByName.has('hafapass-deploy-id')
  const hasRolloutId = rawByName.has('hafapass-rollout-id')
  const hasEnabledLocales = rawByName.has('hafapass-enabled-locales')

  const rawLocales = hasEnabledLocales ? rawByName.get('hafapass-enabled-locales') : null
  const enabledLocales = rawLocales === null
    ? null
    : (rawLocales.trim() === '' ? [] : rawLocales.split(',').map(item => item.trim()))

  return {
    revision: hasRevision ? normalizeSha(rawByName.get('hafapass-revision')) : null,
    deploy_id: hasDeployId ? parseNullableToken(rawByName.get('hafapass-deploy-id')) : null,
    rollout_id: hasRolloutId ? parseNullableToken(rawByName.get('hafapass-rollout-id')) : null,
    enabled_locales: enabledLocales,
    present: {
      revision: hasRevision,
      deploy_id: hasDeployId,
      rollout_id: hasRolloutId,
      enabled_locales: hasEnabledLocales,
    },
  }
}

export function extractHtmlMetaRevision(html) {
  return extractHtmlReleaseMetadata(html).revision
}

async function fetchJsonEndpoint({ url, label, headers = {}, timeoutMs, fetchImpl, failures }) {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)
  try {
    const response = await fetchImpl(url, {
      method: 'GET',
      headers: { Accept: 'application/json', ...headers },
      signal: controller.signal,
    })
    if (!response || response.status !== 200) {
      failures.push(`${label} (${url}): expected HTTP 200, got ${response ? response.status : 'no response'}`)
      return null
    }
    const text = await response.text()
    let parsed
    try {
      parsed = JSON.parse(text)
    } catch {
      failures.push(`${label} (${url}): response is not valid JSON`)
      return null
    }
    if (!isPlainObject(parsed)) {
      failures.push(`${label} (${url}): expected JSON object`)
      return null
    }
    return parsed
  } catch (error) {
    const detail = error?.name === 'AbortError' ? `timed out after ${timeoutMs}ms` : (error?.message || String(error))
    failures.push(`${label} (${url}): unreachable (${detail})`)
    return null
  } finally {
    clearTimeout(timer)
  }
}

async function fetchTextEndpoint({ url, label, timeoutMs, fetchImpl, failures }) {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)
  try {
    const response = await fetchImpl(url, {
      method: 'GET',
      headers: { Accept: 'text/html' },
      signal: controller.signal,
    })
    if (!response || response.status !== 200) {
      failures.push(`${label} (${url}): expected HTTP 200, got ${response ? response.status : 'no response'}`)
      return null
    }
    return await response.text()
  } catch (error) {
    const detail = error?.name === 'AbortError' ? `timed out after ${timeoutMs}ms` : (error?.message || String(error))
    failures.push(`${label} (${url}): unreachable (${detail})`)
    return null
  } finally {
    clearTimeout(timer)
  }
}

export async function verifyReleaseRevisions(options, { fetchImpl = globalThis.fetch, warn = console.warn } = {}) {
  const failures = []

  const apiUrl = String(options.apiUrl || 'https://hafapass-api.onrender.com').replace(/\/+$/, '')
  const siteUrl = String(options.siteUrl || 'https://hafapass.shimizu-technology.com').replace(/\/+$/, '')
  const timeoutMs = parseTimeoutMs(options.timeoutMs)
  const checkIndexMeta = options.checkIndexMeta ?? true
  const allowUnpinnedNetlifyDeploy = parseBooleanFlag(
    options.allowUnpinnedNetlifyDeploy ?? false,
    'allowUnpinnedNetlifyDeploy',
  )

  const expectedSha = normalizeSha(options.expectedSha)
  if (!expectedSha) {
    throw new Error(`expectedSha must be a 40- or 64-character hex git SHA (got "${options.expectedSha ?? ''}")`)
  }

  if (options.expectedRenderRolloutId === undefined) {
    throw new Error('expectedRenderRolloutId is required (pass null or "" to assert unset)')
  }
  if (options.expectedNetlifyRolloutId === undefined) {
    throw new Error('expectedNetlifyRolloutId is required (pass null or "" to assert unset)')
  }

  const expectedRenderRolloutId = parseNullableToken(options.expectedRenderRolloutId)
  const expectedNetlifyRolloutId = parseNullableToken(options.expectedNetlifyRolloutId)
  const expectedRenderLocales = parseLocaleList(options.expectedRenderLocales, { name: 'expectedRenderLocales' })
  const expectedRenderPreviewLocales = parseLocaleList(options.expectedRenderPreviewLocales ?? [], {
    name: 'expectedRenderPreviewLocales',
    allowEmpty: true,
  })
  const expectedNetlifyLocales = parseLocaleList(options.expectedNetlifyLocales, { name: 'expectedNetlifyLocales' })
  const expectedMachineTranslation = parseBooleanFlag(
    options.expectedMachineTranslation ?? false,
    'expectedMachineTranslation',
  )
  const expectedAllowlistEventIds = parseEventIdList(options.expectedAllowlistEventIds ?? [])
  const expectedAllowlistScope = resolveExpectedAllowlistScope(
    options.expectedAllowlistScope,
    expectedAllowlistEventIds,
  )

  const expectedNetlifyDeployId = parseNullableToken(options.expectedNetlifyDeployId)
  if (!expectedNetlifyDeployId) {
    if (!allowUnpinnedNetlifyDeploy) {
      throw new Error(
        'expectedNetlifyDeployId is required (pass --expected-netlify-deploy-id / EXPECTED_NETLIFY_DEPLOY_ID, '
        + 'or pass --allow-unpinned-netlify-deploy to explicitly opt out)',
      )
    }
    warn('WARNING: Netlify deploy_id pinning disabled via --allow-unpinned-netlify-deploy; serving deploy_id is not verified.')
  }

  const adminToken = String(options.adminToken || '').trim()
  if (!adminToken) {
    failures.push('Render operator rollout status: missing admin bearer token (set HAFAPASS_ADMIN_TOKEN env var)')
  }

  const [renderHealth, renderOperator, netlifyRelease, netlifyIndexHtml] = await Promise.all([
    fetchJsonEndpoint({
      url: `${apiUrl}/api/v1/health`,
      label: 'Render public health',
      timeoutMs,
      fetchImpl,
      failures,
    }),
    adminToken
      ? fetchJsonEndpoint({
          url: `${apiUrl}/api/v1/admin/translations/rollout_status`,
          label: 'Render operator rollout status',
          headers: { Authorization: `Bearer ${adminToken}` },
          timeoutMs,
          fetchImpl,
          failures,
        })
      : Promise.resolve(null),
    fetchJsonEndpoint({
      url: `${siteUrl}/release.json`,
      label: 'Netlify release.json',
      timeoutMs,
      fetchImpl,
      failures,
    }),
    checkIndexMeta
      ? fetchTextEndpoint({
          url: `${siteUrl}/`,
          label: 'Netlify HTML shell',
          timeoutMs,
          fetchImpl,
          failures,
        })
      : Promise.resolve(null),
  ])

  if (renderHealth) {
    if (renderHealth.status !== 'ok') {
      failures.push(`Render public health: status expected "ok", got ${JSON.stringify(renderHealth.status)}`)
    }
    const actualRev = normalizeSha(renderHealth.revision)
    if (actualRev !== expectedSha) {
      failures.push(`Render public health: revision expected ${expectedSha}, got ${JSON.stringify(renderHealth.revision ?? null)}`)
    }
    compareStringArrayExact(renderHealth.enabled_locales, expectedRenderLocales, 'Render public health enabled_locales', failures)
    compareStringArrayExact(renderHealth.preview_locales, expectedRenderPreviewLocales, 'Render public health preview_locales', failures)
    if (renderHealth.machine_translation !== expectedMachineTranslation) {
      failures.push(
        `Render public health: machine_translation expected ${expectedMachineTranslation}, got ${JSON.stringify(renderHealth.machine_translation)}`,
      )
    }
    if (renderHealth.machine_translation_allowlist_count !== expectedAllowlistEventIds.length) {
      failures.push(
        `Render public health: machine_translation_allowlist_count expected ${expectedAllowlistEventIds.length}, got ${JSON.stringify(renderHealth.machine_translation_allowlist_count)}`,
      )
    }
    const actualRolloutId = renderHealth.rollout_id ?? null
    if (actualRolloutId !== expectedRenderRolloutId) {
      failures.push(
        `Render public health: rollout_id expected ${JSON.stringify(expectedRenderRolloutId)}, got ${JSON.stringify(actualRolloutId)}`,
      )
    }
    for (const privateField of [
      'machine_translation_allowlist_event_ids',
      'machine_translation_allowlist_scope',
      'machine_translation_allowlist_invalid_count',
    ]) {
      if (privateField in renderHealth) {
        failures.push(`Render public health: leaked ${privateField} in public payload`)
      }
    }
  }

  if (renderOperator) {
    const actualRev = normalizeSha(renderOperator.revision)
    if (actualRev !== expectedSha) {
      failures.push(`Render operator status: revision expected ${expectedSha}, got ${JSON.stringify(renderOperator.revision ?? null)}`)
    }
    compareStringArrayExact(renderOperator.enabled_locales, expectedRenderLocales, 'Render operator status enabled_locales', failures)
    compareStringArrayExact(renderOperator.preview_locales, expectedRenderPreviewLocales, 'Render operator status preview_locales', failures)
    if (renderOperator.machine_translation !== expectedMachineTranslation) {
      failures.push(
        `Render operator status: machine_translation expected ${expectedMachineTranslation}, got ${JSON.stringify(renderOperator.machine_translation)}`,
      )
    }
    if (renderOperator.machine_translation_allowlist_scope !== expectedAllowlistScope) {
      failures.push(
        `Render operator status: machine_translation_allowlist_scope expected ${JSON.stringify(expectedAllowlistScope)}, got ${JSON.stringify(renderOperator.machine_translation_allowlist_scope ?? null)}`,
      )
    }
    if (renderOperator.machine_translation_allowlist_invalid_count !== 0) {
      failures.push(
        `Render operator status: machine_translation_allowlist_invalid_count expected 0, got ${JSON.stringify(renderOperator.machine_translation_allowlist_invalid_count ?? null)}`,
      )
    }
    compareAllowlistTokenArrayExact(
      renderOperator.machine_translation_allowlist_event_ids,
      expectedAllowlistEventIds,
      'Render operator status machine_translation_allowlist_event_ids',
      failures,
    )
    if (renderOperator.machine_translation_allowlist_count !== expectedAllowlistEventIds.length) {
      failures.push(
        `Render operator status: machine_translation_allowlist_count expected ${expectedAllowlistEventIds.length}, got ${JSON.stringify(renderOperator.machine_translation_allowlist_count)}`,
      )
    }
    const actualRolloutId = renderOperator.rollout_id ?? null
    if (actualRolloutId !== expectedRenderRolloutId) {
      failures.push(
        `Render operator status: rollout_id expected ${JSON.stringify(expectedRenderRolloutId)}, got ${JSON.stringify(actualRolloutId)}`,
      )
    }
  }

  if (netlifyRelease) {
    const actualRev = normalizeSha(netlifyRelease.revision)
    if (actualRev !== expectedSha) {
      failures.push(`Netlify release.json: revision expected ${expectedSha}, got ${JSON.stringify(netlifyRelease.revision ?? null)}`)
    }
    compareStringArrayExact(netlifyRelease.enabled_locales, expectedNetlifyLocales, 'Netlify release.json enabled_locales', failures)
    const actualRolloutId = netlifyRelease.rollout_id ?? null
    if (actualRolloutId !== expectedNetlifyRolloutId) {
      failures.push(
        `Netlify release.json: rollout_id expected ${JSON.stringify(expectedNetlifyRolloutId)}, got ${JSON.stringify(actualRolloutId)}`,
      )
    }
    if (expectedNetlifyDeployId !== null) {
      const actualDeployId = netlifyRelease.deploy_id ?? null
      if (actualDeployId !== expectedNetlifyDeployId) {
        failures.push(
          `Netlify release.json: deploy_id expected pinned ${JSON.stringify(expectedNetlifyDeployId)}, got ${JSON.stringify(actualDeployId)}`,
        )
      }
    }
  }

  let netlifyHtmlMetadata = null
  if (checkIndexMeta && netlifyIndexHtml !== null) {
    netlifyHtmlMetadata = extractHtmlReleaseMetadata(netlifyIndexHtml)

    if (!netlifyHtmlMetadata.present.revision || netlifyHtmlMetadata.revision !== expectedSha) {
      failures.push(
        `Netlify HTML shell: <meta name="hafapass-revision"> expected ${expectedSha}, got ${JSON.stringify(netlifyHtmlMetadata.revision)}`,
      )
    }

    if (!netlifyHtmlMetadata.present.deploy_id) {
      failures.push('Netlify HTML shell: missing <meta name="hafapass-deploy-id"> tag')
    } else if (expectedNetlifyDeployId !== null && netlifyHtmlMetadata.deploy_id !== expectedNetlifyDeployId) {
      failures.push(
        `Netlify HTML shell: <meta name="hafapass-deploy-id"> expected pinned ${JSON.stringify(expectedNetlifyDeployId)}, `
        + `got ${JSON.stringify(netlifyHtmlMetadata.deploy_id)}`,
      )
    }

    if (!netlifyHtmlMetadata.present.rollout_id) {
      failures.push('Netlify HTML shell: missing <meta name="hafapass-rollout-id"> tag')
    } else if (netlifyHtmlMetadata.rollout_id !== expectedNetlifyRolloutId) {
      failures.push(
        `Netlify HTML shell: <meta name="hafapass-rollout-id"> expected ${JSON.stringify(expectedNetlifyRolloutId)}, `
        + `got ${JSON.stringify(netlifyHtmlMetadata.rollout_id)}`,
      )
    }

    if (!netlifyHtmlMetadata.present.enabled_locales) {
      failures.push('Netlify HTML shell: missing <meta name="hafapass-enabled-locales"> tag')
    } else {
      compareStringArrayExact(
        netlifyHtmlMetadata.enabled_locales,
        expectedNetlifyLocales,
        'Netlify HTML shell <meta name="hafapass-enabled-locales">',
        failures,
      )
    }

    // Atomic HTML-vs-/release.json deployment consistency check (enforced even with --allow-unpinned-netlify-deploy).
    if (netlifyRelease) {
      const releaseRevision = normalizeSha(netlifyRelease.revision)
      if (netlifyHtmlMetadata.revision !== releaseRevision) {
        failures.push(
          `Netlify HTML shell and /release.json disagree on revision (mixed deployment): `
          + `HTML=${JSON.stringify(netlifyHtmlMetadata.revision)}, release.json=${JSON.stringify(releaseRevision)}`,
        )
      }
      const releaseDeployId = netlifyRelease.deploy_id ?? null
      if (netlifyHtmlMetadata.present.deploy_id && netlifyHtmlMetadata.deploy_id !== releaseDeployId) {
        failures.push(
          `Netlify HTML shell and /release.json disagree on deploy_id (mixed deployment): `
          + `HTML=${JSON.stringify(netlifyHtmlMetadata.deploy_id)}, release.json=${JSON.stringify(releaseDeployId)}`,
        )
      }
      const releaseRolloutId = netlifyRelease.rollout_id ?? null
      if (netlifyHtmlMetadata.present.rollout_id && netlifyHtmlMetadata.rollout_id !== releaseRolloutId) {
        failures.push(
          `Netlify HTML shell and /release.json disagree on rollout_id (mixed deployment): `
          + `HTML=${JSON.stringify(netlifyHtmlMetadata.rollout_id)}, release.json=${JSON.stringify(releaseRolloutId)}`,
        )
      }
      if (netlifyHtmlMetadata.present.enabled_locales && Array.isArray(netlifyRelease.enabled_locales)) {
        const htmlSorted = [...netlifyHtmlMetadata.enabled_locales].sort()
        const releaseSorted = [...netlifyRelease.enabled_locales].sort()
        if (htmlSorted.length !== releaseSorted.length || htmlSorted.some((val, idx) => val !== releaseSorted[idx])) {
          failures.push(
            `Netlify HTML shell and /release.json disagree on enabled_locales (mixed deployment): `
            + `HTML=[${htmlSorted.join(', ')}], release.json=[${releaseSorted.join(', ')}]`,
          )
        }
      }
    }
  }

  return {
    ok: failures.length === 0,
    failures,
    observed: {
      renderHealth,
      renderOperator,
      netlifyRelease,
      netlifyMetaRevision: netlifyHtmlMetadata ? netlifyHtmlMetadata.revision : null,
      netlifyHtmlMetadata,
    },
  }
}

export function parseCliArgs(argv, env = process.env) {
  const options = {
    apiUrl: env.API_URL || 'https://hafapass-api.onrender.com',
    siteUrl: env.SITE_URL || 'https://hafapass.shimizu-technology.com',
    expectedSha: env.EXPECTED_SHA,
    expectedRenderRolloutId: env.EXPECTED_RENDER_ROLLOUT_ID,
    expectedNetlifyRolloutId: env.EXPECTED_NETLIFY_ROLLOUT_ID,
    expectedRenderLocales: env.EXPECTED_RENDER_LOCALES,
    expectedRenderPreviewLocales: env.EXPECTED_RENDER_PREVIEW_LOCALES || '',
    expectedNetlifyLocales: env.EXPECTED_NETLIFY_LOCALES,
    expectedMachineTranslation: env.EXPECTED_MACHINE_TRANSLATION || 'false',
    expectedAllowlistEventIds: env.EXPECTED_ALLOWLIST_EVENT_IDS || '',
    expectedAllowlistScope: env.EXPECTED_ALLOWLIST_SCOPE,
    expectedNetlifyDeployId: env.EXPECTED_NETLIFY_DEPLOY_ID,
    allowUnpinnedNetlifyDeploy: false,
    adminToken: env.HAFAPASS_ADMIN_TOKEN,
    checkIndexMeta: true,
    timeoutMs: env.VERIFY_TIMEOUT_MS !== undefined && String(env.VERIFY_TIMEOUT_MS).trim() !== ''
      ? env.VERIFY_TIMEOUT_MS
      : 15_000,
  }

  const valueFlags = new Map([
    ['--api-url', 'apiUrl'],
    ['--site-url', 'siteUrl'],
    ['--expected-sha', 'expectedSha'],
    ['--expected-render-rollout-id', 'expectedRenderRolloutId'],
    ['--expected-netlify-rollout-id', 'expectedNetlifyRolloutId'],
    ['--expected-render-locales', 'expectedRenderLocales'],
    ['--expected-render-preview-locales', 'expectedRenderPreviewLocales'],
    ['--expected-netlify-locales', 'expectedNetlifyLocales'],
    ['--expected-machine-translation', 'expectedMachineTranslation'],
    ['--expected-allowlist-event-ids', 'expectedAllowlistEventIds'],
    ['--expected-allowlist-scope', 'expectedAllowlistScope'],
    ['--expected-netlify-deploy-id', 'expectedNetlifyDeployId'],
    ['--timeout-ms', 'timeoutMs'],
  ])

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--no-check-index-meta') {
      options.checkIndexMeta = false
      continue
    }
    if (arg === '--check-index-meta') {
      options.checkIndexMeta = true
      continue
    }
    if (arg === '--allow-unpinned-netlify-deploy') {
      options.allowUnpinnedNetlifyDeploy = true
      continue
    }
    const eqIndex = arg.indexOf('=')
    const flag = eqIndex === -1 ? arg : arg.slice(0, eqIndex)
    if (flag === '--admin-token') {
      throw new Error('--admin-token is not supported; pass the bearer token via the HAFAPASS_ADMIN_TOKEN environment variable')
    }
    const key = valueFlags.get(flag)
    if (!key) {
      throw new Error(`Unknown argument: ${arg}`)
    }
    const value = eqIndex === -1 ? argv[++i] : arg.slice(eqIndex + 1)
    if (value === undefined) {
      throw new Error(`Missing value for argument: ${flag}`)
    }
    options[key] = value
  }

  return options
}

async function main() {
  let options
  try {
    options = parseCliArgs(process.argv.slice(2), process.env)
    const result = await verifyReleaseRevisions(options)
    if (!result.ok) {
      console.error(`Cross-deployment release gate FAILED (${result.failures.length} mismatch(es)):`)
      for (const failure of result.failures) {
        console.error(`- ${failure}`)
      }
      process.exit(1)
    }
    console.info(
      `Cross-deployment release gate PASSED (sha=${normalizeSha(options.expectedSha)}, `
      + `render_rollout_id=${parseNullableToken(options.expectedRenderRolloutId) ?? 'null'}, `
      + `netlify_rollout_id=${parseNullableToken(options.expectedNetlifyRolloutId) ?? 'null'}).`,
    )
  } catch (error) {
    console.error(`Cross-deployment release gate ERROR: ${error.message}`)
    process.exit(1)
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main()
}
