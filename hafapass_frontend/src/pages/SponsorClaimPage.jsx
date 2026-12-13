import { useState, useEffect, useCallback, useRef } from 'react'
import { useLocation } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'

function getTokenFromHash(hash) {
  if (!hash) return null
  const params = new URLSearchParams(hash.slice(1))
  return params.get('token')?.trim() || null
}

function generateKey() {
  return `claim-${Date.now()}-${Math.random().toString(36).slice(2)}`
}

const SHA256_K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]

function sha256HexSync(bytes) {
  const bitLen = bytes.length * 8
  const paddedLen = Math.ceil((bytes.length + 9) / 64) * 64
  const padded = new Uint8Array(paddedLen)
  padded.set(bytes)
  padded[bytes.length] = 0x80
  const view = new DataView(padded.buffer)
  view.setUint32(paddedLen - 8, Math.floor(bitLen / 0x100000000), false)
  view.setUint32(paddedLen - 4, bitLen >>> 0, false)

  let h0 = 0x6a09e667
  let h1 = 0xbb67ae85
  let h2 = 0x3c6ef372
  let h3 = 0xa54ff53a
  let h4 = 0x510e527f
  let h5 = 0x9b05688c
  let h6 = 0x1f83d9ab
  let h7 = 0x5be0cd19

  const w = new Uint32Array(64)
  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i += 1) {
      w[i] = view.getUint32(offset + i * 4, false)
    }
    for (let i = 16; i < 64; i += 1) {
      const s0 = ((w[i - 15] >>> 7) | (w[i - 15] << 25)) ^ ((w[i - 15] >>> 18) | (w[i - 15] << 14)) ^ (w[i - 15] >>> 3)
      const s1 = ((w[i - 2] >>> 17) | (w[i - 2] << 15)) ^ ((w[i - 2] >>> 19) | (w[i - 2] << 13)) ^ (w[i - 2] >>> 10)
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0
    }

    let a = h0
    let b = h1
    let c = h2
    let d = h3
    let e = h4
    let f = h5
    let g = h6
    let h = h7
    for (let i = 0; i < 64; i += 1) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))
      const ch = (e & f) ^ (~e & g)
      const temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) >>> 0
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))
      const maj = (a & b) ^ (a & c) ^ (b & c)
      const temp2 = (S0 + maj) >>> 0

      h = g
      g = f
      f = e
      e = (d + temp1) >>> 0
      d = c
      c = b
      b = a
      a = (temp1 + temp2) >>> 0
    }

    h0 = (h0 + a) >>> 0
    h1 = (h1 + b) >>> 0
    h2 = (h2 + c) >>> 0
    h3 = (h3 + d) >>> 0
    h4 = (h4 + e) >>> 0
    h5 = (h5 + f) >>> 0
    h6 = (h6 + g) >>> 0
    h7 = (h7 + h) >>> 0
  }

  return [h0, h1, h2, h3, h4, h5, h6, h7]
    .map(n => n.toString(16).padStart(8, '0'))
    .join('')
}

async function sha256Hex(input) {
  if (!input) return null
  try {
    const encoded = new TextEncoder().encode(input)
    if (globalThis.crypto?.subtle?.digest) {
      try {
        const digest = await globalThis.crypto.subtle.digest('SHA-256', encoded)
        return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('')
      } catch {
        // Fall back to pure-JS SHA-256 when SubtleCrypto rejects
      }
    }
    return sha256HexSync(encoded)
  } catch {
    return null
  }
}

async function hashClaimToken(rawToken) {
  if (!rawToken) return null
  const hex = await sha256Hex(`sponsor-claim-pending:${rawToken}`)
  return hex ? `sponsor_claim_pending_${hex}` : null
}

async function hashPackageId(packageId) {
  if (packageId == null) return null
  const hex = await sha256Hex(`pkg:${packageId}`)
  return hex ? `sponsor_claim_pkg_${hex}` : null
}

function readPendingMarker(storageKey) {
  if (!storageKey) return { status: 'unreadable', marker: null }
  let raw
  try {
    raw = window.sessionStorage.getItem(storageKey)
  } catch {
    return { status: 'unreadable', marker: null }
  }
  if (raw === null) return { status: 'ok', marker: null }
  if (typeof raw !== 'string' || raw.trim() === '') return { status: 'corrupt', marker: null }
  try {
    const parsed = JSON.parse(raw)
    if (
      !parsed
      || typeof parsed !== 'object'
      || parsed.pending !== true
      || typeof parsed.key !== 'string'
      || parsed.key.trim().length === 0
    ) {
      return { status: 'corrupt', marker: null }
    }
    const marker = {
      pending: true,
      key: parsed.key,
    }
    if (typeof parsed.tokenStorageKey === 'string' && parsed.tokenStorageKey.startsWith('sponsor_claim_pending_')) {
      marker.tokenStorageKey = parsed.tokenStorageKey
    }
    return {
      status: 'ok',
      marker,
    }
  } catch {
    return { status: 'corrupt', marker: null }
  }
}

function writePendingMarker(storageKey, idempotencyKey, extra = null) {
  if (!storageKey || !idempotencyKey) return false
  try {
    const payload = extra ? { pending: true, key: idempotencyKey, ...extra } : { pending: true, key: idempotencyKey }
    const serialized = JSON.stringify(payload)
    window.sessionStorage.setItem(storageKey, serialized)
    return window.sessionStorage.getItem(storageKey) === serialized
  } catch {
    return false
  }
}

function rollbackNewMarker(storageKey, expectedKey) {
  if (!storageKey || !expectedKey) return
  try {
    const raw = window.sessionStorage.getItem(storageKey)
    if (raw === null) return
    try {
      const parsed = JSON.parse(raw)
      if (parsed && typeof parsed === 'object' && parsed.pending === true && parsed.key !== expectedKey) {
        return
      }
    } catch {
      // Fall through and remove the marker we just wrote
    }
    window.sessionStorage.removeItem(storageKey)
  } catch {
    // getItem threw during verification/rollback; this key did not exist before our write
    try {
      window.sessionStorage.removeItem(storageKey)
    } catch {
      // Best-effort cleanup
    }
  }
}

