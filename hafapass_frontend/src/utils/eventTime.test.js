import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import i18next from 'i18next'
import { configureEnabledLanguages, setActiveLanguage } from './locale'
import { formatEventDate, formatEventDateTime, formatEventTime, formatEventTimeRange, formatPlatformDateTime, fromEventLocalInput, toEventLocalInput } from './eventTime'

describe('event time formatting', () => {
  const guamSevenPm = '2026-08-15T09:00:00.000Z'

  it('renders the Guam venue time instead of the browser timezone', () => {
    expect(formatEventTime(guamSevenPm, 'Pacific/Guam')).toBe('7:00 PM Guam time')
    expect(formatEventDate(guamSevenPm, 'Pacific/Guam')).toBe('Aug 15, 2026')
  })

  it('names a different event zone and follows daylight saving time', () => {
    expect(formatEventTime('2026-08-15T09:00:00Z', 'America/New_York')).toContain('EDT')
    expect(formatEventTime('2026-01-15T09:00:00Z', 'America/New_York')).toContain('EST')
    expect(formatEventTime('invalid')).toBe('')
  })

  it('round-trips an API timestamp into a Guam datetime-local value', () => {
    expect(toEventLocalInput(guamSevenPm, 'Pacific/Guam')).toBe('2026-08-15T19:00')
    expect(fromEventLocalInput('2026-08-15T19:00', 'Pacific/Guam').toISOString()).toBe('2026-08-15T09:00:00.000Z')
  })

  it('keeps a same-day event range compact in its Guam venue timezone', () => {
    expect(formatEventTimeRange('2026-10-11T09:00:00Z', '2026-10-11T12:00:00Z', 'Pacific/Guam'))
      .toBe('7:00 PM – 10:00 PM Guam\u00a0time')
  })

  it('shows the end date after Guam midnight even when both instants have the same UTC date', () => {
    expect(formatEventTimeRange('2026-10-11T13:14:00Z', '2026-10-11T17:14:00Z', 'Pacific/Guam'))
      .toBe('11:14 PM – Oct 12, 2026, 3:14 AM Guam\u00a0time')
  })

  it('omits an extra date when different UTC days fall on the same Guam local day', () => {
    expect(formatEventTimeRange('2026-10-11T23:00:00Z', '2026-10-12T01:00:00Z', 'Pacific/Guam'))
      .toBe('9:00 AM – 11:00 AM Guam\u00a0time')
  })

  it('includes the correct year when an event continues into the next local year', () => {
    expect(formatEventTimeRange('2026-12-31T13:00:00Z', '2026-12-31T15:00:00Z', 'Pacific/Guam'))
      .toBe('11:00 PM – Jan 1, 2027, 1:00 AM Guam\u00a0time')
  })

  it('keeps AM/PM clarity across noon and both zones across a DST transition', () => {
    expect(formatEventTimeRange('2026-10-11T01:00:00Z', '2026-10-11T03:00:00Z')).toBe('11:00 AM – 1:00 PM Guam\u00a0time')
    expect(formatEventTimeRange('2026-11-01T05:30:00Z', '2026-11-01T06:30:00Z', 'America/New_York')).toBe('1:30 AM EDT – 1:30 AM EST')
  })

  it('keeps the start time for an event without an end and avoids an invalid-date label', () => {
    expect(formatEventTimeRange(guamSevenPm, null, 'Pacific/Guam')).toBe('7:00 PM Guam\u00a0time')
    expect(formatEventTimeRange(guamSevenPm, 'invalid', 'Pacific/Guam')).toBe('7:00 PM Guam\u00a0time')
  })

  it('distinguishes Guam time (ChST, UTC+10) from JST (UTC+9) across midnight rollover without altering instants', () => {
    // 2026-05-01T14:30:00Z is 2026-05-02 00:30 in Guam (UTC+10) and 2026-05-01 23:30 in Tokyo (UTC+9).
    const rolloverInstant = '2026-05-01T14:30:00.000Z'
    const oneHourLater = '2026-05-01T15:30:00.000Z'

    expect(formatEventDate(rolloverInstant, 'Pacific/Guam')).toBe('May 2, 2026')
    expect(formatEventDate(rolloverInstant, 'Asia/Tokyo')).toBe('May 1, 2026')

    expect(toEventLocalInput(rolloverInstant, 'Pacific/Guam')).toBe('2026-05-02T00:30')
    expect(toEventLocalInput(rolloverInstant, 'Asia/Tokyo')).toBe('2026-05-01T23:30')
    expect(fromEventLocalInput('2026-05-02T00:30', 'Pacific/Guam').toISOString()).toBe(rolloverInstant)
    expect(fromEventLocalInput('2026-05-01T23:30', 'Asia/Tokyo').toISOString()).toBe(rolloverInstant)

    // Same calendar day in Guam, but crosses midnight in Tokyo (May 1 11:30 PM to May 2 12:30 AM).
    expect(formatEventTimeRange(rolloverInstant, oneHourLater, 'Pacific/Guam')).toBe('12:30 AM – 1:30 AM Guam\u00a0time')
    expect(formatEventTimeRange(rolloverInstant, oneHourLater, 'Asia/Tokyo')).toMatch(/^11:30 PM – May 2, 2026, 12:30 AM (JST|GMT\+9)$/)
  })
})

