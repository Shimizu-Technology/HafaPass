import { describe, expect, it } from 'vitest'
import { eventEnd, hasEnded } from './eventEnd'
import { getPrimaryAction } from './eventPrimaryAction'

const at = Date.parse
const night = (day, more) => ({ status: 'published', starts_at: `2027-01-${day}T09:00:00Z`, ends_at: `2027-01-${day}T13:00:00Z`, ...more })
const season = { starts_at: '2027-01-08T09:00:00Z', ends_at: '2027-01-08T13:00:00Z' }
const pass = { is_pass: true, on_sale: true, quantity_remaining: 5, included_events: [night('08'), night('15'), night('22')] }

describe('when an event is over', () => {
  it('uses the event’s own end, or four hours after the start', () => {
    expect(eventEnd({ ...season, ticket_types: [{ id: 1 }] })).toBe(at('2027-01-08T13:00:00Z'))
    expect(eventEnd({ starts_at: season.starts_at })).toBe(at('2027-01-08T13:00:00Z'))
    expect(eventEnd({})).toBeNull()
    expect(hasEnded({})).toBe(false)
  })

  it('runs a pass until its last night that is still on', () => {
    expect(eventEnd({ ...season, ticket_types: [pass] })).toBe(at('2027-01-22T13:00:00Z'))
    const lastCalledOff = { ...pass, included_events: [night('08'), night('15'), night('22', { status: 'cancelled' })] }
    expect(eventEnd({ ...season, ticket_types: [lastCalledOff] })).toBe(at('2027-01-15T13:00:00Z'))
    // A pass on its own ignores a later end on its page; one sold beside single tickets does not.
    const long = { ...season, ends_at: '2027-02-01T00:00:00Z' }
    expect(eventEnd({ ...long, ticket_types: [pass] })).toBe(at('2027-01-22T13:00:00Z'))
    expect(eventEnd({ ...long, ticket_types: [pass, { id: 2 }] })).toBe(at('2027-02-01T00:00:00Z'))
    expect(eventEnd({ ...season, ticket_types: [{ ...pass, included_events: [night('08', { status: 'cancelled' })] }] })).toBe(at(season.starts_at))
  })

  it('keeps a pass on sale after its first night, and not after its last', () => {
    const event = { ...season, status: 'published', purchasable: true, ticket_types: [pass] }
    expect(getPrimaryAction(event, { kind: 'from' }, at('2027-01-10T00:00:00Z')).kind).toBe('paid')
    expect(getPrimaryAction(event, { kind: 'from' }, at('2027-01-22T13:00:00Z')).kind).toBe('past')
  })
})
