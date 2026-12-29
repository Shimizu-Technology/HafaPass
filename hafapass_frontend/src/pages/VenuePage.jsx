import { useTranslation } from 'react-i18next'
import { useEffect, useRef, useState } from 'react'
import { Link, useNavigate, useParams, useSearchParams } from 'react-router-dom'
import { BadgeCheck } from 'lucide-react'
import apiClient from '../api/client'
import BuyerTitleBand from '../components/BuyerTitleBand'
import EventRack, { RackLoading } from '../components/EventRack'
import MarketplacePagination from '../components/MarketplacePagination'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import NotFound from '../components/NotFound'
import usePageTurn from '../hooks/usePageTurn'
import useEndedRefresh from '../hooks/useEndedRefresh'
import GetDirections from '../components/GetDirections'

export default function VenuePage() {
  const { t } = useTranslation()
  const { slug } = useParams()
  const [searchParams, setSearchParams] = useSearchParams()
  const page = Math.max(Number(searchParams.get('page')) || 1, 1)
  const navigate = useNavigate()
  const [data, setData] = useState(null)
  const [attempt, setAttempt] = useState(0)
  const results = usePageTurn(slug, page, data?.meta?.current_page)
  // Set when an old venue link resolved, so the swap to the current link
  // reuses the loaded venue instead of fetching it again.
  const resolved = useRef(null)

  useEffect(() => {
    if (resolved.current === slug) {
      resolved.current = null
      return undefined
    }
    let active = true
    setData(null)
    apiClient.get(`/venues/${slug}`, { params: { page } })
      .then(response => {
        if (!active) return
        const venue = response.data
        if (venue.redirected_from === slug && venue.slug && venue.slug !== slug) {
          resolved.current = venue.slug
          navigate(`/venues/${encodeURIComponent(venue.slug)}${window.location.search}`, { replace: true })
        }
        setData(venue)
      })
      .catch(error => { if (active) setData({ error: error.response?.status === 404 ? 'missing' : 'failed' }) })
    return () => { active = false }
  }, [page, slug, attempt, navigate])
  useEndedRefresh(data?.events || [], `${slug}:${page}`, () => apiClient.get(`/venues/${slug}`, { params: { page } }), setData)

  if (!data) return <div className="public-listing-min-height pass-public bg-paper">
    <div data-header-band="dark" className="pp-band pp-band-wait" />
    <div ref={results} className="pp-wrap pb-16 pt-8 md:pt-12"><RackLoading label={t('buyer.Events.loadingEvents')} /></div>
  </div>
  if (data.error === 'missing') return <NotFound kind="venue" />
  if (data.error) return <div className="public-listing-min-height pass-public bg-paper"><div className="pp-wrap pt-6">
    <PublicMessage as="h1" role="alert" title={t('buyerDiscovery.venue.thisVenueCouldnTLoadPleaseTry')} actions={<button type="button" className="btn-primary" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.venue.retry')}</button>} />
  </div></div>

  const address = [data.address, data.address?.toLocaleLowerCase().includes(data.village?.toLocaleLowerCase()) ? null : data.village].filter(Boolean).join(', ')
  return <div className="public-listing-min-height pass-public bg-paper">
    <SEO title={t('buyerDiscovery.venue.eventTitle', { name: data.name })} description={data.description || t('buyerDiscovery.venue.upcomingEventsAtGuam', { name: data.name, village: data.village })} />
    <BuyerTitleBand description={address}
      title={<>{data.name}{data.verified && <BadgeCheck className="ml-2 inline-block h-[.7em] w-[.7em] align-[-.04em] text-[#53f5df]" aria-label={t('buyerDiscovery.venue.verifiedVenue')} />}</>}>
      <div className="mt-3"><GetDirections location={{ venue_name: data.name, venue_address: data.address, venue_city: data.village, latitude: data.latitude, longitude: data.longitude }} tone="dark" /></div>
      {data.description && <p className="pp-lede mt-5 max-w-xl">{data.description}</p>}
      {data.accessibility_notes && <p className="mt-4 max-w-xl text-base"><strong className="text-white">{t('buyerDiscovery.venue.accessibility')}</strong> {data.accessibility_notes}</p>}
    </BuyerTitleBand>
    <div className="pp-wrap pb-16 pt-8 md:pt-12">
      {data.events.length ? <>
        <h2 ref={results} tabIndex={-1} className="pp-h2 font-display mb-6 scroll-mt-6 text-ink outline-none">{t('buyerDiscovery.venue.upcomingEvents')}</h2>
        <EventRack events={data.events} />
      </> : <PublicMessage className="!pt-2" title={data.meta?.total_count > 0 ? t('buyerDiscovery.collections.emptyPage') : t('buyerDiscovery.venue.empty')} actions={<>
        {data.meta?.total_count > 0 && <button type="button" onClick={() => setSearchParams({})} className="btn-primary">{t('buyerDiscovery.collections.firstPage')}</button>}
        <Link to="/events" className={data.meta?.total_count > 0 ? 'pp-link text-ink' : 'btn-primary'}>{t('buyerDiscovery.collections.browseEvents')}</Link>
      </>} />}
      <MarketplacePagination meta={data.meta} page={page} onPage={next => setSearchParams(next > 1 ? { page: next } : {})} />
    </div>
  </div>
}