describe('event time formatting in the active language', () => {
  const originalSupported = [...(i18next.options.supportedLngs || ['en'])]

  beforeEach(() => configureEnabledLanguages('ko,ja,zh-Hant,zh,tl'))
  afterEach(async () => {
    i18next.removeResourceBundle('ja', 'translation')
    i18next.options.supportedLngs = originalSupported
    i18next.services.languageUtils.supportedLngs = originalSupported
    i18next.services.languageUtils.resolveHierarchyCache = {}
    window.history.replaceState({}, '', '/')
    setActiveLanguage('en')
    configureEnabledLanguages('en')
    await i18next.changeLanguage('en')
  })

  it('keeps platform timestamps in US English and Guam time with Japanese active and translated', async () => {
    i18next.options.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.resolveHierarchyCache = {}
    await i18next.changeLanguage('ja')
    i18next.addResourceBundle('ja', 'translation', { eventTime: { guamTime: 'グアム時間' } }, true, true)
    setActiveLanguage('ja')

    expect(formatEventTime('2026-10-21T09:00:00Z')).toBe('19:00 グアム時間')
    expect(formatEventDateTime('2026-10-21T09:00:00Z')).toBe('2026年10月21日 19:00 グアム時間')
    expect(formatEventTimeRange('2026-10-11T09:00:00Z', '2026-10-11T12:00:00Z')).toBe('19:00 – 22:00 グアム時間')
    // Finance/platform timestamps remain US English and Guam time regardless of buyer locale.
    expect(formatPlatformDateTime('2026-10-21T17:00:00Z')).toBe('Oct 22, 2026, 3:00 AM Guam time')
  })

  it('keeps scanner and workspace routes in English Guam time even when Japanese is active', async () => {
    i18next.options.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.resolveHierarchyCache = {}
    await i18next.changeLanguage('ja')
    i18next.addResourceBundle('ja', 'translation', { eventTime: { guamTime: 'グアム時間' } }, true, true)
    setActiveLanguage('ja')
    window.history.replaceState({}, '', '/dashboard/scanner')

    expect(formatEventDateTime('2026-10-21T09:00:00Z')).toBe('Oct 21, 2026, 7:00 PM Guam time')
    expect(formatEventTime('2026-10-21T09:00:00Z')).toBe('7:00 PM Guam time')
  })

  it('keeps the Guam venue time while following the selected language', () => {
    const start = '2026-10-21T09:00:00Z'
    setActiveLanguage('ko')
    expect(formatEventDate(start)).toBe('2026년 10월 21일')
    // ICU releases differ on whether ko-KR renders the day period in Korean or English.
    expect(['오후 7:00 Guam time', 'PM 7:00 Guam time']).toContain(formatEventTime(start))
    setActiveLanguage('ja')
    expect(formatEventDate(start)).toBe('2026年10月21日')
    expect(formatEventTime(start)).toBe('19:00 Guam time')
    setActiveLanguage('zh-Hant')
    expect(formatEventDate(start)).toBe('2026年10月21日')
    setActiveLanguage('en')
    expect(formatEventDateTime(start)).toBe('Oct 21, 2026, 7:00 PM Guam time')
  })
})
