import i18n from 'i18next'
import { initReactI18next } from 'react-i18next'
import LanguageDetector from 'i18next-browser-languagedetector'

import en from './locales/en.json'
import {
  DEFAULT_LANGUAGE, enabledLanguageCode, getEnabledLanguages, languageFor, sanitizeStoredLanguage, setActiveLanguage,
} from './utils/locale'

// English ships in the main bundle; the other languages are separate chunks
// loaded when chosen. Their files are generated from en.json by the `gt` CLI
// (npm run translate); see docs/TRANSLATIONS.md.
const localeLoaders = import.meta.glob([
  './locales/*.json', '!./locales/en.json', '!./locales/ch.json', '!./locales/*.metadata.json',
])

export function sanitizeLocaleCatalog(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return {}
  const clean = {}
  for (const [key, entry] of Object.entries(value)) {
    if (typeof entry === 'string') {
      if (entry.trim() !== '') clean[key] = entry
    } else if (entry && typeof entry === 'object' && !Array.isArray(entry)) {
      const nested = sanitizeLocaleCatalog(entry)
      if (Object.keys(nested).length > 0) clean[key] = nested
    } else if (Array.isArray(entry) && entry.length > 0 && entry.every(item => typeof item === 'string' && item.trim() !== '')) {
      clean[key] = entry
    }
  }
  return clean
}

export function createLazyLocaleBackend(loaders = localeLoaders) {
  return {
    type: 'backend',
    read(language, namespace, callback) {
      const load = loaders[`./locales/${language}.json`]
      if (!load) return callback(null, {})
      Promise.resolve()
        .then(() => load())
        .then(
          module => callback(null, sanitizeLocaleCatalog(module?.default)),
          error => callback(error, false),
        )
    },
  }
}

export function createBuyerI18nOptions({
  englishResources = en,
  supportedLngs = getEnabledLanguages().map(language => language.code),
} = {}) {
  return {
    resources: { en: { translation: englishResources } },
    partialBundledLanguages: true,
    // Only languages enabled with VITE_ENABLED_LOCALES can be chosen or detected.
    supportedLngs,
    // "zh-Hant" must not fall back through Simplified Chinese ("zh").
    load: 'currentOnly',
    fallbackLng: DEFAULT_LANGUAGE,
    returnNull: false,
    returnEmptyString: false,
    interpolation: { escapeValue: false },
    // Show English until a language chunk arrives instead of suspending the app.
    react: { useSuspense: false },
    detection: {
      order: ['localStorage', 'navigator'],
      caches: ['localStorage'],
      // Tags that are not enabled pass through unchanged so i18next skips to the next preference.
      convertDetectedLanguage: tag => enabledLanguageCode(tag) || tag,
    },
  }
}

const lazyLocales = createLazyLocaleBackend(localeLoaders)

function applyLanguage(language) {
  const code = setActiveLanguage(language)
  if (typeof document !== 'undefined') document.documentElement.lang = languageFor(code).html
}

i18n.on('languageChanged', applyLanguage)
if (typeof window !== 'undefined') sanitizeStoredLanguage(window.localStorage)

i18n
  .use(lazyLocales)
  .use(LanguageDetector)
  .use(initReactI18next)
  .init(createBuyerI18nOptions())

applyLanguage(i18n.resolvedLanguage || i18n.language)

export default i18n
