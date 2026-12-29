import { useTranslation } from 'react-i18next'
import { useState } from 'react'
import { Link, useNavigate } from 'react-router-dom'
import { Search } from 'lucide-react'
import SEO from './SEO'

const copyFor = t => ({
  page: {
    title: t('buyer.NotFound.pageTitle'),
    message: t('buyer.NotFound.pageMessage'),
  },
  event: {
    title: t('buyer.NotFound.eventTitle'),
    message: t('buyer.NotFound.eventMessage'),
  },
  organizer: {
    title: t('buyer.NotFound.organizerTitle'),
    message: t('buyer.NotFound.organizerMessage'),
  },
  venue: {
    title: t('buyer.NotFound.venueTitle'),
    message: t('buyer.NotFound.venueMessage'),
  },
  collection: {
    title: t('buyer.NotFound.collectionTitle'),
    message: t('buyer.NotFound.collectionMessage'),
  },
})

// Shared "not found" experience for unknown routes and for public detail pages
// whose record is missing. It always offers a way forward: search, browse, home.
export default function NotFound({ kind = 'page', backTo }) {
  const { t } = useTranslation()
  const navigate = useNavigate()
  const [query, setQuery] = useState('')
  const copy = copyFor(t)[kind] || copyFor(t).page

  const search = event => {
    event.preventDefault()
    const term = query.trim()
    navigate(term ? `/events?search=${encodeURIComponent(term)}` : '/events')
  }

  return (
    <section data-release-safe="not-found" aria-labelledby="not-found-title" className="public-listing-min-height pass-public bg-paper">
      <SEO title={t('buyer.NotFound.notFound')} noIndex />
      <div className="pp-wrap pt-10 md:pt-16">
        <div aria-hidden="true" className="nf-stub"><span className="font-display">404</span></div>
        <h1 id="not-found-title" className="pp-h1 font-display mt-6 max-w-3xl text-ink">{copy.title}</h1>
        <p className="pp-lede mt-3 max-w-xl text-ink-muted">{copy.message}</p>
        <form role="search" onSubmit={search} className="mt-7 flex max-w-xl flex-col gap-3 sm:flex-row">
          <label htmlFor="not-found-search" className="sr-only">{t('buyer.NotFound.searchEvents')}</label>
          <div className="relative flex-1">
            <Search aria-hidden="true" className="pointer-events-none absolute left-4 top-1/2 h-5 w-5 -translate-y-1/2 text-ink-muted" />
            <input id="not-found-search" type="search" value={query} onChange={event => setQuery(event.target.value)}
              placeholder={t('buyer.NotFound.searchEventsOrVenues')} className="input min-h-12 !pl-12 !text-base" />
          </div>
          <button type="submit" className="btn-primary min-h-12">{t('buyer.NotFound.search')}</button>
        </form>
        <div className="mt-4 flex flex-wrap gap-x-6">
          <Link to={backTo || '/events'} className="pp-link text-ink">{t('buyer.NotFound.browseEvents')}</Link>
          <Link to="/" className="pp-link text-ink">{t('buyer.NotFound.goToHome')}</Link>
        </div>
      </div>
    </section>
  )
}
