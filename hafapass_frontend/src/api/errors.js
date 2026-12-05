import i18next from 'i18next'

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
  deadline_passed: 'buyerErrors.codes.deadline_passed',
  no_tickets: 'buyerErrors.codes.no_tickets',
})

const translate = (t, key, options) => (typeof t === 'function' ? t(key, options) : i18next.t(key, options))

export const isTimeoutError = error => Boolean(error?.isTimeout)

export function isOfflineError(error) {
  if (!error || error.response || isTimeoutError(error)) return false
  if (error.code === 'ERR_CANCELED' || error.code === 'ECONNABORTED') return false
  if (error.code === 'ERR_NETWORK') return true
  return typeof navigator !== 'undefined' && navigator.onLine === false
}

export const slowConnectionMessage = (t) => translate(t, 'common.slowConnection')
export const offlineConnectionMessage = (t) => translate(t, 'buyerErrors.offlineConnection')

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

// Structured API error code first (localized), then the server's own
// explanation, then timeout / offline notices, then the caller's fallback.
export function apiErrorMessage(error, fallback, t) {
  const mapped = apiErrorCodeMessage(error, t)
  if (mapped) return mapped
  const data = error?.response?.data
  if (data && typeof data === 'object' && typeof data.error === 'string' && data.error) {
    return data.error
  }
  if (isTimeoutError(error)) return slowConnectionMessage(t)
  if (isOfflineError(error)) return offlineConnectionMessage(t)
  if (error?.response?.status === 429 && !fallback) return translate(t, 'buyerErrors.tooManyRequests')
  return fallback
}
