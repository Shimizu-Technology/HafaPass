import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { clearPicks, pickedForAnotherDate, readPicks, savePicks } from './ticketPicks'

const market = { slug: 'lantern-market', starts_at: '2027-01-02T17:00:00+10:00' }

beforeEach(() => { vi.useFakeTimers(); sessionStorage.clear() })
afterEach(() => vi.useRealTimers())

it('keeps the picks for one event for half an hour, then forgets them', () => {
  savePicks(market, [{ ticket_type_id: 4, quantity: 2 }, { ticket_type_id: 5, quantity: 1 }])
  expect(readPicks(market)).toEqual({ 4: 2, 5: 1 })
  expect(readPicks({ slug: 'grill-off' })).toEqual({})
  vi.advanceTimersByTime(30 * 60_000)
  expect(readPicks(market)).toEqual({})
})

it('asks again when the event has moved to another date', () => {
  savePicks(market, [{ ticket_type_id: 4, quantity: 2 }])
  expect(readPicks({ ...market, starts_at: '2027-01-09T17:00:00+10:00' })).toEqual({})
  expect(readPicks(market)).toEqual({ 4: 2 })
  expect(pickedForAnotherDate({ ...market, starts_at: '2027-01-09T17:00:00+10:00' })).toBe(market.starts_at)
  expect(pickedForAnotherDate(market)).toBeNull()
})

it('forgets them once the order is done, and ignores anything malformed', () => {
  savePicks(market, [{ ticket_type_id: 4, quantity: 2 }])
  clearPicks('lantern-market')
  expect(readPicks(market)).toEqual({})
  sessionStorage.setItem('hafapass:picks:x', '{"at":')
  expect(readPicks({ slug: 'x' })).toEqual({})
  savePicks({ slug: 'y' }, [{ ticket_type_id: 4, quantity: -3 }])
  expect(readPicks({ slug: 'y' })).toEqual({})
  expect(readPicks(undefined)).toEqual({})
})
