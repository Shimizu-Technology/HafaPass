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

it('gives no entry code for a sample event that is cancelled or postponed', async () => {
  const { SAMPLE_TICKETS } = await load('2027-01-05T12:00:00+10:00')
  for (const slug of ['test-cancelled', 'test-postponed']) {
    expect(SAMPLE_TICKETS[`demo-ticket-${slug}`]).toMatchObject({ admission_allowed: false, scan_credential: null })
  }
  expect(SAMPLE_TICKETS['demo-ticket-test-tall']).toMatchObject({ admission_allowed: true })
  expect(SAMPLE_TICKETS['demo-ticket-test-tall'].scan_credential).toBeTruthy()
})
