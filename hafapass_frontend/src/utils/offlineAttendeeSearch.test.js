import { describe, expect, it } from 'vitest'
import { MANIFEST_STATUS_LABELS, OFFLINE_SEARCH_LIMIT, manifestAdmissionAvailable, searchManifestTickets } from './offlineAttendeeSearch'

const tickets = [
  { ticket_id: 503, attendee_name: 'Tåsi Reyes', ticket_type: 'Adult', state: 'valid', door_fields: [{ label: 'Email', value: 'match@example.test' }] },
  { ticket_id: 501, attendee_name: 'Ana Cruz', ticket_type: 'Adult', state: 'valid' },
  { ticket_id: 502, attendee_name: 'ana cruz', ticket_type: 'Child', state: 'cancelled' },
  { ticket_id: 504, attendee_name: 'Guest', ticket_type: 'Adult', state: 'admitted' },
]

describe('searchManifestTickets', () => {
  it('matches names case- and accent-insensitively, sorted by name then ticket', () => {
    expect(searchManifestTickets(tickets, 'ANA').map(ticket => ticket.ticket_id)).toEqual([501, 502])
    expect(searchManifestTickets(tickets, 'tasi').map(ticket => ticket.ticket_id)).toEqual([503])
    expect(searchManifestTickets(tickets, '  reyes ').map(ticket => ticket.ticket_id)).toEqual([503])
  })

  it('matches an exact ticket number with or without the HP-T prefix', () => {
    expect(searchManifestTickets(tickets, 'HP-T504').map(ticket => ticket.ticket_id)).toEqual([504])
    expect(searchManifestTickets(tickets, 'hp-t504').map(ticket => ticket.ticket_id)).toEqual([504])
    expect(searchManifestTickets(tickets, '504').map(ticket => ticket.ticket_id)).toEqual([504])
    expect(searchManifestTickets(tickets, '50')).toEqual([])
  })

  it('never searches door answers or anything but names and ticket numbers', () => {
    expect(searchManifestTickets(tickets, 'example.test')).toEqual([])
    expect(searchManifestTickets(tickets, 'Adult')).toEqual([])
  })

  it('needs two characters and caps results', () => {
    expect(searchManifestTickets(tickets, 'a')).toEqual([])
    expect(searchManifestTickets(null, 'ana')).toEqual([])
    const many = Array.from({ length: 50 }, (_, index) => ({ ticket_id: index + 1, attendee_name: `Guest ${index}`, state: 'valid' }))
    expect(searchManifestTickets(many, 'guest')).toHaveLength(OFFLINE_SEARCH_LIMIT)
  })
})

describe('manifestAdmissionAvailable', () => {
  it('offers Admit for valid tickets, and for checked-in tickets only when re-entry is on', () => {
    expect(manifestAdmissionAvailable({ state: 'valid' })).toBe(true)
    expect(manifestAdmissionAvailable({ state: 'admitted' })).toBe(false)
    expect(manifestAdmissionAvailable({ state: 'admitted' }, true)).toBe(true)
    for (const state of ['cancelled', 'transferred', 'refund_pending', 'payment_blocked', 'unfulfilled', 'invalid']) {
      expect(manifestAdmissionAvailable({ state }, true)).toBe(false)
      expect(MANIFEST_STATUS_LABELS[state]).toBeTruthy()
    }
  })
})
