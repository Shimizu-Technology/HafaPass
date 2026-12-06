import i18next from 'i18next'
import { activeIntlLocale, DEFAULT_LANGUAGE, normalizeLanguage } from './locale'

// Times always show in the event's own time zone; the language only changes
// the wording and order (e.g. "Oct 21, 2026" or "2026年10月21日").
export const DEFAULT_EVENT_TIME_ZONE = 'Pacific/Guam'

function translationLanguage(locale) {
  return normalizeLanguage(locale) || DEFAULT_LANGUAGE
}

function guamTimeLabel(locale) {
  return i18next.t('eventTime.guamTime', { lng: translationLanguage(locale) })
}

const knownZones = new Map()
// The event's IANA time zone when this browser knows it, otherwise Guam. Date
// logic and display share it, so a missing or malformed zone never throws.
export function eventTimeZone(value) {
  if (typeof value !== 'string' || !value) return DEFAULT_EVENT_TIME_ZONE
  if (!knownZones.has(value)) {
    let valid = true
    try { new Intl.DateTimeFormat('en-US', { timeZone: value }) } catch { valid = false }
    knownZones.set(value, valid)
  }
  return knownZones.get(value) ? value : DEFAULT_EVENT_TIME_ZONE
}

function validDate(value) {
  if (!value) return null
  const date = new Date(value)
  return Number.isNaN(date.valueOf()) ? null : date
}

export function formatEventDate(value, timeZone = DEFAULT_EVENT_TIME_ZONE, options = {}) {
  const date = validDate(value)
  if (!date) return ''
  return date.toLocaleDateString(activeIntlLocale(), {
    timeZone,
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    ...options,
  })
}

function formatZoned(value, timeZone, options) {
  const date = validDate(value)
  if (!date) return ''
  const { locale = activeIntlLocale(), includeZone = true, ...formatOptions } = options
  const guamLabel = timeZone === DEFAULT_EVENT_TIME_ZONE && includeZone ? guamTimeLabel(locale) : null
  return new Intl.DateTimeFormat(locale, { ...formatOptions, timeZone, ...(includeZone ? { timeZoneName: 'short' } : {}) })
    .formatToParts(date)
    .map(part => (part.type === 'timeZoneName' && guamLabel ? guamLabel : part.value))
    .join('').replaceAll('\u202f', ' ')
}

export function formatEventTime(value, timeZone = DEFAULT_EVENT_TIME_ZONE, options = {}) {
  return formatZoned(value, timeZone, { hour: 'numeric', minute: '2-digit', ...options })
}

export function formatEventDateTime(value, timeZone = DEFAULT_EVENT_TIME_ZONE, options = {}) {
  return formatZoned(value, timeZone, {
    month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit', ...options,
  })
}

// Finance and platform operations use Guam time, regardless of browser locale.
export function formatPlatformDateTime(value) {
  return formatEventDateTime(value, DEFAULT_EVENT_TIME_ZONE, { locale: 'en-US' })
}

export function formatEventTimeRange(start, end, timeZone = DEFAULT_EVENT_TIME_ZONE) {
  const locale = activeIntlLocale()
  const guamLabel = timeZone === DEFAULT_EVENT_TIME_ZONE ? guamTimeLabel(locale) : null
  const keepZoneTogether = text => (guamLabel ? text.replaceAll(guamLabel, guamLabel.replaceAll(' ', '\u00a0')) : text)
  const startTime = keepZoneTogether(formatEventTime(start, timeZone, { locale }))
  if (!startTime || !validDate(end)) return startTime
  const sameLocalDay = formatEventDate(start, timeZone) === formatEventDate(end, timeZone)
  const endLabel = sameLocalDay ? formatEventTime(end, timeZone, { locale }) : formatEventDateTime(end, timeZone, { locale })
  const zone = value => new Intl.DateTimeFormat(locale, { timeZone, timeZoneName: 'short' })
    .formatToParts(validDate(value)).find(part => part.type === 'timeZoneName')?.value
  // A daylight-saving transition can change the zone label within one event.
  // Keep both labels in that case; otherwise name the zone once at the end.
  const startLabel = zone(start) === zone(end) ? formatEventTime(start, timeZone, { locale, includeZone: false }) : startTime
  return keepZoneTogether(`${startLabel} – ${endLabel}`)
}

export function toEventLocalInput(value, timeZone = DEFAULT_EVENT_TIME_ZONE, { includeSeconds = false } = {}) {
  const date = validDate(value)
  if (!date) return ''
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    ...(includeSeconds ? { second: '2-digit' } : {}),
    hourCycle: 'h23',
  }).formatToParts(date)
  const part = (type) => parts.find(item => item.type === type)?.value
  return `${part('year')}-${part('month')}-${part('day')}T${part('hour')}:${part('minute')}${includeSeconds ? `:${part('second')}` : ''}`
}

export function fromEventLocalInput(value, timeZone = DEFAULT_EVENT_TIME_ZONE) {
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(value || '')) return null
  const requested = Date.parse(`${value}:00Z`)
  if (Number.isNaN(requested)) return null
  let instant = requested
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const actual = Date.parse(`${toEventLocalInput(new Date(instant), timeZone)}:00Z`)
    instant += requested - actual
  }
  const result = new Date(instant)
  return toEventLocalInput(result, timeZone) === value ? result : null
}

export function compareLocalDateTimes(first, second) {
  return first && second ? first.localeCompare(second) : 0
}
