import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  availableLanes,
  clearGateFilter,
  filterIsActive,
  GATE_FILTER_STORAGE_PREFIX,
  isAllowedLane,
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

describe('ticketLane', () => {
  it('prefers the manifest ticket_type_name', () => {
    expect(ticketLane({ ticket_type_name: 'Adult Spectator', ticket_type: 'Adult Spectator · Row A Seat 12', seat: 'Row A Seat 12' })).toBe('Adult Spectator')
  })
  it('keeps type names that themselves contain a middle dot distinct', () => {
    const ringside = ticketLane({ ticket_type_name: 'VIP · Ringside', ticket_type: 'VIP · Ringside' })
    const balcony = ticketLane({ ticket_type_name: 'VIP · Balcony', ticket_type: 'VIP · Balcony' })
    const youth = ticketLane({ ticket_type_name: 'Athlete · Youth', ticket_type: 'Athlete · Youth' })
    expect([ringside, balcony, youth, ticketLane({ ticket_type_name: 'Athlete' })]).toEqual(['VIP · Ringside', 'VIP · Balcony', 'Athlete · Youth', 'Athlete'])
  })
  it('for legacy payloads strips only the exact seat suffix', () => {
    expect(ticketLane({ ticket_type: 'Spectator · Row A Seat 12', seat: 'Row A Seat 12' })).toBe('Spectator')
    expect(ticketLane({ ticket_type: 'Athlete · Youth', seat: 'Row A Seat 12' })).toBe('Athlete · Youth')
    expect(ticketLane({ ticket_type: 'Athlete · Youth' })).toBe('Athlete · Youth')
    expect(ticketLane({ ticket_type: 'VIP · Ringside · Table 4', seat: 'Table 4' })).toBe('VIP · Ringside')
  })
  it('returns a stable placeholder for missing types', () => {
    for (const entry of [undefined, null, {}, { ticket_type: '' }, { ticket_type: '   ' }, { ticket_type_name: ' ' }]) {
      expect(ticketLane(entry)).toBe('Unlabeled ticket')
    }
  })
})

describe('availableLanes', () => {
  it('returns unique lanes alphabetically from the manifest payload', () => {
    const payload = { tickets: [
      { ticket_type_name: 'Spectator', ticket_type: 'Spectator · Row A', seat: 'Row A' },
      { ticket_type_name: 'VIP', ticket_type: 'VIP' },
      { ticket_type_name: 'Athlete Check-In', ticket_type: 'Athlete Check-In' },
      { ticket_type_name: 'Spectator', ticket_type: 'Spectator · Row B', seat: 'Row B' },
      { ticket_type_name: 'VIP', ticket_type: 'VIP' },
    ] }
    expect(availableLanes(payload)).toEqual(['Athlete Check-In', 'Spectator', 'VIP'])
  })
  it('offers dotted type names as separate lanes', () => {
    const payload = { tickets: [{ ticket_type_name: 'Athlete · Youth' }, { ticket_type_name: 'Athlete' }] }
    expect(availableLanes(payload)).toEqual(['Athlete', 'Athlete · Youth'])
  })
  it('handles an empty or missing payload', () => {
    expect(availableLanes(null)).toEqual([])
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

const KEY = `${GATE_FILTER_STORAGE_PREFIX}:${encodeURIComponent(OWNER)}:${EVENT_ID}`

function redefineStorage(name, descriptor) {
  const original = Object.getOwnPropertyDescriptor(window, name)
  Object.defineProperty(window, name, { configurable: true, ...descriptor })
  return () => Object.defineProperty(window, name, original)
}
function stubStorage(name, overrides) {
  const real = window[name]
  return redefineStorage(name, { value: new Proxy(real, {
    get: (target, prop) => (prop in overrides ? overrides[prop] : target[prop].bind(target)),
  }) })
}
const deny = () => { throw new Error('denied') }

describe('save / load / clear per owner and event', () => {
  it('round-trips a filter through localStorage and reports device persistence', () => {
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP', 'Spectator'] })).toBe('device')
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP', 'Spectator'] })
  })
  it('does not leak between events or scanner owners', () => {
    saveGateFilter(OWNER, 1, { lanes: ['VIP'] })
    saveGateFilter(OWNER, 2, { lanes: ['Spectator'] })
    saveGateFilter('door-b', 1, { lanes: ['Athlete Check-In'] })
    expect(loadGateFilter(OWNER, 1)).toEqual({ lanes: ['VIP'] })
    expect(loadGateFilter(OWNER, 2)).toEqual({ lanes: ['Spectator'] })
    expect(loadGateFilter('door-b', 1)).toEqual({ lanes: ['Athlete Check-In'] })
    expect(loadGateFilter(OWNER, 3)).toBeNull()
  })
  it('clears the saved filter from every store', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })
    expect(clearGateFilter(OWNER, EVENT_ID)).toBe(true)
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
    expect(window.localStorage.getItem(KEY)).toBeNull()
    expect(window.sessionStorage.getItem(KEY)).toBeNull()
  })
  it('saves the sanitized filter and refuses an empty one', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP', 'VIP', '   '] })
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP'] })
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: [] })).toBe('none')
  })
})

describe('resilience when storage is blocked or corrupt', () => {
  const restores = []
  afterEach(() => { while (restores.length) restores.pop()() })

  it('returns null without throwing when both stores reject reads, and when the localStorage getter itself throws', () => {
    restores.push(stubStorage('localStorage', { getItem: deny }), stubStorage('sessionStorage', { getItem: deny }))
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
    while (restores.length) restores.pop()()
    restores.push(redefineStorage('localStorage', { get: deny }))
    expect(() => loadGateFilter(OWNER, EVENT_ID)).not.toThrow()
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })).toBe('session')
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['VIP'] })
    expect(clearGateFilter(OWNER, EVENT_ID)).toBe(true)
  })
  it('reports none when every store refuses the write', () => {
    restores.push(stubStorage('localStorage', { setItem: deny, getItem: deny }), stubStorage('sessionStorage', { setItem: deny, getItem: deny }))
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })).toBe('none')
  })
  it('falls back to session storage and removes the stale device entry so it cannot shadow the new filter', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })
    restores.push(stubStorage('localStorage', { setItem: deny }))
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['Athlete Check-In'] })).toBe('session')
    expect(window.localStorage.getItem(KEY)).toBeNull()
    expect(loadGateFilter(OWNER, EVENT_ID)).toEqual({ lanes: ['Athlete Check-In'] })
  })
  it('reports none when a stale device entry cannot be removed', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })
    restores.push(stubStorage('localStorage', { setItem: deny, removeItem: deny }))
    expect(saveGateFilter(OWNER, EVENT_ID, { lanes: ['Athlete Check-In'] })).toBe('none')
  })
  it('reports a clear that cannot remove the saved filter', () => {
    saveGateFilter(OWNER, EVENT_ID, { lanes: ['VIP'] })
    restores.push(stubStorage('localStorage', { removeItem: deny }))
    expect(clearGateFilter(OWNER, EVENT_ID)).toBe(false)
  })
  it('ignores a corrupt saved value instead of throwing', () => {
    window.localStorage.setItem(KEY, 'not-json')
    expect(loadGateFilter(OWNER, EVENT_ID)).toBeNull()
  })
  it('refuses to save without an eventId', () => {
    expect(saveGateFilter(OWNER, null, { lanes: ['VIP'] })).toBe('none')
    expect(loadGateFilter(OWNER, null)).toBeNull()
  })
})
