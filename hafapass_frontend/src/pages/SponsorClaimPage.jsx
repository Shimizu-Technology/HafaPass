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
  const [recipients, setRecipients] = useState([{ name: '', email: '', phone: '', lines: [] }])
  const [ageConfirmed, setAgeConfirmed] = useState(false)
  const [receipt, setReceipt] = useState(null)
  const [replayed, setReplayed] = useState(false)
  const idempotencyKeyRef = useRef(generateKey())

  useEffect(() => {
    if (!token) {
      setError(t('sponsorClaim.invalidLink', 'This claim link is not valid.'))
      setLoading(false)
      return
    }
    lookup()
  }, [token]) // eslint-disable-line react-hooks/exhaustive-deps

  const lookup = useCallback(async () => {
    try {
      setLoading(true)
      setError(null)
      const { data } = await apiClient.post('/sponsor_claims/lookup', { token }, {
        headers: { 'Cache-Control': 'no-store' },
      })
      setPackageInfo(data.package)
      setLines(data.lines)
      setAgeRequirements(data.age_requirements || [])
      setWaiverRequirements(data.waiver_requirements || [])
      if (data.lines.length > 0) {
        setRecipients([{
          name: '', email: '', phone: '',
          lines: data.lines.map(l => ({ allocation_id: l.allocation_id, quantity: 1 })),
        }])
      }
    } catch (err) {
      setError(err.response?.data?.error || t('sponsorClaim.lookupFailed', 'Unable to load claim details.'))
    } finally {
      setLoading(false)
    }
  }, [token, t])

  const rotateKey = () => { idempotencyKeyRef.current = generateKey() }

  const addRecipient = () => {
    rotateKey()
    setRecipients(prev => [...prev, {
      name: '', email: '', phone: '',
      lines: lines.map(l => ({ allocation_id: l.allocation_id, quantity: 1 })),
    }])
  }

  const removeRecipient = (index) => {
    rotateKey()
    setRecipients(prev => prev.filter((_, i) => i !== index))
  }

  const updateRecipient = (index, field, value) => {
    rotateKey()
    setRecipients(prev => prev.map((r, i) => i === index ? { ...r, [field]: value } : r))
  }

  const updateRecipientLine = (recipientIndex, lineIndex, quantity) => {
    rotateKey()
    setRecipients(prev => prev.map((r, i) => {
      if (i !== recipientIndex) return r
      const updated = [...r.lines]
      updated[lineIndex] = { ...updated[lineIndex], quantity: Math.max(0, Math.min(10, quantity)) }
      return { ...r, lines: updated }
    }))
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    setSubmitting(true)
    setError(null)

    const payload = {
      token,
      idempotency_key: idempotencyKeyRef.current,
      recipients: recipients.map(r => ({
        name: r.name, email: r.email, phone: r.phone || undefined,
        lines: r.lines.filter(l => l.quantity > 0),
      })),
    }

    if (ageRequirements.length > 0 && ageConfirmed) {
      payload.age_acknowledgement = {
        confirmed: true,
        scope: ageRequirements.map(req => ({
          admission_event_id: req.admission_event_id ?? req.event_id,
          selling_ticket_type_id: req.selling_ticket_type_id,
          min_age: req.min_age,
          rule_version: req.rule_version,
          disclosure_version: req.disclosure_version,
        })),
      }
    }

    try {
      const { data } = await apiClient.post('/sponsor_claims', payload, {
        headers: { 'Cache-Control': 'no-store' },
      })
      setReceipt(data.receipt)
      setReplayed(data.replayed)
    } catch (err) {
      const code = err.response?.data?.code
      const msg = err.response?.data?.error
      if (code === 'age_confirmation_refresh_required') {
        setAgeConfirmed(false)
        rotateKey()
        lookup()
        setError(t('sponsorClaim.ageRefreshRequired', 'Please refresh to confirm age'))
      } else if (code === 'claim_conflict') {
        rotateKey()
        setError(t('sponsorClaim.claimConflict', 'This claim key was already used. Your form has been reset for a new attempt.'))
      } else if (code === 'claim_in_progress') {
        setError(t('sponsorClaim.claimInProgress', 'This claim is being processed. Please wait a moment and try again.'))
      } else {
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
            {receipt.map((r, i) => (
              <li key={i} className="flex justify-between text-sm">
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

          {ageRequirements.length > 0 && (
            <div className="bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-200 dark:border-yellow-800 rounded p-3 mb-4 text-sm">
              {ageRequirements.map((req, i) => (
                <p key={i}>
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

          {error && (
            <div className="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded p-3 mb-4 text-sm text-red-600 dark:text-red-400">
              {error}
            </div>
          )}

          <form onSubmit={handleSubmit}>
            <fieldset disabled={submitting} className="space-y-6">
              {recipients.map((recipient, ri) => (
                <div key={ri} className="border dark:border-gray-700 rounded p-4 space-y-3">
                  <div className="flex justify-between items-center">
                    <h3 className="text-sm font-medium text-gray-900 dark:text-gray-100">
                      {t('sponsorClaim.recipientLabel', 'Recipient {{n}}', { n: ri + 1 })}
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
                  {lines.map((line, li) => (
                    <div key={li} className="flex items-center justify-between text-sm">
                      <span className="text-gray-700 dark:text-gray-300">{line.ticket_type_name}</span>
                      <input type="number" min="0" max={Math.min(10, line.quantity_available)}
                        value={recipient.lines[li]?.quantity ?? 0}
                        onChange={e => updateRecipientLine(ri, li, parseInt(e.target.value, 10) || 0)}
                        className="w-16 border dark:border-gray-600 rounded px-2 py-1 text-center bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100" />
                    </div>
                  ))}
                </div>
              ))}

              <button type="button" onClick={addRecipient}
                className="text-sm text-blue-600 dark:text-blue-400 hover:underline">
                + {t('sponsorClaim.addRecipient', 'Add another recipient')}
              </button>

              {ageRequirements.length > 0 && (
                <label className="flex items-start gap-2 text-sm text-gray-700 dark:text-gray-300">
                  <input type="checkbox" required checked={ageConfirmed}
                    onChange={e => setAgeConfirmed(e.target.checked)}
                    className="mt-0.5" />
                  <span>{t('sponsorClaim.ageCheckbox', 'I confirm that all recipients meet the minimum age requirements and will present valid photo ID at the door.')}</span>
                </label>
              )}

              <button type="submit" disabled={submitting || (ageRequirements.length > 0 && !ageConfirmed)}
                className="w-full bg-blue-600 hover:bg-blue-700 disabled:opacity-50 text-white font-medium py-2 px-4 rounded">
                {submitting
                  ? t('sponsorClaim.claiming', 'Claiming...')
                  : t('sponsorClaim.claimButton', 'Claim Tickets')}
              </button>
            </fieldset>
          </form>
        </div>
      </div>
    </div>
  )
}
