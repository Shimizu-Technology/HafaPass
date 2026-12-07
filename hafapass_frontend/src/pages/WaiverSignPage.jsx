import { AlertCircle, CheckCircle2, FileSignature, Loader2 } from 'lucide-react'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link, useLocation, useSearchParams } from 'react-router-dom'
import apiClient from '../api/client'
import { buyerApiErrorMessage } from '../api/errors'
import PolicyLanguageNotice from '../components/PolicyLanguageNotice'
import { activeIntlLocale } from '../utils/locale'
import {
  clearWaiverToken,
  extractWaiverTokenFromLocation,
  readWaiverToken,
  stashWaiverToken,
} from '../utils/waiverToken'

function formatEventDate(iso, timeZone) {
  if (!iso) return ''
  try {
    return new Date(iso).toLocaleString(activeIntlLocale(), {
      timeZone: timeZone || 'Pacific/Guam',
      weekday: 'short',
      month: 'short',
      day: 'numeric',
      year: 'numeric',
      hour: 'numeric',
      minute: '2-digit',
      timeZoneName: 'short',
    })
  } catch {
    return iso
  }
}

function emptyDraft(defaultName) {
  return {
    participant_name: defaultName || '',
    signed_name: '',
    is_minor: false,
    minor_age: '',
    minor_date_of_birth: '',
    guardian_name: '',
    guardian_relationship: '',
    guardian_signed_name: '',
  }
}

