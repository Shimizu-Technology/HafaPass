// @vitest-environment node
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { parse as parseYaml } from 'yaml'
import { generateSettings } from '../../node_modules/gt/dist/config/generateSettings.js'
import {
  approveCatalogLocales,
  buildGtArgs,
  checkPayloadHygiene,
  formatSyncMarkdownSummary,
  runCatalogSync,
} from '../../scripts/sync-translations-lib.mjs'
import { parseSyncCliArgs, runSyncCli } from '../../scripts/sync-translations.mjs'
import {
  computeLocaleManifestEntry,
  verifyCommittedCatalogParity,
  writeCatalogManifest,
} from '../../scripts/translate-safe-lib.mjs'
import { parseVerifyParityArgs } from '../../scripts/verify-catalog-parity.mjs'

const testDir = dirname(fileURLToPath(import.meta.url))
const realFrontendRoot = resolve(testDir, '../..')
const realRepoRoot = resolve(realFrontendRoot, '..')

const tempDirs = []
afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop(), { recursive: true, force: true })
  }
})

function createFixtureWorkspace({ includeJaDoc = true, includeTlDoc = false, manifestLocales = null } = {}) {
  const base = mkdtempSync(join(tmpdir(), 'hafapass-sync-test-'))
  tempDirs.push(base)
  const frontend = join(base, 'hafapass_frontend')
  const api = join(base, 'hafapass_api')

  mkdirSync(join(frontend, 'src/locales'), { recursive: true })
  mkdirSync(join(api, 'config/email_locales'), { recursive: true })
  mkdirSync(join(api, 'config/locales'), { recursive: true })

  const locales = ['ko', 'ja', 'zh-Hant', 'zh', 'tl', 'pt']
  writeFileSync(join(frontend, 'gt.config.json'), JSON.stringify({
    defaultLocale: 'en',
    locales,
    customMapping: { tl: { code: 'fil', name: 'Filipino' } },
    files: {
      json: { include: ['src/locales/[locale].json'] },
      yaml: { include: ['../hafapass_api/config/email_locales/[locale].yml'] },
    },
  }, null, 2))

  writeFileSync(join(frontend, 'src/locales/en.json'), JSON.stringify({
    greeting: 'Welcome {{name}}',
    buyButton: 'Buy tickets',
  }, null, 2))

  writeFileSync(join(frontend, 'src/locales/en.metadata.json'), JSON.stringify({
    greeting: { context: 'Buyer welcome message on event page.' },
  }, null, 2))

  writeFileSync(join(frontend, 'src/locales/intentional-identical.json'), JSON.stringify(
    Object.fromEntries(locales.map(locale => [locale, {}])),
    null,
    2,
  ))

  writeFileSync(join(api, 'config/email_locales/en.yml'), 'emails:\n  subject: "Tickets for %{event}"\n  footer: "Thank you"\n')
  writeFileSync(join(api, 'config/email_locales/en.metadata.yml'), 'emails:\n  subject:\n    context: "Order confirmation subject"\n')
  writeFileSync(join(api, 'config/locales/ticket_documents.en.yml'), [
    'en:',
    '  ticket_documents:',
    '    pdf:',
    '      seller_line: "Sold by %{seller}"',
    '    wallet:',
    '      status_change: "Ticket status: %@"',
    '',
  ].join('\n'))

  for (const locale of locales) {
    writeFileSync(join(frontend, `src/locales/${locale}.json`), JSON.stringify({
      greeting: `[${locale}] {{name}}`,
      buyButton: `[${locale}] Buy`,
    }, null, 2))
    writeFileSync(
      join(api, `config/email_locales/${locale}.yml`),
      `emails:\n  subject: "[${locale}] %{event}"\n  footer: "[${locale}] Thanks"\n`,
    )
  }

  if (includeJaDoc) {
    writeFileSync(join(api, 'config/locales/ticket_documents.ja.yml'), [
      'ja:',
      '  ticket_documents:',
      '    pdf:',
      '      seller_line: "販売者: %{seller}"',
      '    wallet:',
      '      status_change: "チケット状況: %@"',
      '',
    ].join('\n'))
  }

  if (includeTlDoc) {
    writeFileSync(join(api, 'config/locales/ticket_documents.tl.yml'), [
      'tl:',
      '  ticket_documents:',
      '    pdf:',
      '      seller_line: "Ibinebenta ng %{seller}"',
      '    wallet:',
      '      status_change: "Katayuan ng tiket: %@"',
      '',
    ].join('\n'))
  }

  const lockEntries = [
    {
      fileId: 'file-json',
      versionId: 'ver-1',
      fileName: 'src/locales/en.json',
      translations: Object.fromEntries(locales.map(locale => [
        locale === 'tl' ? 'fil' : locale,
        { fileName: `src/locales/${locale}.json`, updatedAt: '2026-10-20T00:00:00Z' },
      ])),
    },
    {
      fileId: 'file-yaml',
      versionId: 'ver-1',
      fileName: '../hafapass_api/config/email_locales/en.yml',
      translations: Object.fromEntries(locales.map(locale => [
        locale === 'tl' ? 'fil' : locale,
        { fileName: `../hafapass_api/config/email_locales/${locale}.yml`, updatedAt: '2026-10-20T00:00:00Z' },
      ])),
    },
  ]
  writeFileSync(join(frontend, 'gt-lock.json'), JSON.stringify({
    version: 2,
    branchId: 'brc_old_marianas_open_lock',
    entries: lockEntries,
  }, null, 2))

  const defaultManifestLocales = manifestLocales ?? [
    ...(includeJaDoc ? ['ja'] : []),
    ...(includeTlDoc ? ['tl'] : []),
  ]
  const manifestEntries = {}
  for (const locale of defaultManifestLocales) {
    manifestEntries[locale] = computeLocaleManifestEntry({ root: frontend, apiRoot: api, locale })
  }
  writeCatalogManifest(api, { version: 1, locales: manifestEntries })

  return { base, frontend, api, locales }
}

