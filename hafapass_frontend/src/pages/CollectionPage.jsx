import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link, useParams, useSearchParams } from 'react-router-dom'
import apiClient from '../api/client'
import EventRack, { RackLoading } from '../components/EventRack'
import MarketplacePagination from '../components/MarketplacePagination'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'
import NotFound from '../components/NotFound'
import usePageTurn from '../hooks/usePageTurn'
import useEndedRefresh from '../hooks/useEndedRefresh'

export default function CollectionPage() {
  const { t } = useTranslation()
  const { slug } = useParams()
  const [searchParams, setSearchParams] = useSearchParams()
  const page = Math.max(Number(searchParams.get('page')) || 1, 1)
  const [data, setData] = useState(null)
  const [attempt, setAttempt] = useState(0)
  const results = usePageTurn(slug, page, data?.meta?.current_page)

  useEffect(() => {
    let active = true
    setData(null)
    apiClient.get(`/marketplace_collections/${slug}`, { params: { page } })
      .then(response => { if (active) setData(response.data) })
      .catch(error => { if (active) setData({ error: error.response?.status === 404 ? 'missing' : 'failed' }) })
    return () => { active = false }
  }, [page, slug, attempt])
  useEndedRefresh(data?.events || [], `${slug}:${page}`, () => apiClient.get(`/marketplace_collections/${slug}`, { params: { page } }), setData)

  if (!data) return <div className="public-listing-min-height pass-public bg-paper">
    <BuyerTitleBand title={t('pass.buyer.collection')} description={t('pass.buyer.collectionDescription')} />
    <div ref={results} className="pp-wrap pb-16 pt-8 md:pt-12"><RackLoading label={t('pass.buyer.loadingCollection')} /></div>
  </div>
  if (data.error === 'missing') return <NotFound kind="collection" />
  if (data.error) return <div className="public-listing-min-height pass-public bg-paper"><BuyerTitleBand title={t('pass.buyer.collection')} description={t('pass.buyer.collectionDescription')} /><div className="pp-wrap">
    <PublicMessage role="alert" title={t('buyerDiscovery.collection.thisCollectionCouldnTLoadPleaseTry')} actions={<button type="button" className="btn-primary" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.collection.retry')}</button>} />
  </div></div>

  return <div className="public-listing-min-height pass-public bg-paper">
    <SEO title={data.seo_title || data.title} description={data.seo_description || data.description} />
    <BuyerTitleBand title={data.title} description={data.description} />
    <div className="pp-wrap pb-16 pt-8 md:pt-12">
      <h2 ref={results} tabIndex={-1} className="sr-only scroll-mt-6">{t('pass.buyer.eventResults')}</h2>
      {data.events.length ? <EventRack events={data.events} /> : <PublicMessage className="!pt-2" title={data.meta?.total_count > 0 ? t('buyerDiscovery.collections.emptyPage') : t('buyerDiscovery.collection.empty')} actions={<>
        {data.meta?.total_count > 0 && <button type="button" onClick={() => setSearchParams({})} className="btn-primary">{t('buyerDiscovery.collections.firstPage')}</button>}
        <Link to="/events" className={data.meta?.total_count > 0 ? 'pp-link text-ink' : 'btn-primary'}>{t('buyerDiscovery.collections.browseEvents')}</Link>
      </>} />}
      <MarketplacePagination meta={data.meta} page={page} onPage={next => setSearchParams(next > 1 ? { page: next } : {})} />
    </div>
  </div>
}
