import { beforeEach, describe, expect, it } from 'vitest'
import {
  VENUE_DIRECTIONS_PREFIX,
  clearAllVenueDirections,
  listCachedVenueDirections,
  readVenueDirections,
  saveVenueDirections,
} from './venueDirectionsCache'

describe('venueDirectionsCache', () => {
  const now = Date.parse('2026-12-06T10:00:00Z')

  beforeEach(() => {
    window.localStorage.clear()
  })

  it('stores only public venue fields keyed by event id and strips credentials and personal fields', () => {
    const saved = saveVenueDirections({
      id: 42,
      title: 'Private Gala Dinner',
      venue_name: 'Tumon Bay Pavilion',
      venue_address: '123 Pale San Vitores Rd, Tumon',
      venue_city: 'Tumon',
      latitude: 13.514321,
      longitude: 144.806543,
      getting_there_notes: 'Park in the north lot.',
      ends_at: '2026-12-07T10:00:00Z',
      // Sensitive fields that must never be persisted:
      display_credential: 'disp-secret-123',
      scan_credential: 'scan-secret-456',
      attendee_name: 'Jane Doe',
      buyer_email: 'jane@example.invalid',
      order_id: 9001,
      ticket_id: 8002,
      venue: { latitude: 13.9999, longitude: 144.9999 },
    }, { now })

    expect(saved).toBe(true)
    expect(window.localStorage.length).toBe(1)
    const key = window.localStorage.key(0)
    expect(key).toBe(`${VENUE_DIRECTIONS_PREFIX}42`)

    const raw = window.localStorage.getItem(key)
    expect(raw).not.toContain('disp-secret-123')
    expect(raw).not.toContain('scan-secret-456')
    expect(raw).not.toContain('Jane Doe')
    expect(raw).not.toContain('jane@example.invalid')
    expect(raw).not.toContain('9001')
    expect(raw).not.toContain('8002')
    expect(raw).not.toContain('Private Gala Dinner')

    const parsed = JSON.parse(raw)
    expect(Object.keys(parsed).sort()).toEqual([
      'expires_at',
      'getting_there_notes',
      'latitude',
      'longitude',
      'saved_at',
      'venue_address',
      'venue_city',
      'venue_name',
    ])
    expect(parsed.expires_at).toBe(Date.parse('2026-12-08T10:00:00Z'))
    expect(readVenueDirections(42, { now })).toEqual({
      event_id: '42',
      venue_name: 'Tumon Bay Pavilion',
      venue_address: '123 Pale San Vitores Rd, Tumon',
      venue_city: 'Tumon',
      latitude: 13.514321,
      longitude: 144.806543,
      getting_there_notes: 'Park in the north lot.',
      expires_at: Date.parse('2026-12-08T10:00:00Z'),
    })
  })

  it('refuses to cache TBA or online events and evicts prior entries for that event id', () => {
    saveVenueDirections({
      id: 77,
      venue_name: 'Calvo Field House',
      venue_address: 'UOG Station',
      latitude: 13.4312,
      longitude: 144.8001,
      ends_at: '2026-12-07T10:00:00Z',
    }, { now })
    expect(readVenueDirections(77, { now })).not.toBeNull()

    const saved = saveVenueDirections({
      id: 77,
      venue_name: 'TBA',
      venue_address: 'UOG Station',
      latitude: 13.4312,
      longitude: 144.8001,
      ends_at: '2026-12-07T10:00:00Z',
    }, { now })

    expect(saved).toBe(false)
    expect(readVenueDirections(77, { now })).toBeNull()
    expect(window.localStorage.getItem(`${VENUE_DIRECTIONS_PREFIX}77`)).toBeNull()
  })

  it('expires entries after event end plus one day and removes them on read or list', () => {
    saveVenueDirections({
      id: 55,
      venue_name: 'Ypao Beach Park',
      venue_city: 'Tumon',
      ends_at: '2026-12-07T10:00:00Z',
    }, { now })

    const beforeExpiry = Date.parse('2026-12-08T09:59:59Z')
    const afterExpiry = Date.parse('2026-12-08T10:00:01Z')

    expect(readVenueDirections(55, { now: beforeExpiry })).not.toBeNull()
    expect(readVenueDirections(55, { now: afterExpiry })).toBeNull()
    expect(window.localStorage.getItem(`${VENUE_DIRECTIONS_PREFIX}55`)).toBeNull()
    expect(listCachedVenueDirections({ now: afterExpiry })).toEqual([])
  })

  it('clears all venue direction entries and any legacy ticket cache keys', () => {
    saveVenueDirections({
      id: 1,
      venue_name: 'Venue One',
      ends_at: '2026-12-09T00:00:00Z',
    }, { now })
    window.localStorage.setItem('hafapass:buyer-tickets:v1:guest', 'legacy')
    window.localStorage.setItem('hafapass:buyer-ticket:v1:guest:cred', 'legacy')
    window.localStorage.setItem('unrelated_key', 'keep-me')

    clearAllVenueDirections()

    expect(listCachedVenueDirections({ now })).toEqual([])
    expect(window.localStorage.getItem('hafapass:buyer-tickets:v1:guest')).toBeNull()
    expect(window.localStorage.getItem('hafapass:buyer-ticket:v1:guest:cred')).toBeNull()
    expect(window.localStorage.getItem('unrelated_key')).toBe('keep-me')
  })
})
