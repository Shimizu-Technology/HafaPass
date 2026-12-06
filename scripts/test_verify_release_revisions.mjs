import assert from 'node:assert/strict'
import test from 'node:test'
import {
  extractHtmlMetaRevision,
  parseCliArgs,
  verifyReleaseRevisions,
} from './verify-release-revisions.mjs'

const CANDIDATE_SHA = '1f1dc8d430aa6cd0c2752f28ff4db588753ffcda'
const OLD_SHA = '795e163800000000000000000000000000000000'
const ADMIN_TOKEN = 'test-admin-bearer-token'

function jsonResponse(body, status = 200) {
  return {
    status,
    async text() {
      return typeof body === 'string' ? body : JSON.stringify(body)
    },
  }
}

function htmlResponse(revision, status = 200) {
  return {
    status,
    async text() {
      return `<!doctype html><html><head><meta name="hafapass-revision" content="${revision}"></head><body></body></html>`
    },
  }
}

function makeFakeFetch(overrides = {}) {
  const routes = {
    'https://api.example.test/api/v1/health': () => jsonResponse({
      status: 'ok',
      timestamp: '2027-02-01T10:00:00Z',
      revision: CANDIDATE_SHA,
      enabled_locales: ['en'],
      preview_locales: ['ja'],
      machine_translation: true,
      machine_translation_allowlist_count: 2,
      rollout_id: 'rollout-render-step1',
    }),
    'https://api.example.test/api/v1/admin/translations/rollout_status': (_url, init) => {
      if (init?.headers?.Authorization !== `Bearer ${ADMIN_TOKEN}`) {
        return jsonResponse({ error: 'Unauthorized' }, 401)
      }
      return jsonResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_event_ids: [101, 202],
        machine_translation_allowlist_count: 2,
        rollout_id: 'rollout-render-step1',
      })
    },
    'https://web.example.test/release.json': () => jsonResponse({
      revision: CANDIDATE_SHA,
      enabled_locales: ['en'],
      rollout_id: 'rollout-netlify-step0',
      deploy_id: 'deploy-pinned-english-001',
    }),
    'https://web.example.test/': () => htmlResponse(CANDIDATE_SHA),
    ...overrides,
  }

  return async (url, init) => {
    const handler = routes[url]
    if (!handler) throw new Error(`Unexpected URL in test: ${url}`)
    return handler(url, init)
  }
}

function baseOptions(overrides = {}) {
  return {
    apiUrl: 'https://api.example.test',
    siteUrl: 'https://web.example.test',
    expectedSha: CANDIDATE_SHA,
    expectedRenderRolloutId: 'rollout-render-step1',
    expectedNetlifyRolloutId: 'rollout-netlify-step0',
    expectedRenderLocales: 'en',
    expectedRenderPreviewLocales: 'ja',
    expectedNetlifyLocales: 'en',
    expectedMachineTranslation: 'true',
    expectedAllowlistEventIds: '101,202',
    expectedNetlifyDeployId: 'deploy-pinned-english-001',
    adminToken: ADMIN_TOKEN,
    ...overrides,
  }
}

test('passes when Render health, Render operator status, Netlify release.json, and HTML meta all match exactly', async () => {
  const result = await verifyReleaseRevisions(baseOptions(), { fetchImpl: makeFakeFetch() })
  assert.equal(result.ok, true, result.failures.join('\n'))
  assert.deepEqual(result.failures, [])
})

test('stays closed when either host is failed, unreachable, or returns invalid JSON', async () => {
  const unreachableRender = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': () => {
        throw new Error('ECONNREFUSED')
      },
    }),
  })
  assert.equal(unreachableRender.ok, false)
  assert.ok(unreachableRender.failures.some(msg => msg.includes('Render public health') && msg.includes('unreachable')))

  const failedNetlify = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/release.json': () => jsonResponse('service unavailable', 503),
    }),
  })
  assert.equal(failedNetlify.ok, false)
  assert.ok(failedNetlify.failures.some(msg => msg.includes('Netlify release.json') && msg.includes('HTTP 200, got 503')))

  const badJson = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/release.json': () => jsonResponse('{not-json', 200),
    }),
  })
  assert.equal(badJson.ok, false)
  assert.ok(badJson.failures.some(msg => msg.includes('not valid JSON')))
})

