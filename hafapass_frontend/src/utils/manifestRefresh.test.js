import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  MANIFEST_REFRESH_BUSY_RETRY_MS, MANIFEST_REFRESH_INTERVAL_MS, MANIFEST_REFRESH_JITTER_MS, MANIFEST_STALE_AFTER_MS,
  createManifestRefreshScheduler, formatListAge, isListStale, nextRefreshDelay,
} from './manifestRefresh'

const MINUTE = 60_000

describe('nextRefreshDelay', () => {
  it('spreads phones across a window around the interval', () => {
    expect(nextRefreshDelay(() => 0)).toBe(MANIFEST_REFRESH_INTERVAL_MS - MANIFEST_REFRESH_JITTER_MS / 2)
    expect(nextRefreshDelay(() => 0.5)).toBe(MANIFEST_REFRESH_INTERVAL_MS)
    expect(nextRefreshDelay(() => 0.999999)).toBe(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS / 2 - 1)
    expect(MANIFEST_REFRESH_INTERVAL_MS - MANIFEST_REFRESH_JITTER_MS / 2).toBeGreaterThanOrEqual(3 * MINUTE)
    expect(MANIFEST_REFRESH_INTERVAL_MS + MANIFEST_REFRESH_JITTER_MS / 2).toBeLessThanOrEqual(5 * MINUTE)
  })
})

