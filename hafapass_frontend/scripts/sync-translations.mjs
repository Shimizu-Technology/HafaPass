// CLI entrypoint for the trusted catalog sync workflow (.github/workflows/sync-translations.yml)
// and offline translation approval manifest updates (--approve-locales).
import { dirname, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath, pathToFileURL } from 'node:url'
import {
  approveCatalogLocales,
  formatSyncMarkdownSummary,
  runCatalogSync,
  writeSyncArtifacts,
} from './sync-translations-lib.mjs'

function parseBool(value, flag) {
  if (value === undefined || value === null || String(value).trim() === '') {
    throw new Error(`Missing or empty boolean value for ${flag}`)
  }
  const lower = String(value).trim().toLowerCase()
  if (lower === 'true' || lower === '1') return true
  if (lower === 'false' || lower === '0') return false
  throw new Error(`Invalid boolean flag value for ${flag}: "${value}"`)
}

export function parseSyncCliArgs(argv, env = process.env) {
  const options = {
    locales: 'all',
    localesProvided: false,
    releaseLocales: '',
    approveLocales: null,
    dryRun: true,
    dryRunExplicit: false,
    rebindLock: false,
    force: false,
    sourceRevision: env.GITHUB_SHA || null,
    summaryPath: env.GITHUB_STEP_SUMMARY || null,
    reportPath: null,
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    const eq = arg.indexOf('=')
    const flag = eq === -1 ? arg : arg.slice(0, eq)

    const requireValue = () => {
      const value = eq === -1 ? argv[++i] : arg.slice(eq + 1)
      if (value === undefined || (eq === -1 && value.startsWith('--')) || String(value).trim() === '') {
        throw new Error(`Missing or empty value for ${flag}`)
      }
      return value
    }

    switch (flag) {
      case '--locales':
        options.locales = requireValue()
        options.localesProvided = true
        break
      case '--release-locales':
        options.releaseLocales = requireValue()
        break
      case '--approve-locales':
        options.approveLocales = requireValue()
        break
      case '--dry-run':
        options.dryRun = eq === -1 ? true : parseBool(arg.slice(eq + 1), flag)
        options.dryRunExplicit = true
        break
      case '--no-dry-run':
        if (eq !== -1) throw new Error(`Flag ${flag} does not accept a value`)
        options.dryRun = false
        options.dryRunExplicit = true
        break
      case '--rebind-lock':
        options.rebindLock = eq === -1 ? true : parseBool(arg.slice(eq + 1), flag)
        break
      case '--force':
        options.force = eq === -1 ? true : parseBool(arg.slice(eq + 1), flag)
        break
      case '--source-sha':
        options.sourceRevision = requireValue()
        break
      case '--summary-path':
        options.summaryPath = requireValue()
        break
      case '--report-path':
        options.reportPath = requireValue()
        break
      default:
        throw new Error(`Unknown argument: ${arg}`)
    }
  }

  if (options.approveLocales !== null) {
    if (options.dryRun === false || options.rebindLock || options.force || options.localesProvided) {
      throw new Error('--approve-locales is strictly offline and cannot be combined with --locales, --no-dry-run, --rebind-lock, or --force')
    }
  }

  return options
}

export function runSyncCli({
  argv = process.argv.slice(2),
  root = resolve(dirname(fileURLToPath(import.meta.url)), '..'),
  apiRoot = resolve(root, '../hafapass_api'),
  env = process.env,
  runGt,
} = {}) {
  const options = parseSyncCliArgs(argv, env)
  const report = options.approveLocales !== null
    ? approveCatalogLocales({
        root,
        apiRoot,
        locales: options.approveLocales,
        sourceRevision: options.sourceRevision,
        env,
      })
    : runCatalogSync({
        root,
        apiRoot,
        locales: options.locales,
        releaseLocales: options.releaseLocales,
        dryRun: options.dryRun,
        rebindLock: options.rebindLock,
        force: options.force,
        sourceRevision: options.sourceRevision,
        env,
        ...(runGt ? { runGt } : {}),
      })
  writeSyncArtifacts(report, {
    summaryPath: options.summaryPath,
    reportPath: options.reportPath,
  })
  return report
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const report = runSyncCli()
    if (!report.ok) {
      console.error(formatSyncMarkdownSummary(report))
      process.exit(1)
    }
    console.info(formatSyncMarkdownSummary(report))
  } catch (error) {
    console.error(`Translation sync error: ${error.message}`)
    process.exit(1)
  }
}
