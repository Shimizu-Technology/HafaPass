import { CheckCircle2, Loader2 } from 'lucide-react'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router-dom'
import apiClient, { getApiAuthContext } from '../../api/client'
import { useOrganizerIdentity } from '../../hooks/useOrganizerContext'
import {
  clearScannerInviteToken,
  extractScannerInviteTokenFromLocation,
  isScannerInviteJoinPath,
  readScannerInviteToken,
  stashScannerInviteToken,
} from '../../utils/authDestination'
import { resetOrganizerOrganizations } from '../../utils/organizerOrganizations'

export default function ScannerInviteJoinPage() {
  const { t } = useTranslation()
  const [searchParams] = useSearchParams()
  const location = useLocation()
  const navigate = useNavigate()
  const identity = useOrganizerIdentity()
  const { token: urlToken, fromQuery, fromHash } = extractScannerInviteTokenFromLocation(location)
  const intentNonce = searchParams.get('intent')
  const capturedTokenRef = useRef({ key: null, token: null })
  const activeIntentRef = useRef(null)
  const sourceKey = `${location.key}:${urlToken || ''}:${intentNonce || ''}`
  if (capturedTokenRef.current.key !== sourceKey) {
    capturedTokenRef.current = {
      key: sourceKey,
      token: urlToken || (intentNonce ? readScannerInviteToken(intentNonce) : null),
    }
    // When a raw token is present in the URL, ignore any supplied `intent`
    // nonce so useLayoutEffect always stashes the raw token under a fresh nonce.
    activeIntentRef.current = urlToken ? null : (intentNonce || null)
  }
  const token = capturedTokenRef.current.token
  const visitKey = `${location.key}:${location.pathname}:${token || ''}:${identity.accountKey}`
  const [result, setResult] = useState(null)
  const [error, setError] = useState(null)
  const submitted = useRef(null)

  useLayoutEffect(() => {
    if ((!fromQuery && !fromHash) || typeof window === 'undefined' || !window.history?.replaceState) return
    // Persist the token under an expiring sessionStorage nonce before scrubbing
    // it from the URL so a transient network error can still be retried after reload
    // without leaving the raw bearer token in browser history or referrers.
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
          const nonce = activeIntentRef.current || stashScannerInviteToken(urlToken)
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
    } catch { /* Non-fatal in synthetic environments. */ }
  }, [fromQuery, fromHash, urlToken, location.key])

  useEffect(() => {
    let active = true
    setResult(null)
    setError(null)
    if (!token) {
      setError(t('scannerInvites.joinMissingToken'))
      return
    }
    if (!identity.ready || !isScannerInviteJoinPath(location.pathname)) return
    const authContext = identity.authContext
    if (submitted.current?.visitKey !== visitKey) {
      const organizationId = window.localStorage.getItem('hafapass_organization_id')
      submitted.current = {
        visitKey,
        organizationId,
        promise: apiClient.post('/scanner_invites/join', { token }, { authContext, organizationId }),
      }
    }
    const submission = submitted.current
    const current = () => {
      if (!active || getApiAuthContext() !== authContext) return false
      if (window.localStorage.getItem('hafapass_organization_id') !== submission.organizationId) {
        setError(t('scannerInvites.joinSwitchedOrg'))
        return false
      }
      return true
    }

    submission.promise.then(response => {
      if (!current()) return
      if (activeIntentRef.current) clearScannerInviteToken(activeIntentRef.current)
      const data = response.data
      if (data.organization_id != null) {
        window.localStorage.setItem('hafapass_organization_id', data.organization_id.toString())
        window.dispatchEvent(new StorageEvent('storage', { key: 'hafapass_organization_id' }))
      }
      resetOrganizerOrganizations()
      setResult(data)
      const destination = data.scanner_path || `/dashboard/scanner?event=${data.event?.id}`
      navigate(destination, {
        replace: true,
        state: {
          joinedViaScannerInvite: {
            eventTitle: data.event?.title,
            expiresAt: data.expires_at,
            timezone: data.event?.timezone,
            alreadyJoined: Boolean(data.already_joined),
          },
        },
      })
    }).catch(requestError => {
      if (current()) setError(requestError.response?.data?.error || t('scannerInvites.joinFallbackError'))
    })

    return () => { active = false }
  }, [token, intentNonce, visitKey, identity.authContext, identity.ready, location.pathname, navigate, t])

  return (
    <main className="mx-auto max-w-lg px-4 py-16 sm:py-20">
      <div className="rounded-2xl border border-neutral-200 bg-white p-6 text-center shadow-sm sm:p-8">
        {!result && !error && (
          <>
            <Loader2 aria-hidden="true" className="mx-auto h-8 w-8 animate-spin text-brand-600 motion-reduce:animate-none" />
            <h1 className="mt-4 text-xl font-bold text-neutral-950" role="status">{t('scannerInvites.joinLoading')}</h1>
          </>
        )}
        {error && (
          <>
            <h1 className="text-xl font-bold text-neutral-950">{t('scannerInvites.joinUnavailableTitle')}</h1>
            <p role="alert" className="mt-2 text-sm text-red-700">{error}</p>
            <p className="mt-3 text-sm text-neutral-600">{t('scannerInvites.joinContactOrganizer')}</p>
            <div className="mt-6 flex flex-wrap justify-center gap-3">
              <Link to="/dashboard" className="btn-secondary min-h-11">{t('scannerInvites.goToDashboard')}</Link>
            </div>
          </>
        )}
        {result && (
          <>
            <CheckCircle2 aria-hidden="true" className="mx-auto h-10 w-10 text-emerald-600" />
            <h1 className="mt-4 text-xl font-bold text-neutral-950">{t('scannerInvites.joinSuccessTitle')}</h1>
            <div className="mt-6 flex flex-wrap justify-center gap-3">
              <Link to={result.scanner_path || `/dashboard/scanner?event=${result.event?.id}`} className="btn-primary min-h-11">
                {t('scannerInvites.openScanner')}
              </Link>
            </div>
          </>
        )}
      </div>
    </main>
  )
}
