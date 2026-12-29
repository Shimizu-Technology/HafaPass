import { useId, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Link } from 'react-router-dom'
import { ArrowRight, Calendar, ChevronDown, Download, MapPin, Sparkles, Ticket } from 'lucide-react'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDate, formatEventTime, formatEventTimeRange } from '../utils/eventTime'
import { childTicketHref, getChildNightStatus, nightEnds, selectSpotlightNight } from '../utils/passTicket'
import { getServerNow } from '../utils/serverClock'
import useWhenPassed from '../hooks/useWhenPassed'
import { PassAgeNotice, TicketAgeNotice } from './AgeDisclosureBadge'
import GetDirections from './GetDirections'
import { TicketPaper } from './EventTicket'
import { stockStyle } from '../utils/ticketStock'
import { hasDirections } from '../utils/directions'

export default function PassTicketCard({
  ticket,
  event: fallbackEvent,
  orderId,
  now,
  showSummaryBanner = false,
  actions = null,
}) {
  const { t } = useTranslation()
  const [expanded, setExpanded] = useState(false)
  const scheduleId = useId()
  const currentTime = now || new Date(getServerNow())
  // Left open, the card moves on when a night ends.
  useWhenPassed(nightEnds([ticket]))
  const Heading = showSummaryBanner ? 'h1' : 'h2'

  const parentEvent = ticket.event || fallbackEvent
  const passTitle = parentEvent?.series?.name || ticket.ticket_type?.name || parentEvent?.title
  const childTickets = ticket.child_tickets || []
  const nightsCount = ticket.pass_nights_count ?? new Set(childTickets.map(child => child.event?.id || child.id)).size
  const admissions = ticket.admissions_per_night || 1
  const { kind, ticket: spotlight, ordered } = selectSpotlightNight(childTickets, currentTime)
  const spotlightAdmissions = admissions > 1 && spotlight
    ? ordered.filter(child => child.event?.id === spotlight.event?.id)
    : []
  const spotlightStatus = spotlight ? getChildNightStatus(spotlight, currentTime) : null
  const spotlightHref = spotlight ? childTicketHref(spotlight, orderId) : null

  const spotlightHeading = t(`passTicket.card.spotlight.${kind === 'tonight' || kind === 'next' ? kind : 'latest'}`)
  const typeName = ticket.ticket_type?.name || t('passTicket.card.multiNightPass')

  return (
    <article
      className="rounded-2xl border border-neutral-200 bg-white shadow-soft overflow-hidden tabular-nums"
      aria-label={t('passTicket.card.label', { name: typeName })}
    >
      {showSummaryBanner && (
        <div role="status" className="border-b border-brand-200 bg-brand-50 px-4 py-3 text-sm text-brand-950 sm:px-5">
          {t('passTicket.card.summaryBanner')}
        </div>
      )}

      {/* Pass Header */}
      <div className="tk-head px-4 py-5 sm:px-5" style={parentEvent ? stockStyle(parentEvent) : undefined}>
        {parentEvent && <TicketPaper event={parentEvent} />}
        <div className="flex flex-wrap items-center gap-2">
          <span className="inline-flex items-center gap-1.5 rounded-full border border-brand-200 bg-brand-50 px-2.5 py-0.5 text-xs font-semibold text-brand-900">
            <Sparkles aria-hidden="true" className="h-3.5 w-3.5" />
            {t('passTicket.card.nights', { count: nightsCount })}
          </span>
          {admissions > 1 && <span className="text-xs font-semibold text-neutral-700">{t('familyPass.admissionsPerNight', { count: admissions })}</span>}
          {ticket.status === 'cancelled'  && (
            <span className="inline-flex items-center rounded-full bg-red-100 px-2.5 py-0.5 text-xs font-semibold text-red-800">
              {t('passTicket.nightStatus.cancelled')}
            </span>
          )}
          {ticket.admission_block_reason && ticket.status !== 'cancelled' && (
            <span className="inline-flex items-center rounded-full bg-amber-100 px-2.5 py-0.5 text-xs font-semibold text-amber-900">
              {t(`passTicket.nightStatus.${ticket.admission_block_reason.toLowerCase().includes('refund') ? 'refund_pending' : 'access_paused'}`)}
            </span>
          )}
        </div>

        <div className="mt-2 min-w-0">
          {passTitle && (
            <Heading className="font-display text-3xl font-bold leading-none [overflow-wrap:anywhere]">
              {parentEvent?.slug ? (
                <Link to={`/events/${parentEvent.slug}`} className="hover:underline">
                  {passTitle}
                </Link>
              ) : passTitle}
            </Heading>
          )}
          <p className="mt-1.5 text-lg font-bold [overflow-wrap:anywhere]">
            {typeName}
          </p>
          {ticket.attendee_name && (
            <p className="text-base [overflow-wrap:anywhere]">{ticket.attendee_name}</p>
          )}
          {ticket.age_disclosure && (
            <div className="mt-2">
              <PassAgeNotice disclosure={ticket.age_disclosure} />
            </div>
          )}
        </div>

        {ticket.admission_block_reason && (
          <p className="mt-2 rounded-xl bg-amber-50 px-3 py-2 text-xs text-amber-950">
            {ticket.admission_block_reason}
          </p>
        )}
      </div>

      {/* Tonight's Ticket / Next Night Spotlight */}
      {spotlight ? (
        <div className="bg-surface px-4 py-4 sm:px-5">
          <div className="rounded-xl border border-brand-200/80 bg-white p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <p className="text-xs font-semibold uppercase tracking-wide text-brand-800">
                {spotlightHeading}
              </p>
              {spotlightStatus && (
                <span className={`inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-semibold ${spotlightStatus.className}`}>
                  {spotlightStatus.label}
                </span>
              )}
            </div>

            <p className="mt-1.5 text-base font-bold text-neutral-950 [overflow-wrap:anywhere]">
              {spotlight.event?.title}
            </p>
            {spotlight.age_disclosure && (
              <div className="mt-1.5">
                <TicketAgeNotice disclosure={spotlight.age_disclosure} />
              </div>
            )}

            <div className="mt-2 space-y-1 text-sm text-neutral-600">
              {spotlight.event?.starts_at && (
                <p className="flex items-start gap-2">
                  <Calendar aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-brand-700" />
                  <span className="min-w-0 [overflow-wrap:anywhere]">
                    {formatEventDate(spotlight.event.starts_at, spotlight.event.timezone || DEFAULT_EVENT_TIME_ZONE, { weekday: 'short' })}
                    {' · '}
                    {formatEventTimeRange(spotlight.event.starts_at, spotlight.event.ends_at, spotlight.event.timezone || DEFAULT_EVENT_TIME_ZONE)}
                  </span>
                </p>
              )}
              {(spotlight.event?.venue_name || spotlight.event?.venue_address) && (
                <div className="flex items-start gap-2">
                  <MapPin aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-brand-700" />
                  <div className="min-w-0 [overflow-wrap:anywhere]">
                    {spotlight.event.venue_name && <p>{spotlight.event.venue_name}</p>}
                    {spotlight.event.venue_address && <p className="text-xs text-neutral-500">{spotlight.event.venue_address}</p>}
                  </div>
                </div>
              )}
            </div>
            {hasDirections(spotlight.event) && (
              <div className="mt-2 -ml-2"><GetDirections event={spotlight.event} compact /></div>
            )}

            {spotlight.admission_block_reason && (
              <p className="mt-2 text-xs text-amber-900">{spotlight.admission_block_reason}</p>
            )}

            <div className="mt-4 flex flex-wrap items-center gap-2">
              {spotlightAdmissions.length > 1 ? spotlightAdmissions.map(child => {
                const href = childTicketHref(child, orderId)
                const label = t('familyPass.admission', { number: child.pass_admission_number, total: admissions })
                const canOpen = Boolean(href) && child.status !== 'cancelled' && child.admission_allowed !== false
                return canOpen
                  ? <Link key={child.id} to={href} className="btn-primary min-h-11 w-full justify-center gap-2 text-sm sm:w-auto">{label}</Link>
                  : <p key={child.id} className="text-xs text-neutral-600">{label} · {getChildNightStatus(child, currentTime).label}</p>
              }) : spotlightHref ? (
                <Link
                  to={spotlightHref}
                  className="btn-primary min-h-11 w-full justify-center gap-2 text-sm sm:w-auto"
                >
                  <Ticket aria-hidden="true" className="h-4 w-4 shrink-0" />
                  {t('passTicket.card.openDoorTicket')}
                  <ArrowRight aria-hidden="true" className="h-4 w-4 shrink-0" />
                </Link>
              ) : (
                <p className="text-xs text-neutral-600">
                  {t('passTicket.card.nightLinkUnavailable')}
                </p>
              )}

              {spotlight.pdf_url && (
                <a
                  href={spotlight.pdf_url}
                  className="btn-secondary min-h-11 gap-1.5 text-xs"
                >
                  <Download aria-hidden="true" className="h-3.5 w-3.5" />
                  {t('passTicket.card.pdf')}
                </a>
              )}
              {spotlight.apple_wallet_url && (
                <a href={spotlight.apple_wallet_url} className="btn-secondary min-h-11 text-xs">
                  {t('passTicket.card.appleWallet')}
                </a>
              )}
              {spotlight.google_wallet_url && (
                <a href={spotlight.google_wallet_url} className="btn-secondary min-h-11 text-xs">
                  {t('passTicket.card.googleWallet')}
                </a>
              )}
            </div>
          </div>
        </div>
      ) : (
        <div className="bg-surface px-4 py-4 text-sm text-neutral-600 sm:px-5">
          {ticket.status === 'cancelled' || ticket.refund_pending || (ticket.admission_block_reason || '').toLowerCase().includes('refund')
            ? t('passTicket.card.passCancelled')
            : t(ordered.length > 0 ? 'passTicket.card.nightsOver' : 'passTicket.card.nightsPending')}
        </div>
      )}

      {/* Expandable Night Schedule */}
      {ordered.length > 0 && (
        <div className="border-t border-neutral-100 px-4 py-2 sm:px-5">
          <button
            type="button"
            aria-expanded={expanded}
            aria-controls={scheduleId}
            onClick={() => setExpanded(prev => !prev)}
            className="flex min-h-11 w-full items-center justify-between gap-2 text-left text-sm font-semibold text-neutral-800 hover:text-brand-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus rounded-lg"
          >
            <span>{t('familyPass.schedule', { count: nightsCount })}</span>
            <ChevronDown
              aria-hidden="true"
              className={`h-4 w-4 shrink-0 text-neutral-500 transition-transform ${expanded ? 'rotate-180' : ''}`}
            />
          </button>

          {expanded && (
            <ul id={scheduleId} className="mt-2 divide-y divide-neutral-100 border-t border-neutral-100 pb-2">
              {ordered.map(child => {
                const status = getChildNightStatus(child, currentTime)
                const tz = child.event?.timezone || DEFAULT_EVENT_TIME_ZONE
                const href = childTicketHref(child, orderId)
                const canOpen = Boolean(href) && (child.status === 'issued' || child.status === 'checked_in')
                return (
                  <li key={child.id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <p className="text-sm font-semibold text-neutral-900 [overflow-wrap:anywhere]">
                          {child.event?.title}
                        </p>
                        <span className={`inline-flex items-center rounded-full px-2 py-0.5 text-xs font-medium ${status.className}`}>
                          {status.label}
                        </span>
                      </div>
                      {admissions > 1 && <p className="text-xs text-neutral-700">
                        {t('familyPass.admission', { number: child.pass_admission_number, total: admissions })}
                        {child.attendee_name && ` · ${child.attendee_name}`}
                      </p>}
                      {child.event?.starts_at && (
                        <p className="mt-0.5 text-xs text-neutral-600">
                          {formatEventDate(child.event.starts_at, tz, { weekday: 'short' })} · {formatEventTime(child.event.starts_at, tz)}
                        </p>
                      )}
                      {child.age_disclosure && (
                        <div className="mt-1">
                          <TicketAgeNotice disclosure={child.age_disclosure} />
                        </div>
                      )}
                      {child.admission_block_reason && (
                        <p className="mt-0.5 text-xs text-amber-800">{child.admission_block_reason}</p>
                      )}
                    </div>
                    {canOpen && (
                      <Link
                        to={href}
                        aria-label={admissions > 1
                          ? t('familyPass.viewAdmission', { number: child.pass_admission_number, event: child.event?.title })
                          : t('passTicket.card.viewTicketFor', { event: child.event?.title || t('passTicket.card.nightNumber', { id: child.id }) })}
                        className="inline-flex min-h-11 shrink-0 items-center gap-1 rounded-lg px-2.5 text-sm font-semibold text-brand-800 hover:bg-brand-50"
                      >
                        {t('passTicket.card.viewTicket')}
                        <ArrowRight aria-hidden="true" className="h-3.5 w-3.5" />
                      </Link>
                    )}
                  </li>
                )
              })}
            </ul>
          )}
        </div>
      )}

      {actions && (
        <div className="border-t border-neutral-100 bg-neutral-50 px-4 py-3 sm:px-5">
          {actions}
        </div>
      )}
    </article>
  )
}
