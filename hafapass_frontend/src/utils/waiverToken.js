const WAIVER_TOKEN_PREFIX = 'hafapass:waiver-sign-link:v1:'
const WAIVER_TOKEN_LIFETIME_MS = 30 * 60 * 1000
const memoryWaiverTokens = new Map()

function getParamCaseInsensitive(params, targetKey) {
  for (const [key, value] of params.entries()) {
    if (key.toLowerCase() === targetKey) {
      const trimmed = typeof value === 'string' ? value.trim() : ''
      if (trimmed) return trimmed
    }
  }
  return null
}

export function extractWaiverTokenFromLocation(location) {
  if (!location) return { token: null, fromQuery: false, fromHash: false }
  if (typeof location.hash === 'string' && location.hash) {
    const rawHash = location.hash.startsWith('#') ? location.hash.slice(1) : location.hash
    const hashParams = new URLSearchParams(rawHash)
    const hashToken = getParamCaseInsensitive(hashParams, 'token')
    if (hashToken) return { token: hashToken, fromQuery: false, fromHash: true }
  }
  if (typeof location.search === 'string' && location.search) {
    const searchParams = new URLSearchParams(location.search)
    const queryToken = getParamCaseInsensitive(searchParams, 'token')
    if (queryToken) return { token: queryToken, fromQuery: true, fromHash: false }
  }
  return { token: null, fromQuery: false, fromHash: false }
}

export function stashWaiverToken(rawToken) {
  const token = typeof rawToken === 'string' ? rawToken.trim() : ''
  if (!token) return null
  const nonce = crypto.randomUUID()
  const record = { token, expiresAt: Date.now() + WAIVER_TOKEN_LIFETIME_MS }
  memoryWaiverTokens.set(nonce, record)
  try {
    window.sessionStorage.setItem(`${WAIVER_TOKEN_PREFIX}${nonce}`, JSON.stringify(record))
  } catch {
    // In-memory map still keeps the token off URLs within the current SPA session.
  }
  return nonce
}

export function readWaiverToken(nonce) {
  if (typeof nonce !== 'string' || !nonce || nonce.length > 128) return null
  const now = Date.now()
  const mem = memoryWaiverTokens.get(nonce)
  if (mem) {
    if (mem.expiresAt > now && mem.expiresAt <= now + WAIVER_TOKEN_LIFETIME_MS && typeof mem.token === 'string' && mem.token) {
      return mem.token
    }
    memoryWaiverTokens.delete(nonce)
  }
  try {
    const raw = window.sessionStorage.getItem(`${WAIVER_TOKEN_PREFIX}${nonce}`)
    if (!raw) return null
    const record = JSON.parse(raw)
    if (typeof record?.token !== 'string' || !record.token || !Number.isFinite(record.expiresAt)
      || record.expiresAt <= now || record.expiresAt > now + WAIVER_TOKEN_LIFETIME_MS) {
      window.sessionStorage.removeItem(`${WAIVER_TOKEN_PREFIX}${nonce}`)
      return null
    }
    return record.token
  } catch {
    return null
  }
}

export function clearWaiverToken(nonce) {
  if (typeof nonce !== 'string' || !nonce) return
  memoryWaiverTokens.delete(nonce)
  try {
    window.sessionStorage.removeItem(`${WAIVER_TOKEN_PREFIX}${nonce}`)
  } catch {
    // Expiry still prevents stale reuse.
  }
}
