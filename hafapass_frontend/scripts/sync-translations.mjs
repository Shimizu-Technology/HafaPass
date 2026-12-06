// CLI entrypoint for the trusted catalog sync workflow (.github/workflows/sync-translations.yml).
import { dirname, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'
import {
  formatSyncMarkdownSummary,
  runCatalogSync,
  writeSyncArtifacts,
} from './sync-translations-lib.mjs'

function parseBool(value, fallback = false) {
  if (value === undefined || value === null || value === '') return fallback
  const lower = String(value).trim().toLowerCase()
  if (lower === 'true' || lower === '1') return true
  if (lower === 'false' || lower === '0') return false
  throw new Error(`Invalid boolean flag value: "${value}"`)
}

function parseArgs(argv) {
  const options = {
    locales: 'all',
    releaseLocales: '',
    dryRun: true,
    rebindLock: false,
    force: false,
    sourceRevision: process.env.GITHUB_SHA || null,
    summaryPath: process.env.GITHUB_STEP_SUMMARY || null,
    reportPath: null,
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    const eq = arg.indexOf('=')
    const flag = eq === -1 ? arg : arg.slice(0, eq)
    const nextValue = () => (eq === -1 ? argv[++i] : arg.slice(eq + 1))

    switch (flag) {
      case '--locales':
        options.locales = nextValue()
        break
      case '--release-locales':
        options.releaseLocales = nextValue()
        break
      case '--dry-run':
        options.dryRun = eq === -1 ? true : parseBool(arg.slice(eq + 1), true)
        break
      case '--no-dry-run':
        options.dryRun = false
        break
      case '--rebind-lock':
        options.rebindLock = eq === -1 ? true : parseBool(arg.slice(eq + 1), false)
        break
      case '--force':
        options.force = eq === -1 ? true : parseBool(arg.slice(eq + 1), false)
        break
      case '--source-sha':
        options.sourceRevision = nextValue()
        break
      case '--summary-path':
        options.summaryPath = nextValue()
        break
      case '--report-path':
        options.reportPath = nextValue()
        break
      default:
        throw new Error(`Unknown argument: ${arg}`)
    }
  }

  return options
}

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
try {
  const options = parseArgs(process.argv.slice(2))
  const report = runCatalogSync({
    root,
    locales: options.locales,
    releaseLocales: options.releaseLocales,
    dryRun: options.dryRun,
    rebindLock: options.rebindLock,
    force: options.force,
    sourceRevision: options.sourceRevision,
    env: process.env,
  })
  writeSyncArtifacts(report, {
    summaryPath: options.summaryPath,
    reportPath: options.reportPath,
  })

  if (!report.ok) {
    console.error(formatSyncMarkdownSummary(report))
    process.exit(1)
  }
  console.info(formatSyncMarkdownSummary(report))
} catch (error) {
  console.error(`Translation sync error: ${error.message}`)
  process.exit(1)
}
