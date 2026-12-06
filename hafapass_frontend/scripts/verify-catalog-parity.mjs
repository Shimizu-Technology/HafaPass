// Offline strict parity verification for committed frontend JSON, Rails email
// YAML, and Rails ticket_documents.*.yml catalogs. Never calls General
// Translation and never mutates files on disk.
import { dirname, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'
import { verifyCommittedCatalogParity } from './translate-safe-lib.mjs'

function parseExplicitLocales(argv) {
  const locales = []
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--locales' && argv[i + 1]) {
      locales.push(...argv[i + 1].split(','))
      i += 1
    } else if (arg.startsWith('--locales=')) {
      locales.push(...arg.slice('--locales='.length).split(','))
    }
  }
  return locales.map(item => item.trim()).filter(Boolean)
}

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const explicitLocales = parseExplicitLocales(process.argv.slice(2))
const result = verifyCommittedCatalogParity({ root, env: process.env, explicitLocales })

if (!result.ok) {
  console.error(`Translation catalog parity failed (${result.problems.length} issue(s)):`)
  for (const problem of result.problems) {
    console.error(`- ${problem}`)
  }
  process.exit(1)
}

const summary = result.releaseLocales.length > 0 ? result.releaseLocales.join(', ') : 'en-only (bootstrap)'
console.info(`Translation catalog parity passed (strict release locales: ${summary}).`)
