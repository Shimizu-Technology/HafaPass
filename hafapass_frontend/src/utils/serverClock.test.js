import { afterEach, expect, it, vi } from 'vitest'
import i18next from 'i18next'
import { configureEnabledLanguages, setActiveLanguage } from './locale'
import { formatScheduleTime, getServerNow, scheduleTimezoneLabel, syncServerClock } from './serverClock'

const originalSupported = [...(i18next.options.supportedLngs || ['en'])]

async function enableJapaneseTranslations(bundle) {
  configureEnabledLanguages('en,ja')
  i18next.options.supportedLngs = ['en', 'ja', 'cimode']
  i18next.services.languageUtils.supportedLngs = ['en', 'ja', 'cimode']
  i18next.services.languageUtils.resolveHierarchyCache = {}
  await i18next.changeLanguage('ja')
  i18next.addResourceBundle('ja', 'translation', bundle, true, true)
  setActiveLanguage('ja')
}

afterEach(async () => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  i18next.removeResourceBundle('ja', 'translation')
  i18next.options.supportedLngs = originalSupported
  i18next.services.languageUtils.supportedLngs = originalSupported
  i18next.services.languageUtils.resolveHierarchyCache = {}
  window.history.replaceState({}, '', '/')
  setActiveLanguage('en')
  configureEnabledLanguages('en')
  await i18next.changeLanguage('en')
})

it('anchors server time even when the client clock is spoofed and changes again', () => {
  vi.useFakeTimers({ toFake: ['Date', 'performance'] })
  vi.setSystemTime(new Date('2035-01-01T00:00:00Z'))
  syncServerClock('2027-05-01T13:58:59.000Z')
  expect(getServerNow()).toBe(Date.parse('2027-05-01T13:58:59Z'))
  vi.setSystemTime(new Date('2036-01-01T00:00:00Z'))
  vi.advanceTimersByTime(1000)
  expect(getServerNow()).toBe(Date.parse('2027-05-01T13:59:00Z'))
})

it('ignores a delayed server sample older than the extrapolated server clock', () => {
  vi.useFakeTimers({ toFake: ['Date', 'performance'] })
  vi.setSystemTime(new Date('2027-05-01T14:00:00Z'))
  syncServerClock('2027-05-01T14:00:00.000Z')
  vi.advanceTimersByTime(10_000)
  // A response stamped 1s after the first sample arriving 10s later must not move clock backward.
  syncServerClock('2027-05-01T14:00:01.000Z')
  expect(getServerNow()).toBe(Date.parse('2027-05-01T14:00:10Z'))
})

it.each([
  ['America/Los_Angeles', ' (6:59 AM PDT your time)'],
  ['Pacific/Guam', ''],
])('renders Guam time and conditionally appends the local time for %s', (localZone, suffix) => {
  const DateTimeFormat = Intl.DateTimeFormat
  vi.spyOn(Intl, 'DateTimeFormat').mockImplementation(function (locale, options) {
    return new DateTimeFormat(locale, { timeZone: localZone, ...options })
  })
  expect(formatScheduleTime('2026-05-01T13:59:00Z', 'Pacific/Guam')).toBe(
    `Fri, May 1 at 11:59 PM Guam time (ChST)${suffix}`,
  )
})

