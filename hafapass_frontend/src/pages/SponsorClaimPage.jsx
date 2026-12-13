import { useState, useEffect, useCallback, useRef } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'

const DEFINITIVE_REFUSAL_STATUSES = [400, 403, 404, 422]

function getTokenFromHash() {
  const hash = window.location.hash
  if (!hash) return null
  const params = new URLSearchParams(hash.slice(1))
  return params.get('token')
}

function generateKey() {
  return `claim-${Date.now()}-${Math.random().toString(36).slice(2)}`
}

function isDefinitiveRefusal(err) {
  const status = err?.response?.status
  const code = err?.response?.data?.code
  if (code === 'age_confirmation_refresh_required' || code === 'claim_conflict') return true
  if (DEFINITIVE_REFUSAL_STATUSES.includes(status)) return true
  return false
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
  const [ageConfirmed, setAgeConfirmed] = useState(false)
  const [receipt, setReceipt] = useState(null)
  const [replayed, setReplayed] = useState(false)
  const [unresolvedAttempt, setUnresolvedAttempt] = useState(null)

  const idempotencyKeyRef = useRef(generateKey())
  const nextRecipientIdRef = useRef(2)
  const hasInitializedRecipientsRef = useRef(false)
  const lookupRequestIdRef = useRef(0)
  const activeRef = useRef(true)
  const unresolvedAttemptRef = useRef(null)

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

  const lookup = useCallback(async ({ preserveRecipients = false } = {}) => {
    const requestId = ++lookupRequestIdRef.current
    try {
      if (!preserveRecipients) {
        setLoading(true)
        setError(null)
      }
      const { data } = await apiClient.post('/sponsor_claims/lookup', { token }, {
        headers: { 'Cache-Control': 'no-store' },
      })
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) return false

      setPackageInfo(data.package)
      setLines(data.lines)
      setAgeRequirements(data.age_requirements || [])
      setWaiverRequirements(data.waiver_requirements || [])

      if (data.lines.length > 0) {
        if (preserveRecipients && hasInitializedRecipientsRef.current) {
          setRecipients(prev => prev.map(r => {
            const qtyByAlloc = new Map(r.lines.map(l => [l.allocation_id, l.quantity]))
            return {
              ...r,
              lines: data.lines.map(l => ({
                allocation_id: l.allocation_id,
                quantity: Math.min(l.quantity_available, qtyByAlloc.get(l.allocation_id) ?? 0),
              })),
            }
          }))
        } else {
          hasInitializedRecipientsRef.current = true
          setRecipients([createRecipient(data.lines)])
        }
      }
      return true
    } catch (err) {
      if (!activeRef.current || lookupRequestIdRef.current !== requestId) return false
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
    lookup({ preserveRecipients: false })
    return () => {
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

  const handleSubmit = async (e) => {
    e.preventDefault()
    setSubmitting(true)
    setError(null)

    let payload
    if (unresolvedAttemptRef.current) {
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
      setUnresolved(null)
      setReceipt(data.receipt)
      setReplayed(data.replayed)
    } catch (err) {
      const code = err.response?.data?.code
      const msg = err.response?.data?.error
      if (code === 'age_confirmation_refresh_required') {
        setUnresolved(null)
        setAgeConfirmed(false)
        rotateKey()
        await lookup({ preserveRecipients: true })
        setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
      } else if (code === 'claim_conflict') {
        setUnresolved(null)
        rotateKey()
        setError(t('sponsorClaim.claimConflict', 'This claim key was already used. Review your details and try again.'))
      } else if (code === 'claim_in_progress') {
        setUnresolved({ key: payload.idempotency_key, payload })
        setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
      } else if (isDefinitiveRefusal(err)) {
        setUnresolved(null)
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
        <div className="max-w-md w-full bg-white dark:bg-gray-800 rounded-lg shadow p-6 text-center">
          <p className="text-red-600 dark:text-red-400">{error}</p>
        </div>
      </div>
    )
  }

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

          {unresolvedAttempt && (
            <div role="note" className="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded p-3 mb-4 text-sm text-amber-900 dark:text-amber-200">
              Your previous claim attempt may still be processing. Retry now to recover its status before making any edits.
            </div>
          )}

          {error && (
            <div className="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded p-3 mb-4 text-sm text-red-600 dark:text-red-400">
              {error}
            </div>
          )}

          <form onSubmit={handleSubmit} className="space-y-6">
            <fieldset disabled={submitting || Boolean(unresolvedAttempt)} className="space-y-6">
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
                      return (
                        <div key={line.allocation_id} className="flex items-center justify-between text-sm">
                          <label htmlFor={inputId} className="text-gray-700 dark:text-gray-300">
                            {line.ticket_type_name}
                          </label>
                          <input id={inputId} type="number" min="0" max={Math.min(10, line.quantity_available)}
                            aria-label={`${line.ticket_type_name} quantity for ${recipientLabel}`}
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
                    onChange={e => setAgeConfirmed(e.target.checked)}
                    className="mt-0.5" />
                  <span>{t('sponsorClaim.ageCheckbox', 'I confirm that all recipients meet the minimum age requirements and will present valid photo ID at the door.')}</span>
                </label>
              )}
            </fieldset>

            <button type="submit" disabled={submitting || (!unresolvedAttempt && activeAgeRequirements.length > 0 && !ageConfirmed)}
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
