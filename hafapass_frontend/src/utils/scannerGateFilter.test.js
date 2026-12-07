import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  availableLanes,
  clearGateFilter,
  filterIsActive,
  GATE_FILTER_STORAGE_PREFIX,
  isAllowedLane,
  laneForTicketType,
  loadGateFilter,
  sanitizeFilter,
  saveGateFilter,
  ticketLane,
} from './scannerGateFilter'

const OWNER = 'door-staff-7'
const EVENT_ID = 4242

beforeEach(() => {
  window.localStorage.clear()
  window.sessionStorage.clear()
})

afterEach(() => {
  vi.restoreAllMocks()
  window.localStorage.clear()
  window.sessionStorage.clear()
})

describe('laneForTicketType / ticketLane', () => {
  it('returns the type name before the seat label', () => {
    expect(laneForTicketType('Adult Spectator · Row A Seat 12')).toBe('Adult Spectator')
  })
  it('returns the whole label when no seat is appended', () => {
    expect(laneForTicketType('Athlete Check-In')).toBe('Athlete Check-In')
  })
  it('trims whitespace around the lane', () => {
    expect(laneForTicketType('  VIP  ·  Seat 1  ')).toBe('VIP')
  })
  it('reads the lane from a ticket', () => {
    expect(ticketLane({ ticket_type: '3-Day Pass · Night 1' })).toBe('3-Day Pass')
  })
  it('returns a stable placeholder for missing or empty types', () => {
    expect(ticketLane({})).toBe('Unlabeled ticket')
    expect(ticketLane({ ticket_type: '' })).toBe('Unlabeled ticket')
    expect(ticketLane({ ticket_type: '   ' })).toBe('Unlabeled ticket')
    expect(laneForTicketType(undefined)).toBe('Unlabeled ticket')
    expect(laneForTicketType(null)).toBe('Unlabeled ticket')
  })
})

describe('availableLanes', () => {
  it('returns unique lanes alphabetically from the manifest payload', () => {
    const payload = { tickets: [
      { ticket_type: 'Spectator · Row A' },
      { ticket_type: 'VIP' },
      { ticket_type: 'Athlete Check-In' },
      { ticket_type: 'Spectator · Row B' },
      { ticket_type: 'VIP' },
    ] }
    expect(availableLanes(payload)).toEqual(['Athlete Check-In', 'Spectator', 'VIP'])
  })
  it('groups every night of a multi-night pass under one lane', () => {
    const payload = { tickets: [
      { ticket_type: '3-Day Pass', is_pass_night: true },
      { ticket_type: '3-Day Pass', is_pass_night: true },
      { ticket_type: '3-Day Pass', is_pass_night: true },
      { ticket_type: 'Spectator' },
    ] }
    expect(availableLanes(payload)).toEqual(['3-Day Pass', 'Spectator'])
  })
  it('handles an empty or missing payload', () => {
    expect(availableLanes(null)).toEqual([])
    expect(availableLanes(undefined)).toEqual([])
    expect(availableLanes({ tickets: [] })).toEqual([])
  })
})

describe('sanitizeFilter / filterIsActive / isAllowedLane', () => {
  it('normalizes a filter and drops blank or duplicate lanes', () => {
    expect(sanitizeFilter({ lanes: ['VIP', '  VIP  ', '', 'Spectator', null] }))
      .toEqual({ lanes: ['VIP', 'Spectator'] })
  })
  it('turns an empty set of lanes into null so nobody is silently locked out', () => {
    expect(sanitizeFilter({ lanes: [] })).toBeNull()
    expect(sanitizeFilter({ lanes: ['', '   '] })).toBeNull()
    expect(sanitizeFilter(null)).toBeNull()
    expect(sanitizeFilter({ lanes: 'VIP' })).toBeNull()
  })
  it('reports when a filter is active', () => {
    expect(filterIsActive(null)).toBe(false)
    expect(filterIsActive({ lanes: [] })).toBe(false)
    expect(filterIsActive({ lanes: ['VIP'] })).toBe(true)
  })
  it('allows every lane when no filter is active', () => {
    expect(isAllowedLane(null, 'Anything')).toBe(true)
    expect(isAllowedLane({ lanes: [] }, 'Anything')).toBe(true)
  })
  it('allows only lanes named by the active filter', () => {
    const filter = { lanes: ['Athlete Check-In'] }
    expect(isAllowedLane(filter, 'Athlete Check-In')).toBe(true)
    expect(isAllowedLane(filter, 'Spectator')).toBe(false)
  })
})

