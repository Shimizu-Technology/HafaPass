import { afterEach, describe, expect, it } from 'vitest'
import i18next from 'i18next'
import en from '../locales/en.json'
import {
  API_ERROR_CODE_KEYS,
  apiErrorCode,
  apiErrorCodeMessage,
  apiErrorMessage,
  buyerApiErrorMessage,
  isNetworkError,
  isOfflineError,
  networkConnectionMessage,
  offlineConnectionMessage,
  slowConnectionMessage,
} from './errors'

function fakeResources(source, path = '') {
  return Object.fromEntries(Object.entries(source).map(([key, value]) => {
    const full = path ? `${path}.${key}` : key
    return [key, typeof value === 'object' ? fakeResources(value, full) : `JA:${full}`]
  }))
}

async function createTranslator(lng = 'en') {
  const instance = i18next.createInstance()
  await instance.init({
    lng,
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ja: { translation: fakeResources(en) },
    },
    interpolation: { escapeValue: false },
  })
  return instance.t.bind(instance)
}

describe('buyer API error-code mapping and offline/timeout resolution', () => {
  const originalOnLine = Object.getOwnPropertyDescriptor(window.navigator, 'onLine')

  afterEach(() => {
    if (originalOnLine) {
      Object.defineProperty(window.navigator, 'onLine', originalOnLine)
    } else {
      delete window.navigator.onLine
    }
  })

  it('maps every registered buyer API error code to a real catalog entry in en.json', async () => {
    const tEn = await createTranslator('en')
    const tJa = await createTranslator('ja')

    for (const [code, key] of Object.entries(API_ERROR_CODE_KEYS)) {
      const enValue = key.split('.').reduce((cursor, part) => cursor?.[part], en)
      expect(typeof enValue).toBe('string')
      expect(enValue.length).toBeGreaterThan(0)

      const err = { response: { status: 422, data: { code, error: 'Raw English server string' } } }
      expect(apiErrorCode(err)).toBe(code)
      expect(apiErrorCodeMessage(err, tEn)).toBe(enValue)
      expect(apiErrorMessage(err, 'Fallback', tJa, { language: 'ja' })).toBe(`JA:${key}`)
      expect(buyerApiErrorMessage(err, 'Fallback', tJa, { language: 'ja' })).toBe(`JA:${key}`)
    }
  })

  it('maps error_code payloads (such as unsupported_pdf_text) through i18next', async () => {
    const tJa = await createTranslator('ja')
    const err = { response: { status: 422, data: { error_code: 'unsupported_pdf_text', error: 'Unsupported characters' } } }
    expect(apiErrorMessage(err, 'Fallback', tJa, { language: 'ja' })).toBe('JA:buyerErrors.codes.unsupported_pdf_text')
  })

  it('preserves specific English server detail for catch-all validation codes while keeping generic fallback and non-English localization', async () => {
    const tEn = await createTranslator('en')
    const tJa = await createTranslator('ja')

    const waiverDetailErr = {
      response: {
        status: 422,
        data: {
          code: 'waiver_validation_failed',
          error: 'Participant name for Player Liability Waiver is too long',
        },
      },
    }
    expect(apiErrorMessage(waiverDetailErr, 'Fallback', tEn)).toBe('Participant name for Player Liability Waiver is too long')
    expect(apiErrorMessage(waiverDetailErr, 'Fallback', tEn, { language: 'en' })).toBe('Participant name for Player Liability Waiver is too long')
    expect(buyerApiErrorMessage(waiverDetailErr, 'Fallback', tEn, { language: 'en' })).toBe('Participant name for Player Liability Waiver is too long')
    expect(buyerApiErrorMessage(waiverDetailErr, 'Fallback', tEn, { language: 'en', preferFallback: true })).toBe(en.waivers.signPage.submitFallbackError)
    expect(apiErrorMessage(waiverDetailErr, 'Fallback', tJa, { language: 'ja' })).toBe('JA:waivers.signPage.submitFallbackError')
    expect(buyerApiErrorMessage(waiverDetailErr, 'Fallback', tJa, { language: 'ja' })).toBe('JA:waivers.signPage.submitFallbackError')

    const waiverNoDetailErr = { response: { status: 422, data: { code: 'waiver_validation_failed', error: '   ' } } }
    expect(apiErrorMessage(waiverNoDetailErr, 'Fallback', tEn, { language: 'en' })).toBe(en.waivers.signPage.submitFallbackError)
    expect(buyerApiErrorMessage(waiverNoDetailErr, 'Fallback', tEn, { language: 'en' })).toBe(en.waivers.signPage.submitFallbackError)

    const waitlistErrorsErr = {
      response: {
        status: 422,
        data: {
          code: 'waitlist_validation_failed',
          errors: ['Phone is too long', 'Name is too long'],
        },
      },
    }
    expect(apiErrorMessage(waitlistErrorsErr, 'Fallback', tEn)).toBe('Phone is too long, Name is too long')
    expect(buyerApiErrorMessage(waitlistErrorsErr, 'Fallback', tEn, { language: 'en' })).toBe('Phone is too long, Name is too long')
    expect(apiErrorMessage(waitlistErrorsErr, 'Fallback', tJa, { language: 'ja' })).toBe('JA:buyer.WaitlistForm.validationFailed')
    expect(buyerApiErrorMessage(waitlistErrorsErr, 'Fallback', tJa, { language: 'ja' })).toBe('JA:buyer.WaitlistForm.validationFailed')

    const waitlistNoDetailErr = { response: { status: 422, data: { code: 'waitlist_validation_failed', errors: [] } } }
    expect(apiErrorMessage(waitlistNoDetailErr, 'Fallback', tEn, { language: 'en' })).toBe(en.buyer.WaitlistForm.validationFailed)
    expect(buyerApiErrorMessage(waitlistNoDetailErr, 'Fallback', tEn, { language: 'en' })).toBe(en.buyer.WaitlistForm.validationFailed)

    // Non-catch-all codes keep their mapped catalog message even in English
    const specificErr = {
      response: {
        status: 422,
        data: {
          code: 'waiver_version_mismatch',
          error: 'You must accept the current version of Player Liability Waiver',
        },
      },
    }
    expect(buyerApiErrorMessage(specificErr, 'Fallback', tEn, { language: 'en' })).toBe(en.waivers.signPage.versionMismatchError)
  })

  it('preserves uncoded server error strings in apiErrorMessage and English buyerApiErrorMessage, while localizing non-English buyer boundaries', async () => {
    const tEn = await createTranslator('en')
    const tJa = await createTranslator('ja')
    const err = { response: { status: 422, data: { error: 'Seat A1 is already held.' } } }
    expect(apiErrorCodeMessage(err, tJa)).toBeNull()
    expect(apiErrorMessage(err, 'Fallback', tJa)).toBe('Seat A1 is already held.')
    expect(buyerApiErrorMessage(err, 'English fallback', tEn, { language: 'en' })).toBe('Seat A1 is already held.')
    expect(buyerApiErrorMessage(err, 'Localized fallback', tJa, { language: 'ja' })).toBe('Localized fallback')
    expect(buyerApiErrorMessage(err, 'Forced fallback', tEn, { language: 'en', preferFallback: true })).toBe('Forced fallback')
  })

  it('resolves timeout errors via i18next slowConnectionMessage', async () => {
    const tJa = await createTranslator('ja')
    const err = { isTimeout: true, code: 'ECONNABORTED', message: 'timeout of 20000ms exceeded' }
    expect(isOfflineError(err)).toBe(false)
    expect(isNetworkError(err)).toBe(false)
    expect(slowConnectionMessage(tJa)).toBe('JA:common.slowConnection')
    expect(apiErrorMessage(err, 'Fallback', tJa)).toBe('JA:common.slowConnection')
    expect(buyerApiErrorMessage(err, 'Fallback', tJa, { language: 'ja' })).toBe('JA:common.slowConnection')
  })

  it('uses offline copy only when browser reports offline and neutral copy for generic online Axios ERR_NETWORK', async () => {
    const tJa = await createTranslator('ja')
    Object.defineProperty(window.navigator, 'onLine', { configurable: true, value: true })
    const networkErr = { code: 'ERR_NETWORK', message: 'Network Error' }
    expect(isOfflineError(networkErr)).toBe(false)
    expect(isNetworkError(networkErr)).toBe(true)
    expect(networkConnectionMessage(tJa)).toBe('JA:buyerErrors.networkConnection')
    expect(apiErrorMessage(networkErr, 'Fallback', tJa)).toBe('JA:buyerErrors.networkConnection')
    expect(buyerApiErrorMessage(networkErr, 'Fallback', tJa, { language: 'ja' })).toBe('JA:buyerErrors.networkConnection')

    Object.defineProperty(window.navigator, 'onLine', { configurable: true, value: false })
    expect(isOfflineError(networkErr)).toBe(true)
    expect(isNetworkError(networkErr)).toBe(false)
    expect(offlineConnectionMessage(tJa)).toBe('JA:buyerErrors.offlineConnection')
    expect(apiErrorMessage(networkErr, 'Fallback', tJa)).toBe('JA:buyerErrors.offlineConnection')

    const offlineErr = new Error('Failed to fetch')
    expect(isOfflineError(offlineErr)).toBe(true)
    expect(apiErrorMessage(offlineErr, 'Fallback', tJa)).toBe('JA:buyerErrors.offlineConnection')

    const aborted = { code: 'ECONNABORTED', message: 'Request aborted' }
    const canceled = { code: 'ERR_CANCELED', message: 'Canceled' }
    expect(isOfflineError(aborted)).toBe(false)
    expect(isOfflineError(canceled)).toBe(false)
    expect(isNetworkError(aborted)).toBe(false)
    expect(isNetworkError(canceled)).toBe(false)
    expect(apiErrorMessage(aborted, 'Fallback', tJa)).toBe('Fallback')
    expect(apiErrorMessage(canceled, 'Fallback', tJa)).toBe('Fallback')
  })

  it('falls back cleanly for HTTP 429 without fallback and for Blob error responses', async () => {
    const tJa = await createTranslator('ja')
    expect(apiErrorMessage({ response: { status: 429, data: {} } }, null, tJa)).toBe('JA:buyerErrors.tooManyRequests')
    expect(buyerApiErrorMessage({ response: { status: 429, data: {} } }, null, tJa, { language: 'ja' })).toBe('JA:buyerErrors.tooManyRequests')
    expect(apiErrorMessage({ response: { status: 500, data: new Blob(['oops']) } }, 'Fallback', tJa)).toBe('Fallback')
  })
})
