import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import apiClient from '../api/client'
import useTranslatedContent from '../hooks/useTranslatedContent'
import MachineTranslationNotice from '../components/MachineTranslationNotice'
import { formatEventDateTime } from '../utils/eventTime'
import EventRack, { RackLoading } from '../components/EventRack'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'

export default function SavedPage() {
  const { t } = useTranslation()
  const [data, setData] = useState(null)
  const [error, setError] = useState(false)
  const [attempt, setAttempt] = useState(0)
  useEffect(() => {
    let active = true
    setError(false)
    setData(null)
    Promise.all([apiClient.get('/me/event_favorites'), apiClient.get('/me/organizer_follows'), apiClient.get('/me/event_reminders')])
      .then(([favorites, follows, reminders]) => { if (active) setData({ events: favorites.data.events, organizers: follows.data.organizers, reminders: reminders.data.reminders }) })
      .catch(() => { if (active) setError(true) })
    return () => { active = false }
  }, [attempt])
  const pending = data?.reminders.filter(item => item.status === 'pending') || []
  return <div className="public-listing-min-height pass-public bg-paper">
    <SEO title={t('buyerDiscovery.saved.savedEvents')} description={t('buyerDiscovery.saved.yourHåfaPassFavoritesFollowedOrganizersAndEvent')} noIndex />
    <BuyerTitleBand title={t('buyerDiscovery.saved.saved')} description={t('pass.buyer.savedDescription')} />
    <div className="pp-wrap pb-16 pt-8 md:pt-12">
      {error ? <PublicMessage role="alert" className="!pt-2" title={t('buyerDiscovery.saved.loadError')}
        actions={<button type="button" className="btn-primary" onClick={() => setAttempt(value => value + 1)}>{t('buyerDiscovery.saved.tryAgain')}</button>} />
        : !data ? <RackLoading label={t('pass.buyer.loadingSaved')} />
          : <>
            <section aria-labelledby="saved-events-heading">
              <h2 id="saved-events-heading" className="pp-h2 font-display text-ink">{t('buyerDiscovery.saved.favoriteEvents')}</h2>
              {data.events.length ? <div className="mt-6"><EventRack events={data.events} /></div> : <>
                <p className="pp-lede mt-3 text-ink-muted">{t('pass.buyer.saveHelp')}</p>
                <Link to="/events" className="btn-primary mt-5">{t('buyerDiscovery.collections.browseEvents')}</Link>
              </>}
            </section>
            <div className="mt-14 grid gap-10 md:grid-cols-2">
              <section aria-labelledby="followed-organizers-heading">
                <h2 id="followed-organizers-heading" className="pp-h3 font-display text-ink">{t('buyerDiscovery.saved.followedOrganizers')}</h2>
                {data.organizers.length ? <ul role="list" className="pp-rows mt-3">{data.organizers.map(item => <li key={item.id}><Link to={`/organizers/${item.slug}`}>{item.name}</Link></li>)}</ul>
                  : <p className="mt-2 text-ink-muted">{t('pass.buyer.followHelp')}</p>}
              </section>
              <section aria-labelledby="reminders-heading">
                <h2 id="reminders-heading" className="pp-h3 font-display text-ink">{t('buyerDiscovery.saved.reminders')}</h2>
                {pending.length ? <ul role="list" className="pp-rows mt-3">{pending.map(item => <SavedReminder key={item.id} item={item} />)}</ul>
                  : <p className="mt-2 text-ink-muted">{t('pass.buyer.reminderHelp')}</p>}
              </section>
            </div>
          </>}
    </div>
  </div>
}

function SavedReminder({ item }) {
  const { t } = useTranslation()
  const content = useTranslatedContent(item.event)
  return <li>
    <Link to={`/events/${item.event.slug}`}>
      {content.title}
      <span className="mt-0.5 block text-base font-normal text-ink-muted">{t('buyerDiscovery.saved.reminder', { date: formatEventDateTime(item.remind_at, item.event.time_zone, { month: 'short', day: 'numeric', year: 'numeric' }) })}</span>
    </Link>
    <MachineTranslationNotice {...content.notice} />
  </li>
}
