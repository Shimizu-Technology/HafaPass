import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link, useParams, useSearchParams } from 'react-router-dom'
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
import { approvedImageUrl } from '../utils/eventPageDesign'

export default function OrganizerPage() {
  const { t } = useTranslation()
  const { slug } = useParams()
  const [searchParams, setSearchParams] = useSearchParams()
  const page = Math.max(Number(searchParams.get('page')) || 1, 1)
  const [data, setData] = useState(null)
  const [attempt, setAttempt] = useState(0)
  const results = usePageTurn(slug, page, data?.meta?.current_page)

  useEffect(() => {
    setData(null)
    apiClient.get(`/organizers/${slug}`, { params: { page } }).then(response => setData(response.data)).catch(error => setData({ error: error.response?.status === 404 ? 'missing' : 'failed' }))
  }, [page, slug, attempt])
  useEndedRefresh(data?.events || [], `${slug}:${page}`, () => apiClient.get(`/organizers/${slug}`, { params: { page } }), setData)

  if (!data) return <div className="public-listing-min-height pass-public bg-paper">
    <div data-header-band="dark" className="pp-band pp-band-wait" />
    <div ref={results} className="pp-wrap pb-16 pt-8 md:pt-12"><RackLoading label={t('buyer.Events.loadingEvents')} /></div>
  </div>
  if (data.error === 'missing') return <NotFound kind="organizer" />
  if (data.error) return <div className="public-listing-min-height pass-public bg-paper"><div className="pp-wrap pt-6">
    <PublicMessage as="h1" role="alert" title={t('buyerDiscovery.organizer.thisOrganizerCouldnTLoadPleaseTry')} actions={<button type="button" className="btn-primary" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.organizer.retry')}</button>} />
  </div></div>

  const logo = approvedImageUrl(data.logo_url, data.image_asset_host) ? data.logo_url : null
  // Only the counts that say something: a new organizer shows none.
  const facts = [
    data.completed_events > 0 && t('buyerDiscovery.organizer.completedEvents', { count: data.completed_events }),
    data.tickets_issued > 0 && t('buyerDiscovery.organizer.ticketsIssued', { count: data.tickets_issued, formattedCount: new Intl.NumberFormat().format(data.tickets_issued) }),
    data.followers > 0 && t('buyerDiscovery.organizer.followers', { count: data.followers }),
  ].filter(Boolean)
  return <div className="public-listing-min-height pass-public bg-paper">
    <SEO title={t('buyerDiscovery.organizer.eventTitle', { name: data.name })} description={data.description || t('buyerDiscovery.organizer.eventsFromOnGuam', { name: data.name })} />
    <BuyerTitleBand logo={logo} description={data.description}
      title={<>{data.name}{data.verified && <BadgeCheck className="ml-2 inline-block h-[.7em] w-[.7em] align-[-.04em] text-[#53f5df]" aria-label={t('buyerDiscovery.organizer.verifiedOrganizer')} />}</>}>
      {facts.length > 0 && <p className="mt-4 text-base font-semibold !text-white tabular-nums">{facts.join(' · ')}</p>}
      {data.ambros_partner && <p className="mt-2 text-base">{t('buyerDiscovery.organizer.ambrosPartner')}</p>}
    </BuyerTitleBand>
    <div className="pp-wrap pb-16 pt-8 md:pt-12">
      {data.events.length ? <>
        <h2 ref={results} tabIndex={-1} className="pp-h2 font-display mb-6 scroll-mt-6 text-ink outline-none">{t('buyerDiscovery.organizer.upcomingEvents')}</h2>
        <EventRack events={data.events} />
      </> : <PublicMessage className="!pt-2" title={data.meta?.total_count > 0 ? t('buyerDiscovery.collections.emptyPage') : t('buyerDiscovery.organizer.empty')} actions={<>
        {data.meta?.total_count > 0 && <button type="button" onClick={() => setSearchParams({})} className="btn-primary">{t('buyerDiscovery.collections.firstPage')}</button>}
        <Link to="/events" className={data.meta?.total_count > 0 ? 'pp-link text-ink' : 'btn-primary'}>{t('buyerDiscovery.collections.browseEvents')}</Link>
      </>} />}
      <MarketplacePagination meta={data.meta} page={page} onPage={next => setSearchParams(next > 1 ? { page: next } : {})} />
    </div>
  </div>
}
