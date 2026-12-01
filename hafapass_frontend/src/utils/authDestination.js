export function safeReturnPath(value) {
  if (typeof value !== 'string' || !value.startsWith('/') || value.startsWith('//') || /[\\\r\n\t]/.test(value)) return '/'
  try {
    const url = new URL(value, window.location.origin)
    if (url.origin !== window.location.origin) return '/'
    if (!url.pathname.startsWith('/') || url.pathname.startsWith('//')) return '/'
    return `${url.pathname}${url.search}${url.hash}`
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
  let destination = `${location.pathname}${location.search}${location.hash}`
  if (location.pathname === '/scanner-invites/join' && location.search) {
    const params = new URLSearchParams(location.search)
    const rawToken = params.get('token')
    if (rawToken) {
      const intent = stashScannerInviteToken(rawToken)
      params.delete('token')
      if (intent) params.set('intent', intent)
      const query = params.toString()
      destination = `${location.pathname}${query ? `?${query}` : ''}${location.hash || ''}`
    }
  }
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