function persistAttemptMarkers({ tokenKey, pkgKey, attemptKey, hadTokenMarker, hadPkgMarker }) {
  const tokenOk = writePendingMarker(tokenKey, attemptKey)
  if (!tokenOk) {
    if (!hadTokenMarker) rollbackNewMarker(tokenKey, attemptKey)
    return false
  }
  if (pkgKey) {
    const pkgOk = writePendingMarker(pkgKey, attemptKey, { tokenStorageKey: tokenKey })
    if (!pkgOk) {
      if (!hadPkgMarker) rollbackNewMarker(pkgKey, attemptKey)
      if (!hadTokenMarker) rollbackNewMarker(tokenKey, attemptKey)
      return false
    }
  }
  return true
}

function readOriginatingTokenKey(pkgStorageKey, expectedKey) {
  if (!pkgStorageKey || !expectedKey) return null
  const result = readPendingMarker(pkgStorageKey)
  if (result.status === 'ok' && result.marker?.pending === true && result.marker.key === expectedKey) {
    return result.marker.tokenStorageKey || null
  }
  return null
}

function clearPendingMarker(storageKey, expectedKey) {
  if (!storageKey || !expectedKey) return
  try {
    const raw = window.sessionStorage.getItem(storageKey)
    if (typeof raw !== 'string' || raw.trim() === '') return
    const parsed = JSON.parse(raw)
    if (parsed && typeof parsed === 'object' && parsed.pending === true && parsed.key === expectedKey) {
      window.sessionStorage.removeItem(storageKey)
    }
  } catch {
    // Ignore storage or JSON errors; never remove an unreadable or foreign marker
  }
}

function formatLineDateTime(startsAt, timeZone, locale) {
  if (!startsAt) return ''
  const date = new Date(startsAt)
  if (Number.isNaN(date.valueOf())) return ''
  const options = {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
  }
  const resolvedZone = typeof timeZone === 'string' && timeZone.trim() ? timeZone.trim() : 'Pacific/Guam'
  try {
    return new Intl.DateTimeFormat(locale || undefined, { ...options, timeZone: resolvedZone })
      .format(date)
      .replaceAll('\u202f', ' ')
  } catch {
    try {
      return new Intl.DateTimeFormat(locale || undefined, { ...options, timeZone: 'Pacific/Guam' })
        .format(date)
        .replaceAll('\u202f', ' ')
    } catch {
      return date.toISOString()
    }
  }
}

function RecipientLineRow({ line, entry, recipientId, recipientIndex, recipientLabel, locale, t, onChangeQuantity }) {
  const inputId = `recipient-${recipientId}-allocation-${line.allocation_id}`
  const eventDate = formatLineDateTime(line.event_starts_at, line.event_timezone, locale)
  const eventContext = line.event_title && eventDate
    ? `${line.event_title} · ${eventDate}`
    : (line.event_title || eventDate)
  const visibleLabel = eventContext
    ? `${line.ticket_type_name} (${eventContext})`
    : line.ticket_type_name
  const quantityAriaLabel = eventContext
    ? t('sponsorClaim.quantityLabelWithEvent', '{{ticketType}} ({{event}}) quantity for {{recipient}}', {
        ticketType: line.ticket_type_name,
        event: eventContext,
        recipient: recipientLabel,
      })
    : t('sponsorClaim.quantityLabel', '{{ticketType}} quantity for {{recipient}}', {
        ticketType: line.ticket_type_name,
        recipient: recipientLabel,
      })

  return (
    <div className="flex items-center justify-between text-sm">
      <label htmlFor={inputId} className="text-gray-700 dark:text-gray-300">
        {visibleLabel}
      </label>
      <input
        id={inputId}
        type="number"
        min="0"
        max={Math.min(10, line.quantity_available)}
        aria-label={quantityAriaLabel}
        value={entry?.quantity ?? 0}
        onChange={e => onChangeQuantity(recipientIndex, line.allocation_id, parseInt(e.target.value, 10) || 0)}
        className="w-16 border dark:border-gray-600 rounded px-2 py-1 text-center bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100"
      />
    </div>
  )
}

function compareTuples(a, b) {
  for (let i = 0; i < Math.min(a.length, b.length); i += 1) {
    if (a[i] === b[i]) continue
    if (a[i] == null) return -1
    if (b[i] == null) return 1
    if (a[i] < b[i]) return -1
    if (a[i] > b[i]) return 1
  }
  return a.length - b.length
}

function buildAgeSignature(activeAgeRequirements, recipients, ticketTypeByAllocation) {
  if (activeAgeRequirements.length === 0) return null

  const sortedScope = activeAgeRequirements
    .map(req => [
      req.selling_ticket_type_id ?? null,
      req.admission_event_id ?? req.event_id ?? null,
      req.min_age ?? null,
      req.rule_version ?? null,
      req.disclosure_version ?? null,
    ])
    .sort(compareTuples)

  const hasWildcard = activeAgeRequirements.some(req => req.selling_ticket_type_id == null)
  const restrictedTypeIds = new Set(
    activeAgeRequirements
      .map(req => req.selling_ticket_type_id)
      .filter(id => id != null)
  )

  const covered = []
  recipients.forEach(r => {
    const normalizedName = (r.name || '').trim()
    const normalizedEmail = (r.email || '').trim().toLowerCase()
    r.lines.forEach(l => {
      if (l.quantity <= 0) return
      const typeId = ticketTypeByAllocation.get(l.allocation_id)
      if (hasWildcard || restrictedTypeIds.has(typeId)) {
        covered.push([r.id, l.allocation_id, normalizedName, normalizedEmail, true])
      }
    })
  })
  covered.sort(compareTuples)

  return JSON.stringify({ scope: sortedScope, covered })
}

export default function SponsorClaimPage() {
  const location = useLocation()
  const [, setHashTick] = useState(0)

  useEffect(() => {
    const onHashChange = () => setHashTick(n => n + 1)
    window.addEventListener('hashchange', onHashChange)
    return () => window.removeEventListener('hashchange', onHashChange)
  }, [])

  const canonicalToken = getTokenFromHash(location.hash || window.location.hash)

  return <SponsorClaimSession key={canonicalToken || '__no_token__'} token={canonicalToken} />
}

