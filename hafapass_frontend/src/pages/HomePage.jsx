import { useEffect, useMemo, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link } from 'react-router-dom'
import { ArrowRight } from 'lucide-react'
import apiClient from '../api/client'
import { loadPublicConfig } from '../api/publicConfig'
import EventAlertsSignup from '../components/EventAlertsSignup'
import EventRack, { RackLoading } from '../components/EventRack'
import EventCover from '../components/EventCover'
import { TicketPaper } from '../components/EventTicket'
import GuamPhoto from '../components/GuamPhoto'
import SEO from '../components/SEO'
import TearTicket from '../components/TearTicket'
import ChipRow from '../components/ui/ChipRow'
import useContentLanguage from '../hooks/useContentLanguage'
import useEndedRefresh from '../hooks/useEndedRefresh'
import { listingState } from '../utils/eventListing'
import { DEFAULT_EVENT_TIME_ZONE, eventTimeZone, formatEventDate, formatEventTime } from '../utils/eventTime'
import { describeFee, parseHostPricing } from '../utils/hostPricing'
import { stockStyle } from '../utils/ticketStock'
import { PUBLIC_WEB_URL } from '../utils/site'
import { formatTicketPrice, priceSummary } from '../utils/ticketPricing'

const SCREENS = [['event', 'pick'], ['ticket', 'keep'], ['door', 'show']]

const listed = data => {
  const events = data.events || data
  return { status: 'ready', events: Array.isArray(events) ? events : [], total: data.meta?.total_count ?? events.length }
}

function useHomeEvents() {
  const contentLanguage = useContentLanguage()
  const [state, setState] = useState({ status: 'loading', events: [], total: 0 })
  const [attempt, setAttempt] = useState(0)
  useEffect(() => {
    let active = true
    setState({ status: 'loading', events: [], total: 0 })
    apiClient.get('/events')
      .then(({ data }) => { if (active) setState(listed(data)) })
      .catch(() => { if (active) setState({ status: 'failed', events: [], total: 0 }) })
    return () => { active = false }
  }, [attempt, contentLanguage])
  useEndedRefresh(state.events, contentLanguage, () => apiClient.get('/events'), data => setState(listed(data)))
  return { ...state, retry: () => setAttempt(value => value + 1) }
}

// The fee comes from the server. Until it answers (or if it can't) the line
// stays empty rather than guessing.
function HostFee() {
  const { t } = useTranslation()
  const [pricing, setPricing] = useState(null)
  useEffect(() => {
    let active = true
    loadPublicConfig().then(response => { if (active) setPricing(parseHostPricing(response?.data)) }).catch(() => {})
    return () => { active = false }
  }, [])
  return <p className="mt-4 min-h-[3.5rem] text-xl font-bold sm:min-h-[1.75rem]">{pricing && t('public.home.hostFee', { fee: describeFee(pricing, t) })}</p>
}

function eventFacts(event) {
  const zone = eventTimeZone(event.timezone)
  return {
    date: formatEventDate(event.starts_at, zone, { weekday: 'short', year: undefined }),
    time: formatEventTime(event.starts_at, zone, { includeZone: zone !== DEFAULT_EVENT_TIME_ZONE }),
  }
}

// Cards in "Next on Guam".
const SHOWN = 6

