import { act, renderHook } from '@testing-library/react'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import useEndedRefresh from './useEndedRefresh'

const event = { starts_at: '2099-10-20T08:00:00Z', ends_at: '2099-10-20T12:00:00Z' }
const wait = ms => act(async () => { await vi.advanceTimersByTimeAsync(ms) })
const failsWith = status => () => Promise.reject(status ? { response: { status } } : new Error('Network Error'))

beforeEach(() => vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'], now: Date.parse('2099-10-20T11:59:59Z') }))
afterEach(() => vi.useRealTimers())

it.each([401, 403, 404, 410, 422])('asks once and stops on a %s', async status => {
  const load = vi.fn(failsWith(status))
  renderHook(() => useEndedRefresh([event], 'reef-night', load, vi.fn()))
  await wait(17_000)
  expect(load).toHaveBeenCalledTimes(1)
  await wait(60 * 60_000)
  expect(load).toHaveBeenCalledTimes(1)
})

it.each([0, 408, 429, 500, 503])('tries a passing failure (%s) five more times, then stops', async status => {
  const load = vi.fn(failsWith(status))
  renderHook(() => useEndedRefresh([event], 'reef-night', load, vi.fn()))
  await wait(60 * 60_000)
  expect(load).toHaveBeenCalledTimes(6)
})

it('puts the answer in place once one arrives, and starts afresh when asked again', async () => {
  const load = vi.fn(failsWith(503))
  const apply = vi.fn()
  const { result } = renderHook(() => useEndedRefresh([event], 'reef-night', load, apply))
  await wait(17_000)
  load.mockResolvedValue({ data: 'later end' })
  await wait(30_000)
  expect(apply).toHaveBeenCalledExactlyOnceWith('later end')
  await wait(60 * 60_000)
  expect(load).toHaveBeenCalledTimes(2)

  load.mockImplementation(failsWith(503))
  act(() => { result.current() })
  await wait(60 * 60_000)
  expect(load).toHaveBeenCalledTimes(8)
})
