import assert from 'node:assert/strict'
import test from 'node:test'
import {
  extractHtmlMetaRevision,
  extractHtmlReleaseMetadata,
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

function htmlResponse(revisionOrMeta, status = 200) {
  const meta = typeof revisionOrMeta === 'string'
    ? {
        revision: revisionOrMeta,
        deploy_id: 'deploy-pinned-english-001',
        rollout_id: 'rollout-netlify-step0',
        enabled_locales: ['en'],
      }
    : {
        revision: CANDIDATE_SHA,
        deploy_id: 'deploy-pinned-english-001',
        rollout_id: 'rollout-netlify-step0',
        enabled_locales: ['en'],
        ...revisionOrMeta,
      }
  const tags = [
    meta.revision !== undefined ? `<meta name="hafapass-revision" content="${meta.revision ?? ''}">` : '',
    meta.deploy_id !== undefined ? `<meta name="hafapass-deploy-id" content="${meta.deploy_id ?? ''}">` : '',
    meta.rollout_id !== undefined ? `<meta name="hafapass-rollout-id" content="${meta.rollout_id ?? ''}">` : '',
    meta.enabled_locales !== undefined
      ? `<meta name="hafapass-enabled-locales" content="${Array.isArray(meta.enabled_locales) ? meta.enabled_locales.join(',') : (meta.enabled_locales ?? '')}">`
      : '',
  ].filter(Boolean).join('')
  return {
    status,
    async text() {
      return `<!doctype html><html><head>${tags}</head><body></body></html>`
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
        machine_translation_allowlist_scope: 'allowlist',
        machine_translation_allowlist_event_ids: ['101', '202'],
        machine_translation_allowlist_count: 2,
        machine_translation_allowlist_invalid_count: 0,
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

test('passes for blank allowlist with scope "all" when both endpoints report zero allowlist entries', async () => {
  const result = await verifyReleaseRevisions(
    baseOptions({ expectedAllowlistEventIds: '' }),
    {
      fetchImpl: makeFakeFetch({
        'https://api.example.test/api/v1/health': () => jsonResponse({
          status: 'ok',
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          preview_locales: ['ja'],
          machine_translation: true,
          machine_translation_allowlist_count: 0,
          rollout_id: 'rollout-render-step1',
        }),
        'https://api.example.test/api/v1/admin/translations/rollout_status': () => jsonResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          preview_locales: ['ja'],
          machine_translation: true,
          machine_translation_allowlist_scope: 'all',
          machine_translation_allowlist_event_ids: [],
          machine_translation_allowlist_count: 0,
          machine_translation_allowlist_invalid_count: 0,
          rollout_id: 'rollout-render-step1',
        }),
      }),
    },
  )
  assert.equal(result.ok, true, result.failures.join('\n'))
})

test('stays closed when either host is failed, unreachable, times out, or returns invalid JSON', async () => {
  const unreachableRender = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': () => {
        throw new Error('ECONNREFUSED')
      },
    }),
  })
  assert.equal(unreachableRender.ok, false)
  assert.ok(unreachableRender.failures.some(msg => msg.includes('Render public health') && msg.includes('unreachable')))

  const non200RenderHealth = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': () => jsonResponse({ status: 'degraded' }, 503),
    }),
  })
  assert.equal(non200RenderHealth.ok, false)
  assert.ok(non200RenderHealth.failures.some(msg => msg.includes('Render public health') && msg.includes('HTTP 200, got 503')))

  const unreachableNetlify = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/release.json': () => {
        throw new Error('ENOTFOUND')
      },
      'https://web.example.test/': () => {
        throw new Error('ECONNRESET')
      },
    }),
  })
  assert.equal(unreachableNetlify.ok, false)
  assert.ok(unreachableNetlify.failures.some(msg => msg.includes('Netlify release.json') && msg.includes('unreachable')))
  assert.ok(unreachableNetlify.failures.some(msg => msg.includes('Netlify HTML shell') && msg.includes('unreachable')))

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

  const timedOut = await verifyReleaseRevisions(baseOptions({ timeoutMs: 20 }), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/health': (_url, init) => new Promise((_resolve, reject) => {
        init.signal.addEventListener('abort', () => {
          const err = new Error('aborted')
          err.name = 'AbortError'
          reject(err)
        })
      }),
    }),
  })
  assert.equal(timedOut.ok, false)
  assert.ok(timedOut.failures.some(msg => msg.includes('Render public health') && msg.includes('timed out after 20ms')))
})