function HeroWords({ status, events, total, retry, lead }) {
  const { t } = useTranslation()
  if (status === 'failed') return <div role="alert">
    <p className="pp-lede">{t('public.home.errorLede')}</p>
    <div className="hm-actions"><button type="button" onClick={retry} className="btn-primary text-lg">{t('buyer.Home.retryEvents')}</button>
      <Link to="/orders/recover" className="pp-link">{t('pass.home.findTicket')}</Link></div>
  </div>
  if (status === 'ready' && !events.length) return <>
    <p className="pp-lede">{t('public.home.emptyLede')}</p>
    <div className="hm-actions"><a href="#alerts" className="btn-primary text-lg">{t('public.home.tellMe')}</a>
      <Link to="/host" className="pp-link">{t('pass.home.sellTickets')}</Link></div>
  </>
  if (events.length === 1) {
    const { date, time } = eventFacts(lead)
    const price = priceSummary(lead.ticket_types)
    const state = listingState(lead, t)
    return <>
      <p className="pp-lede"><strong className="font-display line-clamp-2 text-[1.4rem] leading-[1.1] md:text-[1.6rem]">{lead.title}</strong>
        <span className="block truncate">{[date, time, lead.venue_name].filter(Boolean).join(' · ')}</span></p>
      <div className="hm-actions"><Link to={`/events/${lead.slug}`} className="btn-primary gap-2 text-lg">{state.available ? t('public.home.getTickets') : t('pass.home.seeTickets')}<ArrowRight aria-hidden="true" className="h-5 w-5" /></Link>
        <span className="text-lg font-bold">{state.available && price ? (price.kind === 'free' ? t('events.free') : t('events.fromPrice', { price: formatTicketPrice(price.cents) })) : state.tag}</span></div>
    </>
  }
  // Loading already offers both ways on, so nothing moves when the count lands.
  return <>
    <p role={status === 'loading' ? 'status' : undefined} className="pp-lede">{status === 'loading' ? t('public.home.loading') : t('public.home.manyLede', { count: total })}</p>
    <div className="hm-actions"><Link to="/events" className="btn-primary gap-2 text-lg">{t('public.home.seeEvents')}<ArrowRight aria-hidden="true" className="h-5 w-5" /></Link>
      <Link to="/host" className="pp-link">{t('pass.home.sellTickets')}</Link></div>
  </>
}