describe('createManifestRefreshScheduler', () => {
  let state
  let scheduler
  const build = (overrides = {}) => {
    scheduler = createManifestRefreshScheduler({
      refresh: vi.fn(async () => { state.checkedAt = Date.now() }),
      canRefresh: () => state.online && state.visible,
      isBusy: () => state.busy,
      pausedUntil: () => state.pausedUntil,
      lastCheckedAt: () => state.checkedAt,
      random: () => 0.5,
      ...overrides,
    })
    return scheduler
  }
  const advance = ms => vi.advanceTimersByTimeAsync(ms)

  beforeEach(() => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2027-01-30T08:00:00Z'))
    state = { online: true, visible: true, busy: false, pausedUntil: 0, checkedAt: Date.now() }
  })
  afterEach(() => { scheduler?.stop(); vi.useRealTimers() })

  it('waits for a freshly downloaded list, then refreshes on the interval', async () => {
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    build({ refresh }).start()
    await advance(MANIFEST_REFRESH_INTERVAL_MS - 1)
    expect(refresh).not.toHaveBeenCalled()
    await advance(1)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(MANIFEST_REFRESH_INTERVAL_MS)
    expect(refresh).toHaveBeenCalledTimes(2)
  })

  it('refreshes an old list as soon as it starts', async () => {
    state.checkedAt = Date.now() - 20 * MINUTE
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    build({ refresh }).start()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('counts a foreground download (Sync now) and does not repeat it', async () => {
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    build({ refresh }).start()
    await advance(2 * MINUTE)
    state.checkedAt = Date.now() // Staff tapped Sync now.
    await advance(2 * MINUTE)
    expect(refresh).not.toHaveBeenCalled()
    await advance(2 * MINUTE)
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('never refreshes offline or while the screen is hidden', async () => {
    const refresh = vi.fn()
    state.online = false
    build({ refresh }).start()
    await advance(30 * MINUTE)
    state.online = true
    state.visible = false
    await advance(30 * MINUTE)
    expect(refresh).not.toHaveBeenCalled()
  })

  it('refreshes a due list when the screen becomes visible again', async () => {
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    state.visible = false
    build({ refresh }).start()
    await advance(10 * MINUTE)
    expect(refresh).not.toHaveBeenCalled()
    state.visible = true
    scheduler.trigger()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
    // A second visibility change soon after does not refresh again.
    scheduler.trigger()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('never interrupts a scan in progress; it retries shortly after', async () => {
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    state.checkedAt = Date.now() - 10 * MINUTE
    state.busy = true
    build({ refresh }).start()
    await advance(MANIFEST_REFRESH_BUSY_RETRY_MS * 3)
    expect(refresh).not.toHaveBeenCalled()
    state.busy = false
    await advance(MANIFEST_REFRESH_BUSY_RETRY_MS)
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('respects the unknown-code pause and Retry-After', async () => {
    const refresh = vi.fn(async () => { state.checkedAt = Date.now() })
    state.checkedAt = Date.now() - 10 * MINUTE
    state.pausedUntil = Date.now() + 90_000
    build({ refresh }).start()
    await advance(89_999)
    expect(refresh).not.toHaveBeenCalled()
    await advance(1)
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('backs off for as long as the server asks after a failed refresh', async () => {
    state.checkedAt = Date.now() - 10 * MINUTE
    const refresh = vi.fn(async () => ({ retryAfterMs: 10 * MINUTE }))
    build({ refresh }).start()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(10 * MINUTE - 1)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(1)
    expect(refresh).toHaveBeenCalledTimes(2)
  })

  it('keeps the back-off when the screen comes back into view', async () => {
    state.checkedAt = Date.now() - 10 * MINUTE
    const refresh = vi.fn(async () => ({ retryAfterMs: 10 * MINUTE }))
    build({ refresh }).start()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(2 * MINUTE)
    scheduler.trigger()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(8 * MINUTE - 1)
    scheduler.trigger()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(1)
    await advance(1)
    expect(refresh).toHaveBeenCalledTimes(2)
  })

  it('clears the back-off after a successful refresh', async () => {
    state.checkedAt = Date.now() - 10 * MINUTE
    const refresh = vi.fn().mockResolvedValueOnce({ retryAfterMs: MINUTE }).mockResolvedValue(null)
    build({ refresh }).start()
    await advance(0)
    await advance(MANIFEST_REFRESH_INTERVAL_MS)
    expect(refresh).toHaveBeenCalledTimes(2)
    scheduler.trigger()
    await advance(0)
    expect(refresh).toHaveBeenCalledTimes(3)
  })

  it('keeps refreshing on the interval after a failure without a retry hint', async () => {
    state.checkedAt = Date.now() - 10 * MINUTE
    const refresh = vi.fn().mockRejectedValueOnce(new Error('offline')).mockResolvedValue(null)
    build({ refresh }).start()
    await advance(0)
    await advance(MANIFEST_REFRESH_INTERVAL_MS)
    expect(refresh).toHaveBeenCalledTimes(2)
  })

  it('runs one refresh at a time and stops cleanly', async () => {
    state.checkedAt = Date.now() - 10 * MINUTE
    let finish
    const refresh = vi.fn(() => new Promise(resolve => { finish = resolve }))
    build({ refresh }).start()
    await advance(0)
    scheduler.trigger()
    await advance(MANIFEST_REFRESH_INTERVAL_MS * 3)
    expect(refresh).toHaveBeenCalledTimes(1)
    scheduler.stop()
    finish(null)
    await advance(MANIFEST_REFRESH_INTERVAL_MS * 3)
    expect(refresh).toHaveBeenCalledTimes(1)
    expect(vi.getTimerCount()).toBe(0)
  })
})

describe('list age', () => {
  const now = Date.parse('2027-01-30T08:00:00Z')
  it.each([
    [now - 20_000, 'List updated just now'],
    [now - 12 * MINUTE, 'List updated 12 min ago'],
    [now - 60 * MINUTE, 'List updated 1 hr ago'],
    [now - 125 * MINUTE, 'List updated 2 hr 5 min ago'],
    [NaN, 'List update time unknown'],
    [null, 'List update time unknown'],
  ])('describes %s', (checkedAt, text) => {
    expect(formatListAge(checkedAt, now)).toBe(text)
  })

  it('marks a list stale after two missed refreshes', () => {
    expect(isListStale(now - MANIFEST_STALE_AFTER_MS, now)).toBe(false)
    expect(isListStale(now - MANIFEST_STALE_AFTER_MS - 1, now)).toBe(true)
    expect(isListStale(null, now)).toBe(true)
  })
})
