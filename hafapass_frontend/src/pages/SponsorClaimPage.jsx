import { useState, useEffect, useCallback, useRef } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'

function getTokenFromHash() {
  const hash = window.location.hash
  if (!hash) return null
  const params = new URLSearchParams(hash.slice(1))
  return params.get('token')
}

function generateKey() {
  return `claim-${Date.now()}-${Math.random().toString(36).slice(2)}`
}

async function hashClaimToken(rawToken) {
  if (!rawToken || !globalThis.crypto?.subtle) return null
  const encoded = new TextEncoder().encode(`sponsor-claim-pending:${rawToken}`)
  const digest = await globalThis.crypto.subtle.digest('SHA-256', encoded)
  const hex = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('')
  return `sponsor_claim_pending_${hex}`
}

function readPendingMarker(storageKey) {
  if (!storageKey) return null
  try {
    const raw = window.sessionStorage.getItem(storageKey)
    if (!raw) return null
    const parsed = JSON.parse(raw)
    if (parsed?.pending !== true) return null
    return {
      pending: true,
      key: typeof parsed.key === 'string' && parsed.key.length > 0 ? parsed.key : null,
    }
  } catch {
    return null
  }
}

function writePendingMarker(storageKey, idempotencyKey) {
  if (!storageKey) return
  try {
    window.sessionStorage.setItem(storageKey, JSON.stringify({ pending: true, key: idempotencyKey }))
  } catch {
    // Ignore storage quota / private-browsing errors
  }
}

