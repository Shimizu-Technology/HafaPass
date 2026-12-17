import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { Loader2, ArrowRight } from 'lucide-react'
import apiClient from '../api/client'
import EventCard from '../components/EventCard'
import EmptyInventory from '../components/EmptyInventory'
import Ticket from '../components/Ticket'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'

export default function CollectionsPage() {
  const { t } = useTranslation()
  const [collections, setCollections] = useState(null)
  const [error, setError] = useState(false)
  const [attempt, setAttempt] = useState(0)
  const [inventoryEmpty, setInventoryEmpty] = useState(false)
  useEffect(() => {
    let active = true
    setError(false)
    setCollections(null)
    apiClient.get('/marketplace_collections')
      .then(async res => {
        const next = res.data.collections
        let empty = false
        if (next.length === 0) {
          const inventory = await apiClient.get('/events', { params: { page: 1, per_page: 1 } })
          empty = (inventory.data.events || inventory.data).length === 0 && (inventory.data.meta?.total_count ?? 0) === 0
        }
        if (active) { setInventoryEmpty(empty); setCollections(next) }
      })
      .catch(() => { if (active) setError(true) })
    return () => { active = false }
  }, [attempt])
  const showEmptyInventory = !error && collections && inventoryEmpty
  return <div className={`${showEmptyInventory ? '' : 'public-listing-min-height '}pass-public bg-paper`}>
    <SEO title={t('buyerDiscovery.collections.discoverGuam')} description={t('buyerDiscovery.collections.curatedEventsForTonightThisWeekendFamilies')} />
    <BuyerTitleBand title={t('pass.buyer.discover')} description={t('pass.buyer.discoverDescription')} />
    <div className="mx-auto max-w-6xl px-4 py-8 sm:px-6 lg:px-8">
    {showEmptyInventory ? <EmptyInventory className="mx-auto max-w-2xl" /> : <>
    {error ? <div className="text-center"><p role="alert">{t('buyerDiscovery.collections.loadError')}</p><button type="button" className="btn-primary mt-4" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.collections.tryAgain')}</button></div> : !collections ? <Loader2 className="mx-auto my-16 h-8 w-8 animate-spin text-brand-500" /> : collections.length === 0 ?
      <Ticket className="mx-auto max-w-2xl" stub={<div className="px-6 py-3 text-center"><Link className="btn-primary" to="/events">{t('buyerDiscovery.collections.browseEvents')}</Link></div>}>
        <div className="px-6 py-7 text-center">
          <p className="pass-label">{t('pass.home.admitOne')}</p>
          <p className="mt-3 text-base text-ink-muted">{t('buyerDiscovery.collections.empty')}</p>
        </div>
      </Ticket> :
      <div className="space-y-12">{collections.map(collection => <section key={collection.id} className="border-t-2 border-dashed border-perforation pt-5" aria-labelledby={`collection-${collection.id}`}>
        <div className="mb-4 flex items-baseline justify-between gap-3"><div className="min-w-0"><h2 id={`collection-${collection.id}`} className="font-display text-2xl font-bold text-neutral-950 sm:text-3xl [overflow-wrap:anywhere]">{collection.title}</h2><p className="mt-1 text-neutral-600 [overflow-wrap:anywhere]">{collection.description}</p></div><Link className="ticket-link inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-lg px-2 text-sm font-semibold text-brand-800" to={`/collections/${collection.slug}`}>{t('buyerDiscovery.collections.viewAll')}<ArrowRight className="h-4 w-4" /></Link></div>
        <ul className="stub-list">{collection.events.map(event => <li key={event.id} className="min-w-0"><EventCard event={event} variant="stub" /></li>)}</ul>
      </section>)}</div>}
    </>}
    </div>
  </div>
}
