// Bounded, account-scoped offline cache for buyer tickets and venue directions.
// Never shares entries across signed-in accounts; cleared on 401/404.
const TICKETS_PREFIX = 'hafapass:buyer-tickets:v1:'
const SINGLE_TICKET_PREFIX = 'hafapass:buyer-ticket:v1:'
const MAX_CACHED_TICKETS = 200

function storage() {
  try {
    return typeof window !== 'undefined' ? window.localStorage : null
  } catch {
    return null
  }
}

export function buyerCacheAccountKey(userId) {
  return userId ? `user:${userId}` : 'guest'
}

export function saveCachedTickets(accountKey, tickets) {
  const store = storage()
  if (!store || !accountKey || !Array.isArray(tickets)) return
  try {
    store.setItem(`${TICKETS_PREFIX}${accountKey}`, JSON.stringify({
      savedAt: Date.now(),
      tickets: tickets.slice(0, MAX_CACHED_TICKETS),
    }))
  } catch {
    // Ignore quota/storage errors; online view continues unaffected.
  }
}

export function readCachedTickets(accountKey) {
  const store = storage()
  if (!store || !accountKey) return null
  try {
    const raw = store.getItem(`${TICKETS_PREFIX}${accountKey}`)
    if (!raw) return null
    const parsed = JSON.parse(raw)
    if (!parsed || !Array.isArray(parsed.tickets)) return null
    return parsed
  } catch {
    return null
  }
}

export function clearCachedTickets(accountKey) {
  const store = storage()
  if (!store || !accountKey) return
  try {
    store.removeItem(`${TICKETS_PREFIX}${accountKey}`)
  } catch {
    // Ignore storage removal errors.
  }
}

export function saveCachedTicket(accountKey, credential, ticket) {
  const store = storage()
  if (!store || !accountKey || !credential || !ticket) return
  try {
    store.setItem(`${SINGLE_TICKET_PREFIX}${accountKey}:${credential}`, JSON.stringify({
      savedAt: Date.now(),
      ticket,
    }))
  } catch {
    // Ignore quota/storage errors.
  }
}

export function readCachedTicket(accountKey, credential) {
  const store = storage()
  if (!store || !accountKey || !credential) return null
  try {
    const raw = store.getItem(`${SINGLE_TICKET_PREFIX}${accountKey}:${credential}`)
    if (!raw) return null
    const parsed = JSON.parse(raw)
    if (!parsed || !parsed.ticket || typeof parsed.ticket !== 'object') return null
    return parsed
  } catch {
    return null
  }
}

export function clearCachedTicket(accountKey, credential) {
  const store = storage()
  if (!store || !accountKey || !credential) return
  try {
    store.removeItem(`${SINGLE_TICKET_PREFIX}${accountKey}:${credential}`)
  } catch {
    // Ignore storage removal errors.
  }
}
