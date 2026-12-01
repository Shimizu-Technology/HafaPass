const SCANNER_INVITE_JOIN_PATH = '/scanner-invites/join'

// Email-bound signed accept links verify the signed-in user's Clerk email
// server-side and read `?token=` directly after auth return. Every other route
// (including any spelling/encoding of the volunteer scanner join path) must
// never carry a raw `token` parameter in `returnTo`.
const EMAIL_BOUND_ACCEPT_PATHS = new Set([
  '/organization-invitations/accept',
  '/platform-invitations/accept',
  '/ticket-transfers/accept',
])

export function normalizeRouterPathname(pathname) {
  if (typeof pathname !== 'string') return ''
  let resolved = pathname
  try {
    resolved = new URL(pathname, 'https://hafapass.invalid').pathname
  } catch {
    // Keep raw string for segment-level decoding below.
  }
  const decoded = resolved
    .split('/')
    .map(segment => {
      try {
        return decodeURIComponent(segment)
      } catch {
        return segment
      }
    })
    .join('/')
  const collapsed = decoded.replace(/\/+/g, '/').replace(/\/+$/, '')
  return (collapsed || '/').toLowerCase()
}

export function isScannerInviteJoinPath(pathname) {
  return normalizeRouterPathname(pathname) === SCANNER_INVITE_JOIN_PATH
}

function getParamCaseInsensitive(params, targetKey) {
  for (const [key, value] of params.entries()) {
    if (key.toLowerCase() === targetKey) {
      const trimmed = typeof value === 'string' ? value.trim() : ''
      if (trimmed) return trimmed
    }
  }
  return null
}

function deleteParamCaseInsensitive(params, targetKey) {
  let deleted = false
  for (const key of Array.from(params.keys())) {
    if (key.toLowerCase() === targetKey) {
      params.delete(key)
      deleted = true
    }
  }
  return deleted
}

