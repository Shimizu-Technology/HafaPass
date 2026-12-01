import { act, renderHook, waitFor } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import useOfflineCash from './useOfflineCash'
import { offlineCashJournal } from '../utils/offlineCashJournal'

vi.mock('../utils/offlineCashJournal', () => ({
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
    const onChange = vi.fn()
    const { result } = renderHook(() => useOfflineCash({ scope: 'operator-event', eventId: 8,
      current: isCurrent, requestApi, onChange }))

    await waitFor(() => expect(result.current.error).toBe('syncError'))
    expect(result.current.journal.queue.map(item => item.key)).toEqual(['first', 'second'])
    await act(() => result.current.sync())

    expect(requestApi.mock.calls.map(([, , , options]) => options.headers['Idempotency-Key']))
      .toEqual(['first', 'first', 'second'])
    expect(requestApi.mock.calls[2][2]).toMatchObject({ pack_token: 'signed-pack',
      line_items: [{ ticket_type_id: 31, quantity: 1 }], tendered_cents: 2000, change_cents: 300 })
    expect(result.current.journal.queue).toEqual([])
    expect(onChange).toHaveBeenCalledWith(42)
  })
})

function isCurrent() {
  return true
}
