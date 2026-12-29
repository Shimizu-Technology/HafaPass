import { useTranslation } from 'react-i18next'
import { useState, useEffect, useRef } from 'react'
import { Link, useSearchParams, useMatch } from 'react-router-dom'
import { Search, X } from 'lucide-react'
import apiClient from '../api/client'
import EventRack from '../components/EventRack'
import EmptyInventory, { EmptyInventoryActions } from '../components/EmptyInventory'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'
import ChipRow from '../components/ui/ChipRow'
import useEventCategories from '../hooks/useEventCategories'
import useContentLanguage from '../hooks/useContentLanguage'
import useEndedRefresh from '../hooks/useEndedRefresh'
import { PUBLIC_WEB_URL } from '../utils/site'
import { GUAM_VILLAGES, EVENT_DATES } from '../utils/eventFilters'

function guamDate(offsetDays = 0) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit', day: '2-digit'
  }).formatToParts(new Date())
  const value = type => Number(parts.find(part => part.type === type)?.value)
  return new Date(Date.UTC(value('year'), value('month') - 1, value('day') + offsetDays)).toISOString().slice(0, 10)
}

function FilterSelect({ id, label, value, active, onChange, children }) {
  return <div className="chip-select-wrap" data-active={active ? 'true' : undefined}>
    <label htmlFor={id} className="chip-select-prefix max-sm:sr-only">{label}:</label>
    <select id={id} aria-label={label} value={value} onChange={event => onChange(event.target.value)} className="chip-select max-sm:!pl-3.5">{children}</select>
  </div>
}

