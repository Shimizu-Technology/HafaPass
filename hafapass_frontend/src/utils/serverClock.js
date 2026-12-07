import i18next from 'i18next'
import { DEFAULT_EVENT_TIME_ZONE } from './eventTime'
import { activeIntlLocale, DEFAULT_LANGUAGE, normalizeLanguage } from './locale'

let serverClockOffsetMs = 0
let clockSample

export function syncServerClock(serverNow) {
  const timestamp = Date.parse(serverNow)
  if (!Number.isFinite(timestamp) || (clockSample && timestamp < getServerNow())) return
  const clientNow = Date.now()
  serverClockOffsetMs = timestamp - clientNow
  // The monotonic clock keeps elapsed time stable when the device clock changes.
  clockSample = { timestamp, clientNow, monotonicNow: performance.now() }
}

export function getServerNow(fallbackOffsetMs = 0) {
  return clockSample
    ? clockSample.clientNow + (performance.now() - clockSample.monotonicNow) + serverClockOffsetMs
    : Date.now() + fallbackOffsetMs
}

function translationLanguage(locale) {
  return normalizeLanguage(locale) || DEFAULT_LANGUAGE
}

function zonePart(timestamp, timeZone, timeZoneName, locale = activeIntlLocale()) {
  return new Intl.DateTimeFormat(locale, { timeZone, timeZoneName })
    .formatToParts(timestamp).find(part => part.type === 'timeZoneName')?.value
}

export function scheduleTimezoneLabel(timeZone = DEFAULT_EVENT_TIME_ZONE, { locale = activeIntlLocale() } = {}) {
  return timeZone === DEFAULT_EVENT_TIME_ZONE
    ? i18next.t('eventTime.guamTimeFull', { lng: translationLanguage(locale) })
    : timeZone
}

export function formatScheduleTime(value, timeZone = DEFAULT_EVENT_TIME_ZONE, { includeLocal = true, locale = activeIntlLocale() } = {}) {
  const timestamp = Date.parse(value)
  if (!Number.isFinite(timestamp)) return ''
  const lng = translationLanguage(locale)
  const dateOptions = { weekday: 'short', month: 'short', day: 'numeric' }
  const timeOptions = { hour: 'numeric', minute: '2-digit' }
  // Preserve second-level cutoffs when the organizer sets one.
  if (timestamp % 60_000 !== 0) timeOptions.second = '2-digit'
  const date = zone => new Intl.DateTimeFormat(locale, { ...dateOptions, timeZone: zone }).format(timestamp)
  const time = zone => new Intl.DateTimeFormat(locale, { ...timeOptions, timeZone: zone }).format(timestamp)
  const zoneName = zonePart(timestamp, timeZone, 'short', locale)
  const eventLabel = timeZone === DEFAULT_EVENT_TIME_ZONE
    ? i18next.t('eventTime.guamTimeShort', { lng })
    : i18next.t('eventTime.zoneTimeLabel', { lng, timeZone, zoneName })
  const label = i18next.t('eventTime.dateTimeWithZone', {
    lng,
    date: date(timeZone),
    time: time(timeZone),
    zone: eventLabel,
  })
  if (!includeLocal) return label

  const localZone = Intl.DateTimeFormat().resolvedOptions().timeZone
  const canonicalEventZone = new Intl.DateTimeFormat(locale, { timeZone }).resolvedOptions().timeZone
  if (localZone === canonicalEventZone) return label

  const localZoneName = zonePart(timestamp, localZone, 'short', locale)
  if (date(localZone) === date(timeZone)) {
    return i18next.t('eventTime.withLocalTime', {
      lng,
      eventTime: label,
      time: time(localZone),
      zone: localZoneName,
    })
  }
  return i18next.t('eventTime.withLocalDateTime', {
    lng,
    eventTime: label,
    date: date(localZone),
    time: time(localZone),
    zone: localZoneName,
  })
}
