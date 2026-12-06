// @vitest-environment node
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { documentYamlProblems, jsonProblems, translateSafely, translationTargets, yamlProblems } from '../../scripts/translate-safe-lib.mjs'

const englishYaml = [
  'emails:',
  '  hi: "Hi %{name}"',
  '  event_line: "Event: %{event}"',
  '  formats:',
  '    month_names:',
  '      - January',
  '      - February',
  '',
].join('\n')

const validKoreanYaml = [
  'emails:',
  '  hi: "안녕 %{name}"',
  '  event_line: "행사: %{event}"',
  '  formats:',
  '    month_names:',
  '      - 1월',
  '      - 2월',
  '',
].join('\n')

function makeValidLock(config, overrides = {}) {
  const defaultLocale = config.defaultLocale || 'en'
  const locales = config.locales || []
  const patterns = [
    ...(config.files?.json?.include || []),
    ...(config.files?.yaml?.include || []),
  ]
  const entries = patterns.map((pattern, index) => {
    const translations = {}
    for (const locale of locales) {
      translations[locale] = {
        updatedAt: '2026-12-05T00:00:00.000Z',
        fileName: pattern.replaceAll('[locale]', locale),
        postProcessHash: `hash-${index}-${locale}`,
      }
    }
    return {
      fileId: `file-${index}`,
      versionId: `ver-${index}`,
      fileName: pattern.replaceAll('[locale]', defaultLocale),
      translations,
    }
  })
  return JSON.stringify({ version: 2, branchId: 'brc_test_branch', entries, ...overrides })
}

const tempRoots = []

afterEach(() => {
  while (tempRoots.length > 0) {
    rmSync(tempRoots.pop(), { recursive: true, force: true })
  }
})

function project(overrides = {}) {
  const root = mkdtempSync(join(tmpdir(), 'hp-translate-'))
  tempRoots.push(root)
  mkdirSync(join(root, 'src/locales'), { recursive: true })
  mkdirSync(join(root, 'api'), { recursive: true })
  const config = overrides.config || {
    defaultLocale: 'en',
    locales: ['ko'],
    files: {
      json: { include: ['src/locales/[locale].json'] },
      yaml: { include: ['api/[locale].yml'] },
    },
  }
  writeFileSync(join(root, 'gt.config.json'), JSON.stringify(config))
  writeFileSync(
    join(root, 'src/locales/en.json'),
    JSON.stringify(overrides.enJson || {
      greet: 'Hi {{name}}',
      plain: 'Events',
      terms: 'Accept <buyerTerms>Terms</buyerTerms>',
    }),
  )
  writeFileSync(
    join(root, 'src/locales/ko.json'),
    JSON.stringify(overrides.koJson || {
      greet: '안녕 {{name}}',
      plain: '이벤트',
      terms: '<buyerTerms>약관</buyerTerms> 동의',
    }),
  )
  writeFileSync(join(root, 'api/en.yml'), overrides.enYaml ?? englishYaml)
  writeFileSync(join(root, 'api/ko.yml'), overrides.koYaml ?? validKoreanYaml)
  writeFileSync(join(root, 'gt-lock.json'), overrides.lock ?? makeValidLock(config))
  return root
}

const env = { GT_API_KEY: 'key', GT_PROJECT_ID: 'project' }
const read = (root, path) => readFileSync(join(root, path), 'utf-8')
const makeLog = () => ({ info: vi.fn(), warn: vi.fn() })

