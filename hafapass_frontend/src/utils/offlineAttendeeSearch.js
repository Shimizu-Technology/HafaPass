// Searches the signed ticket list saved on a door phone, mirroring the online
// search: attendee name (case- and accent-insensitive) or the exact ticket
// number. Only names and ticket numbers are matched; the saved list has no
// email addresses, and door answers are never searched.

export const OFFLINE_SEARCH_LIMIT = 20

const fold = value => String(value || '').normalize('NFD').replace(/\p{Diacritic}/gu, '').toLocaleLowerCase('en-US').trim()

export const MANIFEST_STATUS_LABELS = {
  valid: 'Valid',
  admitted: 'Already checked in',
  cancelled: 'Cancelled',
  transferred: 'Transferred',
  refund_pending: 'Refund pending',
  payment_blocked: 'Payment blocked',
  inventory_retained: 'Not valid for entry',
  unfulfilled: 'Payment not complete',
  invalid: 'Not valid for entry',
}

export function searchManifestTickets(tickets, query, { limit = OFFLINE_SEARCH_LIMIT } = {}) {
  const needle = fold(query)
  if (needle.length < 2 || !Array.isArray(tickets)) return []
  const ticketNumber = needle.toUpperCase().replace(/^HP-T/, '')
  return tickets
    .filter(ticket => fold(ticket.attendee_name).includes(needle) || String(ticket.ticket_id) === ticketNumber)
    .sort((first, second) => fold(first.attendee_name).localeCompare(fold(second.attendee_name)) || Number(first.ticket_id) - Number(second.ticket_id))
    .slice(0, limit)
}

// The Admit button only appears available for tickets the saved list would let
// in. Admitting still runs every scan rule (re-entry, duplicates, verification).
export function manifestAdmissionAvailable(ticket, reEntryEnabled = false) {
  return ticket?.state === 'valid' || (reEntryEnabled && ticket?.state === 'admitted')
}
