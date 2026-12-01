import { CheckCircle2, Loader2 } from 'lucide-react'
import { useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router-dom'
import apiClient, { getApiAuthContext } from '../../api/client'
import { useOrganizerIdentity } from '../../hooks/useOrganizerContext'
import { resetOrganizerOrganizations } from '../../utils/organizerOrganizations'

export default function ScannerInviteJoinPage() {
  const { t } = useTranslation()
  const [searchParams] = useSearchParams()
  const location = useLocation()
  const navigate = useNavigate()
  const identity = useOrganizerIdentity()
  const token = searchParams.get('token')
  const visitKey = `${location.key}:${location.pathname}:${token}:${identity.accountKey}`
  const [result, setResult] = useState(null)
  const [error, setError] = useState(null)
  const submitted = useRef(null)

  useEffect(() => {
    let active = true
    setResult(null)
    setError(null)
    if (!token) {
      setError(t('scannerInvites.joinMissingToken'))
      return
    }
    if (!identity.ready || location.pathname !== '/scanner-invites/join') return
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
  }, [token, visitKey, identity.authContext, identity.ready, location.pathname, navigate, t])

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