test('stays closed when either host is lagging with an older commit SHA or missing HTML meta tag', async () => {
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

  const missingNetlifyMeta = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/': () => ({
        status: 200,
        async text() {
          return '<!doctype html><html><head><title>HafaPass</title></head><body></body></html>'
        },
      }),
    }),
  })
  assert.equal(missingNetlifyMeta.ok, false)
  assert.ok(missingNetlifyMeta.failures.some(msg => msg.includes('Netlify HTML shell') && msg.includes('got null')))
})

test('stays closed on enabled_locales, preview_locales, and machine_translation mismatches', async () => {
  const staleConfig = await verifyReleaseRevisions(
    baseOptions({
      expectedRenderLocales: 'en,ja',
      expectedRenderPreviewLocales: 'ko',
      expectedNetlifyLocales: 'en,ja',
      expectedMachineTranslation: 'false',
    }),
    { fetchImpl: makeFakeFetch() },
  )
  assert.equal(staleConfig.ok, false)
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render public health enabled_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render operator status enabled_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render public health preview_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render operator status preview_locales')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render public health: machine_translation expected false, got true')))
  assert.ok(staleConfig.failures.some(msg => msg.includes('Render operator status: machine_translation expected false, got true')))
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

test('stays closed on allowlist event ID swaps, scope mismatches ("all" vs "allowlist"), and junk tokens', async () => {
  const swappedEventId = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/admin/translations/rollout_status': () => jsonResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_scope: 'allowlist',
        machine_translation_allowlist_event_ids: ['101', '999'],
        machine_translation_allowlist_count: 2,
        machine_translation_allowlist_invalid_count: 0,
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(swappedEventId.ok, false)
  assert.ok(
    swappedEventId.failures.some(msg => msg.includes('machine_translation_allowlist_event_ids: expected [101, 202], got [101, 999]')),
  )

  // Junk token ("abc") on Render produces scope="allowlist" and invalid_count=1; fails closed when operator expects "all".
  const junkTokensWhenExpectingAll = await verifyReleaseRevisions(
    baseOptions({ expectedAllowlistEventIds: '' }),
    {
      fetchImpl: makeFakeFetch({
        'https://api.example.test/api/v1/health': () => jsonResponse({
          status: 'ok',
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          preview_locales: ['ja'],
          machine_translation: true,
          machine_translation_allowlist_count: 1,
          rollout_id: 'rollout-render-step1',
        }),
        'https://api.example.test/api/v1/admin/translations/rollout_status': () => jsonResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          preview_locales: ['ja'],
          machine_translation: true,
          machine_translation_allowlist_scope: 'allowlist',
          machine_translation_allowlist_event_ids: ['abc'],
          machine_translation_allowlist_count: 1,
          machine_translation_allowlist_invalid_count: 1,
          rollout_id: 'rollout-render-step1',
        }),
      }),
    },
  )
  assert.equal(junkTokensWhenExpectingAll.ok, false)
  assert.ok(
    junkTokensWhenExpectingAll.failures.some(msg => msg.includes('machine_translation_allowlist_scope expected "all", got "allowlist"')),
  )
  assert.ok(
    junkTokensWhenExpectingAll.failures.some(msg => msg.includes('machine_translation_allowlist_invalid_count expected 0, got 1')),
  )

  // Blank Render allowlist ("all") when operator expects a bounded allowlist fails closed.
  const openAllWhenExpectingAllowlist = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://api.example.test/api/v1/admin/translations/rollout_status': () => jsonResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        preview_locales: ['ja'],
        machine_translation: true,
        machine_translation_allowlist_scope: 'all',
        machine_translation_allowlist_event_ids: [],
        machine_translation_allowlist_count: 0,
        machine_translation_allowlist_invalid_count: 0,
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(openAllWhenExpectingAllowlist.ok, false)
  assert.ok(
    openAllWhenExpectingAllowlist.failures.some(msg => msg.includes('machine_translation_allowlist_scope expected "allowlist", got "all"')),
  )
})

test('requires expectedNetlifyDeployId by default and warns when explicitly opted out', async () => {
  for (const missingValue of [undefined, '', '   ', null, 'null']) {
    await assert.rejects(
      () => verifyReleaseRevisions(baseOptions({ expectedNetlifyDeployId: missingValue }), { fetchImpl: makeFakeFetch() }),
      /expectedNetlifyDeployId is required/,
    )
  }

  const warnings = []
  const optedOut = await verifyReleaseRevisions(
    baseOptions({
      expectedNetlifyDeployId: '',
      allowUnpinnedNetlifyDeploy: true,
    }),
    {
      fetchImpl: makeFakeFetch({
        'https://web.example.test/release.json': () => jsonResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          rollout_id: 'rollout-netlify-step0',
          deploy_id: 'deploy-any-unpinned-value',
        }),
        'https://web.example.test/': () => htmlResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          rollout_id: 'rollout-netlify-step0',
          deploy_id: 'deploy-any-unpinned-value',
        }),
      }),
      warn: msg => warnings.push(msg),
    },
  )
  assert.equal(optedOut.ok, true, optedOut.failures.join('\n'))
  assert.equal(warnings.length, 1)
  assert.ok(warnings[0].includes('WARNING') && warnings[0].includes('--allow-unpinned-netlify-deploy'))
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