test('stays closed when either host is lagging with an older commit SHA', async () => {
  const laggingRender = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': () => jsonResponse({
        status: 'ok',
        revision: OLD_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_count: 2,
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(laggingRender.ok, false)
  assert.ok(laggingRender.failures.some(msg => msg.includes('Render public health: revision expected')))

  const laggingNetlifyMeta = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/': () => htmlResponse(OLD_SHA),
    }),
  })
  assert.equal(laggingNetlifyMeta.ok, false)
  assert.ok(laggingNetlifyMeta.failures.some(msg => msg.includes('Netlify HTML shell')))
})

test('stays closed when live deployment has the expected SHA but previous configuration or locales', async () => {
  const staleConfig = await verifyReleaseRevisions(
    baseOptions({
      expectedRenderLocales: 'en,ja',
      expectedNetlifyLocales: 'en,ja',
    }),
    { fetchImpl: makeFakeFetch() },
  )
  assert.equal(staleConfig.ok, false)
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render public health enabled_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render operator status enabled_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Netlify release.json enabled_locales')))
})

test('stays closed when an old Render deployment restarts with a fresh boot timestamp but old rollout_id', async () => {
  const restartedOldRender = await verifyReleaseRevisions(
    baseOptions({ expectedRenderRolloutId: 'rollout-render-step2' }),
    {
      fetchImpl: makeFakeFetch({
        'https://api.example.test/api/v1/health': () => jsonResponse({
          status: 'ok',
          timestamp: '2027-02-01T11:30:00Z',
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          preview_locales: ['ja'],
          machine_translation: true,
          machine_translation_allowlist_count: 2,
          rollout_id: 'rollout-render-step1',
        }),
      }),
    },
  )
  assert.equal(restartedOldRender.ok, false)
  assert.ok(restartedOldRender.failures.some(msg => msg.includes('Render public health: rollout_id expected')))
  assert.ok(restartedOldRender.failures.some(msg => msg.includes('Render operator status: rollout_id expected')))
})

test('stays closed when allowlist has the expected count but a different event ID', async () => {
  const swappedEventId = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/admin/translations/rollout_status': () => jsonResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_event_ids: [101, 999],
        machine_translation_allowlist_count: 2,
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(swappedEventId.ok, false)
  assert.ok(
    swappedEventId.failures.some(msg => msg.includes('machine_translation_allowlist_event_ids: expected [101, 202], got [101, 999]')),
  )
})

test('stays closed when Netlify deploy_id does not match the pinned reviewed deploy ID on a Render-only step', async () => {
  const unexpectedPromotion = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/release.json': () => jsonResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        rollout_id: 'rollout-netlify-step0',
        deploy_id: 'deploy-unapproved-late-promotion-999',
      }),
    }),
  })
  assert.equal(unexpectedPromotion.ok, false)
  assert.ok(unexpectedPromotion.failures.some(msg => msg.includes('deploy_id expected pinned "deploy-pinned-english-001"')))
})

test('stays closed when admin token is rejected or public health leaks allowlist event IDs', async () => {
  const badAuth = await verifyReleaseRevisions(baseOptions({ adminToken: 'wrong-token' }), {
    fetchImpl: makeFakeFetch(),
  })
  assert.equal(badAuth.ok, false)
  assert.ok(badAuth.failures.some(msg => msg.includes('Render operator rollout status') && msg.includes('got 401')))

  const leakedIds = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': () => jsonResponse({
        status: 'ok',
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_count: 2,
        machine_translation_allowlist_event_ids: [101, 202],
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(leakedIds.ok, false)
  assert.ok(leakedIds.failures.some(msg => msg.includes('leaked machine_translation_allowlist_event_ids')))
})

test('parses CLI arguments and HTML meta tags regardless of attribute order', () => {
  const parsed = parseCliArgs([
    '--expected-sha', CANDIDATE_SHA,
    '--expected-render-rollout-id=r1',
    '--expected-netlify-rollout-id', 'null',
    '--expected-render-locales=en,ja',
    '--expected-netlify-locales=en',
    '--expected-netlify-deploy-id=dep-1',
    '--no-check-index-meta',
  ], {})
  assert.equal(parsed.expectedSha, CANDIDATE_SHA)
  assert.equal(parsed.expectedRenderRolloutId, 'r1')
  assert.equal(parsed.expectedNetlifyRolloutId, 'null')
  assert.equal(parsed.expectedNetlifyDeployId, 'dep-1')
  assert.equal(parsed.checkIndexMeta, false)

  assert.equal(
    extractHtmlMetaRevision(`<meta content="${CANDIDATE_SHA.toUpperCase()}" name="hafapass-revision" />`),
    CANDIDATE_SHA,
  )
})
