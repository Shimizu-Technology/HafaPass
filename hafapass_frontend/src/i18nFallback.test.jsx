import { createInstance } from 'i18next'
import { I18nextProvider, initReactI18next, useTranslation } from 'react-i18next'
import { render, screen } from '@testing-library/react'
import { describe, expect, it } from 'vitest'

import en from './locales/en.json'
import { createBuyerI18nOptions, createLazyLocaleBackend, sanitizeLocaleCatalog } from './i18n'

const TARGET_LOCALES = ['ja', 'ko', 'zh', 'zh-Hant', 'tl', 'pt']
const ALL_LOCALES = ['en', ...TARGET_LOCALES]

const SYNTHETIC_ENGLISH = {
  nav: {
    events: 'Browse events',
    greeting: 'Welcome, {{name}}',
  },
  checkout: {
    confirm: 'Complete order',
  },
}

async function initBuyerInstance({ loaders = {}, englishResources = SYNTHETIC_ENGLISH, initialLng = 'en' } = {}) {
  const instance = createInstance()
  await instance
    .use(createLazyLocaleBackend(loaders))
    .use(initReactI18next)
    .init({
      ...createBuyerI18nOptions({ englishResources, supportedLngs: ALL_LOCALES }),
      lng: initialLng,
    })
  return instance
}

function SampleBuyerCopy() {
  const { t } = useTranslation()
  return (
    <div>
      <p data-testid="events">{t('nav.events')}</p>
      <p data-testid="greeting">{t('nav.greeting', { name: 'Ana' })}</p>
      <p data-testid="confirm">{t('checkout.confirm')}</p>
    </div>
  )
}

describe('buyer UI runtime locale fallback', () => {
  it.each(TARGET_LOCALES)('returns English cleanly for %s when the target catalog file is missing', async locale => {
    const instance = await initBuyerInstance({ loaders: {} })
    await instance.changeLanguage(locale)

    expect(instance.t('nav.events')).toBe('Browse events')
    expect(instance.t('nav.greeting', { name: 'Ana' })).toBe('Welcome, Ana')
    expect(instance.t('checkout.confirm')).toBe('Complete order')

    const withRealEnglish = await initBuyerInstance({ loaders: {}, englishResources: en })
    await withRealEnglish.changeLanguage(locale)
    expect(en.nav.events).toBeTruthy()
    expect(withRealEnglish.t('nav.events')).toBe(en.nav.events)
    expect(withRealEnglish.t('nav.findMyTickets')).toBe(en.nav.findMyTickets)
  })

  it.each(TARGET_LOCALES)('returns English cleanly for %s when the target catalog is empty or contains blank entries', async locale => {
    const emptyCases = [
      { label: 'empty object', loader: async () => ({ default: {} }) },
      { label: 'nested empty objects', loader: async () => ({ default: { nav: {}, checkout: {} } }) },
      { label: 'empty and whitespace strings', loader: async () => ({ default: { nav: { events: '', greeting: '   ' }, checkout: { confirm: null } } }) },
      { label: 'null default export', loader: async () => ({ default: null }) },
      { label: 'null module', loader: async () => null },
      { label: 'non-object default export', loader: async () => ({ default: ['unexpected'] }) },
    ]

    for (const testCase of emptyCases) {
      const instance = await initBuyerInstance({
        loaders: { [`./locales/${locale}.json`]: testCase.loader },
      })
      await instance.changeLanguage(locale)

      expect(instance.t('nav.events'), testCase.label).toBe('Browse events')
      expect(instance.t('nav.greeting', { name: 'Ana' }), testCase.label).toBe('Welcome, Ana')
      expect(instance.t('checkout.confirm'), testCase.label).toBe('Complete order')
    }
  })

  it.each(TARGET_LOCALES)('returns English cleanly for %s when the target resource fails to load or throws synchronously', async locale => {
    const rejecting = await initBuyerInstance({
      loaders: {
        [`./locales/${locale}.json`]: async () => {
          throw new Error(`chunk unavailable for ${locale}`)
        },
      },
    })
    await rejecting.changeLanguage(locale)

    const { unmount } = render(
      <I18nextProvider i18n={rejecting}>
        <SampleBuyerCopy />
      </I18nextProvider>,
    )
    expect(screen.getByTestId('events')).toHaveTextContent('Browse events')
    expect(screen.getByTestId('greeting')).toHaveTextContent('Welcome, Ana')
    expect(screen.getByTestId('confirm')).toHaveTextContent('Complete order')
    unmount()

    const throwing = await initBuyerInstance({
      loaders: {
        [`./locales/${locale}.json`]: () => {
          throw new Error(`sync loader error for ${locale}`)
        },
      },
    })
    await throwing.changeLanguage(locale)
    expect(throwing.t('nav.events')).toBe('Browse events')
  })

  it('falls back directly from zh-Hant to English even when zh is already loaded in memory', async () => {
    const loaders = {
      './locales/zh.json': async () => ({
        default: {
          nav: { events: 'ZH_SYNTHETIC_EVENTS', greeting: 'ZH_SYNTHETIC {{name}}' },
        },
      }),
      './locales/zh-Hant.json': async () => ({ default: {} }),
    }
    const instance = await initBuyerInstance({ loaders })

    await instance.changeLanguage('zh')
    expect(instance.t('nav.events')).toBe('ZH_SYNTHETIC_EVENTS')

    await instance.changeLanguage('zh-Hant')
    expect(instance.t('nav.events')).toBe('Browse events')
    expect(instance.t('nav.greeting', { name: 'Ana' })).toBe('Welcome, Ana')
  })

  it('keeps valid synthetic target entries while falling back to English for blank or missing keys', async () => {
    const instance = await initBuyerInstance({
      loaders: {
        './locales/ja.json': async () => ({
          default: {
            nav: { events: 'JA_SYNTHETIC_EVENTS', greeting: '   ' },
          },
        }),
      },
    })
    await instance.changeLanguage('ja')

    expect(instance.t('nav.events')).toBe('JA_SYNTHETIC_EVENTS')
    expect(instance.t('nav.greeting', { name: 'Ana' })).toBe('Welcome, Ana')
    expect(instance.t('checkout.confirm')).toBe('Complete order')
  })

  it('sanitizes non-object and blank-only catalogs to empty objects', () => {
    expect(sanitizeLocaleCatalog(null)).toEqual({})
    expect(sanitizeLocaleCatalog('bad')).toEqual({})
    expect(sanitizeLocaleCatalog({ a: '', b: '  ', c: { d: '' } })).toEqual({})
    expect(sanitizeLocaleCatalog({ a: 'OK', b: { c: 'FINE', d: '  ' } })).toEqual({ a: 'OK', b: { c: 'FINE' } })
  })
})