describe('save / load / clear per owner and event', () => {
  it('round-trips a filter through localStorage', () => {
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP', 'Spectator'] })).toBe(true)
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP', 'Spectator'] })
  })
  it('does not leak between events', () => {
    saveGateFilter(OWNER, 1, { lanes: ['VIP'] })
    saveGateFilter(OWNER, 2, { lanes: ['Spectator'] })
    expect(loadGateFilter(OWNER, 1)).toEqual({ lanes: ['VIP'] })
    expect(loadGateFilter(OWNER, 2)).toEqual({ lanes: ['Spectator'] })
    expect(loadGateFilter(OWNER, 3)).toBeNull()
  })
  it('does not leak between scanner owners', () => {
    saveGateFilter('door-a', EVENT_ID, { lanes: ['VIP'] })
    saveGateFilter('door-b', EVENT_ID, { lanes: ['Athlete Check-In'] })
    expect(loadGateFilter('door-a', EVENT_ID)).toEqual({ lanes: ['VIP'] })
    expect(loadGateFilter('door-b', EVENT_ID)).toEqual({ lanes: ['Athlete Check-In'] })
    expect(loadGateFilter('door-c', EVENT_ID)).toBeNull()
  })
  it('clears the saved filter from every store', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })
    clearGateFilter(OWNER, EVENT_ID)
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
    expect(window.localStorage.getItem(`${GATE_FILTER_STORAGE_PREFIX}:${encodeURIComponent(OWNER)}:${EVENT_ID}`)).toBeNull()
  })
  it('saves the sanitized filter (duplicates and blanks removed)', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP', 'VIP', '   '] })
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP'] })
  })
})

describe('resilience when storage is blocked or corrupt', () => {
  function makeBlockedStorage() {
    const data = new Map()
    return {
      getItem: () => { throw new Error('denied') },
      setItem: () => { throw new Error('denied') },
      removeItem: () => { data.delete },
    }
  }

  it('returns null without throwing when both stores reject reads', () => {
    vi.spyOn(window, 'localStorage', 'get').mockReturnValue(makeBlockedStorage())
    vi.spyOn(window, 'sessionStorage', 'get').mockReturnValue(makeBlockedStorage())
    expect(() => loadGateFilter(OWNER, EVENT_ID)).not.toThrow()
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
  })
  it('reports false when every store refuses the write', () => {
    vi.spyOn(window, 'localStorage', 'get').mockReturnValue(makeBlockedStorage())
    vi.spyOn(window, 'sessionStorage', 'get').mockReturnValue(makeBlockedStorage())
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })).toBe(false)
  })
  it('still saves when only sessionStorage is available', () => {
    vi.spyOn(window, 'localStorage', 'get').mockReturnValue(makeBlockedStorage())
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })).toBe(true)
    // sessionStorage preserves the value and loadGateFilter still returns it.
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP'] })
  })
  it('ignores a corrupt saved value instead of throwing', () => {
    window.localStorage.setItem(`${GATE_FILTER_STORAGE_PREFIX}:${encodeURIComponent(OWNER)}:${EVENT_ID}`, 'not-json')
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
  })
  it('refuses to save without an eventId', () => {
    expect(saveGateFilter(OWNER, null, { lanes: ['VIP'] })).toBe(false)
    expect(loadGateFilter(OWNER, null)).toBeNull()
  })
})
