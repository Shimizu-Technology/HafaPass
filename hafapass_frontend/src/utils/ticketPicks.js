// The tickets someone picked before going to checkout, so Back does not make
// them start again. Kept in this tab for half an hour, and only for the date
// they were picked for. Only quantities: what can still be bought is decided
// from the event as it is now.
const KEEP_MS = 30 * 60_000
const key = slug => `hafapass:picks:${slug}`

export function savePicks({ slug, starts_at }, lineItems) {
  if (!slug) return
  try {
    sessionStorage.setItem(key(slug), JSON.stringify({ at: Date.now(), starts_at, picks: lineItems.map(item => [item.ticket_type_id, item.quantity]) }))
  } catch { /* storage is off or full: Back starts from zero, as before */ }
}

export function readPicks({ slug, starts_at } = {}) {
  if (!slug) return {}
  try {
    const saved = JSON.parse(sessionStorage.getItem(key(slug)))
    const age = Date.now() - saved.at
    if (!(age >= 0 && age < KEEP_MS) || saved.starts_at !== starts_at) return {}
    return Object.fromEntries(saved.picks.filter(([, quantity]) => Number.isSafeInteger(quantity) && quantity > 0))
  } catch { return {} }
}

export function clearPicks(slug) {
  try { sessionStorage.removeItem(key(slug)) } catch { /* nothing kept */ }
}
