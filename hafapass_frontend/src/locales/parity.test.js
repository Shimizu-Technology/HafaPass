// @vitest-environment node
import { existsSync, readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import { parse as parseYaml } from 'yaml'
import {
  compareCatalog,
  flattenLeafStrings,
  jsonProblems,
  translationTargets,
  yamlProblems,
} from '../../scripts/translate-safe-lib.mjs'

const localesDir = dirname(fileURLToPath(import.meta.url))
const frontendRoot = resolve(localesDir, '../..')

// Bootstrap transition: starts empty while Japanese is disabled during T5a-T7c so
// English-only source additions are not rejected before T8 generates and reviews ja.
// T8 promotes 'ja' into this list, after which every ja-enabled source change must
// ship with validated frontend JSON and Rails email YAML in the same commit.
export const RELEASE_GATE_LOCALES = []

function resolveReleaseGateLocales(env = process.env, baseLocales = RELEASE_GATE_LOCALES) {
  const rollout = String(env.HAFAPASS_PARITY_ROLLOUT_LOCALES || '')
    .split(',')
    .map(code => code.trim())
    .filter(Boolean)
  return [...new Set([...baseLocales, ...rollout])]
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

function validateReleaseLocaleTargets({ targets, locale, intentionalIdentical }) {
  const localeTargets = targets.files.filter(file => file.kind !== 'lock' && file.locale === locale)
  const allowlist = intentionalIdentical[locale] || {}
  const problems = []
  const combinedEnglish = {}
  const combinedTranslated = {}

  for (const target of localeTargets) {
    if (!existsSync(target.path)) {
      problems.push(`${target.path}: missing`)
      continue
    }
    const englishRaw = readFileSync(target.sourcePath, 'utf-8')
    const translatedRaw = readFileSync(target.path, 'utf-8')
    const englishParsed = target.kind === 'json' ? JSON.parse(englishRaw) : parseYaml(englishRaw, { uniqueKeys: true, version: '1.1' })
    const fileProblems = target.kind === 'json'
      ? jsonProblems(englishParsed, translatedRaw, target.path, { locale, strictKeys: true, intentionalIdentical: allowlist })
      : yamlProblems(englishParsed, translatedRaw, target.path, { locale, strictKeys: true, intentionalIdentical: allowlist })
    problems.push(...fileProblems)

    Object.assign(combinedEnglish, flattenLeafStrings(englishParsed))
    try {
      const translatedParsed = target.kind === 'json' ? JSON.parse(translatedRaw) : parseYaml(translatedRaw, { uniqueKeys: true, version: '1.1' })
      Object.assign(combinedTranslated, flattenLeafStrings(translatedParsed))
    } catch {
      // Parse errors are already reported in fileProblems above.
    }
  }

  for (const [key, reason] of Object.entries(allowlist)) {
    if (typeof reason !== 'string' || reason.trim().length < 15) {
      problems.push(`${locale}: intentional-identical reason for ${key} must be at least 15 characters`)
    }
    if (!(key in combinedEnglish)) {
      problems.push(`${locale}: stale intentional-identical key ${key} does not exist in English source`)
    } else if (combinedTranslated[key] !== combinedEnglish[key]) {
      problems.push(`${locale}: stale intentional-identical key ${key} is no longer identical to English`)
    }
  }

  return problems
}

const targets = translationTargets(frontendRoot)
const englishJson = JSON.parse(readFileSync(resolve(localesDir, 'en.json'), 'utf-8'))
const englishYaml = parseYaml(readFileSync(resolve(frontendRoot, '../hafapass_api/config/email_locales/en.yml'), 'utf-8'), { uniqueKeys: true, version: '1.1' })
const englishLeaves = {
  ...flattenLeafStrings(englishJson),
  ...flattenLeafStrings(englishYaml),
}
const intentionalIdentical = JSON.parse(readFileSync(resolve(localesDir, 'intentional-identical.json'), 'utf-8'))
const effectiveReleaseLocales = resolveReleaseGateLocales()

describe('catalog configuration, metadata hygiene, and intentional-identical registry', () => {
  it('manages pt and tl->fil customMapping in gt.config.json alongside frontend JSON and rootless email YAML includes', () => {
    expect(targets.defaultLocale).toBe('en')
    expect(targets.locales).toEqual(expect.arrayContaining(['ko', 'ja', 'zh-Hant', 'zh', 'tl', 'pt']))
    expect(targets.customMapping?.tl?.code).toBe('fil')
    expect(targets.english.jsonFiles).toContain(resolve(frontendRoot, 'src/locales/en.json'))
    expect(targets.english.yamlFiles).toContain(resolve(frontendRoot, '../hafapass_api/config/email_locales/en.yml'))
  })

  it('keeps en.metadata.json free of orphan keys and repeated boilerplate paragraphs', () => {
    const metadata = JSON.parse(readFileSync(resolve(localesDir, 'en.metadata.json'), 'utf-8'))
    const contexts = flattenMetadataContexts(metadata)
    const englishJsonLeaves = flattenLeafStrings(englishJson)

    const orphans = Object.keys(contexts).filter(key => !(key in englishJsonLeaves))
    expect(orphans).toEqual([])

    const boilerplate = Object.entries(contexts).filter(([, ctx]) => (
      /Buyer-facing .+ (?:interface|page|copy) on HåfaPass/.test(ctx)
      || /HåfaPass sells tickets to local events on Guam:/.test(ctx)
      || /Buyer-facing HåfaPass interface\. State only what is known\./.test(ctx)
      || /Public HåfaPass .+ page on Guam\. Events are local gatherings/.test(ctx)
    ))
    expect(boilerplate).toEqual([])
  })

  it('documents intentional English-identical strings with explicit reasons for valid source keys', () => {
    for (const locale of targets.locales) {
      expect(intentionalIdentical).toHaveProperty(locale)
      const entries = intentionalIdentical[locale]
      expect(entries && typeof entries === 'object' && !Array.isArray(entries)).toBe(true)
      for (const [key, reason] of Object.entries(entries)) {
        expect(englishLeaves, `${locale} allowlist key ${key} missing from English source`).toHaveProperty(key)
        expect(typeof reason).toBe('string')
        expect(reason.trim().length, `${locale} allowlist reason for ${key} too short`).toBeGreaterThanOrEqual(15)
      }
    }
  })

  it('validates RELEASE_GATE_LOCALES entries and rollout promotion merging without pinning the bootstrap list', () => {
    expect(Array.isArray(RELEASE_GATE_LOCALES)).toBe(true)
    expect(new Set(RELEASE_GATE_LOCALES).size).toBe(RELEASE_GATE_LOCALES.length)
    for (const locale of RELEASE_GATE_LOCALES) {
      expect(targets.locales).toContain(locale)
    }

    expect(resolveReleaseGateLocales({}, [])).toEqual([])
    expect(resolveReleaseGateLocales({}, ['ja'])).toEqual(['ja'])
    expect(resolveReleaseGateLocales({ HAFAPASS_PARITY_ROLLOUT_LOCALES: 'ja, pt , ja' }, ['ja'])).toEqual(['ja', 'pt'])
    expect(resolveReleaseGateLocales({})).toEqual(RELEASE_GATE_LOCALES)
  })
})

describe('committed catalog parity', () => {
  for (const locale of effectiveReleaseLocales) {
    it(`enforces full release-gate parity for ${locale} across JSON and email YAML`, () => {
      expect(validateReleaseLocaleTargets({ targets, locale, intentionalIdentical })).toEqual([])
    })
  }

  for (const locale of targets.locales.filter(code => !effectiveReleaseLocales.includes(code))) {
    it(`validates parse integrity, root structure, and markup/link safety for disabled secondary locale ${locale}`, () => {
      const localeTargets = targets.files.filter(file => file.kind !== 'lock' && file.locale === locale)
      for (const target of localeTargets) {
        expect(existsSync(target.path), `missing ${target.path}`).toBe(true)
        const englishRaw = readFileSync(target.sourcePath, 'utf-8')
        const translatedRaw = readFileSync(target.path, 'utf-8')
        const problems = target.kind === 'json'
          ? jsonProblems(JSON.parse(englishRaw), translatedRaw, target.path, { locale, strictKeys: false })
          : yamlProblems(englishRaw, translatedRaw, target.path, { locale, strictKeys: false, requiredRoot: 'emails' })
        expect(problems, target.path).toEqual([])
      }
    })
  }
})

describe('release-gate parity rules (enforced once a locale is promoted)', () => {
  it('enforces exact key sets, matching value types, and nonblank strings', () => {
    const source = { title: 'Events', countLabel: 'Tickets', nested: { cta: 'Buy now' } }
    expect(compareCatalog(source, { title: 'イベント', nested: { cta: '購入' } }, { file: 'ja.json', locale: 'ja' }))
      .toContain('ja.json: missing key countLabel')
    expect(compareCatalog(source, { title: 'イベント', countLabel: 'チケット', extra: '余分', nested: { cta: '購入' } }, { file: 'ja.json', locale: 'ja' }))
      .toContain('ja.json: extra key extra')
    expect(compareCatalog(source, { title: 123, countLabel: 'チケット', nested: { cta: '購入' } }, { file: 'ja.json', locale: 'ja' }))
      .toContain('ja.json: title type mismatch (expected string, got number)')
    expect(compareCatalog(source, { title: '   ', countLabel: 'チケット', nested: { cta: '購入' } }, { file: 'ja.json', locale: 'ja' }))
      .toContain('ja.json: title must not be blank')
  })

  it('enforces array shape, element count, and element type parity', () => {
    const enYaml = 'emails:\n  formats:\n    month_names:\n      - January\n      - February\n      - March\n'
    const shortYaml = 'emails:\n  formats:\n    month_names:\n      - 1月\n      - 2月\n'
    const badElemYaml = 'emails:\n  formats:\n    month_names:\n      - 1月\n      - 2\n      - "   "\n'
    const okYaml = 'emails:\n  formats:\n    month_names:\n      - 1月\n      - 2月\n      - 3月\n'

    expect(yamlProblems(enYaml, okYaml, 'ja.yml', { locale: 'ja' })).toEqual([])
    expect(yamlProblems(enYaml, shortYaml, 'ja.yml', { locale: 'ja' }))
      .toContain('ja.yml: emails.formats.month_names array length mismatch (expected 3, got 2)')
    const elemProblems = yamlProblems(enYaml, badElemYaml, 'ja.yml', { locale: 'ja' })
    expect(elemProblems).toContain('ja.yml: emails.formats.month_names[1] type mismatch (expected string, got number)')
    expect(elemProblems).toContain('ja.yml: emails.formats.month_names[2] must not be blank')
  })

  it('enforces per-message placeholder names and multiplicity for {{var}} and %{var}', () => {
    const enJson = { a: 'Hi {{name}} and {{name}}', b: 'Order {{code}}' }
    expect(jsonProblems(enJson, JSON.stringify({ a: '{{name}}さん、こんにちは', b: '注文 {{code}}' }), 'ja.json', { locale: 'ja' }))
      .toContain('ja.json: a changed its {{placeholders}}')
    expect(jsonProblems(enJson, JSON.stringify({ a: '{{code}}さん、{{name}}さん', b: '注文 {{name}}' }), 'ja.json', { locale: 'ja' }))
      .toEqual([
        'ja.json: a changed its {{placeholders}}',
        'ja.json: b changed its {{placeholders}}',
      ])

    const enYaml = 'emails:\n  first: "Hi %{name}"\n  second: "Event %{event}"\n'
    const swappedYaml = 'emails:\n  first: "こんにちは %{event}"\n  second: "イベント %{name}"\n'
    expect(yamlProblems(enYaml, swappedYaml, 'ja.yml', { locale: 'ja' })).toEqual([
      'ja.yml: emails.first changed its %{placeholders}',
      'ja.yml: emails.second changed its %{placeholders}',
    ])
  })

  it('preserves safe markup tags and link-target associations while rejecting unsafe markup or altered/swapped links', () => {
    const enJson = {
      terms: 'I agree to the <buyerTerms>Buyer Terms</buyerTerms> and <privacyPolicy>Privacy Policy</privacyPolicy>.',
      linkedTerms: 'Read <buyerTerms href="https://hafapass.com/terms">Terms</buyerTerms> and <privacyPolicy href="https://hafapass.com/privacy">Privacy</privacyPolicy>.',
      mixed: 'See [the guide](https://hafapass.com/help) or <a href="https://hafapass.com/faq">FAQ</a>.',
      nested: '<strong><a href="https://hafapass.com/a">A</a></strong> and <em><a href="https://hafapass.com/b">B</a></em>.',
      help: 'Read [the guide](https://hafapass.com/help) for details.',
      plain: 'Plain text only',
    }
    const valid = {
      terms: '<privacyPolicy>プライバシーポリシー</privacyPolicy>および<buyerTerms>購入者規約</buyerTerms>に同意します。',
      linkedTerms: '<privacyPolicy href="https://hafapass.com/privacy">プライバシー</privacyPolicy>と<buyerTerms href="https://hafapass.com/terms">規約</buyerTerms>を確認してください。',
      mixed: '<a href="https://hafapass.com/faq">よくある質問</a>または[ガイド](https://hafapass.com/help)をご覧ください。',
      nested: '<em><a href="https://hafapass.com/b">B</a></em>と<strong><a href="https://hafapass.com/a">A</a></strong>。',
      help: '詳細は[ガイド](https://hafapass.com/help)をご確認ください。',
      plain: 'テキストのみ',
    }
    expect(jsonProblems(enJson, JSON.stringify(valid), 'ja.json', { locale: 'ja' })).toEqual([])

    const brokenMarkup = {
      terms: '<buyerTerms>購入者規約</buyerTerms>に同意します。',
      linkedTerms: '<buyerTerms href="https://hafapass.com/privacy">規約</buyerTerms>と<privacyPolicy href="https://hafapass.com/terms">プライバシー</privacyPolicy>。',
      mixed: '[ガイド](https://hafapass.com/faq)または<a href="https://hafapass.com/help">よくある質問</a>。',
      nested: '<strong><a href="https://hafapass.com/b">A</a></strong>と<em><a href="https://hafapass.com/a">B</a></em>。',
      help: '詳細はhttps://hafapass.com/helpをご確認ください。',
      plain: '<script>alert(1)</script>テキスト',
    }
    const problems = jsonProblems(enJson, JSON.stringify(brokenMarkup), 'ja.json', { locale: 'ja' })
    expect(problems).toEqual(expect.arrayContaining([
      expect.stringContaining('terms changed markup tags'),
      expect.stringContaining('linkedTerms changed link URLs'),
      expect.stringContaining('mixed changed link URLs'),
      expect.stringContaining('nested changed link URLs'),
      expect.stringContaining('help changed link URLs'),
      expect.stringContaining('plain contains disallowed markup tag <script>'),
    ]))

    const swappedMedia = {
      media: '<img src="https://hafapass.com/logo.png" /> and <a href="https://hafapass.com/help">Help</a>',
    }
    expect(jsonProblems(
      swappedMedia,
      JSON.stringify({ media: '<img src="https://hafapass.com/help" />と<a href="https://hafapass.com/logo.png">ヘルプ</a>' }),
      'ja.json',
      { locale: 'ja' },
    )).toEqual([expect.stringContaining('media changed link URLs')])

    const unsafeHref = {
      terms: '<buyerTerms href="javascript:alert(1)">購入者規約</buyerTerms><privacyPolicy>プライバシーポリシー</privacyPolicy>',
      linkedTerms: '<buyerTerms href="https://hafapass.com/terms">規約</buyerTerms><privacyPolicy href="https://hafapass.com/privacy">プライバシー</privacyPolicy>',
      mixed: '[ガイド](https://hafapass.com/help)と<a href="https://hafapass.com/faq">FAQ</a>',
      nested: '<strong><a href="https://hafapass.com/a">A</a></strong><em><a href="https://hafapass.com/b">B</a></em>',
      help: '詳細は[ガイド](https://hafapass.com/help)をご確認ください。',
      plain: 'テキストのみ',
    }
    expect(jsonProblems(enJson, JSON.stringify(unsafeHref), 'ja.json', { locale: 'ja' }))
      .toEqual(expect.arrayContaining([expect.stringContaining('disallowed URL scheme')]))
  })

  it('parses exact href/src attribute names (keeping data-href distinct), detects swapped same-parent links, and keeps translated labels editable', () => {
    const enJson = {
      sameParentHtml: '<p>Read <a href="https://hafapass.com/terms">Terms</a> and <a href="https://hafapass.com/privacy">Privacy</a>.</p>',
      sameParentMd: 'Read [Terms](https://hafapass.com/terms) and [Privacy](https://hafapass.com/privacy).',
      dataAttr: '<a data-href="https://hafapass.com/meta" href="https://hafapass.com/terms" title=\'href="https://hafapass.com/fake"\'>Terms</a>',
      media: '<img data-src="https://hafapass.com/placeholder.png" src="https://hafapass.com/logo.png" alt="Logo" />',
    }

    // Translated labels and non-link attributes remain freely editable when exact link targets stay aligned.
    const valid = {
      sameParentHtml: '<p><a href="https://hafapass.com/terms">利用規約</a>と<a href="https://hafapass.com/privacy">プライバシーポリシー</a>をご確認ください。</p>',
      sameParentMd: '[利用規約](https://hafapass.com/terms)と[プライバシーポリシー](https://hafapass.com/privacy)をご確認ください。',
      dataAttr: '<a data-href="https://hafapass.com/meta" href="https://hafapass.com/terms" title="利用規約を開く">利用規約</a>',
      media: '<img data-src="https://hafapass.com/placeholder.png" src="https://hafapass.com/logo.png" alt="ロゴ" />',
    }
    expect(jsonProblems(enJson, JSON.stringify(valid), 'ja.json', { locale: 'ja' })).toEqual([])

    // Swapping same-parent links or replacing href/src with data-href/data-src must fail.
    const broken = {
      sameParentHtml: '<p><a href="https://hafapass.com/privacy">利用規約</a>と<a href="https://hafapass.com/terms">プライバシーポリシー</a>をご確認ください。</p>',
      sameParentMd: '[利用規約](https://hafapass.com/privacy)と[プライバシーポリシー](https://hafapass.com/terms)をご確認ください。',
      dataAttr: '<a data-href="https://hafapass.com/terms" title="利用規約を開く">利用規約</a>',
      media: '<img data-src="https://hafapass.com/logo.png" alt="ロゴ" />',
    }
    expect(jsonProblems(enJson, JSON.stringify(broken), 'ja.json', { locale: 'ja' })).toEqual([
      expect.stringContaining('sameParentHtml changed link URLs'),
      expect.stringContaining('sameParentMd changed link URLs'),
      expect.stringContaining('dataAttr changed link URLs'),
      expect.stringContaining('media changed link URLs'),
    ])

    expect(jsonProblems(
      { info: '<p><a href="/terms">Terms</a><a>Privacy</a></p>' },
      JSON.stringify({ info: '<p><a>利用規約</a><a href="/terms">プライバシー</a></p>' }),
      'ja.json',
      { locale: 'ja' },
    )).toEqual([expect.stringContaining('info changed link URLs')])

    // Promoting data-href into a real href when English had only data-href must also fail.
    expect(jsonProblems(
      { info: '<a data-href="https://hafapass.com/meta">Info</a>' },
      JSON.stringify({ info: '<a href="https://hafapass.com/meta">情報</a>' }),
      'ja.json',
      { locale: 'ja' },
    )).toEqual([expect.stringContaining('info changed link URLs')])
  })

  it('validates simple ICU arguments, explicit numeric selectors, required other branch, and locale-specific plural/select categories', () => {
    const enJson = {
      greeting: 'Hello {name}, welcome to {event}',
      amount: 'Total: {amount, number}',
      tickets: '{count, plural, =0 {No tickets} one {# ticket} other {# tickets}}',
      role: '{role, select, organizer {Organizer} buyer {Buyer} other {Guest}}',
    }

    // Valid Japanese: preserves simple ICU args, typed ICU arg, exact =0 + other (Japanese cardinal CLDR category is only 'other').
    const validJa = {
      greeting: '{event}へようこそ、{name}さん',
      amount: '合計: {amount, number}',
      tickets: '{count, plural, =0 {チケットなし} other {#枚のチケット}}',
      role: '{role, select, organizer {主催者} buyer {購入者} other {ゲスト}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(validJa), 'ja.json', { locale: 'ja' })).toEqual([])

    // Simple ICU argument loss, rename, and quoted literal substitution must fail.
    const badSimpleArgs = {
      greeting: 'こんにちは {user}',
      amount: '合計: {amount}',
      tickets: '{count, plural, =0 {チケットなし} other {#枚のチケット}}',
      role: '{role, select, organizer {主催者} buyer {購入者} other {ゲスト}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(badSimpleArgs), 'ja.json', { locale: 'ja' })).toEqual([
      'ja.json: greeting changed its ICU {placeholders}',
      'ja.json: amount ICU arguments mismatch (expected [amount:number], got [])',
    ])

    expect(jsonProblems(
      { solo: 'Hi {name}' },
      JSON.stringify({ solo: "こんにちは '{name}'" }),
      'ja.json',
      { locale: 'ja' },
    )).toEqual(['ja.json: solo changed its ICU {placeholders}'])

    expect(jsonProblems(
      { solo: 'Hi {name}' },
      JSON.stringify({ solo: 'こんにちは' }),
      'ja.json',
      { locale: 'ja' },
    )).toEqual(['ja.json: solo changed its ICU {placeholders}'])

    // Invalid Japanese: missing explicit =0 selector, invalid CLDR category 'one', and renamed select branch.
    const invalidJa = {
      greeting: '{event}へようこそ、{name}さん',
      amount: '合計: {amount, number}',
      tickets: '{count, plural, one {1枚のチケット} other {#枚のチケット}}',
      role: '{role, select, host {主催者} buyer {購入者} other {ゲスト}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(invalidJa), 'ja.json', { locale: 'ja' })).toEqual([
      "ja.json: tickets ICU plural 'count' is missing explicit selector '=0'",
      "ja.json: tickets ICU plural 'count' has invalid category 'one' for locale 'ja'",
      "ja.json: role ICU select 'role' branches mismatch (expected [buyer, organizer, other], got [buyer, host, other])",
    ])

    // Missing 'other' branch in both plural and select must fail.
    const missingOther = {
      greeting: '{event}へようこそ、{name}さん',
      amount: '合計: {amount, number}',
      tickets: '{count, plural, =0 {チケットなし}}',
      role: '{role, select, organizer {主催者} buyer {購入者}}',
    }
    const missingProblems = jsonProblems(enJson, JSON.stringify(missingOther), 'ja.json', { locale: 'ja' })
    expect(missingProblems).toContain("ja.json: tickets ICU plural 'count' is missing required 'other' branch")
    expect(missingProblems).toContain("ja.json: role ICU select 'role' is missing required 'other' branch")

    // Valid Portuguese allows 'one', 'many', and 'other' while preserving explicit '=0'.
    const validPt = {
      greeting: 'Olá {name}, bem-vindo a {event}',
      amount: 'Total: {amount, number}',
      tickets: '{count, plural, =0 {Sem ingressos} one {# ingresso} many {# de ingressos} other {# ingressos}}',
      role: '{role, select, organizer {Organizador} buyer {Comprador} other {Convidado}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(validPt), 'pt.json', { locale: 'pt' })).toEqual([])

    // Dropping explicit '=0' in Portuguese must fail even when CLDR categories are valid.
    const droppedExactPt = {
      ...validPt,
      tickets: '{count, plural, one {# ingresso} many {# de ingressos} other {# ingressos}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(droppedExactPt), 'pt.json', { locale: 'pt' })).toEqual([
      "pt.json: tickets ICU plural 'count' is missing explicit selector '=0'",
    ])
  })

  it('matches exact numeric ICU selector sets bidirectionally and recognizes signed/decimal selectors and offsets', () => {
    const enJson = {
      signedDecimal: '{delta, plural, offset:-1.5 =-1 {Minus one} =+1 {Plus one} =1.5 {One and a half} other {# units}}',
      positiveOffset: '{guests, plural, offset:1.5 =0 {No guests} =2.5 {Two and a half} other {# more guests}}',
      noExplicit: '{count, plural, one {# item} other {# items}}',
    }

    const validJa = {
      signedDecimal: '{delta, plural, offset:-1.5 =-1 {マイナス1} =+1 {プラス1} =1.5 {1.5単位} other {#単位}}',
      positiveOffset: '{guests, plural, offset:1.5 =0 {ゲストなし} =2.5 {2.5名} other {他#名}}',
      noExplicit: '{count, plural, other {#件}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(validJa), 'ja.json', { locale: 'ja' })).toEqual([])

    // Extra explicit numeric selectors in translation, missing signed/decimal selectors, and mismatched offsets must fail.
    const mismatched = {
      signedDecimal: '{delta, plural, offset:1.5 =-1 {マイナス1} =+1 {プラス1} =2 {追加} other {#単位}}',
      positiveOffset: '{guests, plural, offset:1 =0 {ゲストなし} =2.5 {2.5名} other {他#名}}',
      noExplicit: '{count, plural, =0 {なし} other {#件}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(mismatched), 'ja.json', { locale: 'ja' })).toEqual([
      "ja.json: signedDecimal ICU plural 'delta' offset mismatch (expected -1.5, got 1.5)",
      "ja.json: signedDecimal ICU plural 'delta' is missing explicit selector '=1.5'",
      "ja.json: signedDecimal ICU plural 'delta' has unexpected explicit selector '=2'",
      "ja.json: positiveOffset ICU plural 'guests' offset mismatch (expected 1.5, got 1)",
      "ja.json: noExplicit ICU plural 'count' has unexpected explicit selector '=0'",
    ])

    // Malformed signed/decimal selectors and offsets must be rejected.
    const malformedOffsets = {
      signedDecimal: '{delta, plural, offset:1. =-1 {a} =+1 {b} =1.5 {c} other {#}}',
      positiveOffset: '{guests, plural, offset:1.2.3 =0 {a} =2.5 {b} other {#}}',
      noExplicit: '{count, plural, =1. {bad} other {#}}',
    }
    expect(jsonProblems(enJson, JSON.stringify(malformedOffsets), 'ja.json', { locale: 'ja' })).toEqual(
      expect.arrayContaining([
        expect.stringContaining('signedDecimal invalid ICU syntax: invalid ICU offset value'),
        expect.stringContaining('positiveOffset invalid ICU syntax: invalid ICU offset value'),
        expect.stringContaining("noExplicit ICU plural 'count' has invalid category '=1.'"),
      ]),
    )
  })

  it('requires documented reasons for strings identical to English in release-gate locales', () => {
    const source = { brand: 'HåfaPass', greeting: 'Welcome' }
    const target = { brand: 'HåfaPass', greeting: 'ようこそ' }

    expect(compareCatalog(source, target, {
      file: 'ja.json',
      locale: 'ja',
      intentionalIdentical: {},
    })).toContain('ja.json: brand is identical to English without a documented reason in intentional-identical.json')

    expect(compareCatalog(source, target, {
      file: 'ja.json',
      locale: 'ja',
      intentionalIdentical: { brand: 'HåfaPass product name is retained in Latin script across locales.' },
    })).toEqual([])
  })

  it('allows English placeholder/type drift on disabled locales while enforcing strict parity when enabled and preserving root/safety checks', () => {
    const updatedEnglishJson = {
      greeting: 'Hi {{firstName}} {{lastName}}',
      summary: { heading: 'Details', body: 'Updated shape' },
    }
    const staleDisabledJson = JSON.stringify({
      greeting: 'Olá {{name}}',
      summary: 'Texto antigo',
    })

    expect(jsonProblems(updatedEnglishJson, staleDisabledJson, 'pt.json', { locale: 'pt', strictKeys: false })).toEqual([])
    expect(jsonProblems(updatedEnglishJson, staleDisabledJson, 'pt.json', { locale: 'pt', strictKeys: true })).toEqual([
      'pt.json: greeting changed its {{placeholders}}',
      'pt.json: summary type mismatch (expected object, got string)',
    ])

    const updatedEnglishYaml = 'emails:\n  greeting: "Hi %{first_name}"\n  details:\n    line: "New nested shape"\n'
    const staleDisabledYaml = 'emails:\n  greeting: "Olá %{name}"\n  details: "Formato antigo"\n'
    expect(yamlProblems(updatedEnglishYaml, staleDisabledYaml, 'pt.yml', { locale: 'pt', strictKeys: false, requiredRoot: 'emails' })).toEqual([])
    expect(yamlProblems(updatedEnglishYaml, staleDisabledYaml, 'pt.yml', { locale: 'pt', strictKeys: true, requiredRoot: 'emails' })).toEqual([
      'pt.yml: emails.greeting changed its %{placeholders}',
      'pt.yml: emails.details type mismatch (expected object, got string)',
    ])

    // Disabled locales still reject misspelled email YAML root keys and unsafe markup/URL schemes.
    expect(yamlProblems(updatedEnglishYaml, 'emialz:\n  greeting: "Olá"\n', 'pt.yml', { locale: 'pt', strictKeys: false, requiredRoot: 'emails' }))
      .toEqual(["pt.yml: expected single top-level 'emails' mapping, got [emialz]"])
    expect(jsonProblems(updatedEnglishJson, JSON.stringify({ greeting: '<script>alert(1)</script>Olá' }), 'pt.json', { locale: 'pt', strictKeys: false }))
      .toEqual(expect.arrayContaining([expect.stringContaining('disallowed markup tag <script>')]))
    expect(jsonProblems(updatedEnglishJson, JSON.stringify({ greeting: '[clique](javascript:alert(1))' }), 'pt.json', { locale: 'pt', strictKeys: false }))
      .toEqual([expect.stringContaining('disallowed URL scheme')])
  })

  it('parses YAML with 1.1 semantics to match Rails Psych (rejecting unquoted yes/no booleans)', () => {
    const enYaml = 'emails:\n  answer: "No"\n'
    const unquotedNo = 'emails:\n  answer: no\n'
    expect(yamlProblems(enYaml, unquotedNo, 'pt.yml', { locale: 'pt', strictKeys: true }))
      .toEqual(['pt.yml: emails.answer type mismatch (expected string, got boolean)'])
  })
})
