import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { clearPicks, readPicks, savePicks } from './ticketPicks'

beforeEach(() => { vi.useFakeTimers(); sessionStorage.clear() })
afterEach(() => vi.useRealTimers())

it('keeps the picks for one event for half an hour, then forgets them', () => {
  savePicks('lantern-market', [{ ticket_type_id: 4, quantity: 2 }, { ticket_type_id: 5, quantity: 1 }])
  expect(readPicks('lantern-market')).toEqual({ 4: 2, 5: 1 })
  expect(readPicks('grill-off')).toEqual({})
  vi.advanceTimersByTime(30 * 60_000)
  expect(readPicks('lantern-market')).toEqual({})
})

it('forgets them once the order is done, and ignores anything malformed', () => {
  savePicks('lantern-market', [{ ticket_type_id: 4, quantity: 2 }])
  clearPicks('lantern-market')
  expect(readPicks('lantern-market')).toEqual({})
  sessionStorage.setItem('hafapass:picks:x', '{"at":')
  expect(readPicks('x')).toEqual({})
  savePicks('y', [{ ticket_type_id: 4, quantity: -3 }])
  expect(readPicks('y')).toEqual({})
  expect(readPicks(undefined)).toEqual({})
})
