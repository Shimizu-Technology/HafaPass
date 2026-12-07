import { DEFAULT_LANGUAGE, enabledLanguageCode } from './locale'

// The card form runs inside Stripe's iframe, so it is localized by Stripe, not
// by our catalogs. Values come from StripeElementLocale in @stripe/stripe-js:
// Traditional Chinese follows our zh-Hant-TW formatting, Portuguese our pt-BR,
// and Filipino (our "tl") is Stripe's "fil".
export const STRIPE_ELEMENT_LOCALES = {
  en: 'en',
  ko: 'ko',
  pt: 'pt-BR',
  ja: 'ja',
  'zh-Hant': 'zh-TW',
  zh: 'zh',
  tl: 'fil',
}

// A language that is not enabled keeps the card form in English, like the rest of checkout.
/** @returns {import('@stripe/stripe-js').StripeElementLocale} */
export function stripeElementLocale(language) {
  return STRIPE_ELEMENT_LOCALES[enabledLanguageCode(language) || DEFAULT_LANGUAGE]
}
