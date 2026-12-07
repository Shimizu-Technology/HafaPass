import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, resolve } from 'node:path'
import { afterEach, describe, expect, it } from 'vitest'
import { configureEnabledLanguages, SUPPORTED_LANGUAGE_CODES } from './locale'
import { STRIPE_ELEMENT_LOCALES, stripeElementLocale } from './stripeLocale'

// The StripeElementLocale union from the installed @stripe/stripe-js typings.
function stripeElementLocaleUnion() {
  const stripeRoot = dirname(createRequire(import.meta.url).resolve('@stripe/stripe-js/package.json'))
  const typings = readFileSync(resolve(stripeRoot, 'dist/stripe-js/elements-group.d.ts'), 'utf8')
  const union = typings.match(/export type StripeElementLocale =([^;]+);/)
  return union[1].match(/'([^']+)'/g).map(value => value.slice(1, -1))
}

describe('stripeElementLocale', () => {
  afterEach(() => configureEnabledLanguages('en'))

  it('maps every app language to a locale Stripe Elements accepts', () => {
    const allowed = stripeElementLocaleUnion()
    expect(allowed).toContain('fil')
    expect(Object.keys(STRIPE_ELEMENT_LOCALES).sort()).toEqual([...SUPPORTED_LANGUAGE_CODES].sort())
    for (const locale of Object.values(STRIPE_ELEMENT_LOCALES)) expect(allowed).toContain(locale)
  })

  it.each([
    ['en', 'en'], ['ja', 'ja'], ['ko', 'ko'], ['zh', 'zh'], ['zh-Hant', 'zh-TW'], ['pt', 'pt-BR'], ['tl', 'fil'],
  ])('passes %s to Stripe as %s when the language is enabled', (language, locale) => {
    configureEnabledLanguages(SUPPORTED_LANGUAGE_CODES)
    expect(stripeElementLocale(language)).toBe(locale)
  })

  it('normalizes browser tags before mapping', () => {
    configureEnabledLanguages(SUPPORTED_LANGUAGE_CODES)
    expect(stripeElementLocale('ja-JP')).toBe('ja')
    expect(stripeElementLocale('zh-HK')).toBe('zh-TW')
    expect(stripeElementLocale('zh-Hans-CN')).toBe('zh')
    expect(stripeElementLocale('fil-PH')).toBe('fil')
  })

  it('keeps the card form in English for disabled, unsupported or missing languages', () => {
    configureEnabledLanguages('en')
    expect(stripeElementLocale('ja')).toBe('en')
    configureEnabledLanguages(['en', 'ja'])
    expect(stripeElementLocale('ko')).toBe('en')
    expect(stripeElementLocale('de')).toBe('en')
    expect(stripeElementLocale(undefined)).toBe('en')
  })
})
