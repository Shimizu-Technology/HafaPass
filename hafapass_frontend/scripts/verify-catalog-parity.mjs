// Offline strict parity verification for committed frontend JSON, Rails email
// YAML, Rails ticket_documents.*.yml catalogs, and approval manifest hashes.
// Never calls General Translation and never mutates files on disk.
import { dirname, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { loadEnv } from 'vite'
import { verifyCommittedCatalogParity } from './translate-safe-lib.mjs'

export function parseVerifyParityArgs(argv) {
  const explicitLocales = []
  let mode = 'production'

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
      case '--locales': {
        const raw = requireValue()
        const tokens = raw.split(',').map(item => item.trim()).filter(Boolean)
        if (tokens.length === 0) {
          throw new Error('Missing or empty value for --locales')
        }
        explicitLocales.push(...tokens)
        break
      }
      case '--mode': {
        const nextMode = requireValue().trim()
        if (nextMode === 'local') {
          throw new Error('Invalid --mode value: "local" is reserved by Vite')
        }
        mode = nextMode
        break
      }
      default:
        throw new Error(`Unknown argument: ${arg} (supported: --locales <list>, --mode <mode>)`)
    }
  }

  return { explicitLocales, mode }
}

export function resolveParityEnv({ root, mode = 'production', processEnv = process.env } = {}) {
  const loadedFromVite = loadEnv(mode, root, '')
  return { ...loadedFromVite, ...processEnv }
}

export function runVerifyCatalogParity({
  argv = process.argv.slice(2),
  root = resolve(dirname(fileURLToPath(import.meta.url)), '..'),
  apiRoot = resolve(root, '../hafapass_api'),
  processEnv = process.env,
} = {}) {
  const { explicitLocales, mode } = parseVerifyParityArgs(argv)
  const effectiveEnv = resolveParityEnv({ root, mode, processEnv })
  return verifyCommittedCatalogParity({ root, apiRoot, env: effectiveEnv, explicitLocales })
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const result = runVerifyCatalogParity()
    if (!result.ok) {
      console.error(`Translation catalog parity failed (${result.problems.length} issue(s)):`)
      for (const problem of result.problems) {
        console.error(`- ${problem}`)
      }
      process.exit(1)
    }

    const summary = result.releaseLocales.length > 0 ? result.releaseLocales.join(', ') : 'en-only (bootstrap)'
    console.info(`Translation catalog parity passed (strict release locales: ${summary}).`)
  } catch (error) {
    console.error(`Translation catalog parity usage error: ${error.message}`)
    process.exit(1)
  }
}