export function extractScannerInviteTokenFromLocation(location) {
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

function stripTokenFromHash(hash) {
  if (typeof hash !== 'string' || !hash) return { token: null, nextHash: hash || '' }
  const rawHash = hash.startsWith('#') ? hash.slice(1) : hash
  if (!rawHash) return { token: null, nextHash: '' }
  const hashParams = new URLSearchParams(rawHash)
  const hashToken = getParamCaseInsensitive(hashParams, 'token')
  if (!deleteParamCaseInsensitive(hashParams, 'token')) {
    return { token: hashToken, nextHash: hash }
  }
  const remainingHash = hashParams.toString()
  return { token: hashToken, nextHash: remainingHash ? `#${remainingHash}` : '' }
}

function sanitizeAuthDestination(pathname, search = '', hash = '') {
  const safePathname = typeof pathname === 'string' && pathname.startsWith('/') ? pathname : '/'
  const normalized = normalizeRouterPathname(safePathname)
  const searchParams = new URLSearchParams(search || '')
  const { token: hashToken, nextHash } = stripTokenFromHash(hash || '')
  const queryToken = getParamCaseInsensitive(searchParams, 'token')

  if (normalized === SCANNER_INVITE_JOIN_PATH) {
    const rawToken = hashToken || queryToken
    deleteParamCaseInsensitive(searchParams, 'token')
    if (rawToken) {
      deleteParamCaseInsensitive(searchParams, 'intent')
      const intent = stashScannerInviteToken(rawToken)
      if (intent) searchParams.set('intent', intent)
    }
    const nextQuery = searchParams.toString()
    return `${SCANNER_INVITE_JOIN_PATH}${nextQuery ? `?${nextQuery}` : ''}${nextHash}`
  }

  if (EMAIL_BOUND_ACCEPT_PATHS.has(normalized)) {
    return `${safePathname}${search || ''}${nextHash}`
  }

  // Defense in depth: never copy a `token` query or fragment parameter into
  // auth return URLs for any other route (including malformed or double-encoded
  // spellings of the join path).
  const deletedQuery = deleteParamCaseInsensitive(searchParams, 'token')
  const nextSearch = deletedQuery
    ? (searchParams.toString() ? `?${searchParams.toString()}` : '')
    : (search || '')
  return `${safePathname}${nextSearch}${nextHash}`
}

export function safeReturnPath(value) {
  if (typeof value !== 'string' || !value.startsWith('/') || value.startsWith('//') || /[\\\r\n\t]/.test(value)) return '/'
  try {
    const url = new URL(value, window.location.origin)
    if (url.origin !== window.location.origin) return '/'
    if (!url.pathname.startsWith('/') || url.pathname.startsWith('//')) return '/'
    return sanitizeAuthDestination(url.pathname, url.search, url.hash)
  } catch {
    return '/'
  }
}

const scannerInvitePrefix = 'hafapass:scanner-invite-join:v1:'
const scannerInviteLifetime = 30 * 60 * 1000
const memoryScannerInvites = new Map()

export function stashScannerInviteToken(rawToken) {
  const token = typeof rawToken === 'string' ? rawToken.trim() : ''
  if (!token) return null
  const nonce = crypto.randomUUID()
  const record = { token, expiresAt: Date.now() + scannerInviteLifetime }
  memoryScannerInvites.set(nonce, record)
  try {
    window.sessionStorage.setItem(`${scannerInvitePrefix}${nonce}`, JSON.stringify(record))
  } catch {
    // In-memory map still keeps the token off auth URLs within the current SPA session.
  }
  return nonce
}

export function readScannerInviteToken(nonce) {
  if (typeof nonce !== 'string' || !nonce || nonce.length > 128) return null
  const now = Date.now()
  const mem = memoryScannerInvites.get(nonce)
  if (mem) {
    if (mem.expiresAt > now && mem.expiresAt <= now + scannerInviteLifetime && typeof mem.token === 'string' && mem.token) {
      return mem.token
    }
    memoryScannerInvites.delete(nonce)
  }
  try {
    const raw = window.sessionStorage.getItem(`${scannerInvitePrefix}${nonce}`)
    if (!raw) return null
    const record = JSON.parse(raw)
    if (typeof record?.token !== 'string' || !record.token || !Number.isFinite(record.expiresAt)
      || record.expiresAt <= now || record.expiresAt > now + scannerInviteLifetime) {
      window.sessionStorage.removeItem(`${scannerInvitePrefix}${nonce}`)
      return null
    }
    return record.token
  } catch {
    return null
  }
}

export function clearScannerInviteToken(nonce) {
  if (typeof nonce !== 'string' || !nonce) return
  memoryScannerInvites.delete(nonce)
  try {
    window.sessionStorage.removeItem(`${scannerInvitePrefix}${nonce}`)
  } catch { /* Expiry still prevents stale reuse. */ }
}

export function signInDestination(location) {
  const destination = sanitizeAuthDestination(location?.pathname || '/', location?.search || '', location?.hash || '')
  return `/sign-in?returnTo=${encodeURIComponent(destination)}`
}

const intentKey = 'hafapass:auth-return-intent:v1'
const intentLifetime = 30 * 60 * 1000

export function createAuthReturnIntent(destination) {
  return { id: crypto.randomUUID(), destination: safeReturnPath(destination), expiresAt: Date.now() + intentLifetime }
}

export function readAuthReturnIntent() {
  try {
    const intent = JSON.parse(window.sessionStorage.getItem(intentKey) || 'null')
    if (typeof intent?.id !== 'string' || !intent.id || !Number.isFinite(intent.expiresAt)
      || intent.expiresAt <= Date.now() || intent.expiresAt > Date.now() + intentLifetime
      || typeof intent.destination !== 'string' || safeReturnPath(intent.destination) !== intent.destination) return null
    return intent
  } catch { return null }
}

export function storeAuthReturnIntent(intent) {
  try { window.sessionStorage.setItem(intentKey, JSON.stringify(intent)) } catch {
    // A failed replacement must not resume an older attempt after a reload.
    try { window.sessionStorage.removeItem(intentKey) } catch { /* The mounted journey still retains its in-memory intent. */ }
  }
}

export function clearAuthReturnIntent(intentId) {
  try {
    if (readAuthReturnIntent()?.id === intentId) window.sessionStorage.removeItem(intentKey)
  } catch { /* Expiry and a fresh entry still prevent an old intent being reused. */ }
}
