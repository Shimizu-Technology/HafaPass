import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import apiClient from '../api/client'
import useEndedRefresh from '../hooks/useEndedRefresh'
import EventRack, { RackLoading } from '../components/EventRack'
import EmptyInventory from '../components/EmptyInventory'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'

// The collections, and when there are none, whether there are any events at all.
async function loadCollections() {
  const { collections } = (await apiClient.get('/marketplace_collections')).data
  if (collections.length) return { data: { collections, empty: false } }
  const { data } = await apiClient.get('/events', { params: { page: 1, per_page: 1 } })
  return { data: { collections, empty: (data.events || data).length === 0 && (data.meta?.total_count ?? 0) === 0 } }
}

export default function CollectionsPage() {
  const { t } = useTranslation()
  const [collections, setCollections] = useState(null)
  const [error, setError] = useState(false)
  const [attempt, setAttempt] = useState(0)
  const [inventoryEmpty, setInventoryEmpty] = useState(false)
  const show = data => { setInventoryEmpty(data.empty); setCollections(data.collections) }
  useEffect(() => {
    let active = true
    setError(false)
    setCollections(null)
    loadCollections().then(({ data }) => { if (active) show(data) })
      .catch(() => { if (active) setError(true) })
    return () => { active = false }
  }, [attempt])
  useEndedRefresh((collections || []).flatMap(collection => collection.events), attempt, loadCollections, show)
  const showEmptyInventory = !error && collections && inventoryEmpty
  return <div className="public-listing-min-height pass-public bg-paper">
    <SEO title={t('buyerDiscovery.collections.discoverGuam')} description={t('buyerDiscovery.collections.curatedEventsForTonightThisWeekendFamilies')} />
    <BuyerTitleBand title={t('pass.buyer.discover')} description={t('pass.buyer.discoverDescription')} />
    <div className="pp-wrap pb-16 pt-8 md:pt-12">
      {error ? <PublicMessage role="alert" className="!pt-2" title={t('buyerDiscovery.collections.loadError')}
        actions={<button type="button" className="btn-primary" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.collections.tryAgain')}</button>} />
        : !collections ? <RackLoading label={t('pass.buyer.loadingCollection')} count={6} />
          : showEmptyInventory ? <EmptyInventory className="mx-auto max-w-2xl" />
            : collections.length === 0 ? <PublicMessage className="!pt-2" title={t('buyerDiscovery.collections.empty')}
              actions={<Link className="btn-primary" to="/events">{t('buyerDiscovery.collections.browseEvents')}</Link>} />
              : <div className="space-y-14 md:space-y-20">{collections.map(collection => <section key={collection.id} aria-labelledby={`collection-${collection.id}`}>
                <h2 id={`collection-${collection.id}`} className="pp-h2 font-display text-ink">{collection.title}</h2>
                {collection.description && <p className="pp-lede mt-2 max-w-xl text-ink-muted [overflow-wrap:anywhere]">{collection.description}</p>}
                <div className="mt-6"><EventRack events={collection.events.slice(0, 3)} /></div>
                <Link className="pp-link mt-4 text-ink" to={`/collections/${collection.slug}`} aria-label={`${t('buyerDiscovery.collections.viewAll')}: ${collection.title}`}>{t('buyerDiscovery.collections.viewAll')}</Link>
              </section>)}</div>}
    </div>
  </div>
}
