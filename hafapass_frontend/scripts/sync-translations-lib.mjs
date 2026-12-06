// Trusted catalog sync and offline-testable gt-lock.json rebind orchestrator.
// Runs explicit payload hygiene checks before any General Translation CLI
// invocation, snapshots all target files + English source files + gt-lock.json
// + gt.config.json, verifies English source immutability via SHA-256 hashes,
// validates generated JSON/YAML/lockfile output with T3's strict parser,
// enforces release-locale completeness (including ticket_documents.*.yml), and
// restores every snapshotted file atomically on any failure.
import { execFileSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import {
  MANIFEST_RELATIVE_PATH,
  SUPPORTED_TARGET_LOCALES,
  TRANSLATE_TIMEOUT_MS,
  computeLocaleManifestEntry,
  flattenLeafStrings,
  normalizeLocaleCode,
  readCatalogManifest,
  restore,
  sha256File,
  snapshot,
  translationTargets,
  validate,
  verifyCommittedCatalogParity,
  writeCatalogManifest,
} from './translate-safe-lib.mjs'

export const DEFAULT_RETRY_OWNER = '@leonshimizu (release lead)'

const SECRET_PATTERNS = [
  { label: 'Stripe key', regex: /\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{16,}\b/g },
  { label: 'AWS access key', regex: /\bAKIA[0-9A-Z]{16}\b/g },
  { label: 'GitHub token', regex: /\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b/g },
  { label: 'General Translation API key', regex: /\bgt_[A-Za-z0-9_-]{16,}\b/g },
  { label: 'Private key block', regex: /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/g },
  { label: 'Bearer token', regex: /\bBearer\s+[A-Za-z0-9._-]{20,}\b/g },
]

const EMAIL_PATTERN = /\b[A-Za-z0-9._%+-]+@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b/g
const ALLOWED_EMAIL_DOMAINS = new Set([
  'example.com',
  'example.org',
  'example.invalid',
  'shimizu-technology.com',
  'hafapass.com',
])
const REQUIRED_CONFIG_LOCALES = [...SUPPORTED_TARGET_LOCALES]

function scanContentForHygiene(filePath, content, problems) {
  for (const { label, regex } of SECRET_PATTERNS) {
    regex.lastIndex = 0
    if (regex.test(content)) {
      problems.push(`payload hygiene: ${filePath} contains potential ${label}`)
    }
  }
  EMAIL_PATTERN.lastIndex = 0
  for (const match of content.matchAll(EMAIL_PATTERN)) {
    const domain = match[1].toLowerCase()
    if (!ALLOWED_EMAIL_DOMAINS.has(domain)) {
      problems.push(`payload hygiene: ${filePath} contains non-placeholder email domain "@${domain}"`)
    }
  }
}

function collectEnglishSourcePaths({ root, apiRoot, targets }) {
  const candidates = new Set([
    resolve(root, 'src/locales/en.json'),
    resolve(root, 'src/locales/en.metadata.json'),
    resolve(apiRoot, 'config/email_locales/en.yml'),
    resolve(apiRoot, 'config/email_locales/en.metadata.yml'),
    resolve(apiRoot, 'config/locales/ticket_documents.en.yml'),
    ...targets.files
      .filter(file => file.kind !== 'lock' && file.sourcePath)
      .map(file => resolve(file.sourcePath)),
  ])
  const receiptDatesPath = resolve(apiRoot, 'config/locales/receipt_dates.yml')
  if (existsSync(receiptDatesPath)) {
    candidates.add(receiptDatesPath)
  }
  return [...candidates]
}

function flattenMetadataContexts(value, prefix = '', out = {}) {
  if (value && typeof value === 'object' && !Array.isArray(value)) {
    const keys = Object.keys(value)
    if (keys.includes('context') && keys.every(key => ['context', 'd', 'description', 'c'].includes(key))) {
      out[prefix] = value.context
      return out
    }
    for (const [key, child] of Object.entries(value)) {
      flattenMetadataContexts(child, prefix ? `${prefix}.${key}` : key, out)
    }
  }
  return out
}

function readLockBranchId(lockPath) {
  if (!existsSync(lockPath)) return null
  try {
    const parsed = JSON.parse(readFileSync(lockPath, 'utf-8'))
    return typeof parsed?.branchId === 'string' && parsed.branchId.trim() !== '' ? parsed.branchId.trim() : null
  } catch {
    return null
  }
}

function sanitizeErrorText(text, env = {}) {
  let output = String(text || '')
  for (const key of ['GT_API_KEY', 'GT_PROJECT_ID', 'GITHUB_TOKEN', 'GH_TOKEN', 'TRANSLATIONS_SYNC_TOKEN']) {
    const secret = env[key]
    if (typeof secret === 'string' && secret.trim().length >= 4) {
      output = output.split(secret).join(`[REDACTED:${key}]`)
    }
  }
  return output
}

export function checkPayloadHygiene({
  root,
  apiRoot = resolve(root, '../hafapass_api'),
} = {}) {
  const problems = []
  let targets
  try {
    targets = translationTargets(root)
  } catch (error) {
    return { ok: false, problems: [`gt.config.json unreadable: ${error.message}`], scannedFiles: [] }
  }

  if (targets.defaultLocale !== 'en') {
    problems.push(`gt.config.json: defaultLocale must be "en" (got "${targets.defaultLocale}")`)
  }
  for (const locale of REQUIRED_CONFIG_LOCALES) {
    if (!targets.locales.includes(locale)) {
      problems.push(`gt.config.json: missing required target locale "${locale}"`)
    }
  }
  if (targets.customMapping?.tl?.code !== 'fil') {
    problems.push('gt.config.json: customMapping.tl.code must be "fil"')
  }

  const requiredEnglishFiles = [
    resolve(root, 'src/locales/en.json'),
    resolve(root, 'src/locales/en.metadata.json'),
    resolve(apiRoot, 'config/email_locales/en.yml'),
    resolve(apiRoot, 'config/email_locales/en.metadata.yml'),
    resolve(apiRoot, 'config/locales/ticket_documents.en.yml'),
  ]

  // Pinned gt@2.16.4 enables --save-local by default (collectUserEditDiffs.js),
  // which can upload existing translated target catalogs as diffs/localContent.
  // Scan ALL existing translated target catalogs alongside English sources before GT runs.
  const targetCatalogFiles = new Set([
    ...targets.files.filter(file => file.kind !== 'lock').map(file => resolve(file.path)),
    ...SUPPORTED_TARGET_LOCALES.flatMap(locale => [
      resolve(root, `src/locales/${locale}.json`),
      resolve(apiRoot, `config/email_locales/${locale}.yml`),
      resolve(apiRoot, `config/locales/ticket_documents.${locale}.yml`),
    ]),
  ])

  const scannedFiles = []
  const scannedSet = new Set()
  for (const filePath of requiredEnglishFiles) {
    if (!existsSync(filePath)) {
      problems.push(`payload hygiene: missing English source/sidecar file ${filePath}`)
      continue
    }
    scannedSet.add(filePath)
    scannedFiles.push(filePath)
    scanContentForHygiene(filePath, readFileSync(filePath, 'utf-8'), problems)
  }

  for (const filePath of targetCatalogFiles) {
    if (scannedSet.has(filePath) || !existsSync(filePath)) continue
    scannedSet.add(filePath)
    scannedFiles.push(filePath)
    scanContentForHygiene(filePath, readFileSync(filePath, 'utf-8'), problems)
  }

  const enJsonPath = resolve(root, 'src/locales/en.json')
  const enMetadataPath = resolve(root, 'src/locales/en.metadata.json')
  if (existsSync(enJsonPath) && existsSync(enMetadataPath)) {
    try {
      const enJson = JSON.parse(readFileSync(enJsonPath, 'utf-8'))
      const metadata = JSON.parse(readFileSync(enMetadataPath, 'utf-8'))
      const enLeaves = flattenLeafStrings(enJson)
      const contexts = flattenMetadataContexts(metadata)
      for (const [key, ctx] of Object.entries(contexts)) {
        if (!(key in enLeaves)) {
          problems.push(`payload hygiene: ${enMetadataPath} has orphan metadata key "${key}"`)
        }
        if (
          /Buyer-facing .+ (?:interface|page|copy) on HåfaPass/.test(ctx)
          || /HåfaPass sells tickets to local events on Guam:/.test(ctx)
          || /Buyer-facing HåfaPass interface\. State only what is known\./.test(ctx)
          || /Public HåfaPass .+ page on Guam\. Events are local gatherings/.test(ctx)
        ) {
          problems.push(`payload hygiene: ${enMetadataPath} has repeated boilerplate context at "${key}"`)
        }
      }
    } catch (error) {
      problems.push(`payload hygiene: failed to parse English JSON/metadata (${error.message})`)
    }
  }

  return {
    ok: problems.length === 0,
    problems,
    scannedFiles,
  }
}

export function resolveSyncLocales(rawLocales, configuredLocales) {
  if (rawLocales === undefined) {
    return [...configuredLocales]
  }
  const raw = Array.isArray(rawLocales)
    ? rawLocales.join(',')
    : String(rawLocales ?? '').trim()

  if (!raw) {
    throw new Error('At least one target locale (or "all") must be specified.')
  }
  if (raw.toLowerCase() === 'all') {
    return [...configuredLocales]
  }

  const requested = []
  const seen = new Set()
  for (const token of raw.split(',').map(item => item.trim()).filter(Boolean)) {
    const normalized = normalizeLocaleCode(token)
    if (!normalized || normalized === 'en' || !configuredLocales.includes(normalized)) {
      throw new Error(`Unsupported sync locale "${token}". Allowed: ${configuredLocales.join(', ')} or "all".`)
    }
    if (!seen.has(normalized)) {
      seen.add(normalized)
      requested.push(normalized)
    }
  }
  if (requested.length === 0) {
    throw new Error('At least one target locale (or "all") must be specified.')
  }
  return requested
}

export function resolveReleaseLocales(rawReleaseLocales, configuredLocales) {
  const tokens = (Array.isArray(rawReleaseLocales)
    ? rawReleaseLocales
    : String(rawReleaseLocales ?? '').split(',')
  ).map(item => String(item ?? '').trim()).filter(Boolean)

  const resolved = []
  const seen = new Set()
  for (const token of tokens) {
    const normalized = normalizeLocaleCode(token)
    if (!normalized || (normalized !== 'en' && !configuredLocales.includes(normalized))) {
      throw new Error(`Unsupported release locale "${token}". Allowed: ${configuredLocales.join(', ')}.`)
    }
    if (normalized === 'en' || seen.has(normalized)) continue
    seen.add(normalized)
    resolved.push(normalized)
  }
  return resolved
}

export function buildSubsetGtConfig(config, requestedLocales) {
  return {
    ...config,
    locales: [...requestedLocales],
  }
}

export function buildGtArgs({
  requestedLocales,
  configuredLocales,
  rebindLock = false,
  force = false,
  configPath = null,
}) {
  const isSubset = configuredLocales.some(locale => !requestedLocales.includes(locale))
  if (rebindLock && isSubset) {
    throw new Error(
      `rebind_lock requires all configured locales (${configuredLocales.join(', ')}); `
      + `cannot rebind gt-lock.json with a partial subset (${requestedLocales.join(', ')}).`,
    )
  }
  const args = ['gt', 'translate', '--omit-config-ids']
  if (isSubset) {
    if (configPath) {
      args.push('--config', configPath)
    }
    args.push('--locales', ...requestedLocales)
  }
  if (rebindLock) {
    // Rebind resets gt-lock.json and regenerates cleanly against the dedicated
    // HåfaPass GT project without uploading stale Marianas Open local files.
    args.push('--no-save-local', '--force')
  } else if (force) {
    args.push('--force')
  }
  return args
}

function validateGeneratedTargets({ targets, requestedLocales }) {
  const filteredTargets = {
    ...targets,
    locales: requestedLocales,
    files: targets.files.filter(file => file.kind === 'lock' || requestedLocales.includes(file.locale)),
  }
  return validate(filteredTargets)
}

export function formatSyncMarkdownSummary(report) {
  const lines = [
    `## Translation Catalog Sync (${report.status.toUpperCase()})`,
    '',
    `- **Source revision:** \`${report.sourceRevision || 'unknown'}\``,
    `- **Requested locales:** ${report.requestedLocales.join(', ')}`,
    `- **Release-gated locales:** ${report.releaseLocales.length > 0 ? report.releaseLocales.join(', ') : 'none (bootstrap)'}`,
    `- **Mode:** dry_run=${report.dryRun}, rebind_lock=${report.rebindLock}, force=${report.force}`,
    `- **GT command:** \`${report.gtArgs.length > 0 ? `npx ${report.gtArgs.join(' ')}` : 'not executed'}\``,
  ]

  if (report.rebindLock) {
    lines.push(`- **Lock branchId:** \`${report.previousBranchId || 'none'}\` -> \`${report.newBranchId || 'unchanged'}\``)
  }

  if (report.restored) {
    lines.push('- **Rollback:** All snapshotted catalog files, English sources, and `gt-lock.json` were restored atomically.')
  }

  if (report.status === 'failed') {
    lines.push('')
    lines.push(`### Failure (${report.failedStep})`)
    for (const err of report.errors) {
      lines.push(`- ${err}`)
    }
    lines.push('')
    lines.push('### Retry Ownership')
    lines.push(`- **Owner:** ${report.retryOwner}`)
    lines.push(`- **Next step:** ${report.retryAction}`)
  }

  return `${lines.join('\n')}\n`
}

function defaultRunGt(args, { cwd, env, timeout }) {
  execFileSync('npx', args, {
    cwd,
    env,
    timeout,
    stdio: 'inherit',
  })
}

export function runCatalogSync({
  root,
  apiRoot = resolve(root, '../hafapass_api'),
  locales = 'all',
  releaseLocales = [],
  dryRun = true,
  rebindLock = false,
  force = false,
  sourceRevision = null,
  env = process.env,
  runGt = defaultRunGt,
  timeout = TRANSLATE_TIMEOUT_MS,
  retryOwner = DEFAULT_RETRY_OWNER,
} = {}) {
  const targets = translationTargets(root)
  const requestedLocales = resolveSyncLocales(locales, targets.locales)
  const effectiveReleaseLocales = resolveReleaseLocales(releaseLocales, targets.locales)

  const lockPath = resolve(root, 'gt-lock.json')
  const previousBranchId = readLockBranchId(lockPath)
  const isPartialSubset = targets.locales.some(locale => !requestedLocales.includes(locale))
  const gtArgs = rebindLock && isPartialSubset
    ? []
    : buildGtArgs({
        requestedLocales,
        configuredLocales: targets.locales,
        rebindLock,
        force,
      })

  const makeFailure = ({ failedStep, errors, restored = false, newBranchId = null }) => {
    const retryAction = failedStep === 'hygiene'
      ? 'Remove secrets, personal emails, or metadata hygiene issues from English source files, then re-run Sync Translations.'
      : failedStep === 'credentials'
        ? 'Confirm GT_API_KEY and GT_PROJECT_ID repository secrets are provisioned for the dedicated HåfaPass GT project, then re-run.'
        : failedStep === 'rebind_check'
          ? 'Run rebind_lock=true with locales=all and verify GT_PROJECT_ID targets the dedicated HåfaPass GT project (new branchId).'
          : 'Inspect GT quota/errors or strict parity diagnostics above, resolve root cause, and re-run Sync Translations from main.'
    return {
      ok: false,
      status: 'failed',
      failedStep,
      sourceRevision,
      requestedLocales,
      releaseLocales: effectiveReleaseLocales,
      dryRun,
      rebindLock,
      force,
      gtArgs,
      previousBranchId,
      newBranchId,
      restored,
      errors: errors.map(err => sanitizeErrorText(err, env)),
      retryOwner,
      retryAction,
    }
  }

  // Reject partial locale subsets on lock rebind so gt-lock.json is never rewritten with partial targets.
  if (rebindLock && isPartialSubset) {
    return makeFailure({
      failedStep: 'rebind_check',
      errors: [
        `rebind_lock requires all configured locales (${targets.locales.join(', ')}); `
        + `cannot rebind gt-lock.json with a partial subset (${requestedLocales.join(', ')}).`,
      ],
    })
  }

  // Step 1: Payload hygiene gate ALWAYS runs before any GT invocation.
  const hygiene = checkPayloadHygiene({ root, apiRoot })
  if (!hygiene.ok) {
    return makeFailure({ failedStep: 'hygiene', errors: hygiene.problems })
  }

  // Step 2: Dry-run mode performs zero GT calls and zero disk writes.
  if (dryRun) {
    const parity = verifyCommittedCatalogParity({
      root,
      apiRoot,
      env,
      explicitLocales: effectiveReleaseLocales,
    })
    if (!parity.ok) {
      return makeFailure({ failedStep: 'validation', errors: parity.problems })
    }
    return {
      ok: true,
      status: 'dry-run',
      sourceRevision,
      requestedLocales,
      releaseLocales: parity.releaseLocales,
      dryRun: true,
      rebindLock,
      force,
      gtArgs,
      previousBranchId,
      newBranchId: previousBranchId,
      restored: false,
      errors: [],
      retryOwner,
      retryAction: null,
    }
  }

  // Step 3: Live / stubbed GT execution requires credentials.
  if (!env.GT_API_KEY || !env.GT_PROJECT_ID) {
    return makeFailure({
      failedStep: 'credentials',
      errors: ['GT_API_KEY and GT_PROJECT_ID must both be set when dry_run=false.'],
    })
  }

  const englishSourcePaths = collectEnglishSourcePaths({ root, apiRoot, targets })
  const englishHashesBefore = new Map(englishSourcePaths.map(filePath => [filePath, sha256File(filePath)]))
  const gtConfigPath = resolve(root, 'gt.config.json')
  const gtConfigHashBefore = sha256File(gtConfigPath)
  const nonRequestedTargetPaths = [
    ...new Set(
      targets.files
        .filter(file => file.kind !== 'lock' && !requestedLocales.includes(file.locale))
        .map(file => resolve(file.path)),
    ),
  ]
  const nonRequestedHashesBefore = new Map(
    nonRequestedTargetPaths.map(filePath => [filePath, sha256File(filePath)]),
  )
  const manifestPath = resolve(apiRoot, MANIFEST_RELATIVE_PATH)
  const snapshotPaths = [
    ...new Set([
      gtConfigPath,
      manifestPath,
      ...englishSourcePaths,
      ...targets.files.map(file => file.path),
    ]),
  ]
  const saved = snapshot(snapshotPaths)

  let subsetConfigDir = null
  let effectiveGtArgs = gtArgs
  try {
    if (isPartialSubset) {
      const rawGtConfig = JSON.parse(readFileSync(gtConfigPath, 'utf-8'))
      subsetConfigDir = mkdtempSync(join(tmpdir(), 'hafapass-gt-subset-'))
      const subsetConfigPath = join(subsetConfigDir, 'gt.config.json')
      writeFileSync(
        subsetConfigPath,
        `${JSON.stringify(buildSubsetGtConfig(rawGtConfig, requestedLocales), null, 2)}\n`,
        'utf-8',
      )
      effectiveGtArgs = buildGtArgs({
        requestedLocales,
        configuredLocales: targets.locales,
        rebindLock,
        force,
        configPath: subsetConfigPath,
      })
    }

    if (rebindLock && existsSync(lockPath)) {
      rmSync(lockPath, { force: true })
    }

    runGt(effectiveGtArgs, { cwd: root, env, timeout })

    // Verify GT did not mutate or delete any English source file, gt.config.json,
    // or any non-requested sibling target catalog.
    const unexpectedMutations = []
    if (sha256File(gtConfigPath) !== gtConfigHashBefore) {
      unexpectedMutations.push(`gt.config.json was unexpectedly mutated by GT: ${gtConfigPath}`)
    }
    for (const [filePath, beforeHash] of englishHashesBefore) {
      if (sha256File(filePath) !== beforeHash) {
        unexpectedMutations.push(`English source file was unexpectedly mutated by GT: ${filePath}`)
      }
    }
    for (const [filePath, beforeHash] of nonRequestedHashesBefore) {
      if (sha256File(filePath) !== beforeHash) {
        unexpectedMutations.push(`Non-requested target catalog was unexpectedly mutated by GT: ${filePath}`)
      }
    }
    if (unexpectedMutations.length > 0) {
      restore(saved)
      return makeFailure({
        failedStep: 'validation',
        errors: unexpectedMutations,
        restored: true,
        newBranchId: readLockBranchId(lockPath),
      })
    }

    const newBranchId = readLockBranchId(lockPath)
    if (rebindLock) {
      if (!newBranchId) {
        restore(saved)
        return makeFailure({
          failedStep: 'rebind_check',
          errors: ['gt-lock.json rebind did not produce a valid branchId'],
          restored: true,
          newBranchId,
        })
      }
      if (previousBranchId && newBranchId === previousBranchId) {
        restore(saved)
        return makeFailure({
          failedStep: 'rebind_check',
          errors: [`gt-lock.json rebind kept previous branchId "${previousBranchId}"; verify GT_PROJECT_ID targets the dedicated HåfaPass project`],
          restored: true,
          newBranchId,
        })
      }
    }

    const generatedProblems = rebindLock
      ? validate(targets)
      : validateGeneratedTargets({ targets, requestedLocales })
    if (generatedProblems.length > 0) {
      restore(saved)
      return makeFailure({
        failedStep: 'validation',
        errors: generatedProblems,
        restored: true,
        newBranchId,
      })
    }

    // Update translation_catalog_manifest.json for the freshly synced locales before
    // enforcing complete release-locale parity (restored atomically if parity fails).
    const existingManifest = readCatalogManifest(apiRoot)
    if (existingManifest.error) {
      restore(saved)
      return makeFailure({
        failedStep: 'validation',
        errors: [existingManifest.error],
        restored: true,
        newBranchId,
      })
    }
    const updatedManifest = {
      version: 1,
      locales: { ...(existingManifest.data?.locales || {}) },
    }
    for (const locale of requestedLocales) {
      updatedManifest.locales[locale] = computeLocaleManifestEntry({ root, apiRoot, locale })
    }
    writeCatalogManifest(apiRoot, updatedManifest)

    // Also verify complete release-locale parity across JSON + email YAML + ticket_documents.*.yml + manifest.
    const parity = verifyCommittedCatalogParity({
      root,
      apiRoot,
      env,
      explicitLocales: effectiveReleaseLocales,
    })
    if (!parity.ok) {
      restore(saved)
      return makeFailure({
        failedStep: 'validation',
        errors: parity.problems,
        restored: true,
        newBranchId,
      })
    }

    return {
      ok: true,
      status: rebindLock ? 'rebound' : 'synced',
      sourceRevision,
      requestedLocales,
      releaseLocales: parity.releaseLocales,
      dryRun: false,
      rebindLock,
      force,
      gtArgs: effectiveGtArgs,
      previousBranchId,
      newBranchId,
      restored: false,
      errors: [],
      retryOwner,
      retryAction: null,
    }
  } catch (error) {
    restore(saved)
    return makeFailure({
      failedStep: 'gt_translate',
      errors: [error?.message || String(error)],
      restored: true,
    })
  } finally {
    if (subsetConfigDir) {
      rmSync(subsetConfigDir, { recursive: true, force: true })
    }
  }
}

export function approveCatalogLocales({
  root,
  apiRoot = resolve(root, '../hafapass_api'),
  locales,
  sourceRevision = null,
  env = process.env,
  retryOwner = DEFAULT_RETRY_OWNER,
} = {}) {
  const approvedLocales = resolveSyncLocales(locales, SUPPORTED_TARGET_LOCALES)
  const makeFailure = ({ failedStep, errors, restored = false }) => ({
    ok: false,
    status: 'failed',
    failedStep,
    sourceRevision,
    requestedLocales: approvedLocales,
    releaseLocales: approvedLocales,
    dryRun: true,
    rebindLock: false,
    force: false,
    gtArgs: [],
    previousBranchId: null,
    newBranchId: null,
    restored,
    errors: errors.map(err => sanitizeErrorText(err, env)),
    retryOwner,
    retryAction: 'Resolve the hygiene or strict parity errors above, then re-run --approve-locales offline.',
  })

  const hygiene = checkPayloadHygiene({ root, apiRoot })
  if (!hygiene.ok) {
    return makeFailure({ failedStep: 'hygiene', errors: hygiene.problems })
  }

  const strictParity = verifyCommittedCatalogParity({
    root,
    apiRoot,
    env: {},
    baseLocales: [],
    explicitLocales: approvedLocales,
    skipManifestCheck: true,
  })
  if (!strictParity.ok) {
    return makeFailure({ failedStep: 'validation', errors: strictParity.problems })
  }

  const existingManifest = readCatalogManifest(apiRoot)
  if (existingManifest.error) {
    return makeFailure({ failedStep: 'validation', errors: [existingManifest.error] })
  }

  const manifestPath = resolve(apiRoot, MANIFEST_RELATIVE_PATH)
  const saved = snapshot([manifestPath])
  try {
    const updatedManifest = {
      version: 1,
      locales: { ...(existingManifest.data?.locales || {}) },
    }
    for (const locale of approvedLocales) {
      updatedManifest.locales[locale] = computeLocaleManifestEntry({ root, apiRoot, locale })
    }
    writeCatalogManifest(apiRoot, updatedManifest)

    const verified = verifyCommittedCatalogParity({
      root,
      apiRoot,
      env: {},
      baseLocales: [],
      explicitLocales: approvedLocales,
    })
    if (!verified.ok) {
      restore(saved)
      return makeFailure({ failedStep: 'validation', errors: verified.problems, restored: true })
    }

    return {
      ok: true,
      status: 'approved',
      sourceRevision,
      requestedLocales: approvedLocales,
      releaseLocales: approvedLocales,
      dryRun: true,
      rebindLock: false,
      force: false,
      gtArgs: [],
      previousBranchId: null,
      newBranchId: null,
      restored: false,
      errors: [],
      retryOwner,
      retryAction: null,
      manifestPath,
    }
  } catch (error) {
    restore(saved)
    return makeFailure({ failedStep: 'validation', errors: [error?.message || String(error)], restored: true })
  }
}

export function writeSyncArtifacts(report, { summaryPath, reportPath } = {}) {
  if (reportPath) {
    writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, 'utf-8')
  }
  if (summaryPath) {
    writeFileSync(summaryPath, formatSyncMarkdownSummary(report), { encoding: 'utf-8', flag: 'a' })
  }
}
