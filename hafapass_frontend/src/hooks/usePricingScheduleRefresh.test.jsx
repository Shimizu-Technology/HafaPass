import { act, renderHook } from '@testing-library/react'
import { afterEach, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import { syncServerClock } from '../utils/serverClock'
import usePricingScheduleRefresh from './usePricingScheduleRefresh'

vi.mock('../api/client', () => ({ default: { get: vi.fn() } }))

afterEach(() => {
  vi.useRealTimers()
  vi.resetAllMocks()
})

it('refreshes once at a shared cutoff in server time and resyncs on focus or visibility', async () => {
  vi.useFakeTimers({ toFake: ['Date', 'performance', 'setTimeout', 'clearTimeout'] })
  vi.setSystemTime(new Date('2099-05-01T00:00:00Z'))
  const serverNow = '2027-05-01T13:58:59.000Z'
  const cutoff = '2027-05-01T13:59:00.000500Z'
  syncServerClock(serverNow)
  const event = { slug: 'reunion', server_now: serverNow, ticket_types: [
    { pricing_schedule: { active_tier: { tier_type: 'time_based', ends_at: cutoff }, next_tier: { starts_at: cutoff } } },
    { pricing_schedule: { next_tier: { starts_at: cutoff } } },
  ] }
  const updated = { ...event, server_now: cutoff }
  apiClient.get.mockResolvedValue({ data: updated })
  const apply = vi.fn()
  const { rerender } = renderHook(props => usePricingScheduleRefresh(props, '/events/reunion', apply), { initialProps: event })

  await act(async () => { await vi.advanceTimersByTimeAsync(1000) })
  expect(apiClient.get).not.toHaveBeenCalled()
  await act(async () => { await vi.advanceTimersByTimeAsync(1) })
  expect(apiClient.get).toHaveBeenCalledTimes(1)
  expect(apply).toHaveBeenCalledWith(updated)
  rerender({ ...event })
  expect(apiClient.get).toHaveBeenCalledTimes(1)
  await act(async () => {
    window.dispatchEvent(new Event('focus'))
    document.dispatchEvent(new Event('visibilitychange'))
  })
  expect(apiClient.get).toHaveBeenCalledTimes(2)
})

it('marks automatic cutoff consumed only after a token-aware callback accepts the response without tight retry loops', async () => {
  vi.useFakeTimers({ toFake: ['Date', 'performance', 'setTimeout', 'clearTimeout'] })
  vi.setSystemTime(new Date('2099-05-01T00:00:00Z'))
  const serverNow = '2027-05-01T13:58:59.000Z'
  const cutoff = '2027-05-01T13:59:00.000Z'
  syncServerClock(serverNow)
  const event = {
    slug: 'reunion',
    server_now: serverNow,
    ticket_types: [
      { pricing_schedule: { active_tier: { tier_type: 'time_based', ends_at: cutoff }, next_tier: { starts_at: cutoff } } },
    ],
  }
  const malformedSameSlug = { slug: 'reunion', age_disclosure: null, ticket_types: [] }
  const validUpdated = { ...event, server_now: cutoff }
  apiClient.get
    .mockResolvedValueOnce({ data: malformedSameSlug })
    .mockResolvedValueOnce({ data: validUpdated })

  let seq = 0
  const onRequestStart = vi.fn(() => ({ seq: ++seq }))
  const onRequestEnd = vi.fn()
  const onRefresh = vi.fn((data) => data === validUpdated)

  const { rerender } = renderHook(
    props => usePricingScheduleRefresh(props, '/events/reunion', onRefresh, { onRequestStart, onRequestEnd }),
    { initialProps: event }
  )

  await act(async () => { await vi.advanceTimersByTimeAsync(1000) })
  expect(apiClient.get).toHaveBeenCalledTimes(1)
  expect(onRefresh).toHaveBeenCalledWith(malformedSameSlug, { seq: 1 })
  expect(onRequestEnd).toHaveBeenCalledWith({ seq: 1 }, 'rejected')

  // Advancing timers must not spin a tight automatic retry loop on malformed payload.
  await act(async () => { await vi.advanceTimersByTimeAsync(120_000) })
  expect(apiClient.get).toHaveBeenCalledTimes(1)

  // Restarting the effect with the same URL/cutoff retries because the rejected response was not consumed.
  await act(async () => {
    rerender({ ...event })
    await Promise.resolve()
  })
  expect(apiClient.get).toHaveBeenCalledTimes(2)
  expect(onRefresh).toHaveBeenCalledWith(validUpdated, { seq: 2 })
  expect(onRequestEnd).toHaveBeenCalledWith({ seq: 2 }, 'applied')

  // Once accepted, restarting the effect with the same URL/cutoff does not re-fetch automatically.
  await act(async () => {
    rerender({ ...event })
    await Promise.resolve()
  })
  expect(apiClient.get).toHaveBeenCalledTimes(2)
})

it('skips a refresh when checkout already owns the request and retries on a later focus', async () => {
  const event = {
    slug: 'reunion',
    server_now: '2027-05-01T13:58:59.000Z',
    ticket_types: [{ pricing_schedule: {} }],
  }
  apiClient.get.mockResolvedValue({ data: event })
  const onRequestStart = vi.fn().mockReturnValueOnce(false).mockReturnValue({ seq: 1 })
  const onRequestEnd = vi.fn()
  const onRefresh = vi.fn()
  renderHook(() => usePricingScheduleRefresh(event, '/events/reunion', onRefresh, { onRequestStart, onRequestEnd }))

  await act(async () => { window.dispatchEvent(new Event('focus')) })
  expect(apiClient.get).not.toHaveBeenCalled()
  expect(onRequestEnd).not.toHaveBeenCalled()
  await act(async () => { window.dispatchEvent(new Event('focus')) })
  expect(apiClient.get).toHaveBeenCalledTimes(1)
  expect(onRefresh).toHaveBeenCalledWith(event, { seq: 1 })
  expect(onRequestEnd).toHaveBeenCalledWith({ seq: 1 }, 'applied')
})