export default function HomePage() {
  const { t } = useTranslation()
  const listing = useHomeEvents()
  // The server says what is still on; a season pass outlives its own first date.
  const upcoming = useMemo(() => [...listing.events].sort((a, b) => new Date(a.starts_at) - new Date(b.starts_at)), [listing.events])
  // The ticket in the hero shows a featured event people can still buy,
  // otherwise the next one.
  const lead = useMemo(() => {
    const open = upcoming.filter(event => listingState(event, t).available)
    return open.find(event => event.is_featured) || open[0] || upcoming[0] || null
  }, [upcoming, t])
  const facts = lead ? eventFacts(lead) : null
  const loading = listing.status === 'loading'
  const many = upcoming.length > 1
  // Filters and an "All 24 events" link only help once there is more to see
  // than the page already shows.
  const filters = loading || upcoming.length > 3
  const total = listing.total > listing.events.length ? listing.total : upcoming.length
  const more = total > SHOWN
  const empty = listing.status === 'ready' && upcoming.length === 0

  return (
    <div className="bg-paper text-content">
      <SEO />
      <section data-testid="home-hero-section" data-header-band="dark" className="hm-hero surface-dark">
        <GuamPhoto photo="nightMarket" priority className="hm-photo" />
        <div className="pp-wrap hm-grid">
          <div className="min-w-0">
            <h1 className="pp-h1 font-display whitespace-pre-line">{t('public.home.title').replace('. ', '.\n')}</h1>
            <div className="hm-say"><HeroWords {...listing} events={upcoming} total={total} lead={lead} /></div>
          </div>
          <TearTicket
            loading={loading}
            cover={loading ? <span className="ev-cover bg-paper-deep" /> : lead ? <EventCover bare key={lead.id} event={lead} eager /> : <img className="ev-cover" src="/images/app/lantern-market.webp" alt="" width="800" height="450" />}
            paper={loading ? <span aria-hidden="true" className="tk-paper" /> : lead ? <TicketPaper event={lead} eager /> : <span aria-hidden="true" className="tk-paper"><img src="/images/app/lantern-market.webp" alt="" /></span>}
            stock={lead ? stockStyle(lead) : undefined}
            title={lead ? lead.title : t('public.tear.title')}
            date={facts?.date || t('public.tear.date')}
            time={facts?.time || t('public.tear.time')}
            place={lead ? lead.venue_name : t('public.tear.place')}
            ticketType={lead?.ticket_types?.[0]?.name || t('public.tear.type')}
            qrValue={`${PUBLIC_WEB_URL}/events`}
            after={lead && listingState(lead, t).available ? <Link to={`/events/${lead.slug}`} className="btn-primary">{t('public.home.getTickets')}</Link> : null}
          />
        </div>
      </section>

      {(many || loading) && <section aria-labelledby="upcoming-heading" className="pp-sec">
        <div className="pp-wrap">
          <div className="mb-5 flex items-end justify-between gap-4 md:mb-6">
            <h2 id="upcoming-heading" className="pp-h2 font-display">{t('public.home.nextOnGuam')}</h2>
            {more && <Link to="/events" className="pp-link shrink-0">{t('public.home.allEvents', { count: total })}</Link>}
          </div>
          {filters && <ChipRow role="group" ariaLabel={t('pass.home.quickFilters')} className="mb-5 md:mb-8">
            {[['date=tonight', t('buyer.Events.tonight')], ['date=weekend', t('buyer.Events.thisWeekend')], ['price=free', t('buyer.Events.free')],
              ['category=concert', t('buyer.Home.MusicConcerts')], ['category=dining', t('buyer.Home.FoodDrink')], ['category=sports', t('buyer.Home.Sports')], ['category=festival', t('buyer.Home.FestivalsCulture')]]
              .map(([query, label]) => <Link key={query} to={`/events?${query}`} className="chip">{label}</Link>)}
          </ChipRow>}
          {loading ? <RackLoading label={t('buyer.Events.loadingEvents')} count={SHOWN} /> : <EventRack events={upcoming.slice(0, SHOWN)} aria-labelledby="upcoming-heading" />}
        </div>
      </section>}

      {!many && !loading && <section id="alerts" className="scroll-mt-20 pp-sec">
        <div className="pp-wrap"><EventAlertsSignup source="home" />
          {empty && <p className="mt-6 text-ink-muted"><Link to="/orders/recover" className="pp-link text-ink">{t('pass.home.findTicket')}</Link></p>}
        </div>
      </section>}

      <section aria-labelledby="screens-heading" className="pp-dark surface-dark pp-sec">
        <div className="pp-wrap">
          <h2 id="screens-heading" className="pp-h2 font-display max-w-3xl">{t('public.home.screensTitle')}</h2>
          <ol role="list" tabIndex={0} aria-labelledby="screens-heading" className="hm-screens">
            {SCREENS.map(([file, key]) => <li key={file}>
              <div className="pp-phone"><img src={`/images/app/${file}.webp`} alt={t(`public.home.${key}Alt`)} width="780" height="1500" loading="lazy" decoding="async" /></div>
              <h3 className="pp-h3 font-display">{t(`public.home.${key}Title`)}</h3>
              <p>{t(`public.home.${key}Body`)}</p>
            </li>)}
          </ol>
          <p className="mt-7 text-sm text-brand-100">{t('public.home.screensNote')}</p>
        </div>
      </section>

      <section aria-labelledby="host-heading" className="hm-sell pass-public">
        <div className="pp-wrap hm-sell-in">
          <div className="hm-sell-say">
            <h2 id="host-heading" className="pp-h1 font-display">{t('public.home.hostTitle')}</h2>
            <HostFee />
            <Link to="/host" className="btn-primary mt-4 gap-2 text-lg">{t('nav.hostEvent')}<ArrowRight aria-hidden="true" className="h-5 w-5" /></Link>
          </div>
          <div className="pp-phone hm-sell-phone"><img src="/images/app/sales.webp" alt={t('public.host.salesAlt')} width="780" height="1500" loading="lazy" decoding="async" /></div>
        </div>
      </section>
    </div>
  )
}
