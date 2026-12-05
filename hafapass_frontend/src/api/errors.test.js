import { afterEach, describe, expect, it } from 'vitest'
import i18next from 'i18next'
import en from '../locales/en.json'
import {
  API_ERROR_CODE_KEYS,
  apiErrorCode,
  apiErrorCodeMessage,
  apiErrorMessage,
  isOfflineError,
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
      expect(apiErrorMessage(err, 'Fallback', tJa)).toBe(`JA:${key}`)
    }
  })

  it('maps error_code payloads (such as unsupported_pdf_text) through i18next', async () => {
    const tJa = await createTranslator('ja')
    const err = { response: { status: 422, data: { error_code: 'unsupported_pdf_text', error: 'Unsupported characters' } } }
    expect(apiErrorMessage(err, 'Fallback', tJa)).toBe('JA:buyerErrors.codes.unsupported_pdf_text')
  })

  it('preserves uncoded server error strings when no known code is present', async () => {
    const tJa = await createTranslator('ja')
    const err = { response: { status: 422, data: { error: 'Seat A1 is already held.' } } }
    expect(apiErrorCodeMessage(err, tJa)).toBeNull()
    expect(apiErrorMessage(err, 'Fallback', tJa)).toBe('Seat A1 is already held.')
  })

  it('resolves timeout errors via i18next slowConnectionMessage', async () => {
    const tJa = await createTranslator('ja')
    const err = { isTimeout: true, code: 'ECONNABORTED', message: 'timeout of 20000ms exceeded' }
    expect(isOfflineError(err)).toBe(false)
    expect(slowConnectionMessage(tJa)).toBe('JA:common.slowConnection')
    expect(apiErrorMessage(err, 'Fallback', tJa)).toBe('JA:common.slowConnection')
  })

  it('resolves offline errors via i18next offlineConnectionMessage without misclassifying aborts', async () => {
    const tJa = await createTranslator('ja')
    const networkErr = { code: 'ERR_NETWORK', message: 'Network Error' }
    expect(isOfflineError(networkErr)).toBe(true)
    expect(offlineConnectionMessage(tJa)).toBe('JA:buyerErrors.offlineConnection')
    expect(apiErrorMessage(networkErr, 'Fallback', tJa)).toBe('JA:buyerErrors.offlineConnection')

    Object.defineProperty(window.navigator, 'onLine', { configurable: true, value: false })
    const offlineErr = new Error('Failed to fetch')
    expect(isOfflineError(offlineErr)).toBe(true)
    expect(apiErrorMessage(offlineErr, 'Fallback', tJa)).toBe('JA:buyerErrors.offlineConnection')

    const aborted = { code: 'ECONNABORTED', message: 'Request aborted' }
    const canceled = { code: 'ERR_CANCELED', message: 'Canceled' }
    expect(isOfflineError(aborted)).toBe(false)
    expect(isOfflineError(canceled)).toBe(false)
    expect(apiErrorMessage(aborted, 'Fallback', tJa)).toBe('Fallback')
    expect(apiErrorMessage(canceled, 'Fallback', tJa)).toBe('Fallback')
  })

  it('falls back cleanly for HTTP 429 without fallback and for Blob error responses', async () => {
    const tJa = await createTranslator('ja')
    expect(apiErrorMessage({ response: { status: 429, data: {} } }, null, tJa)).toBe('JA:buyerErrors.tooManyRequests')
    expect(apiErrorMessage({ response: { status: 500, data: new Blob(['oops']) } }, 'Fallback', tJa)).toBe('Fallback')
  })
})
