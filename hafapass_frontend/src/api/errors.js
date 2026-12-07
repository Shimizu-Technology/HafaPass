import i18next from 'i18next'
import { normalizeLanguage } from '../utils/locale'

// Kept apart from the axios client so pages can use these helpers while
// tests replace the client itself.

// A stalled request on venue Wi-Fi or a weak signal must end with a message,
// not a spinner. File downloads (CSV, PDF, wallet passes) get longer.
export const DEFAULT_TIMEOUT_MS = 20_000
export const DOWNLOAD_TIMEOUT_MS = 60_000
// Order and payment writes without an idempotency key wait longer: giving up
// early leaves the buyer unsure whether the action happened.
export const SLOW_WRITE_TIMEOUT_MS = 45_000
// File uploads sent through the API (FormData bodies) can take minutes on a
// weak signal.
export const UPLOAD_TIMEOUT_MS = 120_000

// Known buyer-facing API error codes mapped to i18next catalog keys so
// localized buyer surfaces resolve structured backend conditions through i18next.
export const API_ERROR_CODE_KEYS = Object.freeze({
  checkout_busy: 'buyerErrors.codes.checkout_busy',
  waiting_room_required: 'buyerErrors.codes.waiting_room_required',
  waiting_room_network_limit: 'buyerErrors.codes.waiting_room_network_limit',
  invalid_waiting_room_id: 'buyerErrors.codes.invalid_waiting_room_id',
  price_changed: 'buyerErrors.codes.price_changed',
  sales_closed: 'buyerErrors.codes.sales_closed',
  attendee_grouping_changed: 'buyerErrors.codes.attendee_grouping_changed',
  age_confirmation_refresh_required: 'buyerErrors.codes.age_confirmation_refresh_required',
  unsupported_pdf_text: 'buyerErrors.codes.unsupported_pdf_text',
  offer_withdrawn: 'buyerErrors.codes.offer_withdrawn',
  upload_temporarily_unavailable: 'buyerErrors.codes.upload_temporarily_unavailable',
  no_change: 'buyerErrors.codes.no_change',
  wrong_event: 'buyerErrors.codes.wrong_event',
  change_not_refundable: 'buyerErrors.codes.change_not_refundable',
  ordered_after_change: 'buyerErrors.codes.ordered_after_change',
  accepted_later_change: 'buyerErrors.codes.accepted_later_change',
  event_cancelled: 'buyerErrors.codes.event_cancelled',
  event_closed: 'buyerErrors.codes.event_closed',
  event_not_found: 'buyerErrors.codes.event_not_found',
  deadline_passed: 'buyerErrors.codes.deadline_passed',
  no_tickets: 'buyerErrors.codes.no_tickets',
  verified_order_link_required: 'buyerAccount.privacyRequests.guestSubmitFailed',
  privacy_challenge_delivery_failed: 'buyerAccount.privacyRequests.codeSendRetryable',
  invalid_or_expired_challenge: 'buyerAccount.privacyRequests.codeInvalid',
  invalid_privacy_request_kind: 'buyerAccount.privacyRequests.invalidKind',
  verified_email_required: 'buyerAccount.privacyRequests.verifiedEmailRequired',
  waiver_link_not_found: 'waivers.signPage.linkInvalidOrUnavailable',
  waiver_already_signed: 'waivers.signPage.alreadySignedError',
  waiver_expired: 'waivers.signPage.expired',
  waiver_revoked: 'waivers.signPage.revoked',
  waiver_cancelled: 'waivers.signPage.cancelled',
  waiver_version_mismatch: 'waivers.signPage.versionMismatchError',
  waiver_pass_updated: 'waivers.signPage.passUpdatedError',
  waiver_minor_age_invalid: 'waivers.errors.minorAgeInvalid',
  waiver_minor_dob_invalid: 'waivers.errors.minorDobInvalid',
  waiver_validation_failed: 'waivers.signPage.submitFallbackError',
  waitlist_ticket_type_not_found: 'buyer.WaitlistForm.errors.ticketTypeNotFound',
  waitlist_already_joined: 'buyer.WaitlistForm.errors.alreadyJoined',
  waitlist_invalid_email: 'buyer.WaitlistForm.errors.invalidEmail',
  waitlist_invalid_quantity: 'buyer.WaitlistForm.errors.invalidQuantity',
  waitlist_validation_failed: 'buyer.WaitlistForm.validationFailed',
  waitlist_entry_not_found: 'buyer.WaitlistForm.errors.entryNotFound',
  waitlist_entry_inactive: 'buyer.WaitlistForm.errors.entryInactive',
})