test('rejects invalid timeoutMs values before making network calls', async () => {
  for (const invalidTimeout of [Number.NaN, 0, -50, 1.5, 'abc', '', null, true]) {
    await assert.rejects(
      () => verifyReleaseRevisions(baseOptions({ timeoutMs: invalidTimeout }), {
        fetchImpl: () => {
          throw new Error('fetch should not be called for invalid timeoutMs')
        },
      }),
      /timeoutMs must be a finite positive integer/,
    )
  }
})

test('stays closed when admin token is missing, rejected, or public health leaks private allowlist fields', async () => {
  const missingToken = await verifyReleaseRevisions(baseOptions({ adminToken: '' }), {
    fetchImpl: makeFakeFetch(),
  })
  assert.equal(missingToken.ok, false)
  assert.ok(missingToken.failures.some(msg => msg.includes('missing admin bearer token') && msg.includes('HAFAPASS_ADMIN_TOKEN')))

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
        machine_translation_allowlist_event_ids: ['101', '202'],
        rollout_id: 'rollout-render-step1',
      }),
    }),
  })
  assert.equal(leakedIds.ok, false)
  assert.ok(leakedIds.failures.some(msg => msg.includes('leaked machine_translation_allowlist_event_ids')))
})

test('parses CLI arguments securely, reads HAFAPASS_ADMIN_TOKEN from env only, and rejects invalid CLI usage', () => {
  const parsed = parseCliArgs([
    '--expected-sha', CANDIDATE_SHA,
    '--expected-render-rollout-id=r1',
    '--expected-netlify-rollout-id', 'null',
    '--expected-render-locales=en,ja',
    '--expected-netlify-locales=en',
    '--expected-netlify-deploy-id=dep-1',
    '--allow-unpinned-netlify-deploy',
    '--no-check-index-meta',
    '--timeout-ms=5000',
  ], { HAFAPASS_ADMIN_TOKEN: 'env-only-token' })
  assert.equal(parsed.expectedSha, CANDIDATE_SHA)
  assert.equal(parsed.expectedRenderRolloutId, 'r1')
  assert.equal(parsed.expectedNetlifyRolloutId, 'null')
  assert.equal(parsed.expectedNetlifyDeployId, 'dep-1')
  assert.equal(parsed.allowUnpinnedNetlifyDeploy, true)
  assert.equal(parsed.adminToken, 'env-only-token')
  assert.equal(parsed.checkIndexMeta, false)
  assert.equal(parsed.timeoutMs, '5000')

  assert.throws(
    () => parseCliArgs(['--admin-token=secret-in-argv'], {}),
    /--admin-token is not supported.*HAFAPASS_ADMIN_TOKEN/,
  )
  assert.throws(
    () => parseCliArgs(['--admin-token', 'secret-in-argv'], {}),
    /--admin-token is not supported.*HAFAPASS_ADMIN_TOKEN/,
  )
  assert.throws(
    () => parseCliArgs(['--unknown-flag=1'], {}),
    /Unknown argument: --unknown-flag=1/,
  )
  assert.throws(
    () => parseCliArgs(['--expected-sha'], {}),
    /Missing value for argument: --expected-sha/,
  )

  assert.equal(
    extractHtmlMetaRevision(`<meta content="${CANDIDATE_SHA.toUpperCase()}" name="hafapass-revision" />`),
    CANDIDATE_SHA,
  )
})