function SponsorClaimSession({ token }) {
  const { t, i18n } = useTranslation()
  const [loading, setLoading] = useState(Boolean(token))
  const [submitting, setSubmitting] = useState(false)
  const [error, setError] = useState(() => (
    token ? null : t('sponsorClaim.invalidLink', 'This claim link is not valid.')
  ))
  const [packageInfo, setPackageInfo] = useState(null)
  const [lines, setLines] = useState([])
  const [ageRequirements, setAgeRequirements] = useState([])
  const [waiverRequirements, setWaiverRequirements] = useState([])
  const [recipients, setRecipients] = useState([{ id: 1, name: '', email: '', phone: '', lines: [] }])
  const [confirmedAgeSignature, setConfirmedAgeSignature] = useState(null)
  const [receipt, setReceipt] = useState(null)
  const [replayed, setReplayed] = useState(false)
  const [unresolvedAttempt, setUnresolvedAttempt] = useState(null)
  const [reloadGuardActive, setReloadGuardActive] = useState(false)
  const [reloadGuardStatus, setReloadGuardStatus] = useState(null)
  const [storageBlocked, setStorageBlocked] = useState(false)
  const [markerCorrupt, setMarkerCorrupt] = useState(false)
  const [checkingPending, setCheckingPending] = useState(false)
  const [refreshFailed, setRefreshFailed] = useState(false)

  const idempotencyKeyRef = useRef(generateKey())
  const nextRecipientIdRef = useRef(2)
  const hasInitializedRecipientsRef = useRef(false)
  const initRequestIdRef = useRef(0)
  const lookupRequestIdRef = useRef(0)
  const activeRef = useRef(true)
  const unresolvedAttemptRef = useRef(null)
  const storageKeyRef = useRef(null)
  const packageStorageKeyRef = useRef(null)
  const pendingReloadKeyRef = useRef(null)
  const inFlightActionIdRef = useRef(null)
  const nextActionIdRef = useRef(0)
  const attemptEpochRef = useRef(0)
  const markerCorruptRef = useRef(false)

  const createRecipient = useCallback((availableLines) => ({
    id: nextRecipientIdRef.current++,
    name: '',
    email: '',
    phone: '',
    lines: availableLines.map(l => ({ allocation_id: l.allocation_id, quantity: 1 })),
  }), [])

  const setUnresolved = useCallback((attempt) => {
    unresolvedAttemptRef.current = attempt
    setUnresolvedAttempt(attempt)
  }, [])

  const clearPendingMarkers = useCallback((expectedKey, storageKey = storageKeyRef.current, pkgStorageKey = packageStorageKeyRef.current) => {
    const originatingTokenKey = readOriginatingTokenKey(pkgStorageKey, expectedKey)
    clearPendingMarker(storageKey, expectedKey)
    clearPendingMarker(pkgStorageKey, expectedKey)
    if (originatingTokenKey && originatingTokenKey !== storageKey) {
      clearPendingMarker(originatingTokenKey, expectedKey)
    }
  }, [])

  const clearPendingState = useCallback((expectedKey, storageKey = storageKeyRef.current, pkgStorageKey = packageStorageKeyRef.current) => {
    unresolvedAttemptRef.current = null
    setUnresolvedAttempt(null)
    clearPendingMarkers(expectedKey, storageKey, pkgStorageKey)
  }, [clearPendingMarkers])

  const lookup = useCallback(async ({ preserveRecipients = false, pendingKey = null } = {}) => {
    const requestId = ++lookupRequestIdRef.current
    const activeStorageKey = storageKeyRef.current
    let effectivePendingKey = pendingKey
    try {
      if (!preserveRecipients) {
        setLoading(true)
        setError(null)
      }
      const body = effectivePendingKey ? { token, idempotency_key: effectivePendingKey } : { token }
      const { data } = await apiClient.post('/sponsor_claims/lookup', body, {
        headers: { 'Cache-Control': 'no-store' },
      })
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) {
        return false
      }

      const pkgId = data.package?.id
      const pkgStorageKey = pkgId != null ? await hashPackageId(pkgId) : packageStorageKeyRef.current
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) {
        return false
      }
      if (pkgStorageKey) {
        packageStorageKeyRef.current = pkgStorageKey
      }

      let effectiveData = data
      if (!effectivePendingKey) {
        const tokenMarkerResult = activeStorageKey
          ? readPendingMarker(activeStorageKey)
          : { status: 'ok', marker: null }
        if (tokenMarkerResult.status === 'unreadable') {
          setStorageBlocked(true)
          setError(t(
            'sponsorClaim.storageRequired',
            'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
          ))
          return false
        }
        if (tokenMarkerResult.status === 'corrupt') {
          markerCorruptRef.current = true
          setMarkerCorrupt(true)
          setRefreshFailed(false)
          setError(t(
            'sponsorClaim.corruptMarker',
            'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
          ))
          return false
        }

        const pkgMarkerResult = pkgStorageKey
          ? readPendingMarker(pkgStorageKey)
          : { status: 'ok', marker: null }
        if (pkgMarkerResult.status === 'unreadable') {
          setStorageBlocked(true)
          setError(t(
            'sponsorClaim.storageRequired',
            'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
          ))
          return false
        }
        if (pkgMarkerResult.status === 'corrupt') {
          markerCorruptRef.current = true
          setMarkerCorrupt(true)
          setRefreshFailed(false)
          setError(t(
            'sponsorClaim.corruptMarker',
            'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
          ))
          return false
        }

        setStorageBlocked(false)

        const pendingMarker = tokenMarkerResult.marker?.pending
          ? tokenMarkerResult.marker
          : (pkgMarkerResult.marker?.pending ? pkgMarkerResult.marker : null)
        if (pendingMarker) {
          effectivePendingKey = pendingMarker.key
          pendingReloadKeyRef.current = effectivePendingKey
          setReloadGuardActive(true)
          setReloadGuardStatus('processing')
          const { data: recoveryData } = await apiClient.post(
            '/sponsor_claims/lookup',
            { token, idempotency_key: effectivePendingKey },
            { headers: { 'Cache-Control': 'no-store' } }
          )
          if (!activeRef.current || lookupRequestIdRef.current !== requestId) {
            return false
          }
          effectiveData = recoveryData
        }
      }

      if (effectivePendingKey) {
        const postTokenMarker = activeStorageKey
          ? readPendingMarker(activeStorageKey)
          : { status: 'ok', marker: null }
        if (postTokenMarker.status === 'corrupt') {
          markerCorruptRef.current = true
          setMarkerCorrupt(true)
          setRefreshFailed(false)
          setError(t(
            'sponsorClaim.corruptMarker',
            'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
          ))
          return false
        }
        if (postTokenMarker.status === 'unreadable') {
          setStorageBlocked(true)
          setError(t(
            'sponsorClaim.storageRequired',
            'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
          ))
          return false
        }

        const postPkgMarker = pkgStorageKey
          ? readPendingMarker(pkgStorageKey)
          : { status: 'ok', marker: null }
        if (postPkgMarker.status === 'corrupt') {
          markerCorruptRef.current = true
          setMarkerCorrupt(true)
          setRefreshFailed(false)
          setError(t(
            'sponsorClaim.corruptMarker',
            'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
          ))
          return false
        }
        if (postPkgMarker.status === 'unreadable') {
          setStorageBlocked(true)
          setError(t(
            'sponsorClaim.storageRequired',
            'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
          ))
          return false
        }

        setStorageBlocked(false)

        const pendingStatus = effectiveData.pending_attempt?.status
        if (pendingStatus === 'completed' && Array.isArray(effectiveData.pending_attempt?.receipt)) {
          attemptEpochRef.current += 1
          clearPendingState(effectivePendingKey, activeStorageKey, pkgStorageKey)
          pendingReloadKeyRef.current = null
          setReloadGuardActive(false)
          setReloadGuardStatus(null)
          setReceipt(effectiveData.pending_attempt.receipt)
          setReplayed(true)
          return true
        }
        if (pendingStatus === 'not_issued') {
          attemptEpochRef.current += 1
          clearPendingState(effectivePendingKey, activeStorageKey, pkgStorageKey)
          pendingReloadKeyRef.current = null
          setReloadGuardActive(false)
          setReloadGuardStatus(null)
          idempotencyKeyRef.current = generateKey()
        } else if (pendingStatus === 'unknown') {
          pendingReloadKeyRef.current = effectivePendingKey
          setReloadGuardActive(true)
          setReloadGuardStatus('unknown')
        } else {
          pendingReloadKeyRef.current = effectivePendingKey
          setReloadGuardActive(true)
          setReloadGuardStatus('processing')
        }
      }

      const nextLines = effectiveData.lines || []
      setPackageInfo(effectiveData.package)
      setLines(nextLines)
      setAgeRequirements(effectiveData.age_requirements || [])
      setWaiverRequirements(effectiveData.waiver_requirements || [])
      setRefreshFailed(false)

      if (preserveRecipients && hasInitializedRecipientsRef.current) {
        setRecipients(prev => prev.map(r => {
          const qtyByAlloc = new Map(r.lines.map(l => [l.allocation_id, l.quantity]))
          return {
            ...r,
            lines: nextLines.map(l => ({
              allocation_id: l.allocation_id,
              quantity: Math.min(l.quantity_available, qtyByAlloc.get(l.allocation_id) ?? 0),
            })),
          }
        }))
      } else {
        hasInitializedRecipientsRef.current = true
        setRecipients([createRecipient(nextLines)])
      }
      return true
    } catch (err) {
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) {
        return false
      }
      if (effectivePendingKey) {
        pendingReloadKeyRef.current = effectivePendingKey
        setReloadGuardActive(true)
        setReloadGuardStatus('processing')
      }
      setError(err.response?.data?.error || t('sponsorClaim.lookupFailed', 'Unable to load claim details.'))
      return false
    } finally {
      if (activeRef.current && lookupRequestIdRef.current === requestId) {
        setLoading(false)
      }
    }
  }, [token, t, createRecipient, clearPendingState])

  const initializeFromStorage = useCallback(async () => {
    const initId = ++initRequestIdRef.current
    setLoading(true)
    setError(null)
    setStorageBlocked(false)
    markerCorruptRef.current = false
    setMarkerCorrupt(false)
    const storageKey = storageKeyRef.current || await hashClaimToken(token)
    if (!activeRef.current || initRequestIdRef.current !== initId) return
    storageKeyRef.current = storageKey

    const markerResult = readPendingMarker(storageKey)
    if (markerResult.status === 'unreadable') {
      setStorageBlocked(true)
      setError(t(
        'sponsorClaim.storageRequired',
        'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
      ))
      setLoading(false)
      return
    }
    if (markerResult.status === 'corrupt') {
      markerCorruptRef.current = true
      setMarkerCorrupt(true)
      setRefreshFailed(false)
      setError(t(
        'sponsorClaim.corruptMarker',
        'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
      ))
      setLoading(false)
      return
    }

    if (markerResult.marker?.pending) {
      setReloadGuardActive(true)
      setReloadGuardStatus('processing')
      pendingReloadKeyRef.current = markerResult.marker.key
      await lookup({ preserveRecipients: false, pendingKey: markerResult.marker.key })
      return
    }

    await lookup({ preserveRecipients: false })
  }, [token, t, lookup])

  useEffect(() => {
    activeRef.current = true
    if (!token) {
      setError(t('sponsorClaim.invalidLink', 'This claim link is not valid.'))
      setLoading(false)
      return () => {
        activeRef.current = false
        inFlightActionIdRef.current = null
        initRequestIdRef.current += 1
        lookupRequestIdRef.current += 1
        attemptEpochRef.current += 1
      }
    }
    initializeFromStorage()
    return () => {
      activeRef.current = false
      inFlightActionIdRef.current = null
      initRequestIdRef.current += 1
      lookupRequestIdRef.current += 1
      attemptEpochRef.current += 1
    }
  }, [token]) // eslint-disable-line react-hooks/exhaustive-deps

  const rotateKey = () => {
    if (unresolvedAttemptRef.current) return
    attemptEpochRef.current += 1
    idempotencyKeyRef.current = generateKey()
  }

  const addRecipient = () => {
    if (unresolvedAttemptRef.current) return
    rotateKey()
    setRecipients(prev => [...prev, createRecipient(lines)])
  }

  const removeRecipient = (index) => {
    if (unresolvedAttemptRef.current) return
    rotateKey()
    setRecipients(prev => prev.filter((_, i) => i !== index))
  }

  const updateRecipient = (index, field, value) => {
    if (unresolvedAttemptRef.current) return
    rotateKey()
    setRecipients(prev => prev.map((r, i) => i === index ? { ...r, [field]: value } : r))
  }

  const updateRecipientLine = (recipientIndex, allocationId, quantity) => {
    if (unresolvedAttemptRef.current) return
    rotateKey()
    const clamped = Math.max(0, Math.min(10, quantity))
    setRecipients(prev => prev.map((r, i) => {
      if (i !== recipientIndex) return r
      return {
        ...r,
        lines: r.lines.map(l => l.allocation_id === allocationId ? { ...l, quantity: clamped } : l),
      }
    }))
  }

  const ticketTypeByAllocation = new Map(lines.map(l => [l.allocation_id, l.ticket_type_id]))
  const eventByAllocation = new Map(lines.map(l => [l.allocation_id, l.event_id]))
  const selectedTicketTypeIds = new Set()
  const selectedEventIds = new Set()
  recipients.forEach(r => {
    r.lines.forEach(l => {
      if (l.quantity > 0) {
        const typeId = ticketTypeByAllocation.get(l.allocation_id)
        if (typeId != null) selectedTicketTypeIds.add(typeId)
        const eventId = eventByAllocation.get(l.allocation_id)
        if (eventId != null) selectedEventIds.add(eventId)
      }
    })
  })

  const activeAgeRequirements = ageRequirements.filter(req =>
    req.selling_ticket_type_id == null
      ? selectedTicketTypeIds.size > 0
      : selectedTicketTypeIds.has(req.selling_ticket_type_id)
  )

  const activeWaiverRequirements = waiverRequirements.filter(waiver => {
    if (selectedTicketTypeIds.size === 0) return false
    if (Array.isArray(waiver.applicable_ticket_type_ids)) {
      return waiver.applicable_ticket_type_ids.some(id => selectedTicketTypeIds.has(id))
    }
    if (Array.isArray(waiver.ticket_type_ids) && waiver.ticket_type_ids.length > 0) {
      return waiver.ticket_type_ids.some(id => selectedTicketTypeIds.has(id))
    }
    return waiver.event_id == null || selectedEventIds.has(waiver.event_id)
  })

  const currentAgeSignature = buildAgeSignature(activeAgeRequirements, recipients, ticketTypeByAllocation)
  const ageConfirmed = Boolean(currentAgeSignature) && confirmedAgeSignature === currentAgeSignature

  const verifyStorageBeforeCheck = () => {
    const tokenResult = storageKeyRef.current
      ? readPendingMarker(storageKeyRef.current)
      : { status: 'ok', marker: null }
    const pkgResult = packageStorageKeyRef.current
      ? readPendingMarker(packageStorageKeyRef.current)
      : { status: 'ok', marker: null }
    if (tokenResult.status === 'corrupt' || pkgResult.status === 'corrupt') {
      markerCorruptRef.current = true
      setMarkerCorrupt(true)
      setRefreshFailed(false)
      setError(t(
        'sponsorClaim.corruptMarker',
        'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
      ))
      return false
    }
    if (tokenResult.status === 'unreadable' || pkgResult.status === 'unreadable') {
      setStorageBlocked(true)
      setError(t(
        'sponsorClaim.storageRequired',
        'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
      ))
      return false
    }
    setStorageBlocked(false)
    return true
  }

  const handleCheckPendingStatus = async () => {
    const pendingKey = pendingReloadKeyRef.current
    if (markerCorrupt || markerCorruptRef.current || !pendingKey || inFlightActionIdRef.current !== null) return
    if (!verifyStorageBeforeCheck()) return
    const actionId = ++nextActionIdRef.current
    inFlightActionIdRef.current = actionId
    setCheckingPending(true)
    setError(null)
    try {
      await lookup({ preserveRecipients: hasInitializedRecipientsRef.current, pendingKey })
    } finally {
      if (inFlightActionIdRef.current === actionId) {
        inFlightActionIdRef.current = null
        if (activeRef.current) setCheckingPending(false)
      }
    }
  }

  const handleCheckUnresolvedStatus = async () => {
    const pendingKey = unresolvedAttemptRef.current?.key
    if (markerCorrupt || markerCorruptRef.current || !pendingKey || inFlightActionIdRef.current !== null) return
    if (!verifyStorageBeforeCheck()) return
    const actionId = ++nextActionIdRef.current
    inFlightActionIdRef.current = actionId
    setCheckingPending(true)
    setError(null)
    try {
      await lookup({ preserveRecipients: true, pendingKey })
    } finally {
      if (inFlightActionIdRef.current === actionId) {
        inFlightActionIdRef.current = null
        if (activeRef.current) setCheckingPending(false)
      }
    }
  }

  const handleRetryRefresh = async () => {
    if (markerCorrupt || markerCorruptRef.current || inFlightActionIdRef.current !== null) return
    const actionId = ++nextActionIdRef.current
    inFlightActionIdRef.current = actionId
    setError(null)
    try {
      const refreshed = await lookup({ preserveRecipients: true })
      if (!activeRef.current) return
      if (refreshed) {
        setRefreshFailed(false)
      } else if (!markerCorruptRef.current) {
        setRefreshFailed(true)
      }
    } finally {
      if (inFlightActionIdRef.current === actionId) {
        inFlightActionIdRef.current = null
      }
    }
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    if (storageBlocked || markerCorrupt || markerCorruptRef.current || reloadGuardActive || refreshFailed || checkingPending || submitting || inFlightActionIdRef.current !== null) {
      return
    }

    const wasPending = Boolean(unresolvedAttemptRef.current)
    if (!wasPending) {
      for (let i = 0; i < recipients.length; i += 1) {
        const r = recipients[i]
        if (!(r.name || '').trim()) {
          setError(t('sponsorClaim.recipientNameRequired', 'Recipient {{n}} needs a name.', { n: i + 1 }))
          return
        }
        if (!(r.email || '').trim()) {
          setError(t('sponsorClaim.recipientEmailRequired', 'Recipient {{n}} needs a valid email address.', { n: i + 1 }))
          return
        }
      }
    }

    const actionId = ++nextActionIdRef.current
    inFlightActionIdRef.current = actionId
    const submitEpoch = attemptEpochRef.current
    const isCurrentAttempt = () => activeRef.current && attemptEpochRef.current === submitEpoch

    setSubmitting(true)
    setError(null)

    try {
      const attemptKey = wasPending ? unresolvedAttemptRef.current.key : idempotencyKeyRef.current
      if (!storageKeyRef.current && token) {
        storageKeyRef.current = await hashClaimToken(token)
        if (!isCurrentAttempt()) return
      }
      if (!packageStorageKeyRef.current && packageInfo?.id != null) {
        packageStorageKeyRef.current = await hashPackageId(packageInfo.id)
        if (!isCurrentAttempt()) return
      }
      const submitStorageKey = storageKeyRef.current
      const submitPackageStorageKey = packageStorageKeyRef.current

      const existingTokenMarker = readPendingMarker(submitStorageKey)
      const existingPkgMarker = submitPackageStorageKey
        ? readPendingMarker(submitPackageStorageKey)
        : { status: 'ok', marker: null }

      if (existingTokenMarker.status === 'unreadable' || existingPkgMarker.status === 'unreadable') {
        setError(t(
          'sponsorClaim.storageRequired',
          'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
        ))
        return
      }
      if (existingTokenMarker.status === 'corrupt' || existingPkgMarker.status === 'corrupt') {
        markerCorruptRef.current = true
        setMarkerCorrupt(true)
        setRefreshFailed(false)
        setError(t(
          'sponsorClaim.corruptMarker',
          'We cannot verify the status of a previous claim attempt in this tab. Please contact the organizer to confirm whether tickets were already issued before trying again.'
        ))
        return
      }

      const blockingMarker = (existingTokenMarker.marker?.pending && (!wasPending || existingTokenMarker.marker.key !== attemptKey))
        ? existingTokenMarker.marker
        : ((existingPkgMarker.marker?.pending && (!wasPending || existingPkgMarker.marker.key !== attemptKey))
            ? existingPkgMarker.marker
            : null)

      if (blockingMarker) {
        setReloadGuardActive(true)
        setReloadGuardStatus('processing')
        setSubmitting(false)
        pendingReloadKeyRef.current = blockingMarker.key
        setCheckingPending(true)
        try {
          await lookup({ preserveRecipients: true, pendingKey: blockingMarker.key })
        } finally {
          if (activeRef.current) setCheckingPending(false)
        }
        return
      }

      const hadTokenMarker = Boolean(existingTokenMarker.marker?.pending && existingTokenMarker.marker.key === attemptKey)
      const hadPkgMarker = Boolean(existingPkgMarker.marker?.pending && existingPkgMarker.marker.key === attemptKey)
      if (!persistAttemptMarkers({
        tokenKey: submitStorageKey,
        pkgKey: submitPackageStorageKey,
        attemptKey,
        hadTokenMarker,
        hadPkgMarker,
      })) {
        setError(t(
          'sponsorClaim.storageRequired',
          'Browser session storage is required to safely claim tickets without duplicate issuance. Enable session storage or allow site storage and try again.'
        ))
        return
      }

      let payload
      if (wasPending) {
        payload = unresolvedAttemptRef.current.payload
      } else {
        payload = {
          token,
          idempotency_key: attemptKey,
          recipients: recipients.map(r => ({
            name: r.name.trim(),
            email: r.email.trim(),
            phone: r.phone || undefined,
            lines: r.lines.filter(l => l.quantity > 0),
          })),
        }

        if (activeAgeRequirements.length > 0 && ageConfirmed) {
          payload.age_acknowledgement = {
            confirmed: true,
            scope: activeAgeRequirements.map(req => ({
              admission_event_id: req.admission_event_id ?? req.event_id,
              selling_ticket_type_id: req.selling_ticket_type_id,
              min_age: req.min_age,
              rule_version: req.rule_version,
              disclosure_version: req.disclosure_version,
            })),
          }
        }
      }

      try {
        const { data } = await apiClient.post('/sponsor_claims', payload, {
          headers: { 'Cache-Control': 'no-store' },
        })
        if (!isCurrentAttempt()) return
        attemptEpochRef.current += 1
        clearPendingState(attemptKey, submitStorageKey, submitPackageStorageKey)
        setReceipt(data.receipt)
        setReplayed(data.replayed)
      } catch (err) {
        const code = err.response?.data?.code
        const msg = err.response?.data?.error
        const confirmedNotIssued = err.response?.data?.attempt_not_issued === true
        const shouldRefreshAvailability = code === 'availability_changed'
          || /not linked|not enough tickets|no longer available|sold out|exceeds the per-/i.test(msg || '')

        if (confirmedNotIssued || (!wasPending && (code === 'claim_conflict' || code === 'age_confirmation_refresh_required'))) {
          clearPendingMarkers(attemptKey, submitStorageKey, submitPackageStorageKey)
        }
        if (!isCurrentAttempt()) return

        if (confirmedNotIssued) {
          clearPendingState(attemptKey, submitStorageKey, submitPackageStorageKey)
          rotateKey()
          const postRotateEpoch = attemptEpochRef.current
          if (code === 'age_confirmation_refresh_required') {
            setConfirmedAgeSignature(null)
            const refreshed = await lookup({ preserveRecipients: true })
            if (!activeRef.current || attemptEpochRef.current !== postRotateEpoch) return
            if (refreshed) {
              setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
            } else if (!markerCorruptRef.current) {
              setRefreshFailed(true)
            }
          } else if (shouldRefreshAvailability) {
            const refreshed = await lookup({ preserveRecipients: true })
            if (!activeRef.current || attemptEpochRef.current !== postRotateEpoch) return
            if (refreshed) {
              setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
            } else if (!markerCorruptRef.current) {
              setRefreshFailed(true)
            }
          } else {
            setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
          }
        } else if (wasPending) {
          setUnresolved({ key: payload.idempotency_key, payload })
          if (code === 'claim_in_progress') {
            setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
          } else {
            setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
          }
        } else if (code === 'age_confirmation_refresh_required') {
          clearPendingState(attemptKey, submitStorageKey, submitPackageStorageKey)
          setConfirmedAgeSignature(null)
          rotateKey()
          const postRotateEpoch = attemptEpochRef.current
          const refreshed = await lookup({ preserveRecipients: true })
          if (!activeRef.current || attemptEpochRef.current !== postRotateEpoch) return
          if (refreshed) {
            setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
          } else if (!markerCorruptRef.current) {
            setRefreshFailed(true)
          }
        } else if (code === 'claim_conflict') {
          clearPendingState(attemptKey, submitStorageKey, submitPackageStorageKey)
          rotateKey()
          setError(t('sponsorClaim.claimConflict', 'This claim key was already used. Review your details and try again.'))
        } else if (code === 'claim_in_progress') {
          setUnresolved({ key: payload.idempotency_key, payload })
          setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
        } else {
          setUnresolved({ key: payload.idempotency_key, payload })
          setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
        }
      }
    } finally {
      if (inFlightActionIdRef.current === actionId) {
        inFlightActionIdRef.current = null
        if (activeRef.current) setSubmitting(false)
      }
    }
  }

  if (loading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50 dark:bg-gray-900">
        <p className="text-gray-600 dark:text-gray-400">{t('sponsorClaim.loading', 'Loading claim details...')}</p>
      </div>
    )
  }

  if (receipt) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50 dark:bg-gray-900 px-4">
        <div className="max-w-md w-full bg-white dark:bg-gray-800 rounded-lg shadow p-6">
          <h1 className="text-xl font-bold text-green-600 dark:text-green-400 mb-4">
            {replayed
              ? t('sponsorClaim.alreadyClaimed', 'Tickets already claimed')
              : t('sponsorClaim.claimSuccess', 'Tickets claimed successfully!')}
          </h1>
          <p className="text-gray-600 dark:text-gray-400 mb-4">
            {t('sponsorClaim.checkEmail', 'Each recipient will receive their tickets by email.')}
          </p>
          <ul className="space-y-2">
            {receipt.map((r) => (
              <li key={r.ordinal} className="flex justify-between text-sm">
                <span>{t('sponsorClaim.recipientLabel', 'Recipient {{n}}', { n: r.ordinal })}</span>
                <span className="font-medium">{t('sponsorClaim.ticketCount', '{{count}} ticket(s)', { count: r.ticket_count })}</span>
              </li>
            ))}
          </ul>
        </div>
      </div>
    )
  }

  if (error && !packageInfo) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50 dark:bg-gray-900 px-4">
        <div className="max-w-md w-full bg-white dark:bg-gray-800 rounded-lg shadow p-6 text-center space-y-4">
          <p className="text-red-600 dark:text-red-400">{error}</p>
          {storageBlocked && !markerCorrupt && (
            <button
              type="button"
              onClick={initializeFromStorage}
              className="inline-flex items-center px-3 py-1.5 rounded bg-blue-600 hover:bg-blue-700 text-white text-xs font-medium"
            >
              {t('common.retry', 'Try again')}
            </button>
          )}
          {!markerCorrupt && reloadGuardActive && reloadGuardStatus !== 'unknown' && pendingReloadKeyRef.current && (
            <div role="alert" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 text-sm text-amber-900 dark:text-amber-200 space-y-2 text-left">
              <p>{t('sponsorClaim.reloadGuardNotice', 'A previous claim submission in this tab may still be processing. Check its status before starting a new claim.')}</p>
              <button
                type="button"
                disabled={checkingPending}
                onClick={handleCheckPendingStatus}
                className="inline-flex items-center px-3 py-1.5 rounded bg-amber-600 hover:bg-amber-700 disabled:opacity-50 text-white text-xs font-medium"
              >
                {t('sponsorClaim.checkPreviousStatus', 'Check previous claim status')}
              </button>
            </div>
          )}
        </div>
      </div>
    )
  }

  const submitDisabled = submitting
    || checkingPending
    || storageBlocked
    || markerCorrupt
    || reloadGuardActive
    || refreshFailed
    || (!unresolvedAttempt && activeAgeRequirements.length > 0 && !ageConfirmed)

  return (
    <div className="min-h-screen bg-gray-50 dark:bg-gray-900 py-8 px-4">
      <div className="max-w-lg mx-auto">
        <div className="bg-white dark:bg-gray-800 rounded-lg shadow p-6">
          <h1 className="text-xl font-bold text-gray-900 dark:text-gray-100 mb-1">
            {t('sponsorClaim.title', 'Claim Your Tickets')}
          </h1>
          {packageInfo && (
            <p className="text-sm text-gray-500 dark:text-gray-400 mb-4">
              {t('sponsorClaim.packageInfo', 'Sponsor: {{sponsor}} · {{package}}', {
                sponsor: packageInfo.sponsor_name,
                package: packageInfo.name,
              })}
            </p>
          )}

          {activeAgeRequirements.length > 0 && (
            <div className="bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-200 dark:border-yellow-800 rounded p-3 mb-4 text-sm">
              {activeAgeRequirements.map((req) => (
                <p key={`${req.selling_ticket_type_id ?? 'tt'}-${req.admission_event_id ?? req.event_id ?? 'ev'}`}>
                  {req.min_age}+ · {t('sponsorClaim.photoIdRequired', 'photo ID required')}
                </p>
              ))}
            </div>
          )}

          {activeWaiverRequirements.length > 0 && (
            <div className="bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded p-3 mb-4 text-sm">
              <p>{t('sponsorClaim.waiversRequired', 'Required waivers will be sent to each recipient by email.')}</p>
            </div>
          )}

          {!markerCorrupt && reloadGuardActive && (
            <div role="alert" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 mb-4 text-sm text-amber-900 dark:text-amber-200 space-y-2">
              <p>
                {reloadGuardStatus === 'unknown'
                  ? t(
                      'sponsorClaim.unknownPendingStatus',
                      'A previous claim attempt for this package could not be verified with this link—it may have already been issued using an earlier link. Please contact the organizer to confirm whether tickets were issued before submitting another claim.'
                    )
                  : t(
                      'sponsorClaim.reloadGuardNotice',
                      'A previous claim submission in this tab may still be processing. Check its status before starting a new claim.'
                    )}
              </p>
              {reloadGuardStatus !== 'unknown' && pendingReloadKeyRef.current && (
                <button
                  type="button"
                  disabled={checkingPending}
                  onClick={handleCheckPendingStatus}
                  className="inline-flex items-center px-3 py-1.5 rounded bg-amber-600 hover:bg-amber-700 disabled:opacity-50 text-white text-xs font-medium"
                >
                  {t('sponsorClaim.checkPreviousStatus', 'Check previous claim status')}
                </button>
              )}
            </div>
          )}

          {!markerCorrupt && unresolvedAttempt && (
            <div role="note" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 mb-4 text-sm text-amber-900 dark:text-amber-200 space-y-2">
              <p>{t('sponsorClaim.pendingRecovery', 'Your previous claim attempt may still be processing. Retry now to recover its status before making any edits.')}</p>
              {!reloadGuardActive && (
                <button
                  type="button"
                  disabled={checkingPending || submitting}
                  onClick={handleCheckUnresolvedStatus}
                  className="inline-flex items-center px-3 py-1.5 rounded bg-amber-600 hover:bg-amber-700 disabled:opacity-50 text-white text-xs font-medium"
                >
                  {t('sponsorClaim.checkPreviousStatus', 'Check previous claim status')}
                </button>
              )}
            </div>
          )}

          {error && (
            <div className="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded p-3 mb-4 text-sm text-red-600 dark:text-red-400 space-y-2">
              <p>{error}</p>
              {refreshFailed && !markerCorrupt && (
                <button
                  type="button"
                  onClick={handleRetryRefresh}
                  className="inline-flex items-center px-3 py-1.5 rounded bg-red-600 hover:bg-red-700 text-white text-xs font-medium"
                >
                  {t('sponsorClaim.retryRefresh', 'Retry refresh')}
                </button>
              )}
            </div>
          )}

          <form onSubmit={handleSubmit} className="space-y-6">
            <fieldset disabled={submitting || checkingPending || Boolean(unresolvedAttempt) || storageBlocked || markerCorrupt || reloadGuardActive || refreshFailed} className="space-y-6">
              {recipients.map((recipient, ri) => {
                const recipientLabel = t('sponsorClaim.recipientLabel', 'Recipient {{n}}', { n: ri + 1 })
                return (
                  <div key={recipient.id} className="border dark:border-gray-700 rounded p-4 space-y-3">
                    <div className="flex justify-between items-center">
                      <h3 className="text-sm font-medium text-gray-900 dark:text-gray-100">
                        {recipientLabel}
                      </h3>
                      {recipients.length > 1 && (
                        <button type="button" onClick={() => removeRecipient(ri)}
                          className="text-xs text-red-600 dark:text-red-400 hover:underline">
                          {t('sponsorClaim.remove', 'Remove')}
                        </button>
                      )}
                    </div>
                    <input type="text" required placeholder={t('sponsorClaim.namePlaceholder', 'Full name')}
                      value={recipient.name} onChange={e => updateRecipient(ri, 'name', e.target.value)}
                      className="w-full border dark:border-gray-600 rounded px-3 py-2 text-sm bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100" />
                    <input type="email" required placeholder={t('sponsorClaim.emailPlaceholder', 'Email address')}
                      value={recipient.email} onChange={e => updateRecipient(ri, 'email', e.target.value)}
                      className="w-full border dark:border-gray-600 rounded px-3 py-2 text-sm bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100" />
                    <input type="tel" placeholder={t('sponsorClaim.phonePlaceholder', 'Phone (optional)')}
                      value={recipient.phone} onChange={e => updateRecipient(ri, 'phone', e.target.value)}
                      className="w-full border dark:border-gray-600 rounded px-3 py-2 text-sm bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100" />
                    {lines.map((line) => (
                      <RecipientLineRow
                        key={line.allocation_id}
                        line={line}
                        entry={recipient.lines.find(l => l.allocation_id === line.allocation_id)}
                        recipientId={recipient.id}
                        recipientIndex={ri}
                        recipientLabel={recipientLabel}
                        locale={i18n?.language}
                        t={t}
                        onChangeQuantity={updateRecipientLine}
                      />
                    ))}
                  </div>
                )
              })}

              <button type="button" onClick={addRecipient}
                className="text-sm text-blue-600 dark:text-blue-400 hover:underline">
                + {t('sponsorClaim.addRecipient', 'Add another recipient')}
              </button>

              {activeAgeRequirements.length > 0 && (
                <label className="flex items-start gap-2 text-sm text-gray-700 dark:text-gray-300">
                  <input type="checkbox" required checked={ageConfirmed}
                    onChange={e => setConfirmedAgeSignature(e.target.checked ? currentAgeSignature : null)}
                    className="mt-0.5" />
                  <span>{t('sponsorClaim.ageCheckbox', 'I confirm that all recipients meet the minimum age requirements and will present valid photo ID at the door.')}</span>
                </label>
              )}
            </fieldset>

            <button type="submit" disabled={submitDisabled}
              className="w-full bg-blue-600 hover:bg-blue-700 disabled:opacity-50 text-white font-medium py-2 px-4 rounded">
              {submitting
                ? t('sponsorClaim.claiming', 'Claiming...')
                : t('sponsorClaim.claimButton', 'Claim Tickets')}
            </button>
          </form>
        </div>
      </div>
    </div>
  )
}