export default function WaiverSignPage() {
  const { t, i18n } = useTranslation()
  const language = i18n.resolvedLanguage || i18n.language
  const location = useLocation()
  const [searchParams] = useSearchParams()
  const { token: urlToken, fromQuery, fromHash } = extractWaiverTokenFromLocation(location)
  const intentNonce = searchParams.get('intent')
  const capturedTokenRef = useRef({ key: null, token: null })
  const activeIntentRef = useRef(null)
  const sourceKey = `${location.key}:${urlToken || ''}:${intentNonce || ''}`
  if (capturedTokenRef.current.key !== sourceKey) {
    capturedTokenRef.current = {
      key: sourceKey,
      token: urlToken || (intentNonce ? readWaiverToken(intentNonce) : null),
    }
    activeIntentRef.current = urlToken ? null : (intentNonce || null)
  }
  const token = capturedTokenRef.current.token

  const [loading, setLoading] = useState(true)
  const [lookupError, setLookupError] = useState(null)
  const [data, setData] = useState(null)
  const [drafts, setDrafts] = useState({})
  const [fieldErrors, setFieldErrors] = useState({})
  const [submitError, setSubmitError] = useState(null)
  const [submitting, setSubmitting] = useState(false)

  useLayoutEffect(() => {
    if ((!fromQuery && !fromHash) || typeof window === 'undefined' || !window.history?.replaceState) return
    try {
      const url = new URL(window.location.href)
      let changed = false
      for (const key of Array.from(url.searchParams.keys())) {
        if (key.toLowerCase() === 'token') {
          url.searchParams.delete(key)
          changed = true
        }
      }
      if (url.hash) {
        const hashParams = new URLSearchParams(url.hash.slice(1))
        let hashChanged = false
        for (const key of Array.from(hashParams.keys())) {
          if (key.toLowerCase() === 'token') {
            hashParams.delete(key)
            hashChanged = true
          }
        }
        if (hashChanged) {
          const remaining = hashParams.toString()
          url.hash = remaining ? `#${remaining}` : ''
          changed = true
        }
      }
      if (changed) {
        if (urlToken) {
          const nonce = activeIntentRef.current || stashWaiverToken(urlToken)
          for (const key of Array.from(url.searchParams.keys())) {
            if (key.toLowerCase() === 'intent') url.searchParams.delete(key)
          }
          if (nonce) {
            activeIntentRef.current = nonce
            url.searchParams.set('intent', nonce)
          }
        }
        window.history.replaceState(window.history.state, '', `${url.pathname}${url.search}${url.hash}`)
      }
    } catch {
      // Non-fatal in synthetic environments.
    }
  }, [fromQuery, fromHash, urlToken, location.key])

  useEffect(() => {
    let active = true
    setLoading(true)
    setLookupError(null)
    setData(null)
    if (!token) {
      setLookupError(t('waivers.signPage.missingToken'))
      setLoading(false)
      return
    }
    apiClient.post('/waiver_signing_links/lookup', { token })
      .then(response => {
        if (!active) return
        const payload = response.data
        setData(payload)
        const initialDrafts = {}
        ;(payload.waivers || []).forEach(waiver => {
          if (!waiver.signed) {
            initialDrafts[waiver.id] = emptyDraft(payload.participant_name)
          }
        })
        setDrafts(initialDrafts)
      })
      .catch(error => {
        if (!active) return
        const notFound = error?.response?.status === 404
        setLookupError(buyerApiErrorMessage(
          error,
          t(notFound ? 'waivers.signPage.linkInvalidOrUnavailable' : 'waivers.signPage.unavailableTitle'),
          t,
          { language, preferFallback: notFound },
        ))
      })
      .finally(() => {
        if (active) setLoading(false)
      })
    return () => { active = false }
  }, [token, t, language])

  const updateDraft = (waiverId, patch) => {
    setDrafts(prev => ({
      ...prev,
      [waiverId]: { ...(prev[waiverId] || emptyDraft(data?.participant_name)), ...patch },
    }))
    setFieldErrors(prev => {
      const next = { ...prev }
      Object.keys(patch).forEach(key => { delete next[`${waiverId}_${key}`] })
      return next
    })
  }

  const unsignedWaivers = (data?.waivers || []).filter(waiver => !waiver.signed)

  const validate = () => {
    const errors = {}
    unsignedWaivers.forEach(waiver => {
      const draft = drafts[waiver.id] || {}
      if (!draft.participant_name?.trim()) {
        errors[`${waiver.id}_participant_name`] = t('waivers.errors.participantNameRequired')
      }
      if (draft.is_minor) {
        if (!draft.guardian_name?.trim()) {
          errors[`${waiver.id}_guardian_name`] = t('waivers.errors.guardianNameRequired')
        }
        if (!draft.guardian_relationship?.trim()) {
          errors[`${waiver.id}_guardian_relationship`] = t('waivers.errors.guardianRelationshipRequired')
        }
        if (!draft.guardian_signed_name?.trim()) {
          errors[`${waiver.id}_guardian_signed_name`] = t('waivers.errors.guardianSignatureRequired')
        }
        if (waiver.collect_minor_age_mode === 'age') {
          const parsedAge = Number(draft.minor_age)
          if (draft.minor_age === '' || !Number.isInteger(parsedAge) || parsedAge < 0 || parsedAge > 17) {
            errors[`${waiver.id}_minor_age`] = t('waivers.errors.minorAgeInvalid')
          }
        }
        if (waiver.collect_minor_age_mode === 'dob') {
          if (!/^\d{4}-\d{2}-\d{2}$/.test(draft.minor_date_of_birth || '')) {
            errors[`${waiver.id}_minor_date_of_birth`] = t('waivers.errors.minorDobInvalid')
          }
        }
      } else if (!draft.signed_name?.trim()) {
        errors[`${waiver.id}_signed_name`] = t('waivers.errors.signatureRequired')
      }
    })
    return errors
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    setSubmitError(null)
    const errors = validate()
    if (Object.keys(errors).length > 0) {
      setFieldErrors(errors)
      const firstKey = Object.keys(errors)[0]
      requestAnimationFrame(() => document.getElementById(`waiver-field-${firstKey}`)?.focus())
      return
    }
    setSubmitting(true)
    try {
      const waiversPayload = unsignedWaivers.map(waiver => {
        const draft = drafts[waiver.id] || {}
        return {
          event_waiver_id: waiver.id,
          version: waiver.version,
          participant_name: draft.participant_name.trim(),
          signed_name: draft.is_minor ? draft.guardian_signed_name.trim() : draft.signed_name.trim(),
          is_minor: Boolean(draft.is_minor),
          ...(draft.is_minor ? {
            guardian_name: draft.guardian_name.trim(),
            guardian_relationship: draft.guardian_relationship.trim(),
            guardian_signed_name: draft.guardian_signed_name.trim(),
            ...(waiver.collect_minor_age_mode === 'age' ? { minor_age: Number(draft.minor_age) } : {}),
            ...(waiver.collect_minor_age_mode === 'dob' ? { minor_date_of_birth: draft.minor_date_of_birth } : {}),
          } : {}),
        }
      })
      const requiredWaiverIds = Array.isArray(data?.waivers)
        && data.waivers.every(waiver => typeof waiver.required === 'boolean')
        ? data.waivers
            .filter(waiver => waiver.required)
            .map(waiver => waiver.id)
            .filter(id => Number.isInteger(id) && id > 0)
        : null
      const response = await apiClient.post('/waiver_signing_links/sign', {
        token,
        waivers: waiversPayload,
        ...(requiredWaiverIds ? { required_waiver_ids: requiredWaiverIds } : {}),
      })
      if (activeIntentRef.current) clearWaiverToken(activeIntentRef.current)
      setData(response.data)
    } catch (error) {
      const notFound = error?.response?.status === 404
      setSubmitError(buyerApiErrorMessage(
        error,
        t(notFound ? 'waivers.signPage.linkInvalidOrUnavailable' : 'waivers.signPage.submitFallbackError'),
        t,
        { language, preferFallback: notFound },
      ))
    } finally {
      setSubmitting(false)
    }
  }

  const unavailableMessage = () => {
    if (!data) return lookupError
    if (data.status === 'expired') return t('waivers.signPage.expired')
    if (data.status === 'revoked') return t('waivers.signPage.revoked')
    if (data.status === 'cancelled') return t('waivers.signPage.cancelled')
    return null
  }

  const blockedMessage = unavailableMessage()

  return (
    <main translate="no" className="notranslate mx-auto max-w-lg px-4 py-6 sm:py-10">
      <div className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-sm sm:p-7">
        {loading && (
          <div className="py-10 text-center" role="status">
            <Loader2 aria-hidden="true" className="mx-auto h-8 w-8 animate-spin text-brand-600 motion-reduce:animate-none" />
            <p className="mt-4 text-base font-semibold text-neutral-900">{t('waivers.signPage.loading')}</p>
          </div>
        )}

        {!loading && blockedMessage && (
          <div className="py-4 text-center">
            <AlertCircle aria-hidden="true" className="mx-auto h-10 w-10 text-amber-600" />
            <h1 className="mt-3 text-xl font-bold text-neutral-950">{t('waivers.signPage.unavailableTitle')}</h1>
            <p role="alert" className="mt-2 text-sm text-neutral-700">{blockedMessage}</p>
            <p className="mt-3 text-sm text-neutral-600">{t('waivers.signPage.contactOrganizer')}</p>
            <nav aria-label={t('waivers.signPage.navigationLabel')} className="mt-5 flex flex-wrap justify-center gap-x-4 gap-y-2 text-sm">
              {data?.event?.slug && (
                <Link to={`/events/${data.event.slug}`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                  {t('waivers.signPage.backToEvent')}
                </Link>
              )}
              <Link to="/orders/recover" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                {t('waivers.signPage.findYourOrder')}
              </Link>
              <Link to="/events" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                {t('waivers.signPage.browseEvents')}
              </Link>
            </nav>
          </div>
        )}

        {!loading && data && !blockedMessage && (
          <>
            <header className="border-b border-neutral-200 pb-4">
              <div className="flex items-start gap-3">
                <FileSignature aria-hidden="true" className="mt-0.5 h-6 w-6 shrink-0 text-brand-600" />
                <div className="min-w-0 flex-1">
                  <h1 className="break-words text-xl font-bold text-neutral-950">{data.event?.title}</h1>
                  {data.event?.starts_at && (
                    <p className="mt-1 text-sm text-neutral-600">
                      {formatEventDate(data.event.starts_at, data.event.timezone)}
                    </p>
                  )}
                  {data.event?.venue_name && (
                    <p className="text-sm text-neutral-600">{data.event.venue_name}</p>
                  )}
                  {data.ticket?.code && (
                    <p className="mt-2 inline-flex rounded-full bg-neutral-100 px-3 py-1 text-xs font-medium text-neutral-800">
                      {t('waivers.signPage.ticketLabel', {
                        type: data.ticket.ticket_type_name || '',
                        code: data.ticket.code,
                      })}
                    </p>
                  )}
                </div>
              </div>
            </header>

            {data.status === 'signed' || unsignedWaivers.length === 0 ? (
              <section className="py-6 text-center" role="status">
                <CheckCircle2 aria-hidden="true" className="mx-auto h-11 w-11 text-emerald-600" />
                <h2 className="mt-3 text-xl font-bold text-neutral-950">{t('waivers.signPage.signedTitle')}</h2>
                <p className="mt-1 text-sm text-neutral-600">{t('waivers.signPage.signedSubtitle')}</p>
                <div className="mt-5 space-y-3 text-left">
                  {(data.waivers || []).filter(w => w.signed && w.acceptance).map(waiver => (
                    <div key={waiver.id} className="rounded-xl border border-emerald-200 bg-emerald-50/60 p-4 text-sm">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <p translate="no" className="notranslate font-semibold text-neutral-900">{waiver.title}</p>
                        <span className="rounded-full bg-emerald-100 px-2.5 py-0.5 text-xs font-medium text-emerald-800">
                          {t('waivers.versionBadge', { version: waiver.acceptance.version })}
                        </span>
                      </div>
                      <p className="mt-1.5 text-neutral-700">
                        {waiver.acceptance.is_minor
                          ? t('waivers.signPage.guardianSignedBy', {
                              guardian: waiver.acceptance.guardian_name,
                              relationship: waiver.acceptance.guardian_relationship,
                              participant: waiver.acceptance.participant_name,
                            })
                          : t('waivers.signPage.signedBy', { name: waiver.acceptance.signed_name })}
                      </p>
                      {waiver.acceptance.accepted_at && (
                        <p className="mt-1 text-xs text-neutral-600">
                          {t('waivers.signPage.signedAt', {
                            date: formatEventDate(waiver.acceptance.accepted_at, data.event?.timezone),
                          })}
                        </p>
                      )}
                    </div>
                  ))}
                </div>
                <nav aria-label={t('waivers.signPage.navigationLabel')} className="mt-6 flex flex-wrap justify-center gap-x-4 gap-y-2 border-t border-neutral-200 pt-4 text-sm">
                  {data.event?.slug && (
                    <Link to={`/events/${data.event.slug}`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                      {t('waivers.signPage.backToEvent')}
                    </Link>
                  )}
                  <Link to="/orders/recover" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                    {t('waivers.signPage.findYourOrder')}
                  </Link>
                  <Link to="/events" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                    {t('waivers.signPage.browseEvents')}
                  </Link>
                </nav>
              </section>
            ) : (
              <form onSubmit={handleSubmit} noValidate className="mt-5 space-y-6">
                <div className="space-y-2 text-sm text-neutral-600">
                  <p>{t('waivers.signPage.instructions')}</p>
                  <p>{t('waivers.signPage.noAccountNote')}</p>
                </div>

                {submitError && (
                  <div role="alert" className="rounded-xl border border-red-200 bg-red-50 p-3.5 text-sm text-red-800">
                    {submitError}
                  </div>
                )}

                {unsignedWaivers.map(waiver => {
                  const draft = drafts[waiver.id] || emptyDraft(data.participant_name)
                  const err = field => fieldErrors[`${waiver.id}_${field}`]
                  const fieldId = field => `waiver-field-${waiver.id}_${field}`
                  return (
                    <section key={waiver.id} className="space-y-4 rounded-xl border border-neutral-200 p-4">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <h2 translate="no" className="notranslate text-base font-semibold text-neutral-950">{waiver.title}</h2>
                        <span className="rounded-full bg-neutral-100 px-2.5 py-0.5 text-xs font-medium text-neutral-700">
                          {t('waivers.versionBadge', { version: waiver.version })}
                        </span>
                      </div>

                      <PolicyLanguageNotice kind="waiver" />

                      <div
                        translate="no"
                        data-testid={`authoritative-waiver-body-${waiver.id}`}
                        className="notranslate max-h-56 overflow-y-auto whitespace-pre-wrap rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm leading-relaxed text-neutral-800"
                      >
                        {waiver.body}
                      </div>

                      <div>
                        <label htmlFor={fieldId('participant_name')} className="mb-1 block text-sm font-medium text-neutral-800">
                          {t('waivers.participantName')} *
                        </label>
                        <input
                          id={fieldId('participant_name')}
                          type="text"
                          autoComplete="name"
                          value={draft.participant_name}
                          disabled={submitting}
                          aria-invalid={Boolean(err('participant_name'))}
                          aria-describedby={err('participant_name') ? `${fieldId('participant_name')}-error` : undefined}
                          onChange={e => updateDraft(waiver.id, { participant_name: e.target.value })}
                          placeholder={t('waivers.participantNamePlaceholder')}
                          className={`input text-base ${err('participant_name') ? 'input-error' : ''}`}
                        />
                        {err('participant_name') && (
                          <p id={`${fieldId('participant_name')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                            {err('participant_name')}
                          </p>
                        )}
                      </div>

                      <label className="flex min-h-11 items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2.5 text-sm text-neutral-800">
                        <input
                          id={fieldId('is_minor')}
                          type="checkbox"
                          checked={Boolean(draft.is_minor)}
                          disabled={submitting}
                          onChange={e => updateDraft(waiver.id, { is_minor: e.target.checked })}
                          className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300 text-brand-600"
                        />
                        <span>{t('waivers.isMinor')}</span>
                      </label>

                      {draft.is_minor ? (
                        <div className="space-y-4 rounded-xl border border-amber-200 bg-amber-50/50 p-3.5">
                          {waiver.collect_minor_age_mode === 'age' && (
                            <div>
                              <label htmlFor={fieldId('minor_age')} className="mb-1 block text-sm font-medium text-neutral-800">
                                {t('waivers.minorAge')} *
                              </label>
                              <input
                                id={fieldId('minor_age')}
                                type="number"
                                inputMode="numeric"
                                min="0"
                                max="17"
                                value={draft.minor_age}
                                disabled={submitting}
                                aria-invalid={Boolean(err('minor_age'))}
                                aria-describedby={err('minor_age') ? `${fieldId('minor_age')}-error` : undefined}
                                onChange={e => updateDraft(waiver.id, { minor_age: e.target.value })}
                                placeholder={t('waivers.minorAgePlaceholder')}
                                className={`input text-base ${err('minor_age') ? 'input-error' : ''}`}
                              />
                              {err('minor_age') && (
                                <p id={`${fieldId('minor_age')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                                  {err('minor_age')}
                                </p>
                              )}
                            </div>
                          )}

                          {waiver.collect_minor_age_mode === 'dob' && (
                            <div>
                              <label htmlFor={fieldId('minor_date_of_birth')} className="mb-1 block text-sm font-medium text-neutral-800">
                                {t('waivers.minorDob')} *
                              </label>
                              <input
                                id={fieldId('minor_date_of_birth')}
                                type="date"
                                value={draft.minor_date_of_birth}
                                disabled={submitting}
                                aria-invalid={Boolean(err('minor_date_of_birth'))}
                                aria-describedby={err('minor_date_of_birth') ? `${fieldId('minor_date_of_birth')}-error` : undefined}
                                onChange={e => updateDraft(waiver.id, { minor_date_of_birth: e.target.value })}
                                className={`input text-base ${err('minor_date_of_birth') ? 'input-error' : ''}`}
                              />
                              {err('minor_date_of_birth') && (
                                <p id={`${fieldId('minor_date_of_birth')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                                  {err('minor_date_of_birth')}
                                </p>
                              )}
                            </div>
                          )}

                          <div>
                            <label htmlFor={fieldId('guardian_name')} className="mb-1 block text-sm font-medium text-neutral-800">
                              {t('waivers.guardianName')} *
                            </label>
                            <input
                              id={fieldId('guardian_name')}
                              type="text"
                              autoComplete="name"
                              value={draft.guardian_name}
                              disabled={submitting}
                              aria-invalid={Boolean(err('guardian_name'))}
                              aria-describedby={err('guardian_name') ? `${fieldId('guardian_name')}-error` : undefined}
                              onChange={e => updateDraft(waiver.id, { guardian_name: e.target.value })}
                              placeholder={t('waivers.guardianNamePlaceholder')}
                              className={`input text-base ${err('guardian_name') ? 'input-error' : ''}`}
                            />
                            {err('guardian_name') && (
                              <p id={`${fieldId('guardian_name')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                                {err('guardian_name')}
                              </p>
                            )}
                          </div>

                          <div>
                            <label htmlFor={fieldId('guardian_relationship')} className="mb-1 block text-sm font-medium text-neutral-800">
                              {t('waivers.guardianRelationship')} *
                            </label>
                            <input
                              id={fieldId('guardian_relationship')}
                              type="text"
                              value={draft.guardian_relationship}
                              disabled={submitting}
                              aria-invalid={Boolean(err('guardian_relationship'))}
                              aria-describedby={err('guardian_relationship') ? `${fieldId('guardian_relationship')}-error` : undefined}
                              onChange={e => updateDraft(waiver.id, { guardian_relationship: e.target.value })}
                              placeholder={t('waivers.guardianRelationshipPlaceholder')}
                              className={`input text-base ${err('guardian_relationship') ? 'input-error' : ''}`}
                            />
                            {err('guardian_relationship') && (
                              <p id={`${fieldId('guardian_relationship')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                                {err('guardian_relationship')}
                              </p>
                            )}
                          </div>

                          <div>
                            <label htmlFor={fieldId('guardian_signed_name')} className="mb-1 block text-sm font-medium text-neutral-800">
                              {t('waivers.guardianSignature')} *
                            </label>
                            <input
                              id={fieldId('guardian_signed_name')}
                              type="text"
                              autoComplete="off"
                              value={draft.guardian_signed_name}
                              disabled={submitting}
                              aria-invalid={Boolean(err('guardian_signed_name'))}
                              aria-describedby={err('guardian_signed_name') ? `${fieldId('guardian_signed_name')}-error` : undefined}
                              onChange={e => updateDraft(waiver.id, { guardian_signed_name: e.target.value })}
                              placeholder={t('waivers.guardianSignaturePlaceholder')}
                              className={`input text-base italic ${err('guardian_signed_name') ? 'input-error' : ''}`}
                            />
                            <p className="mt-1.5 text-xs text-neutral-600">
                              {t('waivers.esignGuardianConsent', { version: waiver.version })}
                            </p>
                            {err('guardian_signed_name') && (
                              <p id={`${fieldId('guardian_signed_name')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                                {err('guardian_signed_name')}
                              </p>
                            )}
                          </div>
                        </div>
                      ) : (
                        <div>
                          <label htmlFor={fieldId('signed_name')} className="mb-1 block text-sm font-medium text-neutral-800">
                            {t('waivers.typedSignature')} *
                          </label>
                          <input
                            id={fieldId('signed_name')}
                            type="text"
                            autoComplete="off"
                            value={draft.signed_name}
                            disabled={submitting}
                            aria-invalid={Boolean(err('signed_name'))}
                            aria-describedby={err('signed_name') ? `${fieldId('signed_name')}-error` : undefined}
                            onChange={e => updateDraft(waiver.id, { signed_name: e.target.value })}
                            placeholder={t('waivers.typedSignaturePlaceholder')}
                            className={`input text-base italic ${err('signed_name') ? 'input-error' : ''}`}
                          />
                          <p className="mt-1.5 text-xs text-neutral-600">
                            {t('waivers.esignConsent', { version: waiver.version })}
                          </p>
                          {err('signed_name') && (
                            <p id={`${fieldId('signed_name')}-error`} role="alert" className="mt-1 text-sm text-danger-700">
                              {err('signed_name')}
                            </p>
                          )}
                        </div>
                      )}
                    </section>
                  )
                })}

                <button type="submit" disabled={submitting} className="btn-primary min-h-12 w-full text-base">
                  {submitting
                    ? t('waivers.signPage.submitting')
                    : unsignedWaivers.length > 1
                      ? t('waivers.signPage.submitMultiple')
                      : t('waivers.signPage.submitSingle')}
                </button>
                <nav aria-label={t('waivers.signPage.navigationLabel')} className="flex flex-wrap justify-center gap-x-4 gap-y-2 border-t border-neutral-200 pt-4 text-sm">
                  {data.event?.slug && (
                    <Link to={`/events/${data.event.slug}`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                      {t('waivers.signPage.backToEvent')}
                    </Link>
                  )}
                  <Link to="/orders/recover" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">
                    {t('waivers.signPage.findYourOrder')}
                  </Link>
                </nav>
              </form>
            )}
          </>
        )}
      </div>
    </main>
  )
}
