import { useEffect, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { useLocation, useNavigate, useParams } from 'react-router-dom'
import { Loader2 } from 'lucide-react'
import apiClient from '../api/client'
import { anonymousId, saveAttribution } from '../utils/marketplaceAttribution'

export default function DistributionRedirectPage() {
  const { t } = useTranslation()
  const { code } = useParams()
  const navigate = useNavigate()
  const location = useLocation()
  const [failed, setFailed] = useState(false)

  useEffect(() => {
    let active = true
    setFailed(false)
    const endpoint = location.pathname.startsWith('/refer/') ? 'event_referrals' : 'distribution_links'
    apiClient.get(`/${endpoint}/${encodeURIComponent(code)}`, { params: { anonymous_id: anonymousId() } })
      .then(({ data }) => {
        if (!active) return
        saveAttribution(data.attribution)
        const attributionKey = data.attribution.event_referral_code ? 'event_referral_code' : 'distribution_code'
        navigate(`/events/${data.event_slug}?${attributionKey}=${encodeURIComponent(code)}`, { replace: true })
      })
      .catch(() => {
        if (active) setFailed(true)
      })
    return () => { active = false }
  }, [code, location.pathname, navigate])

  return <div className="mx-auto max-w-xl px-4 py-24 text-center">
    {failed ? <><p className="text-red-600">{t('buyerRedirect.linkUnavailable')}</p><button type="button" className="btn-primary mt-4" onClick={() => navigate('/events')}>{t('buyerRedirect.browseEvents')}</button></> :
      <><Loader2 className="mx-auto h-8 w-8 animate-spin text-brand-500" /><p className="mt-3 text-neutral-500">{t('buyerRedirect.openingEvent')}</p></>}
  </div>
}
