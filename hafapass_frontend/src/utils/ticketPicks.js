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

const sameMoment = (a, b) => Object.is(Date.parse(a), Date.parse(b))

function read(slug) {
  try {
    const saved = JSON.parse(sessionStorage.getItem(key(slug)))
    const age = Date.now() - saved.at
    const picks = saved.picks.filter(([, quantity]) => Number.isSafeInteger(quantity) && quantity > 0)
    return age >= 0 && age < KEEP_MS && picks.length ? { starts_at: saved.starts_at, picks } : null
  } catch { return null }
}

export function readPicks({ slug, starts_at } = {}) {
  const saved = slug ? read(slug) : null
  return saved && sameMoment(saved.starts_at, starts_at) ? Object.fromEntries(saved.picks) : {}
}

/** The date tickets were picked for, when the event has moved since then. */
export function pickedForAnotherDate({ slug, starts_at } = {}) {
  const saved = slug ? read(slug) : null
  return saved && !sameMoment(saved.starts_at, starts_at) ? saved.starts_at : null
}

export function clearPicks(slug) {
  try { sessionStorage.removeItem(key(slug)) } catch { /* nothing kept */ }
}
