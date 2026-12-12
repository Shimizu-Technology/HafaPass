import { act, renderHook, waitFor } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import useOfflineCash from './useOfflineCash'
import { buildOfflineSale, offlineCashJournal } from '../utils/offlineCashJournal'

vi.mock('../utils/offlineCashJournal', async importOriginal => ({
  ...await importOriginal(),
  offlineCashJournal: vi.fn(),
  buildOfflineSale: vi.fn(),
}))

describe('offline cash sync', () => {
  afterEach(() => vi.unstubAllGlobals())

  it('keeps an interrupted sale, then acknowledges the same key before sending the next sale', async () => {
    vi.stubGlobal('indexedDB', {})
    const sale = key => ({
      key, pack_id: 15, occurred_at: '2026-12-02T01:30:00.000Z', total_cents: 1700,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }],
      tendered_cents: 2000, change_cents: 300, recover_online: false,
    })
    let journal = { pack: { id: 15, token: 'signed-pack' }, queue: [sale('first'), sale('second')] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal)
      update?.(journal)
      return journal
    })
    const requestApi = vi.fn()
      .mockRejectedValueOnce(new Error('response lost'))
      .mockResolvedValueOnce({ data: { id: 41 } })
      .mockResolvedValueOnce({ data: { id: 42 } })
      .mockResolvedValue({ data: { status: 'open' } })
    const onChange = vi.fn()
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange }))

    await waitFor(() => expect(result.current.error).toBe('syncError'))
    expect(result.current.journal.queue.map(item => item.key)).toEqual(['first', 'second'])
    await act(() => result.current.sync())

    expect(requestApi.mock.calls.flatMap(([, , , options]) => options.headers?.['Idempotency-Key'] ?? []))
      .toEqual(['first', 'first', 'second'])
    expect(requestApi.mock.calls[2][2]).toMatchObject({ pack_token: 'signed-pack',
      line_items: [{ ticket_type_id: 31, quantity: 1 }], tendered_cents: 2000, change_cents: 300 })
    expect(result.current.journal.queue).toEqual([])
    expect(onChange).toHaveBeenCalledWith(42)
  })

  it('quarantines permanent refusals, syncs later sales and blocks shift close', async () => {
    vi.stubGlobal('indexedDB', {})
    const queued = ['first', 'second', 'third'].map(key => ({
      key, pack_id: 15, line_items: [], total_cents: 1700,
    }))
    let journal = { pack: { id: 15, token: 'signed-pack' }, deviceId: 'current-device', queue: queued, attention: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal)
      update?.(journal)
      return journal
    })
    const requestApi = vi.fn()
      .mockRejectedValueOnce({ response: { status: 403, data: { code: 'offline_cash_wrong_device' } } })
      .mockRejectedValueOnce({ response: { status: 422, data: { error: 'Invalid sale' } } })
      .mockResolvedValueOnce({ data: { id: 42, pack_voided: true } })
    const onChange = vi.fn()
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange }))
    await waitFor(() => expect(onChange).toHaveBeenCalledWith(42))
    expect(result.current.journal.queue).toEqual([])
    // With the p1.07 fence, a `pack_voided: true` sync response on an
    // unconfirmed pack marks the pack voided locally but keeps the token so
    // the cashier can still confirm stop-and-handoff. Only a server-confirmed
    // handoff archives the pack with `terminal: 'voided'`.
    expect(result.current.journal.pack.voided).toBe(true)
    expect(result.current.journal.pack.token).toBe('signed-pack')
    expect(result.current.journal.pack.terminal).toBeUndefined()
    expect(result.current.journal.attention.map(({ key, refusal }) => [key, refusal.status])).toEqual([
      ['first', 403], ['second', 422],
    ])
    expect(requestApi.mock.calls[0][2].device_id).toBe('current-device')
    await act(() => result.current.close())
    expect(result.current.error).toBe('closeError')
    // Three sync calls plus zero or more `offline_pack_status` polls (the
    // pack is now preserved on `pack_voided`, so the poll may fire). The
    // important invariant is that no extra sync was attempted after the queue
    // drained.
    const syncCalls = requestApi.mock.calls.filter(call => call[1].endsWith('/sync_offline_cash'))
    expect(syncCalls).toHaveLength(3)
  })

  it('checks a pack with an empty queue on reconnect and archives both journals after manual resolution', async () => {
    vi.stubGlobal('indexedDB', {})
    const cash = { key: 'manual', pack_id: 15, total_cents: 1700 }
    let journal = { pack: { id: 15, token: 'signed-pack' }, deviceId: 'current-device',
      queue: [], attention: [cash], synced: { original: { key: 'original', order_id: 41 } } }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal)
      update?.(journal)
      return journal
    })
    const requestApi = vi.fn().mockResolvedValueOnce({ data: { status: 'open' } })
      .mockResolvedValueOnce({ data: { status: 'closed' } })
    const onChange = vi.fn()
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange }))
    await waitFor(() => expect(requestApi).toHaveBeenCalledTimes(1))
    act(() => window.dispatchEvent(new Event('offline')))
    act(() => window.dispatchEvent(new Event('online')))
    await waitFor(() => expect(result.current.journal.pack.terminal).toBe('closed'))
    await act(() => result.current.resolveAttention(cash.key))

    expect(result.current.journal.pack).toBeNull()
    expect(result.current.journal.attention).toEqual([])
    expect(result.current.journal.archives).toEqual([expect.objectContaining({
      pack: { id: 15, terminal: 'closed' },
      attention: [expect.objectContaining({ key: 'manual', recorded_by_hand: true })],
      synced: { original: { key: 'original', order_id: 41 } },
    })])
  })

  it('releases the ticket of a sale undone online, once, and archives it as undone', async () => {
    vi.stubGlobal('indexedDB', {})
    const sale = { key: 'undone', pack_id: 15, total_cents: 1700, occurred_at: '2026-12-02T01:30:00.000Z',
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }], tendered_cents: 2000, change_cents: 300,
      recover_online: true }
    // One $17 ticket was left; the queued sale used it on this device.
    let journal = { pack: { id: 15, token: 'signed-pack', items: [{ ticket_type_id: 31, remaining: 0 }] },
      deviceId: 'current-device', queue: [sale], attention: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal)
      update?.(journal)
      return journal
    })
    const requestApi = vi.fn()
      .mockRejectedValueOnce({ response: { status: 409, data: { code: 'offline_cash_needs_attention', reason: 'sale_undone',
        error: 'Sale HP-1 was undone or refunded after it was taken, so it was not counted again.' } } })
      .mockResolvedValue({ data: { status: 'open' } })
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal.attention).toHaveLength(1))
    expect(result.current.journal.attention[0].refusal).toMatchObject({ status: 409, reason: 'sale_undone' })

    await act(() => result.current.releaseUndone('undone'))
    await act(() => result.current.releaseUndone('undone'))

    expect(result.current.journal.pack.items[0].remaining).toBe(1)
    expect(result.current.journal.attention).toEqual([])
    expect(result.current.journal.resolved).toEqual([expect.objectContaining({ key: 'undone', resolution: 'undone' })])
    expect(result.current.journal.resolved[0]).not.toHaveProperty('recorded_by_hand')
  })

  it('handoff: seals the journal locally before posting and freezes queueCash', async () => {
    vi.stubGlobal('indexedDB', {})
    // A resolved record (not queued, so sync does not try to flush it)
    // provides the UUID that must appear in the sealed handoff journal.
    const resolved = { key: 'box-office-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', pack_id: 15,
      occurred_at: '2026-12-02T01:30:00.000Z',
      total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'current-device', handoff_confirmed_at: null, items: [{ ticket_type_id: 31, remaining: 5 }] },
      deviceId: 'current-device', queue: [], attention: [], acknowledged: {}, resolved: [resolved] }
    vi.mocked(buildOfflineSale).mockReturnValue(newSale('box-office-eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'))
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/offline_pack_status')) return { data: { status: 'open' } }
      if (path.endsWith('/handoff_offline_pack')) {
        return { data: { id: 15, handoff_confirmed_at: '2026-12-05T01:00:00Z',
          handoff_journal_digest: 'srv_digest', replayed: false, after_void: false } }
      }
      return { data: {} }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(async () => { await result.current.handoff() })

    expect(result.current.error).toBe('')
    expect(result.current.journal.pack.handoff_confirmed_at).toBe('2026-12-05T01:00:00Z')
    const call = requestApi.mock.calls.find(c => c[1].endsWith('/handoff_offline_pack'))
    expect(call[2].pack_token).toBe('signed-pack')
    expect(call[2].device_id).toBe('current-device')
    // The device computed the sealed entries from the real queue — one
    // entry with the UUID from the queued record's key.
    expect(call[2].journal_entries).toEqual([
      { uuid: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', digest: expect.stringMatching(/^[0-9a-f]{64}$/) }
    ])
    expect(call[2].journal_digest).toMatch(/^[0-9a-f]{64}$/)
    // Subsequent queueCash is refused: the pack is handed off.
    let nextSale
    await act(async () => { nextSale = await result.current.queueCash({ 31: 1 }, 2000, null) })
    expect(nextSale).toBeUndefined()
    expect(result.current.error).toBe('saveError')
  })

  it('handoff: older API that 404s on the new route surfaces a translated error and clears the local seal', async () => {
    vi.stubGlobal('indexedDB', {})
    let journal = { pack: { id: 15, token: 'signed-pack', items: [], handoff_confirmed_at: null },
      deviceId: 'dev', queue: [], attention: [], resolved: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/offline_pack_status')) return { data: { status: 'open' } }
      if (path.endsWith('/handoff_offline_pack')) {
        const err = new Error('Not Found'); err.response = { status: 404, data: {} }; throw err
      }
      return { data: {} }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())
    await act(async () => { await result.current.handoff() })
    expect(result.current.error).toBe('handoffError')
    // Pack stays usable (no server ack), token preserved so a retry works.
    expect(result.current.journal.pack).toBeDefined()
    expect(result.current.journal.pack.handoff_confirmed_at).toBeNull()
    // Only a definitive 404 clears the local seal (the route itself is gone).
    expect(result.current.journal.handoffPending).toBeFalsy()
  })

  it('handoff: network error keeps the seal persisted so retry reuses the exact digest', async () => {
    vi.stubGlobal('indexedDB', {})
    const resolved = { key: 'box-office-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', pack_id: 15,
      occurred_at: '2026-12-02T01:30:00.000Z',
      total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'dev', items: [{ ticket_type_id: 31, remaining: 5 }],
      handoff_confirmed_at: null },
      deviceId: 'dev', queue: [], attention: [], acknowledged: {}, resolved: [resolved] }
    vi.mocked(buildOfflineSale).mockReturnValue(newSale('box-office-ffffffff-ffff-ffff-ffff-ffffffffffff'))
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    let requestCount = 0
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/offline_pack_status')) return { data: { status: 'open' } }
      if (path.endsWith('/handoff_offline_pack')) {
        requestCount += 1
        if (requestCount === 1) {
          // Network/timeout: no `response` property.
          throw Object.assign(new Error('timeout'), { code: 'ECONNABORTED' })
        }
        return { data: { id: 15, handoff_confirmed_at: '2026-12-05T01:00:00Z',
          handoff_journal_digest: 'srv_digest', replayed: true, after_void: false } }
      }
      return { data: {} }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(async () => { await result.current.handoff() })
    // Seal persists — queueCash stays refused and the next handoff posts
    // exactly the same entries and digest.
    expect(result.current.journal.handoffPending).toBeTruthy()
    expect(result.current.journal.handoffPending.packId).toBe(15)
    const firstEntries = result.current.journal.handoffPending.entries
    const firstDigest = result.current.journal.handoffPending.digest
    expect(firstDigest).toMatch(/^[0-9a-f]{64}$/)

    let refused
    await act(async () => { refused = await result.current.queueCash({ 31: 1 }, 2000, null) })
    expect(refused).toBeUndefined()

    await act(async () => { await result.current.handoff() })
    const retryCall = requestApi.mock.calls.filter(c => c[1].endsWith('/handoff_offline_pack'))[1]
    expect(retryCall[2].journal_digest).toBe(firstDigest)
    expect(retryCall[2].journal_entries).toEqual(firstEntries)
    expect(result.current.journal.pack.handoff_confirmed_at).toBe('2026-12-05T01:00:00Z')
    expect(result.current.journal.handoffPending).toBeNull()
  })

  it('handoff: a stale seal from another pack is overwritten and does not block the current pack', async () => {
    vi.stubGlobal('indexedDB', {})
    const resolved = { key: 'box-office-cccccccc-cccc-cccc-cccc-cccccccccccc', pack_id: 16,
      occurred_at: '2026-12-02T01:30:00.123Z', total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 16, token: 'signed-pack', device_id: 'dev', clockOffset: 0,
      opens_at: new Date(Date.now() - 3_600_000).toISOString(), expires_at: new Date(Date.now() + 3_600_000).toISOString(),
      items: [{ ticket_type_id: 31, remaining: 5, unit_price_cents: 1700 }], handoff_confirmed_at: null },
    deviceId: 'dev', queue: [], attention: [], acknowledged: {}, resolved: [resolved],
    handoffPending: { packId: 15, digest: 'f'.repeat(64), entries: [], sealed_at: '2026-12-01T00:00:00.000Z' } }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    vi.mocked(buildOfflineSale).mockReturnValue({ key: 'box-office-dddddddd-dddd-dddd-dddd-dddddddddddd', pack_id: 16,
      occurred_at: '2026-12-02T01:31:00.000Z', total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] })
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/handoff_offline_pack')) return { data: { handoff_confirmed_at: '2026-12-05T01:00:00Z' } }
      return { data: { status: 'open' } }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn(), offlineOnly: true }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    // The seal for pack 15 must not freeze pack 16's sales.
    let sale
    await act(async () => { sale = await result.current.queueCash({ 31: 1 }, 2000, null) })
    expect(result.current.error).toBe('')
    expect(sale).toBeDefined()

    await act(async () => { await result.current.handoff() })
    const call = requestApi.mock.calls.find(c => c[1].endsWith('/handoff_offline_pack'))
    // Entries are rebuilt from the current pack (resolved + the new sale), never the stale seal's [].
    expect(call[2].journal_entries.map(entry => entry.uuid)).toEqual(['cccccccc-cccc-cccc-cccc-cccccccccccc', 'dddddddd-dddd-dddd-dddd-dddddddddddd'])
    expect(call[2].journal_entries).toHaveLength(2)
    expect(call[2].journal_digest).not.toBe('f'.repeat(64))
    expect(result.current.journal.pack.handoff_confirmed_at).toBe('2026-12-05T01:00:00Z')
  })

  it('queueCash control: the same fixture with no seal saves, so the freeze test is blocked by the seal alone', async () => {
    vi.stubGlobal('indexedDB', {})
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'current-device', handoff_confirmed_at: null,
      items: [{ ticket_type_id: 31, remaining: 5 }] },
    deviceId: 'current-device', queue: [], attention: [], acknowledged: {}, resolved: [] }
    vi.mocked(buildOfflineSale).mockReturnValue(newSale('box-office-eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'))
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn().mockResolvedValue({ data: { status: 'open' } })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi,
      onChange: vi.fn(), offlineOnly: true }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    let sale
    await act(async () => { sale = await result.current.queueCash({ 31: 1 }, 2000, null) })

    expect(result.current.error).toBe('')
    expect(sale).toMatchObject({ key: 'box-office-eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee' })
    expect(result.current.journal.queue).toHaveLength(1)
  })

  it('handoff: a pack change during the digest await aborts without sealing or posting for the new pack', async () => {
    vi.stubGlobal('indexedDB', {})
    const realCrypto = globalThis.crypto
    const resolved = { key: 'box-office-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', pack_id: 15,
      occurred_at: '2026-12-02T01:30:00.123Z', total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 15, token: 'old-pack', device_id: 'dev', items: [], handoff_confirmed_at: null },
      deviceId: 'dev', queue: [], attention: [], acknowledged: {}, resolved: [resolved] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    // The shift is replaced by a different pack while the digest is being computed.
    vi.stubGlobal('crypto', {
      randomUUID: () => realCrypto.randomUUID(),
      subtle: {
        digest: async (...args) => {
          journal.pack = { id: 99, token: 'new-pack', device_id: 'dev', items: [], handoff_confirmed_at: null }
          return realCrypto.subtle.digest(...args)
        },
      },
    })
    const requestApi = vi.fn().mockResolvedValue({ data: { status: 'open' } })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi,
      onChange: vi.fn(), offlineOnly: true }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(async () => { await result.current.handoff() })

    expect(result.current.error).toBe('handoffError')
    expect(requestApi.mock.calls.some(call => call[1].endsWith('/handoff_offline_pack'))).toBe(false)
    expect(result.current.journal.pack.id).toBe(99)
    expect(result.current.journal.handoffPending).toBeFalsy()
  })

  it('handoff: a definitive 422 clears the seal so the device is never wedged', async () => {
    vi.stubGlobal('indexedDB', {})
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'dev', items: [], handoff_confirmed_at: null },
      deviceId: 'dev', queue: [], attention: [], acknowledged: {}, resolved: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/handoff_offline_pack')) {
        throw Object.assign(new Error('Unprocessable'), { response: { status: 422, data: {} } })
      }
      return { data: { status: 'open' } }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi,
      onChange: vi.fn(), offlineOnly: true }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(async () => { await result.current.handoff() })

    expect(result.current.error).toBe('handoffError')
    expect(result.current.journal.handoffPending).toBeFalsy()
    expect(result.current.journal.pack.token).toBe('signed-pack')
  })

  it('handoff: a 5xx keeps the seal and the retry posts the identical digest and entries', async () => {
    vi.stubGlobal('indexedDB', {})
    const resolved = { key: 'box-office-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', pack_id: 15,
      occurred_at: '2026-12-02T01:30:00.123Z', total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'dev', items: [], handoff_confirmed_at: null },
      deviceId: 'dev', queue: [], attention: [], acknowledged: {}, resolved: [resolved] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    let posts = 0
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/handoff_offline_pack')) {
        posts += 1
        if (posts === 1) throw Object.assign(new Error('Service Unavailable'), { response: { status: 503, data: {} } })
        return { data: { handoff_confirmed_at: '2026-12-05T01:00:00Z', replayed: true } }
      }
      return { data: { status: 'open' } }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi,
      onChange: vi.fn(), offlineOnly: true }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(async () => { await result.current.handoff() })
    const seal = result.current.journal.handoffPending
    expect(seal).toBeTruthy()
    await act(async () => { await result.current.handoff() })

    const [first, second] = requestApi.mock.calls.filter(call => call[1].endsWith('/handoff_offline_pack'))
    expect(second[2].journal_digest).toBe(first[2].journal_digest)
    expect(second[2].journal_entries).toEqual(first[2].journal_entries)
    expect(result.current.journal.pack.handoff_confirmed_at).toBe('2026-12-05T01:00:00Z')
  })

  it('sync: records manager_review and the order reference, and treats an older API reply as not under review', async () => {
    vi.stubGlobal('indexedDB', {})
    const sale = key => ({ key, pack_id: 15, occurred_at: '2026-12-02T01:30:00.000Z', total_cents: 1700,
      tendered_cents: 2000, change_cents: 300, line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] })
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'dev', items: [{ ticket_type_id: 31, remaining: 5 }] },
      deviceId: 'dev', queue: [sale('flagged'), sale('legacy')], attention: [], acknowledged: {}, resolved: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn()
      .mockResolvedValueOnce({ data: { id: 71, reference: 'HP-REVIEW-71', offline_cash_details: { manager_review: true } } })
      .mockResolvedValueOnce({ data: { id: 72 } })
      .mockResolvedValue({ data: { status: 'open' } })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn() }))

    await waitFor(() => expect(Object.keys(result.current.journal.synced ?? {})).toHaveLength(2))

    expect(result.current.journal.synced.flagged).toMatchObject({ order_id: 71, order_reference: 'HP-REVIEW-71', manager_review: true })
    expect(result.current.journal.synced.legacy).toMatchObject({ order_id: 72, order_reference: null, manager_review: false })
    expect(result.current.journal.attention).toEqual([])
  })

  it('sync: a pack_voided response on an unconfirmed pack preserves the token for the handoff', async () => {
    vi.stubGlobal('indexedDB', {})
    const sale = { key: 'box-office-queued', pack_id: 15, occurred_at: '2026-12-02T01:30:00.000Z',
      total_cents: 1700, tendered_cents: 2000, change_cents: 300,
      line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
    let journal = { pack: { id: 15, token: 'signed-pack', device_id: 'dev', items: [{ ticket_type_id: 31, remaining: 5 }],
      handoff_confirmed_at: null },
      deviceId: 'dev', queue: [sale], attention: [], resolved: [] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal); update?.(journal); return journal
    })
    const requestApi = vi.fn().mockImplementation(async (_, path) => {
      if (path.endsWith('/sync_offline_cash')) return { data: { id: 99, pack_voided: true, offline_cash_details: {} } }
      if (path.endsWith('/offline_pack_status')) return { data: { status: 'voided' } }
      return { data: {} }
    })
    const { result } = renderHook(() => useOfflineCash({ scope: 'op', eventId: 8, current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal?.pack).toBeDefined())

    await act(() => result.current.sync())

    // Queue drained but the pack and its signed token are preserved so the
    // cashier can still confirm the handoff.
    expect(result.current.journal.pack).toBeDefined()
    expect(result.current.journal.pack.token).toBe('signed-pack')
    expect(result.current.journal.pack.voided).toBe(true)
    expect(result.current.journal.pack.handoff_confirmed_at).toBeNull()
  })

  it('does not release tickets for a partly refunded sale sent to manual review', async () => {
    vi.stubGlobal('indexedDB', {})
    const sale = { key: 'other', pack_id: 15, total_cents: 3400, line_items: [{ ticket_type_id: 31, quantity: 2 }],
      refusal: { status: 409, code: 'offline_cash_needs_attention', reason: null,
        message: 'Sale HP-1 was refunded or changed after it was taken, so it was not counted.' } }
    let journal = { pack: { id: 15, token: 'signed-pack', items: [{ ticket_type_id: 31, remaining: 0 }] },
      deviceId: 'current-device', queue: [], attention: [sale] }
    vi.mocked(offlineCashJournal).mockImplementation(async (_scope, update) => {
      journal = structuredClone(journal)
      update?.(journal)
      return journal
    })
    const requestApi = vi.fn().mockResolvedValue({ data: { status: 'open' } })
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange: vi.fn() }))
    await waitFor(() => expect(result.current.journal.attention).toHaveLength(1))
    await act(() => result.current.releaseUndone('other'))
    expect(result.current.journal.pack.items[0].remaining).toBe(0)
    expect(result.current.journal.attention).toHaveLength(1)
  })
})

function newSale(key, packId = 15) {
  return { key, pack_id: packId, occurred_at: '2026-12-02T01:31:00.000Z', total_cents: 1700,
    tendered_cents: 2000, change_cents: 300, line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }] }
}

function isCurrent() {
  return true
}
