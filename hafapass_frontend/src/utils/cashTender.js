export const TENDER_PRESETS = [2000, 5000, 10000]

const DOLLAR_INPUT_PATTERN = /^\$?\s*(\d+)?(?:\.(\d{0,2}))?\s*$/
const MAX_TENDER_CENTS = 100_000_000 // $1,000,000.00 sanity cap

/**
 * Parses a human-entered dollar string (e.g. "20", "$20.50", ".75") into
 * exact integer cents without floating-point rounding drift.
 * Returns null for blank input, or NaN for invalid / negative input.
 */
export function parseDollarInput(raw) {
  if (raw == null) return null
  const text = String(raw).trim()
  if (text === '') return null

  const match = DOLLAR_INPUT_PATTERN.exec(text)
  if (!match) return Number.NaN

  const [, wholePart = '', fracPart = ''] = match
  if (wholePart === '' && fracPart === '') return Number.NaN

  const dollars = wholePart === '' ? 0 : Number.parseInt(wholePart, 10)
  const cents = fracPart === '' ? 0 : Number.parseInt(fracPart.padEnd(2, '0'), 10)
  if (!Number.isSafeInteger(dollars) || !Number.isSafeInteger(cents)) return Number.NaN

  const total = dollars * 100 + cents
  if (!Number.isSafeInteger(total) || total > MAX_TENDER_CENTS) return Number.NaN
  return total
}

/**
 * Computes change due or amount short from integer cents.
 */
export function calculateTender({ totalCents, tenderedCents }) {
  const safeTotal = Number.isSafeInteger(totalCents) && totalCents >= 0 ? totalCents : 0
  if (tenderedCents === null || tenderedCents === undefined || Number.isNaN(tenderedCents)) {
    return {
      totalCents: safeTotal,
      tenderedCents: null,
      changeDueCents: 0,
      amountShortCents: 0,
      status: 'none',
    }
  }
  const safeTendered = Math.max(0, Math.trunc(tenderedCents))
  const diff = safeTendered - safeTotal
  if (diff === 0) {
    return {
      totalCents: safeTotal,
      tenderedCents: safeTendered,
      changeDueCents: 0,
      amountShortCents: 0,
      status: 'exact',
    }
  }
  if (diff > 0) {
    return {
      totalCents: safeTotal,
      tenderedCents: safeTendered,
      changeDueCents: diff,
      amountShortCents: 0,
      status: 'change',
    }
  }
  return {
    totalCents: safeTotal,
    tenderedCents: safeTendered,
    changeDueCents: 0,
    amountShortCents: -diff,
    status: 'short',
  }
}

const DEFAULT_LOCATION_ENTRY = { name: 'Door', admits_at_door: true }

export function defaultAdmitsAtDoor(name) {
  return typeof name === 'string' && name.trim().toLowerCase() === 'door'
}

export function normalizeLocationEntries(locations) {
  if (!Array.isArray(locations)) return [{ ...DEFAULT_LOCATION_ENTRY }]
  const seen = new Set()
  const cleaned = []
  for (const entry of locations) {
    let rawName = ''
    let admitsAtDoor
    if (typeof entry === 'string') {
      rawName = entry
      admitsAtDoor = defaultAdmitsAtDoor(entry)
    } else if (entry && typeof entry === 'object' && typeof entry.name === 'string') {
      rawName = entry.name
      admitsAtDoor = typeof entry.admits_at_door === 'boolean'
        ? entry.admits_at_door
        : defaultAdmitsAtDoor(entry.name)
    } else {
      continue
    }
    const trimmed = rawName.trim().replace(/\s+/g, ' ')
    if (!trimmed) continue
    const key = trimmed.toLowerCase()
    if (seen.has(key)) continue
    seen.add(key)
    cleaned.push({ name: trimmed, admits_at_door: Boolean(admitsAtDoor) })
  }
  return cleaned.length > 0 ? cleaned : [{ ...DEFAULT_LOCATION_ENTRY }]
}

export function normalizeLocations(locations) {
  return normalizeLocationEntries(locations).map(entry => entry.name)
}

export function findLocationEntry(locations, name) {
  const entries = normalizeLocationEntries(locations)
  if (typeof name === 'string' && name.trim()) {
    const match = entries.find(entry => entry.name.toLowerCase() === name.trim().toLowerCase())
    if (match) return match
  }
  return entries[0]
}

export function readStoredLocation(storageKey, allowedLocations) {
  const options = normalizeLocations(allowedLocations)
  try {
    const saved = window.localStorage.getItem(storageKey)
    if (saved) {
      const match = options.find(loc => loc.toLowerCase() === saved.trim().toLowerCase())
      if (match) return match
    }
  } catch {
    // Ignore storage access errors in private browsing or restricted contexts.
  }
  return options[0]
}

export function writeStoredLocation(storageKey, location) {
  try {
    if (location) window.localStorage.setItem(storageKey, location)
  } catch {
    // Ignore storage access errors in private browsing or restricted contexts.
  }
}