function clearPendingMarker(storageKey) {
  if (!storageKey) return
  try {
    window.sessionStorage.removeItem(storageKey)
  } catch {
    // Ignore storage errors
  }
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
  const { t } = useTranslation()
  const [token] = useState(getTokenFromHash)
  const [loading, setLoading] = useState(true)
  const [submitting, setSubmitting] = useState(false)
  const [error, setError] = useState(null)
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
  const [checkingPending, setCheckingPending] = useState(false)
  const [refreshFailed, setRefreshFailed] = useState(false)

  const idempotencyKeyRef = useRef(generateKey())
  const nextRecipientIdRef = useRef(2)
  const hasInitializedRecipientsRef = useRef(false)
  const lookupRequestIdRef = useRef(0)
  const activeRef = useRef(true)
  const unresolvedAttemptRef = useRef(null)
  const storageKeyRef = useRef(null)
  const pendingReloadKeyRef = useRef(null)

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

  const clearPendingState = useCallback(() => {
    unresolvedAttemptRef.current = null
    setUnresolvedAttempt(null)
    clearPendingMarker(storageKeyRef.current)
  }, [])

  const lookup = useCallback(async ({ preserveRecipients = false, pendingKey = null } = {}) => {
    const requestId = ++lookupRequestIdRef.current
    try {
      if (!preserveRecipients) {
        setLoading(true)
        setError(null)
      }
      const body = pendingKey ? { token, idempotency_key: pendingKey } : { token }
      const { data } = await apiClient.post('/sponsor_claims/lookup', body, {
        headers: { 'Cache-Control': 'no-store' },
      })
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) return false

      if (pendingKey) {
        const pendingStatus = data.pending_attempt?.status
        if (pendingStatus === 'completed' && Array.isArray(data.pending_attempt?.receipt)) {
          clearPendingMarker(storageKeyRef.current)
          pendingReloadKeyRef.current = null
          setReloadGuardActive(false)
          setReceipt(data.pending_attempt.receipt)
          setReplayed(true)
          return true
        }
        if (pendingStatus === 'not_issued') {
          clearPendingMarker(storageKeyRef.current)
          pendingReloadKeyRef.current = null
          setReloadGuardActive(false)
          idempotencyKeyRef.current = generateKey()
        } else {
          setReloadGuardActive(true)
        }
      }

      const nextLines = data.lines || []
      setPackageInfo(data.package)
      setLines(nextLines)
      setAgeRequirements(data.age_requirements || [])
      setWaiverRequirements(data.waiver_requirements || [])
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
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) return false
      if (pendingKey) {
        setReloadGuardActive(true)
      }
      setError(err.response?.data?.error || t('sponsorClaim.lookupFailed', 'Unable to load claim details.'))
      return false
    } finally {
      if (activeRef.current && lookupRequestIdRef.current === requestId) {
        setLoading(false)
      }
    }
  }, [token, t, createRecipient])

  useEffect(() => {
    activeRef.current = true
    if (!token) {
      setError(t('sponsorClaim.invalidLink', 'This claim link is not valid.'))
      setLoading(false)
      return undefined
    }
    let cancelled = false
    ;(async () => {
      const storageKey = await hashClaimToken(token)
      if (cancelled || !activeRef.current) return
      storageKeyRef.current = storageKey
      const marker = readPendingMarker(storageKey)
      if (marker?.pending) {
        setReloadGuardActive(true)
        if (marker.key) {
          pendingReloadKeyRef.current = marker.key
          await lookup({ preserveRecipients: false, pendingKey: marker.key })
        } else {
          await lookup({ preserveRecipients: false })
        }
      } else {
        await lookup({ preserveRecipients: false })
      }
    })()
    return () => {
      cancelled = true
      activeRef.current = false
      lookupRequestIdRef.current += 1
    }
  }, [token]) // eslint-disable-line react-hooks/exhaustive-deps

  const rotateKey = () => {
    if (unresolvedAttemptRef.current) return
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
  const selectedTicketTypeIds = new Set()
  recipients.forEach(r => {
    r.lines.forEach(l => {
      if (l.quantity > 0) {
        const typeId = ticketTypeByAllocation.get(l.allocation_id)
        if (typeId != null) selectedTicketTypeIds.add(typeId)
      }
    })
  })

  const activeAgeRequirements = ageRequirements.filter(req =>
    req.selling_ticket_type_id == null
      ? selectedTicketTypeIds.size > 0
      : selectedTicketTypeIds.has(req.selling_ticket_type_id)
  )

  const currentAgeSignature = buildAgeSignature(activeAgeRequirements, recipients, ticketTypeByAllocation)
  const ageConfirmed = Boolean(currentAgeSignature) && confirmedAgeSignature === currentAgeSignature

  const handleCheckPendingStatus = async () => {
    const pendingKey = pendingReloadKeyRef.current
    if (!pendingKey) return
    setCheckingPending(true)
    setError(null)
    try {
      await lookup({ preserveRecipients: false, pendingKey })
    } finally {
      if (activeRef.current) setCheckingPending(false)
    }
  }

  const handleRetryRefresh = async () => {
    setError(null)
    const refreshed = await lookup({ preserveRecipients: true })
    if (refreshed) {
      setRefreshFailed(false)
    } else {
      setRefreshFailed(true)
    }
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    if (reloadGuardActive || refreshFailed) return
    setSubmitting(true)
    setError(null)

    const wasPending = Boolean(unresolvedAttemptRef.current)
    const attemptKey = wasPending ? unresolvedAttemptRef.current.key : idempotencyKeyRef.current
    if (!storageKeyRef.current && token) {
      storageKeyRef.current = await hashClaimToken(token)
    }
    writePendingMarker(storageKeyRef.current, attemptKey)

    let payload
    if (wasPending) {
      payload = unresolvedAttemptRef.current.payload
    } else {
      payload = {
        token,
        idempotency_key: idempotencyKeyRef.current,
        recipients: recipients.map(r => ({
          name: r.name,
          email: r.email,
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
      clearPendingState()
      setReceipt(data.receipt)
      setReplayed(data.replayed)
    } catch (err) {
      const code = err.response?.data?.code
      const msg = err.response?.data?.error
      const confirmedNotIssued = err.response?.data?.attempt_not_issued === true

      if (wasPending) {
        if (confirmedNotIssued) {
          clearPendingState()
          if (code === 'age_confirmation_refresh_required') {
            setConfirmedAgeSignature(null)
            rotateKey()
            const refreshed = await lookup({ preserveRecipients: true })
            if (refreshed) {
              setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
            } else {
              setRefreshFailed(true)
            }
          } else {
            setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
          }
        } else {
          setUnresolved({ key: payload.idempotency_key, payload })
          if (code === 'claim_in_progress') {
            setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
          } else {
            setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
          }
        }
      } else if (code === 'age_confirmation_refresh_required') {
        clearPendingState()
        setConfirmedAgeSignature(null)
        rotateKey()
        const refreshed = await lookup({ preserveRecipients: true })
        if (refreshed) {
          setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
        } else {
          setRefreshFailed(true)
        }
      } else if (code === 'claim_conflict') {
        clearPendingState()
        rotateKey()
        setError(t('sponsorClaim.claimConflict', 'This claim key was already used. Review your details and try again.'))
      } else if (code === 'claim_in_progress') {
        setUnresolved({ key: payload.idempotency_key, payload })
        setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
      } else if (confirmedNotIssued) {
        clearPendingState()
        setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
      } else {
        setUnresolved({ key: payload.idempotency_key, payload })
        setError(msg || t('sponsorClaim.claimFailed', 'Unable to complete claim.'))
      }
    } finally {
      setSubmitting(false)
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
          {reloadGuardActive && pendingReloadKeyRef.current && (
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

          {waiverRequirements.length > 0 && (
            <div className="bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded p-3 mb-4 text-sm">
              <p>{t('sponsorClaim.waiversRequired', 'Required waivers will be sent to each recipient by email.')}</p>
            </div>
          )}

          {reloadGuardActive && (
            <div role="alert" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 mb-4 text-sm text-amber-900 dark:text-amber-200 space-y-2">
              <p>{t('sponsorClaim.reloadGuardNotice', 'A previous claim submission in this tab may still be processing. Check its status before starting a new claim.')}</p>
              {pendingReloadKeyRef.current && (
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

          {unresolvedAttempt && (
            <div role="note" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 mb-4 text-sm text-amber-900 dark:text-amber-200">
              {t('sponsorClaim.pendingRecovery', 'Your previous claim attempt may still be processing. Retry now to recover its status before making any edits.')}
            </div>
          )}

          {error && (
            <div className="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded p-3 mb-4 text-sm text-red-600 dark:text-red-400 space-y-2">
              <p>{error}</p>
              {refreshFailed && (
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
            <fieldset disabled={submitting || Boolean(unresolvedAttempt) || reloadGuardActive || refreshFailed} className="space-y-6">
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
                    {lines.map((line) => {
                      const entry = recipient.lines.find(l => l.allocation_id === line.allocation_id)
                      const inputId = `recipient-${recipient.id}-allocation-${line.allocation_id}`
                      const quantityAriaLabel = line.event_title
                        ? t('sponsorClaim.quantityLabelWithEvent', '{{ticketType}} ({{event}}) quantity for {{recipient}}', {
                            ticketType: line.ticket_type_name,
                            event: line.event_title,
                            recipient: recipientLabel,
                          })
                        : t('sponsorClaim.quantityLabel', '{{ticketType}} quantity for {{recipient}}', {
                            ticketType: line.ticket_type_name,
                            recipient: recipientLabel,
                          })
                      return (
                        <div key={line.allocation_id} className="flex items-center justify-between text-sm">
                          <label htmlFor={inputId} className="text-gray-700 dark:text-gray-300">
                            {line.ticket_type_name}
                          </label>
                          <input id={inputId} type="number" min="0" max={Math.min(10, line.quantity_available)}
                            aria-label={quantityAriaLabel}
                            value={entry?.quantity ?? 0}
                            onChange={e => updateRecipientLine(ri, line.allocation_id, parseInt(e.target.value, 10) || 0)}
                            className="w-16 border dark:border-gray-600 rounded px-2 py-1 text-center bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100" />
                        </div>
                      )
                    })}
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
