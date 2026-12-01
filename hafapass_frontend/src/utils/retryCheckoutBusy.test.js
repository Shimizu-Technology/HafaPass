import { afterEach, describe, expect, it, vi } from 'vitest'
import { retryCheckoutBusy } from './retryCheckoutBusy'

const busy = { response: { status: 503, data: { code: 'checkout_busy' }, headers: { 'retry-after': '4' } } }

afterEach(() => vi.useRealTimers())

describe('checkout contention retries', () => {
  it('waits for Retry-After and returns the successful response', async () => {
    vi.useFakeTimers()
    const request = vi.fn().mockRejectedValueOnce(busy).mockResolvedValue({ data: { id: 100 } })
    const onRetry = vi.fn()
    const result = retryCheckoutBusy(request, { current: () => true, onRetry })
    await vi.advanceTimersByTimeAsync(3_999)
    expect(request).toHaveBeenCalledTimes(1)
    expect(onRetry).toHaveBeenLastCalledWith(true)
    await vi.runAllTimersAsync()
    await expect(result).resolves.toEqual({ data: { id: 100 } })
    expect(request).toHaveBeenCalledTimes(2)
    expect(onRetry).toHaveBeenLastCalledWith(false)
  })

  it('stops at the per-email limit even if every request is refused', async () => {
    vi.useFakeTimers()
    const request = vi.fn().mockRejectedValue(busy)
    const onRetry = vi.fn()
    const result = expect(retryCheckoutBusy(request, { current: () => true, onRetry })).rejects.toBe(busy)
    await vi.runAllTimersAsync()
    await result
    expect(request).toHaveBeenCalledTimes(5)
    expect(onRetry).toHaveBeenLastCalledWith(false)
  })

  it('does not replay an unknown 503 or a request after leaving checkout', async () => {
    vi.useFakeTimers()
    const unknown = { response: { status: 503, data: {} } }
    const request = vi.fn().mockRejectedValue(unknown)
    const current = vi.fn().mockReturnValue(true)
    const onRetry = vi.fn()
    await expect(retryCheckoutBusy(request, { current, onRetry })).rejects.toBe(unknown)
    expect(request).toHaveBeenCalledTimes(1)

    request.mockClear().mockRejectedValue(busy)
    const result = expect(retryCheckoutBusy(request, { current, onRetry })).rejects.toBe(busy)
    await vi.advanceTimersByTimeAsync(10)
    current.mockReturnValue(false)
    await vi.runAllTimersAsync()
    await result
    expect(request).toHaveBeenCalledTimes(1)
  })
})
