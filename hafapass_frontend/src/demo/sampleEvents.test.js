import { afterEach, beforeEach, expect, it, vi } from 'vitest'

// Each case loads the samples fresh, as opening the page does.
const load = async now => {
  vi.setSystemTime(new Date(now))
  vi.resetModules()
  return import('./sampleEvents')
}
const mic = ({ slug }) => slug === 'open-mic-night'

beforeEach(() => vi.useFakeTimers())
afterEach(() => vi.useRealTimers())

it('has something tonight until it ends, then opens on tomorrow’s', async () => {
  expect((await load('2027-01-05T23:29:00+10:00')).SAMPLE_EVENTS.find(mic).starts_at).toBe('2027-01-05T19:00:00+10:00')
  expect((await load('2027-01-05T23:30:00+10:00')).SAMPLE_EVENTS.find(mic).starts_at).toBe('2027-01-06T19:00:00+10:00')
})

it('never moves an event’s date in an open page, and stops listing it once it ends', async () => {
  const { SAMPLE_EVENTS, listedSampleEvents } = await load('2027-01-05T23:29:00+10:00')
  expect(listedSampleEvents([]).some(mic)).toBe(true)
  vi.setSystemTime(new Date('2027-01-05T23:35:00+10:00'))
  expect(SAMPLE_EVENTS.find(mic).starts_at).toBe('2027-01-05T19:00:00+10:00')
  expect(listedSampleEvents([]).some(mic)).toBe(false)
})