test('treats empty VERIFY_TIMEOUT_MS env var as unset default 15000 while still rejecting invalid non-empty values', async () => {
  const fromEmptyEnv = parseCliArgs([], { VERIFY_TIMEOUT_MS: '' })
  assert.equal(fromEmptyEnv.timeoutMs, 15_000)

  const fromWhitespaceEnv = parseCliArgs([], { VERIFY_TIMEOUT_MS: '   ' })
  assert.equal(fromWhitespaceEnv.timeoutMs, 15_000)

  const result = await verifyReleaseRevisions(
    baseOptions({ timeoutMs: fromEmptyEnv.timeoutMs }),
    { fetchImpl: makeFakeFetch() },
  )
  assert.equal(result.ok, true, result.failures.join('\n'))

  for (const invalidEnvTimeout of ['abc', '0', '-1', 'NaN']) {
    const parsedInvalid = parseCliArgs([], { VERIFY_TIMEOUT_MS: invalidEnvTimeout })
    await assert.rejects(
      () => verifyReleaseRevisions(baseOptions({ timeoutMs: parsedInvalid.timeoutMs }), {
        fetchImpl: () => {
          throw new Error('fetch should not be called for invalid VERIFY_TIMEOUT_MS')
        },
      }),
      /timeoutMs must be a finite positive integer/,
    )
  }
})

test('rejects mixed Netlify deployments where HTML shell and /release.json share SHA but disagree on deploy_id, rollout_id, or enabled_locales', async () => {
  // 1. Different deploy_id between HTML and /release.json (even when --allow-unpinned-netlify-deploy is enabled!)
  const mixedDeployUnpinned = await verifyReleaseRevisions(
    baseOptions({
      expectedNetlifyDeployId: '',
      allowUnpinnedNetlifyDeploy: true,
    }),
    {
      fetchImpl: makeFakeFetch({
        'https://web.example.test/release.json': () => jsonResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          rollout_id: 'rollout-netlify-step0',
          deploy_id: 'deploy-new-after-promotion',
        }),
        'https://web.example.test/': () => htmlResponse({
          revision: CANDIDATE_SHA,
          enabled_locales: ['en'],
          rollout_id: 'rollout-netlify-step0',
          deploy_id: 'deploy-old-before-promotion',
        }),
      }),
      warn: () => {},
    },
  )
  assert.equal(mixedDeployUnpinned.ok, false)
  assert.ok(
    mixedDeployUnpinned.failures.some(msg => msg.includes('disagree on deploy_id (mixed deployment)')),
    mixedDeployUnpinned.failures.join('\n'),
  )

  // 2. Different rollout_id between HTML and /release.json with same SHA
  const mixedRollout = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/': () => htmlResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en'],
        rollout_id: 'rollout-netlify-stale',
        deploy_id: 'deploy-pinned-english-001',
      }),
    }),
  })
  assert.equal(mixedRollout.ok, false)
  assert.ok(
    mixedRollout.failures.some(msg => msg.includes('disagree on rollout_id (mixed deployment)')),
    mixedRollout.failures.join('\n'),
  )

  // 3. Different enabled_locales between HTML and /release.json with same SHA
  const mixedLocales = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/': () => htmlResponse({
        revision: CANDIDATE_SHA,
        enabled_locales: ['en', 'ja'],
        rollout_id: 'rollout-netlify-step0',
        deploy_id: 'deploy-pinned-english-001',
      }),
    }),
  })
  assert.equal(mixedLocales.ok, false)
  assert.ok(
    mixedLocales.failures.some(msg => msg.includes('disagree on enabled_locales (mixed deployment)')),
    mixedLocales.failures.join('\n'),
  )

  // 4. Missing deploy_id / rollout_id / enabled_locales meta tags in HTML shell fails closed
  const partialHtml = await verifyReleaseRevisions(baseOptions(), {
    fetchImpl: makeFakeFetch({
      'https://web.example.test/': () => htmlResponse({
        revision: CANDIDATE_SHA,
        deploy_id: undefined,
        rollout_id: undefined,
        enabled_locales: undefined,
      }),
    }),
  })
  assert.equal(partialHtml.ok, false)
  assert.ok(partialHtml.failures.some(msg => msg.includes('missing <meta name="hafapass-deploy-id">')))
  assert.ok(partialHtml.failures.some(msg => msg.includes('missing <meta name="hafapass-rollout-id">')))
  assert.ok(partialHtml.failures.some(msg => msg.includes('missing <meta name="hafapass-enabled-locales">')))

  const extracted = extractHtmlReleaseMetadata(
    `<meta content="${CANDIDATE_SHA}" name="hafapass-revision">`
    + `<meta name='hafapass-deploy-id' content='dep-42'>`
    + `<meta name="hafapass-rollout-id" content="">`
    + `<meta name="hafapass-enabled-locales" content="en,ja">`,
  )
  assert.deepEqual(extracted, {
    revision: CANDIDATE_SHA,
    deploy_id: 'dep-42',
    rollout_id: null,
    enabled_locales: ['en', 'ja'],
    present: { revision: true, deploy_id: true, rollout_id: true, enabled_locales: true },
  })
})