function writeValidLock(frontend, branchId, locales) {
  writeFileSync(join(frontend, 'gt-lock.json'), JSON.stringify({
    version: 2,
    branchId,
    entries: [
      {
        fileId: 'file-json-new',
        versionId: 'ver-2',
        fileName: 'src/locales/en.json',
        translations: Object.fromEntries(locales.map(locale => [
          locale === 'tl' ? 'fil' : locale,
          { fileName: `src/locales/${locale}.json`, updatedAt: '2027-02-01T00:00:00Z' },
        ])),
      },
      {
        fileId: 'file-yaml-new',
        versionId: 'ver-2',
        fileName: '../hafapass_api/config/email_locales/en.yml',
        translations: Object.fromEntries(locales.map(locale => [
          locale === 'tl' ? 'fil' : locale,
          { fileName: `../hafapass_api/config/email_locales/${locale}.yml`, updatedAt: '2027-02-01T00:00:00Z' },
        ])),
      },
    ],
  }, null, 2))
}

describe('trusted catalog sync workflow and offline parity gate', () => {
  it('passes payload hygiene and bootstrap offline parity on the committed repository', () => {
    const hygiene = checkPayloadHygiene({ root: realFrontendRoot })
    expect(hygiene.ok, hygiene.problems.join('\n')).toBe(true)

    const parity = verifyCommittedCatalogParity({ root: realFrontendRoot, env: { VITE_ENABLED_LOCALES: 'en' } })
    expect(parity.ok, parity.problems.join('\n')).toBe(true)
    expect(parity.releaseLocales).toEqual([])
  })

  it('triggers .github/workflows/sync-translations.yml ONLY on workflow_dispatch on main with least-privilege secret isolation', () => {
    const workflowRaw = readFileSync(resolve(realRepoRoot, '.github/workflows/sync-translations.yml'), 'utf-8')
    const workflow = parseYaml(workflowRaw)
    expect(Object.keys(workflow.on)).toEqual(['workflow_dispatch'])
    expect(workflow.on.workflow_dispatch.inputs.dry_run.default).toBe(true)
    expect(workflow.on.workflow_dispatch.inputs.rebind_lock.default).toBe(false)
    expect(workflowRaw).not.toMatch(/\bpull_request(?:_target)?\s*:/)

    // Least-privilege workflow permissions & strict refs/heads/main guard
    expect(workflow.permissions).toEqual({ contents: 'read' })
    expect(workflow.jobs['sync-catalogs'].if).toContain("github.ref == 'refs/heads/main'")
    expect(workflow.jobs['sync-catalogs'].permissions).toEqual({ contents: 'read' })

    // Checkout steps must disable persisted credentials
    const syncCheckout = workflow.jobs['sync-catalogs'].steps.find(step => step.uses?.startsWith('actions/checkout@'))
    expect(syncCheckout.with['persist-credentials']).toBe(false)

    // Dry-run step must NOT receive GT secrets; live step is guarded by !inputs.dry_run
    const dryRunStep = workflow.jobs['sync-catalogs'].steps.find(step => step.name.includes('dry-run'))
    expect(dryRunStep.env?.GT_API_KEY).toBeUndefined()
    expect(dryRunStep.env?.GT_PROJECT_ID).toBeUndefined()
    const liveStep = workflow.jobs['sync-catalogs'].steps.find(step => step.name.includes('GT sync'))
    expect(liveStep.if).toContain('!inputs.dry_run')
    expect(liveStep.env.GT_API_KEY).toContain('secrets.GT_API_KEY')
    expect(liveStep.env.GT_PROJECT_ID).toContain('secrets.GT_PROJECT_ID')

    // PR publication runs in an isolated job with write permissions and optional TRANSLATIONS_SYNC_TOKEN
    const publishJob = workflow.jobs['publish-pr']
    expect(publishJob.needs).toContain('sync-catalogs')
    expect(publishJob.if).toContain("github.ref == 'refs/heads/main'")
    expect(publishJob.permissions).toEqual({ contents: 'write', 'pull-requests': 'write' })
    const publishJobSerialized = JSON.stringify(publishJob)
    expect(publishJobSerialized).not.toContain('GT_API_KEY')
    expect(publishJobSerialized).not.toContain('GT_PROJECT_ID')
    const publishCheckout = publishJob.steps.find(step => step.uses?.startsWith('actions/checkout@'))
    expect(publishCheckout.with['persist-credentials']).toBe(false)
    const publishPrStep = publishJob.steps.find(step => step.env?.GH_TOKEN)
    expect(publishPrStep.env.GH_TOKEN).toContain('secrets.TRANSLATIONS_SYNC_TOKEN || secrets.GITHUB_TOKEN')
    expect(publishPrStep.run).toContain('git diff --cached --name-status --no-renames')
    expect(publishPrStep.run).not.toContain('push an operator commit')

    // Verify publish-pr's staged-file filter allows only A/M catalog data paths and rejects deletes, renames, .rb, .js, nested, and workflow files
    const patternMatch = publishPrStep.run.match(/allowed_path_pattern='([^']+)'/)
    expect(patternMatch).not.toBeNull()
    const stagedEntryRegex = new RegExp(`^[AM]\\t${patternMatch[1]}$`)
    expect(stagedEntryRegex.test('A\thafapass_frontend/src/locales/ja.json')).toBe(true)
    expect(stagedEntryRegex.test('M\thafapass_frontend/gt-lock.json')).toBe(true)
    expect(stagedEntryRegex.test('A\thafapass_api/config/email_locales/ja.yml')).toBe(true)
    expect(stagedEntryRegex.test('M\thafapass_api/config/locales/ticket_documents.ja.yml')).toBe(true)
    expect(stagedEntryRegex.test('M\thafapass_api/config/translation_catalog_manifest.json')).toBe(true)
    expect(stagedEntryRegex.test('A\thafapass_api/config/translation_catalog_manifest.json')).toBe(true)
    expect(stagedEntryRegex.test('D\thafapass_api/config/translation_catalog_manifest.json')).toBe(false)
    expect(stagedEntryRegex.test('D\thafapass_frontend/src/locales/ja.json')).toBe(false)
    expect(stagedEntryRegex.test('R100\thafapass_frontend/src/locales/en.json\thafapass_frontend/src/locales/ja.json')).toBe(false)
    expect(stagedEntryRegex.test('M\thafapass_api/config/locales/emails.rb')).toBe(false)
    expect(stagedEntryRegex.test('M\thafapass_frontend/src/locales/parity.test.js')).toBe(false)
    expect(stagedEntryRegex.test('A\thafapass_frontend/src/locales/sub/ja.json')).toBe(false)
    expect(stagedEntryRegex.test('M\t.github/workflows/sync-translations.yml')).toBe(false)
  })

  it('blocks GT invocation if payload hygiene detects a secret, personal email, or orphan metadata key', () => {
    const { frontend, api } = createFixtureWorkspace()
    const syntheticStripeKey = ['sk', 'live', '1234567890abcdef123456'].join('_')
    writeFileSync(join(frontend, 'src/locales/en.json'), JSON.stringify({
      greeting: 'Welcome {{name}} — contact alice@gmail.com',
      buyButton: `Buy ${syntheticStripeKey}`,
    }, null, 2))
    writeFileSync(join(frontend, 'src/locales/en.metadata.json'), JSON.stringify({
      orphanKey: { context: 'Does not exist in en.json' },
    }, null, 2))

    const runGt = vi.fn()
    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_test_secret_value', GT_PROJECT_ID: 'prj_test' },
      runGt,
    })

    expect(report.ok).toBe(false)
    expect(report.failedStep).toBe('hygiene')
    expect(runGt).not.toHaveBeenCalled()
    expect(report.errors.some(err => err.includes('Stripe key'))).toBe(true)
    expect(report.errors.some(err => err.includes('@gmail.com'))).toBe(true)
    expect(report.errors.some(err => err.includes('orphan metadata key "orphanKey"'))).toBe(true)
  })

  it('runs dry-run mode without invoking GT, requiring credentials, or mutating disk', () => {
    const { frontend, api } = createFixtureWorkspace()
    const beforeLock = readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')
    const runGt = vi.fn()

    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'all',
      releaseLocales: ['ja'],
      dryRun: true,
      rebindLock: true,
      env: {},
      runGt,
    })

    expect(report.ok, report.errors.join('\n')).toBe(true)
    expect(report.status).toBe('dry-run')
    expect(report.gtArgs).toEqual(['gt', 'translate', '--omit-config-ids', '--no-save-local', '--force'])
    expect(runGt).not.toHaveBeenCalled()
    expect(readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')).toBe(beforeLock)
  })

  it('rejects rebindLock when a partial locale subset is requested without calling GT', () => {
    const { frontend, api, locales } = createFixtureWorkspace()
    const beforeLock = readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')
    const runGt = vi.fn()

    expect(() => buildGtArgs({
      requestedLocales: ['ja'],
      configuredLocales: locales,
      rebindLock: true,
    })).toThrow(/rebind_lock requires all configured locales/)

    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      rebindLock: true,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt,
    })

    expect(report.ok).toBe(false)
    expect(report.failedStep).toBe('rebind_check')
    expect(report.errors.some(err => err.includes('rebind_lock requires all configured locales'))).toBe(true)
    expect(runGt).not.toHaveBeenCalled()
    expect(readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')).toBe(beforeLock)
  })

  it('detects and restores any English source file mutation caused by GT', () => {
    const { frontend, api, locales } = createFixtureWorkspace()
    writeFileSync(join(api, 'config/locales/receipt_dates.yml'), 'en:\n  date:\n    formats:\n      short: "%b %d"\n')

    const originalEnJson = readFileSync(join(frontend, 'src/locales/en.json'), 'utf-8')
    const originalEnMetadata = readFileSync(join(frontend, 'src/locales/en.metadata.json'), 'utf-8')
    const originalEnEmail = readFileSync(join(api, 'config/email_locales/en.yml'), 'utf-8')
    const originalReceiptDates = readFileSync(join(api, 'config/locales/receipt_dates.yml'), 'utf-8')
    const originalJaJson = readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')
    const originalLock = readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')

    const mutatingGt = vi.fn(() => {
      // GT writes valid target files AND unexpectedly mutates English source files!
      writeFileSync(join(frontend, 'src/locales/en.json'), JSON.stringify({
        greeting: 'Mutated {{name}}',
        buyButton: 'Buy tickets',
      }, null, 2))
      writeFileSync(join(frontend, 'src/locales/en.metadata.json'), '{}')
      writeFileSync(join(api, 'config/email_locales/en.yml'), 'emails:\n  subject: "Mutated %{event}"\n  footer: "Thank you"\n')
      writeFileSync(join(api, 'config/locales/receipt_dates.yml'), 'en:\n  date:\n    formats:\n      short: "MUTATED"\n')
      writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
        greeting: 'ようこそ {{name}}',
        buyButton: 'チケット購入',
      }, null, 2))
      writeValidLock(frontend, 'brc_mutated_run', locales)
    })

    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: mutatingGt,
    })

    expect(report.ok).toBe(false)
    expect(report.failedStep).toBe('validation')
    expect(report.restored).toBe(true)
    expect(report.errors.some(err => err.includes('en.json') && err.includes('mutated by GT'))).toBe(true)
    expect(report.errors.some(err => err.includes('en.metadata.json') && err.includes('mutated by GT'))).toBe(true)
    expect(report.errors.some(err => err.includes('en.yml') && err.includes('mutated by GT'))).toBe(true)
    expect(report.errors.some(err => err.includes('receipt_dates.yml') && err.includes('mutated by GT'))).toBe(true)

    // All English source files, target files, and lockfile are restored atomically.
    expect(readFileSync(join(frontend, 'src/locales/en.json'), 'utf-8')).toBe(originalEnJson)
    expect(readFileSync(join(frontend, 'src/locales/en.metadata.json'), 'utf-8')).toBe(originalEnMetadata)
    expect(readFileSync(join(api, 'config/email_locales/en.yml'), 'utf-8')).toBe(originalEnEmail)
    expect(readFileSync(join(api, 'config/locales/receipt_dates.yml'), 'utf-8')).toBe(originalReceiptDates)
    expect(readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')).toBe(originalJaJson)
    expect(readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')).toBe(originalLock)
  })

  it('rejects unknown locale tokens in locales and releaseLocales before invoking GT', () => {
    const { frontend, api } = createFixtureWorkspace()
    const runGt = vi.fn()

    expect(() => runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja,jpx',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt,
    })).toThrow(/Unsupported sync locale "jpx"/)

    expect(() => runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      releaseLocales: 'ja,jpx',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt,
    })).toThrow(/Unsupported release locale "jpx"/)

    expect(() => runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      releaseLocales: ['jpx'],
      dryRun: true,
      env: {},
      runGt,
    })).toThrow(/Unsupported release locale "jpx"/)

    expect(runGt).not.toHaveBeenCalled()
  })

  it('restores all snapshotted files atomically and records retry ownership on GT error or invalid output', () => {
    const { frontend, api } = createFixtureWorkspace()
    const originalJaJson = readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')
    const originalJaYaml = readFileSync(join(api, 'config/email_locales/ja.yml'), 'utf-8')
    const originalLock = readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')

    // Case 1: GT CLI throws while leaking API key in message
    const throwingGt = vi.fn(() => {
      writeFileSync(join(frontend, 'src/locales/ja.json'), '{"corrupted": true}')
      throw new Error('GT API failed with key gt_live_secret_token_999')
    })

    const failedRun = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      sourceRevision: 'a'.repeat(40),
      env: { GT_API_KEY: 'gt_live_secret_token_999', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: throwingGt,
    })

    expect(failedRun.ok).toBe(false)
    expect(failedRun.failedStep).toBe('gt_translate')
    expect(failedRun.restored).toBe(true)
    expect(failedRun.retryOwner).toContain('@leonshimizu')
    expect(failedRun.errors[0]).toContain('[REDACTED:GT_API_KEY]')
    expect(failedRun.errors[0]).not.toContain('gt_live_secret_token_999')
    expect(readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')).toBe(originalJaJson)
    expect(readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')).toBe(originalLock)

    const md = formatSyncMarkdownSummary(failedRun)
    expect(md).toContain('Retry Ownership')
    expect(md).toContain('@leonshimizu')

    // Case 2: GT succeeds with broken email placeholder -> strict T3 validation restores everything
    const brokenPlaceholderGt = vi.fn(() => {
      writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
        greeting: 'ようこそ {{name}}',
        buyButton: 'チケット購入',
      }, null, 2))
      writeFileSync(
        join(api, 'config/email_locales/ja.yml'),
        'emails:\n  subject: "チケット %{wrong_placeholder}"\n  footer: "ありがとう"\n',
      )
      writeValidLock(frontend, 'brc_new_hafapass', ['ja'])
    })

    const invalidRun = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: brokenPlaceholderGt,
    })

    expect(invalidRun.ok).toBe(false)
    expect(invalidRun.failedStep).toBe('validation')
    expect(invalidRun.restored).toBe(true)
    expect(invalidRun.errors.some(err => err.includes('changed its %{placeholders}'))).toBe(true)
    expect(readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')).toBe(originalJaJson)
    expect(readFileSync(join(api, 'config/email_locales/ja.yml'), 'utf-8')).toBe(originalJaYaml)
    expect(readFileSync(join(frontend, 'gt-lock.json'), 'utf-8')).toBe(originalLock)
  })

  it('blocks incomplete release locales when ticket_documents.<locale>.yml is missing and restores files', () => {
    const { frontend, api } = createFixtureWorkspace({ includeTlDoc: false })
    const originalTlJson = readFileSync(join(frontend, 'src/locales/tl.json'), 'utf-8')

    const stubGt = vi.fn(() => {
      writeFileSync(join(frontend, 'src/locales/tl.json'), JSON.stringify({
        greeting: 'Maligayang pagdating {{name}}',
        buyButton: 'Bumili ng tiket',
      }, null, 2))
      writeFileSync(
        join(api, 'config/email_locales/tl.yml'),
        'emails:\n  subject: "Mga tiket para sa %{event}"\n  footer: "Salamat"\n',
      )
      writeValidLock(frontend, 'brc_new_hafapass', ['tl'])
    })

    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'tl',
      releaseLocales: ['tl'],
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: stubGt,
    })

    expect(report.ok).toBe(false)
    expect(report.failedStep).toBe('validation')
    expect(report.restored).toBe(true)
    expect(report.errors.some(err => err.includes('ticket_documents.tl.yml'))).toBe(true)
    expect(readFileSync(join(frontend, 'src/locales/tl.json'), 'utf-8')).toBe(originalTlJson)
  })

  it('rebinds gt-lock.json to a new branchId and preserves hand-reviewed overrides across a second incremental run', () => {
    const { frontend, api, locales } = createFixtureWorkspace({ includeJaDoc: true })

    // Reject if rebind keeps the old branchId
    const staleBranchGt = vi.fn(() => {
      writeValidLock(frontend, 'brc_old_marianas_open_lock', locales)
    })
    const rejectedRebind = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'all',
      dryRun: false,
      rebindLock: true,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: staleBranchGt,
    })
    expect(rejectedRebind.ok).toBe(false)
    expect(rejectedRebind.failedStep).toBe('rebind_check')
    expect(rejectedRebind.restored).toBe(true)

    // Run 1: Clean lock rebind to new dedicated HafaPass GT project branchId
    const rebindGt = vi.fn((args) => {
      expect(args).toContain('--no-save-local')
      expect(args).toContain('--force')
      writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
        greeting: 'ようこそ {{name}}',
        buyButton: 'チケットを購入',
      }, null, 2))
      writeFileSync(
        join(api, 'config/email_locales/ja.yml'),
        'emails:\n  subject: "%{event} のチケット"\n  footer: "ありがとうございます"\n',
      )
      writeValidLock(frontend, 'brc_dedicated_hafapass_001', locales)
    })

    const firstRun = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'all',
      releaseLocales: ['ja'],
      dryRun: false,
      rebindLock: true,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: rebindGt,
    })
    expect(firstRun.ok, firstRun.errors.join('\n')).toBe(true)
    expect(firstRun.status).toBe('rebound')
    expect(firstRun.previousBranchId).toBe('brc_old_marianas_open_lock')
    expect(firstRun.newBranchId).toBe('brc_dedicated_hafapass_001')

    // Apply a hand-reviewed override before Run 2 (incremental sync without --force)
    writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
      greeting: 'ようこそ {{name}}様',
      buyButton: 'チケットを購入する',
    }, null, 2))

    const incrementalGt = vi.fn((args) => {
      expect(args).not.toContain('--no-save-local')
      expect(args).not.toContain('--force')
      // Incremental run keeps the dedicated branchId and preserves the local override.
      const current = JSON.parse(readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8'))
      expect(current.buyButton).toBe('チケットを購入する')
    })

    const secondRun = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'all',
      releaseLocales: ['ja'],
      dryRun: false,
      rebindLock: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: incrementalGt,
    })
    expect(secondRun.ok, secondRun.errors.join('\n')).toBe(true)
    expect(secondRun.status).toBe('synced')
    expect(JSON.parse(readFileSync(join(frontend, 'src/locales/ja.json'), 'utf-8')).buyButton).toBe('チケットを購入する')
  })

  it('fails offline build parity when an enabled release locale has broken document placeholders (%@)', () => {
    const { frontend, api } = createFixtureWorkspace({ includeJaDoc: true })
    writeFileSync(join(api, 'config/locales/ticket_documents.ja.yml'), [
      'ja:',
      '  ticket_documents:',
      '    pdf:',
      '      seller_line: "販売者: %{seller}"',
      '    wallet:',
      '      status_change: "チケット状況"',
      '',
    ].join('\n'))

    const parity = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(parity.ok).toBe(false)
    expect(parity.problems.some(err => err.includes('ticket_documents.ja.yml') && err.includes('status_change'))).toBe(true)
  })

  it('reports clean parity errors instead of throwing when English source files are malformed or contain YAML aliases', () => {
    const { frontend, api } = createFixtureWorkspace({ includeJaDoc: true })
    writeFileSync(join(frontend, 'src/locales/en.json'), '{not-valid-json')
    writeFileSync(join(api, 'config/email_locales/en.yml'), 'emails:\n  subject: &s "Tickets for %{event}"\n  footer: *s\n')

    const strictParity = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(strictParity.ok).toBe(false)
    expect(strictParity.problems.some(err => err.includes('en.json') && err.includes('English source is not valid JSON'))).toBe(true)
    expect(strictParity.problems.some(err => err.includes('en.yml') && err.includes('English source is not valid YAML'))).toBe(true)

    const bootstrapParity = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en' },
    })
    expect(bootstrapParity.ok).toBe(false)
    expect(bootstrapParity.problems.some(err => err.includes('English source is not valid JSON'))).toBe(true)
    expect(bootstrapParity.problems.some(err => err.includes('English source is not valid YAML'))).toBe(true)
  })

  it('rejects secrets or personal emails in translated target catalog files before runGt executes (--save-local hygiene)', () => {
    const { frontend, api } = createFixtureWorkspace()
    const syntheticGtKey = ['gt', 'secret_token_1234567890'].join('_')
    writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
      greeting: 'ようこそ {{name}} — bob@gmail.com',
      buyButton: 'チケット購入',
    }, null, 2))
    writeFileSync(
      join(api, 'config/email_locales/ja.yml'),
      `emails:\n  subject: "チケット %{event} ${syntheticGtKey}"\n  footer: "ありがとう"\n`,
    )

    const runGt = vi.fn()
    const report = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_test_key_valid', GT_PROJECT_ID: 'prj_test' },
      runGt,
    })

    expect(report.ok).toBe(false)
    expect(report.failedStep).toBe('hygiene')
    expect(runGt).not.toHaveBeenCalled()
    expect(report.errors.some(err => err.includes('ja.json') && err.includes('@gmail.com'))).toBe(true)
    expect(report.errors.some(err => err.includes('ja.yml') && err.includes('General Translation API key'))).toBe(true)
  })

  it('passes a subset gt config to pinned gt@2.16.4 generateSettings so subset runs resolve ONLY requested locales and reject sibling mutations', async () => {
    const { frontend, api } = createFixtureWorkspace({ includeJaDoc: true, includeTlDoc: true })
    const originalGtConfig = readFileSync(join(frontend, 'gt.config.json'), 'utf-8')
    const capturedSettings = []

    const extractGtFlags = (args) => {
      const flags = { omitConfigIds: args.includes('--omit-config-ids') }
      const configIdx = args.indexOf('--config')
      if (configIdx !== -1) flags.config = args[configIdx + 1]
      const localesIdx = args.indexOf('--locales')
      if (localesIdx !== -1) {
        const list = []
        for (let i = localesIdx + 1; i < args.length && !args[i].startsWith('--'); i += 1) {
          list.push(args[i])
        }
        flags.locales = list
      }
      return flags
    }

    // 1. Subset locales=ja resolves ONLY ['ja'] via real gt@2.16.4 generateSettings
    let pendingSettingsPromise = null
    const jaReport = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: (args, { cwd }) => {
        const flags = extractGtFlags(args)
        expect(flags.config).toBeTruthy()
        expect(flags.config).not.toBe(join(frontend, 'gt.config.json'))
        // Snapshot the subset config contents before finally deletes the temp dir
        const subsetConfig = JSON.parse(readFileSync(flags.config, 'utf-8'))
        expect(subsetConfig.locales).toEqual(['ja'])
        // Also run real gt@2.16.4 generateSettings against the exact temp config file while it exists
        const tempCopy = join(frontend, '.test-subset-ja.json')
        writeFileSync(tempCopy, JSON.stringify(subsetConfig, null, 2))
        pendingSettingsPromise = generateSettings({ ...flags, config: tempCopy }, cwd).finally(() => {
          rmSync(tempCopy, { force: true })
        })
      },
    })
    expect(jaReport.ok, jaReport.errors.join('\n')).toBe(true)
    const jaSettings = await pendingSettingsPromise
    capturedSettings.push(jaSettings)
    expect(jaSettings.locales).toEqual(['ja'])
    expect(readFileSync(join(frontend, 'gt.config.json'), 'utf-8')).toBe(originalGtConfig)

    // 2. Subset locales=tl resolves ONLY ['tl'] with customMapping.tl.code === 'fil'
    let tlSettingsPromise = null
    const tlReport = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'tl',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: (args, { cwd }) => {
        const flags = extractGtFlags(args)
        const subsetConfig = JSON.parse(readFileSync(flags.config, 'utf-8'))
        expect(subsetConfig.locales).toEqual(['tl'])
        const tempCopy = join(frontend, '.test-subset-tl.json')
        writeFileSync(tempCopy, JSON.stringify(subsetConfig, null, 2))
        tlSettingsPromise = generateSettings({ ...flags, config: tempCopy }, cwd).finally(() => {
          rmSync(tempCopy, { force: true })
        })
      },
    })
    expect(tlReport.ok, tlReport.errors.join('\n')).toBe(true)
    const tlSettings = await tlSettingsPromise
    expect(tlSettings.locales).toEqual(['tl'])
    expect(tlSettings.customMapping?.tl?.code).toBe('fil')

    // 3. Unexpected mutation to a non-requested sibling catalog (ko.json) during a ja-only run fails and restores
    const originalKoJson = readFileSync(join(frontend, 'src/locales/ko.json'), 'utf-8')
    const siblingMutateReport = runCatalogSync({
      root: frontend,
      apiRoot: api,
      locales: 'ja',
      dryRun: false,
      env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
      runGt: () => {
        writeFileSync(join(frontend, 'src/locales/ko.json'), JSON.stringify({
          greeting: '[ko-mutated] {{name}}',
          buyButton: '[ko-mutated] Buy',
        }, null, 2))
      },
    })
    expect(siblingMutateReport.ok).toBe(false)
    expect(siblingMutateReport.failedStep).toBe('validation')
    expect(siblingMutateReport.restored).toBe(true)
    expect(siblingMutateReport.errors.some(err => err.includes('Non-requested target catalog') && err.includes('ko.json'))).toBe(true)
    expect(readFileSync(join(frontend, 'src/locales/ko.json'), 'utf-8')).toBe(originalKoJson)
  })

  it('rejects missing or empty values for CLI flags in sync-translations.mjs before invoking runGt', () => {
    const { frontend, api } = createFixtureWorkspace()
    const runGt = vi.fn()

    for (const badArgv of [
      ['--no-dry-run', '--locales'],
      ['--locales', '--force'],
      ['--locales='],
      ['--locales', '   '],
      ['--release-locales'],
      ['--release-locales='],
      ['--source-sha'],
      ['--report-path='],
      ['--approve-locales'],
      ['--approve-locales='],
      ['--approve-locales=ja', '--no-dry-run'],
      ['--approve-locales=ja', '--locales=ja'],
    ]) {
      expect(
        () => runSyncCli({
          argv: badArgv,
          root: frontend,
          apiRoot: api,
          env: { GT_API_KEY: 'gt_key', GT_PROJECT_ID: 'prj_hafapass' },
          runGt,
        }),
        `expected ${badArgv.join(' ')} to fail`,
      ).toThrow()
    }
    expect(runGt).not.toHaveBeenCalled()

    // Omitting --locales completely still defaults to 'all'
    expect(parseSyncCliArgs(['--dry-run=true'], {}).locales).toBe('all')
  })

  it('enforces strict parity independently of gt.config.json locales and files includes', () => {
    // Case A: removing 'ja' from gt.config.json still enforces strict parity when VITE_ENABLED_LOCALES=en,ja
    const ws1 = createFixtureWorkspace({ includeJaDoc: true })
    const cfg1 = JSON.parse(readFileSync(join(ws1.frontend, 'gt.config.json'), 'utf-8'))
    cfg1.locales = cfg1.locales.filter(code => code !== 'ja')
    writeFileSync(join(ws1.frontend, 'gt.config.json'), JSON.stringify(cfg1, null, 2))
    writeFileSync(join(ws1.frontend, 'src/locales/ja.json'), JSON.stringify({ greeting: 'Missing buyButton {{name}}' }, null, 2))

    const removedLocaleParity = verifyCommittedCatalogParity({
      root: ws1.frontend,
      apiRoot: ws1.api,
      env: { VITE_ENABLED_LOCALES: 'en,ja-JP' },
    })
    expect(removedLocaleParity.ok).toBe(false)
    expect(removedLocaleParity.problems.some(err => err.includes('ja.json') && err.includes('missing key buyButton'))).toBe(true)

    // Case B: removing files.json.include and files.yaml.include from gt.config.json still enforces JSON + email YAML
    const ws2 = createFixtureWorkspace({ includeJaDoc: true })
    const cfg2 = JSON.parse(readFileSync(join(ws2.frontend, 'gt.config.json'), 'utf-8'))
    cfg2.files = {}
    writeFileSync(join(ws2.frontend, 'gt.config.json'), JSON.stringify(cfg2, null, 2))
    writeFileSync(join(ws2.api, 'config/email_locales/ja.yml'), 'emails:\n  subject: "壊れた %{wrong}"\n  footer: "ありがとう"\n')

    const removedFilesParity = verifyCommittedCatalogParity({
      root: ws2.frontend,
      apiRoot: ws2.api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(removedFilesParity.ok).toBe(false)
    expect(removedFilesParity.problems.some(err => err.includes('email_locales/ja.yml') && err.includes('changed its %{placeholders}'))).toBe(true)
  })

  it('enforces translation_catalog_manifest.json staleness binding and supports offline --approve-locales re-binding', () => {
    const { frontend, api } = createFixtureWorkspace({ includeJaDoc: true, manifestLocales: [] })

    // (a) English-only bootstrap passes with {"version": 1, "locales": {}}
    const bootstrap = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en' },
    })
    expect(bootstrap.ok, bootstrap.problems.join('\n')).toBe(true)

    // Enabled ja fails when manifest entry is missing
    const unapproved = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(unapproved.ok).toBe(false)
    expect(unapproved.problems.some(err => err.includes("missing approval manifest entry for enabled locale 'ja'"))).toBe(true)

    // (e) Offline --approve-locales=ja validates strict parity and writes manifest hashes (zero GT calls)
    const approval = approveCatalogLocales({ root: frontend, apiRoot: api, locales: 'ja', env: {} })
    expect(approval.ok, approval.errors.join('\n')).toBe(true)
    expect(approval.status).toBe('approved')

    // (b) Enabled ja with matching hashes passes
    const approvedParity = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(approvedParity.ok, approvedParity.problems.join('\n')).toBe(true)

    // (c) Changing English wording with identical placeholders fails frontend parity as stale
    writeFileSync(join(api, 'config/locales/ticket_documents.en.yml'), [
      'en:',
      '  ticket_documents:',
      '    pdf:',
      '      seller_line: "Sold by %{seller}"',
      '    wallet:',
      '      status_change: "Ticket revoked: %@"',
      '',
    ].join('\n'))
    const staleSource = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(staleSource.ok).toBe(false)
    expect(staleSource.problems.some(err => err.includes("locale 'ja' is stale") && err.includes('documents_en_yml'))).toBe(true)

    // Re-approving offline after review re-binds the hashes cleanly
    const reapproval = runSyncCli({ argv: ['--approve-locales=ja'], root: frontend, apiRoot: api, env: {} })
    expect(reapproval.ok, reapproval.errors.join('\n')).toBe(true)
    expect(verifyCommittedCatalogParity({ root: frontend, apiRoot: api, env: { VITE_ENABLED_LOCALES: 'en,ja' } }).ok).toBe(true)

    // (d) Modifying a target catalog without updating the manifest fails parity
    writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
      greeting: '更新 {{name}}',
      buyButton: '購入する',
    }, null, 2))
    const unapprovedTarget = verifyCommittedCatalogParity({
      root: frontend,
      apiRoot: api,
      env: { VITE_ENABLED_LOCALES: 'en,ja' },
    })
    expect(unapprovedTarget.ok).toBe(false)
    expect(unapprovedTarget.problems.some(err => err.includes("locale 'ja' target 'frontend_json' was modified without updating the approval manifest"))).toBe(true)

    // Approving a broken target catalog refuses to update the manifest
    const manifestBeforeBroken = readFileSync(join(api, 'config/translation_catalog_manifest.json'), 'utf-8')
    writeFileSync(join(frontend, 'src/locales/ja.json'), JSON.stringify({
      greeting: '壊れた',
      buyButton: '購入する',
    }, null, 2))
    const rejectedApproval = approveCatalogLocales({ root: frontend, apiRoot: api, locales: 'ja', env: {} })
    expect(rejectedApproval.ok).toBe(false)
    expect(readFileSync(join(api, 'config/translation_catalog_manifest.json'), 'utf-8')).toBe(manifestBeforeBroken)
  })

  it('rejects unknown/empty CLI flags in verify-catalog-parity.mjs and loads .env.production via Vite loadEnv with process.env precedence', () => {
    // Finding #11: unknown flags, bare --locales, empty --locales=, invalid --mode fail with usage error
    expect(parseVerifyParityArgs([])).toEqual({ explicitLocales: [], mode: 'production' })
    expect(parseVerifyParityArgs(['--locales=ja,ko', '--mode', 'staging'])).toEqual({
      explicitLocales: ['ja', 'ko'],
      mode: 'staging',
    })
    for (const badArgv of [
      ['--locale=ja'],
      ['--locales'],
      ['--locales='],
      ['--locales', '--mode', 'production'],
      ['--mode'],
      ['--mode='],
      ['--mode=local'],
      ['ja'],
    ]) {
      expect(() => parseVerifyParityArgs(badArgv), `expected ${badArgv.join(' ')} to fail`).toThrow()
    }

    const verifyScript = resolve(realFrontendRoot, 'scripts/verify-catalog-parity.mjs')
    let badCliExit = 0
    try {
      execFileSync(process.execPath, [verifyScript, '--locale=ja'], { cwd: realFrontendRoot, stdio: 'pipe' })
    } catch (error) {
      badCliExit = error.status
      expect(String(error.stderr)).toContain('Unknown argument: --locale=ja')
    }
    expect(badCliExit).toBe(1)

    // Finding #12: .env.production sets VITE_ENABLED_LOCALES=en,ja; without process.env override it enforces ja parity
    // and fails on missing ticket_documents.ja.yml; with process.env.VITE_ENABLED_LOCALES=en it overrides .env.production.
    const { frontend, api } = createFixtureWorkspace({ includeJaDoc: false, manifestLocales: [] })
    writeFileSync(join(frontend, '.env.production'), 'VITE_ENABLED_LOCALES=en,ja\n', 'utf-8')

    const cleanEnv = { ...process.env }
    delete cleanEnv.VITE_ENABLED_LOCALES
    delete cleanEnv.HAFAPASS_ENABLED_LOCALES
    delete cleanEnv.HAFAPASS_PARITY_ROLLOUT_LOCALES

    const runnerCode = `
      import { runVerifyCatalogParity } from ${JSON.stringify(verifyScript)};
      const res = runVerifyCatalogParity({
        argv: [],
        root: ${JSON.stringify(frontend)},
        apiRoot: ${JSON.stringify(api)},
      });
      process.stdout.write(JSON.stringify(res));
    `

    const fromDotEnvRaw = execFileSync(process.execPath, ['--input-type=module', '-e', runnerCode], {
      cwd: realFrontendRoot,
      env: cleanEnv,
      encoding: 'utf-8',
    })
    const fromDotEnv = JSON.parse(fromDotEnvRaw)
    expect(fromDotEnv.ok).toBe(false)
    expect(fromDotEnv.releaseLocales).toEqual(['ja'])
    expect(fromDotEnv.problems.some(err => err.includes('ticket_documents.ja.yml'))).toBe(true)

    const overriddenRaw = execFileSync(process.execPath, ['--input-type=module', '-e', runnerCode], {
      cwd: realFrontendRoot,
      env: { ...cleanEnv, VITE_ENABLED_LOCALES: 'en' },
      encoding: 'utf-8',
    })
    const overridden = JSON.parse(overriddenRaw)
    expect(overridden.ok, overridden.problems.join('\n')).toBe(true)
    expect(overridden.releaseLocales).toEqual([])
  })
})
