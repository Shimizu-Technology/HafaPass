import { afterEach, expect, it, vi } from 'vitest'
import { SAMPLE_EVENTS } from './sampleEvents'

afterEach(() => vi.useRealTimers())

const mic = SAMPLE_EVENTS.find(event => event.slug === 'open-mic-night')

it('keeps tonight’s sample on tonight until it ends, then moves it to tomorrow, even in a page left open', () => {
  vi.useFakeTimers({ now: new Date('2027-01-05T23:29:00+10:00') })
  expect(mic).toMatchObject({ starts_at: '2027-01-05T19:00:00+10:00', ends_at: '2027-01-05T23:30:00+10:00' })
  vi.setSystemTime(new Date('2027-01-05T23:35:00+10:00'))
  expect(mic).toMatchObject({ starts_at: '2027-01-06T19:00:00+10:00', ends_at: '2027-01-06T23:30:00+10:00' })
})

it('never lists a sample that is already over', () => {
  vi.useFakeTimers()
  for (let hour = 0; hour < 24 * 8; hour += 1) {
    vi.setSystemTime(new Date(Date.parse('2027-01-03T00:00:00+10:00') + hour * 3600_000 + 60_000))
    const over = SAMPLE_EVENTS.filter(event => !event.slug.startsWith('test-') && Date.parse(event.ends_at) <= Date.now())
    expect(over.map(event => event.slug)).toEqual([])
  }
})