describe('translate-safe', () => {
  it('skips without credentials', () => {
    const run = vi.fn()
    const log = makeLog()
    expect(translateSafely({ root: project(), env: {}, run, log })).toBe('skipped')
    expect(run).not.toHaveBeenCalled()
  })

  it('keeps valid output and passes a timeout to the CLI', () => {
    const root = project()
    const config = JSON.parse(read(root, 'gt.config.json'))
    const log = makeLog()
    const run = vi.fn(() => {
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        greet: '반가워요 {{name}}',
        plain: '행사',
        terms: '<buyerTerms>이용약관</buyerTerms>에 동의합니다',
      }))
      writeFileSync(join(root, 'gt-lock.json'), makeValidLock(config, { branchId: 'brc_updated_branch' }))
    })
    expect(translateSafely({ root, env, run, log, timeout: 1234 })).toBe('translated')
    expect(run).toHaveBeenCalledWith('npx gt translate', expect.objectContaining({ timeout: 1234, cwd: root }))
    expect(JSON.parse(read(root, 'src/locales/ko.json')).greet).toBe('반가워요 {{name}}')
    expect(JSON.parse(read(root, 'gt-lock.json')).branchId).toBe('brc_updated_branch')
  })

  it('iterates every include pattern in gt.config.json and restores all targets on failure', () => {
    const root = project({
      config: {
        defaultLocale: 'en',
        locales: ['ko'],
        files: {
          json: { include: ['src/locales/[locale].json', 'src/extra/[locale].json'] },
          yaml: { include: ['api/[locale].yml', 'api/extra/[locale].yml'] },
        },
      },
    })
    mkdirSync(join(root, 'src/extra'), { recursive: true })
    mkdirSync(join(root, 'api/extra'), { recursive: true })
    writeFileSync(join(root, 'src/extra/en.json'), JSON.stringify({ badge: 'VIP' }))
    writeFileSync(join(root, 'src/extra/ko.json'), JSON.stringify({ badge: 'VIP 입장' }))
    writeFileSync(join(root, 'api/extra/en.yml'), 'docs:\n  label: "Ticket %{code}"\n')
    writeFileSync(join(root, 'api/extra/ko.yml'), 'docs:\n  label: "티켓 %{code}"\n')

    const targets = translationTargets(root)
    expect(targets.files.filter(file => file.kind === 'json')).toHaveLength(2)
    expect(targets.files.filter(file => file.kind === 'yaml')).toHaveLength(2)

    const beforeExtraYaml = read(root, 'api/extra/ko.yml')
    const beforeLock = read(root, 'gt-lock.json')
    const log = makeLog()
    const run = vi.fn(() => {
      writeFileSync(join(root, 'src/extra/ko.json'), JSON.stringify({ badge: 'VIP' }))
      // Break placeholder in the second YAML include pattern.
      writeFileSync(join(root, 'api/extra/ko.yml'), 'docs:\n  label: "티켓"\n')
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })

    expect(translateSafely({ root, env, run, log })).toBe('restored')
    expect(read(root, 'api/extra/ko.yml')).toBe(beforeExtraYaml)
    expect(read(root, 'gt-lock.json')).toBe(beforeLock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('changed its %{placeholders}'))
  })

  it('fails and restores all files when a newly added English key is missing from target JSON or YAML', () => {
    const root = project({
      enJson: { greet: 'Hi {{name}}', plain: 'Events', terms: 'Accept <buyerTerms>Terms</buyerTerms>', brandNew: 'New feature' },
    })
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
    }
    const log = makeLog()
    const run = vi.fn(() => {
      // Target omits newly added key `brandNew`.
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        greet: '반가워요 {{name}}',
        plain: '행사',
        terms: '<buyerTerms>약관</buyerTerms>',
      }))
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })

    expect(translateSafely({ root, env, run, log })).toBe('restored')
    expect(read(root, 'src/locales/ko.json')).toBe(before.ko)
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('missing key brandNew'))
  })

  it('fails and restores all files when a removed English key remains as an extra key in target JSON or YAML', () => {
    const root = project()
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
    }
    const log = makeLog()
    const run = vi.fn(() => {
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        greet: '안녕 {{name}}',
        plain: '이벤트',
        terms: '<buyerTerms>약관</buyerTerms>',
        obsoleteKey: '삭제된 키',
      }))
      writeFileSync(join(root, 'api/ko.yml'), `${validKoreanYaml}  removed_key: "남아있음"\n`)
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })

    expect(translateSafely({ root, env, run, log })).toBe('restored')
    expect(read(root, 'src/locales/ko.json')).toBe(before.ko)
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('extra key obsoleteKey'))
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('extra key emails.removed_key'))
  })

  it('fails and restores all files on malformed YAML, duplicate YAML keys, or truncated array', () => {
    const root = project()
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
    }
    const log = makeLog()

    const malformed = vi.fn(() => {
      writeFileSync(join(root, 'api/ko.yml'), 'emails:\n  hi: "unterminated %{name}\n  bad: [1, 2\n')
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })
    expect(translateSafely({ root, env, run: malformed, log })).toBe('restored')
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('not valid YAML'))

    const shortArray = vi.fn(() => {
      writeFileSync(join(root, 'api/ko.yml'), 'emails:\n  hi: "안녕 %{name}"\n  event_line: "행사: %{event}"\n  formats:\n    month_names:\n      - 1월\n')
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })
    expect(translateSafely({ root, env, run: shortArray, log })).toBe('restored')
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('array length mismatch'))
  })

  it('fails and restores all files when placeholders are swapped across messages (even if file-wide multiset matches)', () => {
    const root = project({
      enJson: { first: 'Hi {{name}}', second: 'Code {{code}}' },
      koJson: { first: '안녕 {{name}}', second: '코드 {{code}}' },
    })
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
    }
    const log = makeLog()
    const run = vi.fn(() => {
      // File-wide placeholders are identical, but swapped between messages!
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        first: '안녕 {{code}}',
        second: '코드 {{name}}',
      }))
      writeFileSync(join(root, 'api/ko.yml'), [
        'emails:',
        '  hi: "안녕 %{event}"',
        '  event_line: "행사: %{name}"',
        '  formats:',
        '    month_names:',
        '      - 1월',
        '      - 2월',
        '',
      ].join('\n'))
      writeFileSync(join(root, 'gt-lock.json'), '{"version":3}')
    })

    expect(translateSafely({ root, env, run, log })).toBe('restored')
    expect(read(root, 'src/locales/ko.json')).toBe(before.ko)
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('changed its {{placeholders}}'))
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('changed its %{placeholders}'))
  })

  it('fails and restores all files on partially written artifacts including truncated gt-lock.json, CLI failures, and newly created files', () => {
    const root = project({
      config: {
        defaultLocale: 'en',
        locales: ['ko', 'ja'],
        files: {
          json: { include: ['src/locales/[locale].json'] },
          yaml: { include: ['api/[locale].yml'] },
        },
      },
    })
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
      config: read(root, 'gt.config.json'),
    }
    const log = makeLog()

    // Case 1: CLI exits cleanly after writing valid ko/ja catalogs but truncating gt-lock.json.
    const partialLock = vi.fn(() => {
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        greet: '반가워요 {{name}}',
        plain: '행사',
        terms: '<buyerTerms>약관</buyerTerms>',
      }))
      writeFileSync(join(root, 'src/locales/ja.json'), JSON.stringify({
        greet: 'こんにちは {{name}}',
        plain: 'イベント',
        terms: '<buyerTerms>規約</buyerTerms>',
      }))
      writeFileSync(join(root, 'api/ja.yml'), [
        'emails:',
        '  hi: "こんにちは %{name}"',
        '  event_line: "イベント: %{event}"',
        '  formats:',
        '    month_names:',
        '      - 1月',
        '      - 2月',
        '',
      ].join('\n'))
      writeFileSync(join(root, 'gt.config.json'), '{}')
      writeFileSync(join(root, 'gt-lock.json'), '{"version":2,"entries":')
    })

    expect(translateSafely({ root, env, run: partialLock, log })).toBe('restored')
    expect(read(root, 'src/locales/ko.json')).toBe(before.ko)
    expect(read(root, 'api/ko.yml')).toBe(before.yml)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(read(root, 'gt.config.json')).toBe(before.config)
    expect(existsSync(join(root, 'src/locales/ja.json'))).toBe(false)
    expect(existsSync(join(root, 'api/ja.yml'))).toBe(false)
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('gt-lock.json: not valid JSON'))

    // Case 2: CLI times out mid-write after creating a new file and mutating gt-lock.json.
    const timedOut = vi.fn(() => {
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({ greet: 'partial' }))
      writeFileSync(join(root, 'src/locales/ja.json'), '{}')
      writeFileSync(join(root, 'gt-lock.json'), '{"partial":true}')
      const error = new Error('spawnSync /bin/sh ETIMEDOUT')
      error.code = 'ETIMEDOUT'
      throw error
    })

    expect(translateSafely({ root, env, run: timedOut, log })).toBe('restored')
    expect(read(root, 'src/locales/ko.json')).toBe(before.ko)
    expect(read(root, 'gt-lock.json')).toBe(before.lock)
    expect(existsSync(join(root, 'src/locales/ja.json'))).toBe(false)
  })

  it('rejects missing or incomplete gt-lock.json output (including {}) and restores all snapshots', () => {
    const config = {
      defaultLocale: 'en',
      locales: ['ko', 'ja'],
      files: {
        json: { include: ['src/locales/[locale].json'] },
        yaml: { include: ['api/[locale].yml'] },
      },
    }
    const root = project({ config })
    const before = {
      ko: read(root, 'src/locales/ko.json'),
      yml: read(root, 'api/ko.yml'),
      lock: read(root, 'gt-lock.json'),
    }

    const writeValidCatalogs = () => {
      writeFileSync(join(root, 'src/locales/ko.json'), JSON.stringify({
        greet: '반가워요 {{name}}',
        plain: '행사',
        terms: '<buyerTerms>약관</buyerTerms>',
      }))
      writeFileSync(join(root, 'src/locales/ja.json'), JSON.stringify({
        greet: 'こんにちは {{name}}',
        plain: 'イベント',
        terms: '<buyerTerms>規約</buyerTerms>',
      }))
      writeFileSync(join(root, 'api/ja.yml'), [
        'emails:',
        '  hi: "こんにちは %{name}"',
        '  event_line: "イベント: %{event}"',
        '  formats:',
        '    month_names:',
        '      - 1月',
        '      - 2月',
        '',
      ].join('\n'))
    }

    const cases = [
      {
        name: 'missing lock file',
        mutateLock: () => rmSync(join(root, 'gt-lock.json'), { force: true }),
        expectedWarning: 'gt-lock.json: missing',
      },
      {
        name: 'empty object {}',
        mutateLock: () => writeFileSync(join(root, 'gt-lock.json'), '{}'),
        expectedWarning: 'gt-lock.json must include an entries array',
      },
      {
        name: 'empty entries array',
        mutateLock: () => writeFileSync(join(root, 'gt-lock.json'), JSON.stringify({ version: 2, branchId: 'brc_test_branch', entries: [] })),
        expectedWarning: 'gt-lock.json entries must not be empty',
      },
      {
        name: 'omitted branchId in partial v2 lock',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          delete parsed.branchId
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing a valid branchId',
      },
      {
        name: 'omitted fileId in entry',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          delete parsed.entries[0].fileId
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing fileId',
      },
      {
        name: 'omitted versionId in entry',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          delete parsed.entries[0].versionId
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing versionId',
      },
      {
        name: 'non-v2 lock version',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          parsed.version = 1
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'gt-lock.json must use version 2',
      },
      {
        name: 'staged incomplete entry',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          parsed.entries[0].staged = true
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is still staged',
      },
      {
        name: 'duplicate fileId across entries',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          parsed.entries[1].fileId = parsed.entries[0].fileId
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'has duplicate fileId',
      },
      {
        name: 'missing yaml source entry',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          parsed.entries = parsed.entries.filter(entry => entry.fileName.endsWith('.json'))
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing entry for source',
      },
      {
        name: 'missing locale translation in entry',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          delete parsed.entries[0].translations.ja
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing translation for locale ja',
      },
      {
        name: 'empty locale translation object',
        mutateLock: () => {
          const parsed = JSON.parse(makeValidLock(config))
          parsed.entries[0].translations.ko = {}
          writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
        },
        expectedWarning: 'is missing fileName',
      },
    ]

    for (const testCase of cases) {
      const log = makeLog()
      const run = vi.fn(() => {
        writeValidCatalogs()
        testCase.mutateLock()
      })
      expect(translateSafely({ root, env, run, log }), testCase.name).toBe('restored')
      expect(read(root, 'src/locales/ko.json'), testCase.name).toBe(before.ko)
      expect(read(root, 'api/ko.yml'), testCase.name).toBe(before.yml)
      expect(read(root, 'gt-lock.json'), testCase.name).toBe(before.lock)
      expect(existsSync(join(root, 'src/locales/ja.json')), testCase.name).toBe(false)
      expect(existsSync(join(root, 'api/ja.yml')), testCase.name).toBe(false)
      expect(log.warn, testCase.name).toHaveBeenCalledWith(expect.stringContaining(testCase.expectedWarning))
    }
  })

  it('allows ordinary prose containing data: (e.g. Portuguese "Nova data:" and "Metadata:") while rejecting unsafe URL schemes in link contexts', () => {
    const enJson = {
      rescheduled: 'New date: {{date}}',
      meta: 'Metadata: info',
    }
    const validPtJson = JSON.stringify({
      rescheduled: 'Nova data: {{date}}',
      meta: 'Metadata: info',
    })
    expect(jsonProblems(enJson, validPtJson, 'pt.json', { locale: 'pt' })).toEqual([])

    const enYaml = 'emails:\n  rescheduled: "New date: %{date}"\n  meta: "Metadata: info"\n'
    const validPtYaml = 'emails:\n  rescheduled: "Nova data: %{date}"\n  meta: "Metadata: info"\n'
    expect(yamlProblems(enYaml, validPtYaml, 'pt.yml', { locale: 'pt' })).toEqual([])

    const unsafeCases = [
      { label: 'html href data:', value: '<a href="data:text/html,hello">clique</a>' },
      { label: 'html href javascript:', value: '<a href="javascript:alert(1)">clique</a>' },
      { label: 'html src data:', value: '<img src="data:image/svg+xml,svg" />' },
      { label: 'markdown javascript:', value: '[click](javascript:alert(1))' },
      { label: 'markdown data:', value: '[click](data:text/html,hello)' },
    ]
    for (const testCase of unsafeCases) {
      const problems = jsonProblems({ body: 'Click here' }, JSON.stringify({ body: testCase.value }), 'pt.json', { locale: 'pt' })
      expect(problems, testCase.label).toEqual(expect.arrayContaining([expect.stringContaining('disallowed URL scheme')]))
    }
  })

  it('treats escaped %%{...} in YAML as literal text rather than a real %{...} placeholder', () => {
    const enYaml = 'emails:\n  seller: "Sold by %{seller}"\n  discount: "Save 100%% with %{seller}"\n'
    const escapedYaml = 'emails:\n  seller: "SYN %%{seller}"\n  discount: "100%%割引 %{seller}"\n'
    expect(yamlProblems(enYaml, escapedYaml, 'ja.yml', { locale: 'ja' })).toEqual([
      'ja.yml: emails.seller changed its %{placeholders}',
    ])

    const validEscapedYaml = 'emails:\n  seller: "販売元 %{seller}"\n  discount: "100%%割引 %{seller}"\n'
    expect(yamlProblems(enYaml, validEscapedYaml, 'ja.yml', { locale: 'ja' })).toEqual([])
  })

  it('resolves tl -> fil customMapping entries in gt-lock.json and rejects missing or mismatched fil lock entries', () => {
    const config = {
      defaultLocale: 'en',
      locales: ['tl'],
      customMapping: {
        tl: { code: 'fil', name: 'Filipino' },
      },
      files: {
        json: { include: ['src/locales/[locale].json'] },
        yaml: { include: ['api/[locale].yml'] },
      },
    }
    const makeFilLock = (jsonFileName = 'src/locales/tl.json', yamlFileName = 'api/tl.yml') => JSON.stringify({
      version: 2,
      branchId: 'brc_fil_branch',
      entries: [
        {
          fileId: 'file-json',
          versionId: 'ver-json',
          fileName: 'src/locales/en.json',
          translations: {
            fil: {
              updatedAt: '2026-12-05T00:00:00.000Z',
              fileName: jsonFileName,
              postProcessHash: 'hash-json-fil',
            },
          },
        },
        {
          fileId: 'file-yaml',
          versionId: 'ver-yaml',
          fileName: 'api/en.yml',
          translations: {
            fil: {
              updatedAt: '2026-12-05T00:00:00.000Z',
              fileName: yamlFileName,
              postProcessHash: 'hash-yaml-fil',
            },
          },
        },
      ],
    })

    const root = project({ config, lock: makeFilLock() })
    writeFileSync(join(root, 'src/locales/tl.json'), JSON.stringify({
      greet: 'Kumusta {{name}}',
      plain: 'Mga Kaganapan',
      terms: '<buyerTerms>Mga Tuntunin</buyerTerms>',
    }))
    writeFileSync(join(root, 'api/tl.yml'), [
      'emails:',
      '  hi: "Kumusta %{name}"',
      '  event_line: "Kaganapan: %{event}"',
      '  formats:',
      '    month_names:',
      '      - Enero',
      '      - Pebrero',
      '',
    ].join('\n'))

    const log = makeLog()
    const validRun = vi.fn(() => {
      writeFileSync(join(root, 'gt-lock.json'), makeFilLock())
    })
    expect(translateSafely({ root, env, run: validRun, log })).toBe('translated')

    const mismatchedFileRun = vi.fn(() => {
      writeFileSync(join(root, 'gt-lock.json'), makeFilLock('src/locales/fil.json', 'api/tl.yml'))
    })
    expect(translateSafely({ root, env, run: mismatchedFileRun, log })).toBe('restored')
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('fileName mismatch for tl'))

    const missingFilRun = vi.fn(() => {
      const parsed = JSON.parse(makeFilLock())
      delete parsed.entries[0].translations.fil
      writeFileSync(join(root, 'gt-lock.json'), JSON.stringify(parsed))
    })
    expect(translateSafely({ root, env, run: missingFilRun, log })).toBe('restored')
    expect(log.warn).toHaveBeenCalledWith(expect.stringContaining('is missing translation for locale tl'))
  })

  it('rejects YAML aliases in both email and ticket document YAML catalogs', () => {
    const enEmail = 'emails:\n  greeting: "Hello %{name}"\n  footer: "Thank you"\n'
    const aliasedEmail = 'emails:\n  greeting: &g "こんにちは %{name}"\n  footer: *g\n'
    expect(yamlProblems(enEmail, aliasedEmail, 'ja.yml', { locale: 'ja' })).toEqual([
      expect.stringContaining('ja.yml: not valid YAML'),
    ])

    const enDoc = 'en:\n  ticket_documents:\n    pdf:\n      seller_line: "Sold by %{seller}"\n    wallet:\n      status_change: "Status: %@"\n'
    const aliasedDoc = 'ja:\n  ticket_documents:\n    pdf:\n      seller_line: &s "販売者: %{seller}"\n    wallet:\n      status_change: *s\n'
    expect(documentYamlProblems(enDoc, aliasedDoc, 'ticket_documents.ja.yml', { locale: 'ja' })).toEqual([
      expect.stringContaining('ticket_documents.ja.yml: not valid YAML'),
    ])
  })

  it('requires the ticket_documents wrapper in English ticket document YAML independently even when both English and target omit it', () => {
    const enWithoutWrapper = 'en:\n  pdf:\n    seller_line: "Sold by %{seller}"\n'
    const jaWithoutWrapper = 'ja:\n  pdf:\n    seller_line: "販売者: %{seller}"\n'

    expect(documentYamlProblems(enWithoutWrapper, jaWithoutWrapper, 'ticket_documents.ja.yml', { locale: 'ja' })).toEqual([
      expect.stringContaining("English document source must have a single 'ticket_documents' mapping under 'en'"),
    ])

    const validEn = 'en:\n  ticket_documents:\n    pdf:\n      seller_line: "Sold by %{seller}"\n'
    expect(documentYamlProblems(validEn, jaWithoutWrapper, 'ticket_documents.ja.yml', { locale: 'ja' })).toEqual([
      expect.stringContaining("expected single 'ticket_documents' mapping under 'ja'"),
    ])
  })
})