it('formats Guam time (ChST, UTC+10) vs. JST (UTC+9) including midnight rollover without altering instants', () => {
  const DateTimeFormat = Intl.DateTimeFormat
  vi.spyOn(Intl, 'DateTimeFormat').mockImplementation(function (locale, options) {
    return new DateTimeFormat(locale, { timeZone: 'Asia/Tokyo', ...options })
  })

  // Same calendar day: 2026-05-01T13:59:00Z = May 1 11:59 PM ChST / May 1 10:59 PM JST
  expect(formatScheduleTime('2026-05-01T13:59:00Z', 'Pacific/Guam')).toMatch(
    /^Fri, May 1 at 11:59 PM Guam time \(ChST\) \(10:59 PM (JST|GMT\+9) your time\)$/,
  )

  // Midnight rollover: 2026-05-01T14:30:00Z = May 2 12:30 AM ChST / May 1 11:30 PM JST
  expect(formatScheduleTime('2026-05-01T14:30:00Z', 'Pacific/Guam')).toMatch(
    /^Sat, May 2 at 12:30 AM Guam time \(ChST\) \(Fri, May 1 at 11:30 PM (JST|GMT\+9) your time\)$/,
  )

  // Year rollover across midnight: 2026-12-31T14:30:00Z = Jan 1 12:30 AM ChST / Dec 31 11:30 PM JST
  expect(formatScheduleTime('2026-12-31T14:30:00Z', 'Pacific/Guam')).toMatch(
    /^Fri, Jan 1 at 12:30 AM Guam time \(ChST\) \(Thu, Dec 31 at 11:30 PM (JST|GMT\+9) your time\)$/,
  )

  // Second-level expiry cutoffs stay intact across time zones
  expect(formatScheduleTime('2026-05-01T14:00:30Z', 'Pacific/Guam')).toMatch(
    /^Sat, May 2 at 12:00:30 AM Guam time \(ChST\) \(Fri, May 1 at 11:00:30 PM (JST|GMT\+9) your time\)$/,
  )
})

it('formats schedule dates using the requested interface locale', () => {
  const formatted = formatScheduleTime('2026-05-01T13:59:00Z', 'Pacific/Guam', { includeLocal: false, locale: 'ja-JP' })
  expect(formatted).toContain('5月1日')
  expect(formatted).toContain('Guam time (ChST)')
})

it('resolves Guam timezone labels, connectors, and local time copy through i18next while keeping workspace/scanner English', async () => {
  await enableJapaneseTranslations({
    eventTime: {
      guamTimeShort: 'グアム時間 (ChST)',
      guamTimeFull: 'グアム時間 (ChST, UTC+10)',
      zoneTimeLabel: '{{timeZone}} 時間 ({{zoneName}})',
      dateTimeWithZone: '{{date}} {{time}} {{zone}}',
      withLocalTime: '{{eventTime}} (現地時間 {{time}} {{zone}})',
      withLocalDateTime: '{{eventTime}} (現地時間 {{date}} {{time}} {{zone}})',
    },
  })

  expect(scheduleTimezoneLabel('Pacific/Guam')).toBe('グアム時間 (ChST, UTC+10)')
  expect(scheduleTimezoneLabel('Asia/Tokyo')).toBe('Asia/Tokyo')

  const DateTimeFormat = Intl.DateTimeFormat
  vi.spyOn(Intl, 'DateTimeFormat').mockImplementation(function (locale, options) {
    return new DateTimeFormat(locale, { timeZone: 'Asia/Tokyo', ...options })
  })

  const rolloverJa = formatScheduleTime('2026-05-01T14:30:00Z', 'Pacific/Guam')
  expect(rolloverJa).toContain('グアム時間 (ChST)')
  expect(rolloverJa).toContain('現地時間')
  expect(rolloverJa).toContain('5月2日')
  expect(rolloverJa).toContain('5月1日')
  expect(rolloverJa).not.toContain(' at ')
  expect(rolloverJa).not.toContain('your time')

  const sameDayJa = formatScheduleTime('2026-05-01T13:59:00Z', 'Pacific/Guam')
  expect(sameDayJa).toContain('グアム時間 (ChST)')
  expect(sameDayJa).toContain('現地時間 22:59 JST')

  const nonGuamJa = formatScheduleTime('2026-05-01T13:59:00Z', 'America/Los_Angeles', { includeLocal: false })
  expect(nonGuamJa).toContain('America/Los_Angeles 時間')

  // Workspace / scanner routes stay English even when Japanese is active
  window.history.replaceState({}, '', '/dashboard/scanner')
  expect(scheduleTimezoneLabel('Pacific/Guam')).toBe('Guam time (ChST, UTC+10)')
  expect(formatScheduleTime('2026-05-01T14:30:00Z', 'Pacific/Guam')).toContain('Guam time (ChST)')
  expect(formatScheduleTime('2026-05-01T14:30:00Z', 'Pacific/Guam')).toContain('your time')
})