const translate = (t, key, options) => (typeof t === 'function' ? t(key, options) : i18next.t(key, options))

export function isEnglishLanguage(language) {
  const active = language ?? (i18next.isInitialized ? (i18next.resolvedLanguage || i18next.language) : 'en')
  return (normalizeLanguage(active) || 'en') === 'en'
}

export const isTimeoutError = error => Boolean(error?.isTimeout)

// Report offline copy only when the browser explicitly reports offline.
// Generic Axios ERR_NETWORK failures while online (server down, CORS, proxy)
// fall through to isNetworkError / neutral copy.
export function isOfflineError(error) {
  if (!error || error.response || isTimeoutError(error)) return false
  if (error.code === 'ERR_CANCELED' || error.code === 'ECONNABORTED') return false
  return typeof navigator !== 'undefined' && navigator.onLine === false
}

export function isNetworkError(error) {
  if (!error || error.response || isTimeoutError(error) || isOfflineError(error)) return false
  return error.code === 'ERR_NETWORK'
}

export const slowConnectionMessage = (t) => translate(t, 'common.slowConnection')
export const offlineConnectionMessage = (t) => translate(t, 'buyerErrors.offlineConnection')
export const networkConnectionMessage = (t) => translate(t, 'buyerErrors.networkConnection')

export function apiErrorCode(error) {
  const data = error?.response?.data
  if (!data || typeof data !== 'object') return null
  return data.code || data.error_code || null
}

export function apiErrorCodeMessage(error, t) {
  const code = apiErrorCode(error)
  if (!code || !Object.hasOwn(API_ERROR_CODE_KEYS, code)) return null
  return translate(t, API_ERROR_CODE_KEYS[code])
}

// Catch-all validation codes that may accompany specific English server
// error/errors prose. On English surfaces we preserve the specific server
// detail when present; on non-English surfaces (or when no detail is returned)
// we resolve the localized catch-all catalog key.
const CATCH_ALL_ERROR_CODES = Object.freeze({
  waiver_validation_failed: true,
  waitlist_validation_failed: true,
})

const isCatchAllErrorCode = (code) => Boolean(code && Object.hasOwn(CATCH_ALL_ERROR_CODES, code))

function serverErrorDetail(error) {
  const data = error?.response?.data
  if (!data || typeof data !== 'object') return null
  if (typeof data.error === 'string' && data.error.trim()) {
    return data.error.trim()
  }
  if (Array.isArray(data.errors)) {
    const messages = data.errors
      .filter(item => typeof item === 'string' && item.trim())
      .map(item => item.trim())
    if (messages.length > 0) return messages.join(', ')
  }
  return null
}

// Structured API error code first (localized), except catch-all validation
// codes on English surfaces where specific server detail is preserved; then
// the server's own explanation, then timeout / offline / neutral network
// notices, then fallback.
export function apiErrorMessage(error, fallback, t, { language } = {}) {
  const code = apiErrorCode(error)
  const detail = serverErrorDetail(error)
  if (isCatchAllErrorCode(code) && isEnglishLanguage(language) && detail) {
    return detail
  }
  const mapped = apiErrorCodeMessage(error, t)
  if (mapped) return mapped
  if (detail) return detail
  if (isTimeoutError(error)) return slowConnectionMessage(t)
  if (isOfflineError(error)) return offlineConnectionMessage(t)
  if (isNetworkError(error)) return networkConnectionMessage(t)
  if (error?.response?.status === 429 && !fallback) return translate(t, 'buyerErrors.tooManyRequests')
  return fallback
}

// Buyer-boundary error resolution: prefers stable localized error codes and
// localized transport notices, preserves specific English server detail for
// catch-all validation codes (and uncoded errors) on English surfaces unless
// preferFallback is set, and avoids leaking raw English backend prose onto
// non-English buyer surfaces.
export function buyerApiErrorMessage(error, fallback, t, { language, preferFallback = false } = {}) {
  const code = apiErrorCode(error)
  const detail = serverErrorDetail(error)
  if (!preferFallback && isCatchAllErrorCode(code) && isEnglishLanguage(language) && detail) {
    return detail
  }
  const mapped = apiErrorCodeMessage(error, t)
  if (mapped) return mapped
  if (isTimeoutError(error)) return slowConnectionMessage(t)
  if (isOfflineError(error)) return offlineConnectionMessage(t)
  if (isNetworkError(error)) return networkConnectionMessage(t)
  if (error?.response?.status === 429 && !fallback) return translate(t, 'buyerErrors.tooManyRequests')
  if (!preferFallback && isEnglishLanguage(language) && detail) {
    return detail
  }
  return fallback
}