export default function EventsPage() {
  const { t } = useTranslation()
  const [events, setEvents] = useState([])
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState(false)
  const [retry, setRetry] = useState(0)
  const [inventoryEmpty, setInventoryEmpty] = useState(false)
  const [meta, setMeta] = useState({ current_page: 1, total_pages: 1, total_count: 0 })
  const onListingRoute = Boolean(useMatch('/events'))
  const [searchParams, setSearchParams] = useSearchParams()
  const contentLanguage = useContentLanguage()
  const [search, setSearch] = useState(searchParams.get('search') ?? searchParams.get('q') ?? '')
  const [activeCategory, setActiveCategory] = useState(searchParams.get('category') || 'all')
  const [dateRange, setDateRange] = useState(searchParams.get('date') || 'upcoming')
  const [price, setPrice] = useState(searchParams.get('price') || 'all')
  const [village, setVillage] = useState(searchParams.get('village') || '')
  const activeFilterCount = [activeCategory !== 'all', dateRange !== 'upcoming', price !== 'all', Boolean(village)].filter(Boolean).length
  const [page, setPage] = useState(Number(searchParams.get('page')) || 1)
  const categories = useEventCategories().map(category => ({ ...category, label: t(`buyer.categories.${category.value}`, { defaultValue: category.label }) }))

  const listingParams = () => {
    const params = { page, per_page: 12 }
    if (search.trim()) params.q = search.trim()
    if (activeCategory !== 'all') params.category = activeCategory
    if (price !== 'all') params.price = price
    if (village) params.village = village
    if (dateRange === 'today') {
      params.date_from = guamDate()
      params.date_to = guamDate()
    } else if (dateRange === 'week') {
      params.date_from = guamDate()
      params.date_to = guamDate(7)
    } else if (dateRange === 'tonight' || dateRange === 'weekend') {
      params.window = dateRange
    }
    return params
  }
  const showListing = data => {
    const list = data.events || data
    const unfiltered = !search.trim() && activeCategory === 'all' && price === 'all' && !village && dateRange === 'upcoming'
    setInventoryEmpty(unfiltered && Array.isArray(list) && list.length === 0 && (data.meta?.total_count ?? 0) === 0)
    setEvents(Array.isArray(list) ? list : [])
    setMeta(data.meta || { current_page: 1, total_pages: 1, total_count: list.length })
  }
  const listing = useRef(null)
  listing.current = { listingParams, showListing }

  useEffect(() => {
    if (!onListingRoute) return undefined
    let active = true
    setLoading(true)
    setLoadError(false)
    const timer = setTimeout(() => {
      apiClient.get('/events', { params: listing.current.listingParams() })
      .then(res => { if (active) listing.current.showListing(res.data) })
      .catch(() => {
        if (!active) return
        setEvents([])
        setLoadError(true)
      })
      .finally(() => { if (active) setLoading(false) })

    }, 250)

    return () => { active = false; clearTimeout(timer) }
  }, [search, activeCategory, dateRange, price, village, page, retry, onListingRoute, contentLanguage])

  useEndedRefresh(onListingRoute && !loading ? events : [], JSON.stringify([search, activeCategory, dateRange, price, village, page, contentLanguage, loading, onListingRoute]),
    () => apiClient.get('/events', { params: listingParams() }), showListing)

  useEffect(() => {
    if (!onListingRoute) return
    const nextParams = {}
    if (search.trim()) nextParams.search = search.trim()
    if (activeCategory !== 'all') nextParams.category = activeCategory
    if (dateRange !== 'upcoming') nextParams.date = dateRange
    if (price !== 'all') nextParams.price = price
    if (village) nextParams.village = village
    if (page > 1) nextParams.page = String(page)
    if (searchParams.toString() !== new URLSearchParams(nextParams).toString()) {
      setSearchParams(nextParams, { replace: true })
    }
  }, [search, activeCategory, dateRange, price, village, page, searchParams, setSearchParams, onListingRoute])

  const changeCategory = (value) => { setActiveCategory(value); setPage(1) }
  const changePage = value => { setPage(value); window.scrollTo({ top: 0, behavior: 'instant' }) }
  const clearFilters = () => { setSearch(''); setActiveCategory('all'); setDateRange('upcoming'); setPrice('all'); setVillage(''); setPage(1) }

  if (!onListingRoute) return null
  const filtered = activeFilterCount > 0 || Boolean(search.trim())
  const showEmptyInventory = !loading && !loadError && inventoryEmpty

  return (
    <div className="public-listing-min-height bg-paper">
      <SEO
        title={t('buyer.Events.browseEvents')}
        description={t('buyer.Events.discoverWhatsHappeningOnGuamBrowseConcertsNightlife')}
        url={`${PUBLIC_WEB_URL}/events`}
      />
      <BuyerTitleBand title={t('public.events.title')} description={t('public.events.lede')}>
        {/* The same slot either way, so nothing below it moves. */}
        {showEmptyInventory ? <div className="mt-5 flex min-h-[3.25rem] flex-wrap items-center gap-x-6 gap-y-2"><EmptyInventoryActions /></div> : <div className="relative mt-5 max-w-xl">
          <label htmlFor="browse-event-search" className="sr-only">{t('buyer.Events.searchEventsAndVenues')}</label>
          <Search aria-hidden="true" className="absolute left-4 top-1/2 h-5 w-5 -translate-y-1/2 text-neutral-500" />
          <input
            id="browse-event-search"
            type="search"
            enterKeyHint="search"
            value={search}
            onChange={(e) => { setSearch(e.target.value); setPage(1) }}
            placeholder={t('buyer.Events.searchEventsVenues')}
            className="input min-h-[3.25rem] !pl-12"
          />
        </div>}
      </BuyerTitleBand>
      <div className="pp-wrap pb-16 pt-5 md:pt-8">
        {showEmptyInventory ? <EmptyInventory actions={false} /> : <>
          <h2 className="sr-only">{t('pass.buyer.eventResults')}</h2>
          {/* Two rows: what, then when, price and where. On phones the choices
              speak for themselves, so all three filters show. */}
          <div className="flex flex-col gap-2">
            <ChipRow role="group" ariaLabel={t('buyer.Events.category')} activeKey={activeCategory} className="lg:flex-wrap">
              {[{ value: 'all', label: t('buyer.Events.allEvents') }, ...categories].map(({ value, label }) => (
                <button key={value} type="button" onClick={() => changeCategory(value)} aria-pressed={activeCategory === value} className="chip">{label}</button>
              ))}
            </ChipRow>
            <ChipRow role="group" ariaLabel={t('buyer.Events.filters')}>
              <FilterSelect id="event-date-range" label={t('buyer.Events.when')} value={dateRange} active={dateRange !== 'upcoming'} onChange={value => { setDateRange(value); setPage(1) }}>
                {EVENT_DATES.map(([value, key]) => <option key={value} value={value}>{t(key)}</option>)}
              </FilterSelect>
              <FilterSelect id="event-price" label={t('buyer.Events.price')} value={price} active={price !== 'all'} onChange={value => { setPrice(value); setPage(1) }}>
                <option value="all">{t('buyer.Events.anyPrice')}</option>
                <option value="free">{t('buyer.Events.free')}</option>
                <option value="under_25">{t('buyer.Events.under25')}</option>
                <option value="under_50">{t('buyer.Events.under50')}</option>
              </FilterSelect>
              <FilterSelect id="event-village" label={t('buyer.Events.village')} value={village} active={Boolean(village)} onChange={value => { setVillage(value); setPage(1) }}>
                <option value="">{t('buyer.Events.allVillages')}</option>
                {GUAM_VILLAGES.map(item => <option key={item}>{item}</option>)}
              </FilterSelect>
              {filtered && (
                <button type="button" onClick={clearFilters} className="chip-ghost">
                  <X aria-hidden="true" className="h-4 w-4" />
                  {t('buyer.Events.clearFilters')}
                </button>
              )}
            </ChipRow>
          </div>
          <p role="status" className="mb-4 mt-4 min-h-6 text-base font-semibold text-ink-muted md:mb-6">{!loading && !loadError && events.length > 0 && t('public.events.count', { count: meta.total_count })}</p>

          {loading ? (
            <div role="status" aria-label={t('buyer.Events.loadingEvents')}><p className="sr-only">{t('buyer.Events.loadingEvents2')}</p><div aria-hidden="true" className="ev-grid ev-list">
              {Array.from({ length: 6 }).map((_, i) => <div key={i} className="ev-skeleton animate-pulse motion-reduce:animate-none" />)}
            </div></div>
          ) : loadError ? (
            <PublicMessage role="alert" title={t('buyer.Events.couldntLoadEvents')} className="!pt-4"
              actions={<button type="button" onClick={() => setRetry(value => value + 1)} className="btn-primary">{t('buyer.Events.tryAgain')}</button>}>
              {t('buyer.Events.yourFiltersAreSavedTryAgainToSee')}
            </PublicMessage>
          ) : events.length === 0 ? (
            <PublicMessage title={filtered ? t('buyer.Events.noMatchingEvents') : t('buyer.Events.noEventsYet')} className="!pt-4"
              actions={filtered ? <button type="button" className="btn-primary" onClick={clearFilters}>{t('public.events.showAll')}</button> : <Link to="/host" className="btn-primary">{t('nav.hostEvent')}</Link>}>
              {filtered ? t('buyer.Events.tryAdjustingYourSearchOrFiltersToFind') : t('buyer.Events.thereAreNoUpcomingEventsListedRightNow')}
            </PublicMessage>
          ) : <EventRack events={events} />}
          {!loading && !loadError && meta.total_pages > 1 && (
            <nav className="mt-12 flex items-center justify-center gap-4" aria-label={t('buyer.Events.eventResultsPages')}>
              <button type="button" className="btn-secondary" disabled={!meta.prev_page} onClick={() => changePage(meta.prev_page)}>{t('buyer.Events.previous')}</button>
              <span className="whitespace-nowrap text-base text-ink-muted">{t('buyer.Events.pageOf', { page: meta.current_page, total: meta.total_pages })}</span>
              <button type="button" className="btn-secondary" disabled={!meta.next_page} onClick={() => changePage(meta.next_page)}>{t('buyer.Events.next')}</button>
            </nav>
          )}
        </>}
      </div>
    </div>
  )
}
