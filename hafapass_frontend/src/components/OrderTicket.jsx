import { useEffect, useRef, useState } from 'react'
import { flushSync } from 'react-dom'
import { Link, useNavigate } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import usePrefersReducedMotion from '../hooks/usePrefersReducedMotion'
import { formatEventDate, formatEventTimeRange } from '../utils/eventTime'
import { getServerNow } from '../utils/serverClock'
import EventTicket from './EventTicket'

const TEAR_MS = 480
const FRESH_MS = 15 * 60_000 // The stub is for someone who just paid, not someone at the door.
const tornKey = orderId => `hafapass_ticket_torn:${orderId}`
const wasTorn = orderId => { try { return localStorage.getItem(tornKey(orderId)) === '1' } catch { return false } }
const keepTorn = orderId => { try { localStorage.setItem(tornKey(orderId), '1') } catch { /* The stub just comes back next time. */ } }
const plainClick = click => !(click.defaultPrevented || click.button !== 0 || click.metaKey || click.ctrlKey || click.shiftKey || click.altKey)

/** The event's ticket once it belongs to the buyer. The stub is a plain link
 *  to the ticket with its QR. Right after buying it tears off on the way there,
 *  once; a plain link does the same without it. Any later visit starts with
 *  that link and the stub is gone. When `to` is a place on this page (a pass
 *  with several nights to choose from) the same buttons lead down to it. */
export default function OrderTicket({ orderId, event, title, tickets, to, orderedAt }) {
  const { t } = useTranslation()
  const navigate = useNavigate()
  const still = usePrefersReducedMotion()
  const [torn, setTorn] = useState(() => wasTorn(orderId) || !(getServerNow() - Date.parse(orderedAt) < FRESH_MS))
  const [tearing, setTearing] = useState(false)
  const timer = useRef(null)
  useEffect(() => () => clearTimeout(timer.current), [])

  const groups = Object.entries(tickets.reduce((all, ticket) => ({ ...all, [ticket.ticket_type.name]: (all[ticket.ticket_type.name] || 0) + 1 }), {}))
  const names = [...new Set(tickets.map(ticket => ticket.attendee_name).filter(Boolean))]

  const here = to.startsWith('#')
  const go = () => {
    if (!here) return navigate(to)
    // The stub comes off first, so the page is its final height before it moves.
    flushSync(() => { setTorn(true); setTearing(false) })
    const place = document.getElementById(to.slice(1))
    place?.focus({ preventScroll: true })
    place?.scrollIntoView({ block: 'start', behavior: 'instant' })
  }
  const show = click => {
    keepTorn(orderId)
    if (!here || !plainClick(click)) return
    click.preventDefault()
    go()
  }
  const open = click => {
    if (!plainClick(click)) return
    keepTorn(orderId)
    if (still && !here) return
    click.preventDefault()
    if (still) return go()
    if (tearing) return
    setTearing(true)
    timer.current = setTimeout(go, TEAR_MS)
  }

  const label = t('public.ticket.show', { count: tickets.length })
  return <>
    {!torn && <Link to={to} onClick={show} className="or-plain pp-link">{label}</Link>}
    {torn && <Link to={to} onClick={show} className="btn-primary mt-5 min-h-14 w-full text-lg lg:mb-6 lg:mt-0">{label}</Link>}
    <EventTicket event={event} title={title} eager count={tickets.length} torn={torn} tearing={tearing} data-testid="order-ticket" className="or-ticket"
      stub={torn ? null : <Link to={to} onClick={open} className="tk-stub" aria-label={`${t('public.ticket.tear')}. ${label}`}>
        <b className="font-display">{t('public.ticket.tear')}</b><span>{t('public.ticket.inside', { count: tickets.length })}</span>
      </Link>}>
      <h2 data-long={title?.length > 30 || undefined} className="tk-title font-display">{title}</h2>
      <dl className="tk-fields">
        <div>
          <dt>{t('buyer.EventDetail.dateAndTime')}</dt>
          <dd className="tk-big">{formatEventDate(event.starts_at, event.timezone, { weekday: 'long', month: 'long' })}</dd>
          <dd>{formatEventTimeRange(event.starts_at, event.ends_at, event.timezone)}</dd>
        </div>
        {names.length > 0 && <div className="tk-half"><dt>{t('public.ticket.name')}</dt>{names.slice(0, 3).map(name => <dd key={name} className="tk-big">{name}</dd>)}</div>}
        <div className={names.length > 0 ? 'tk-half' : undefined}><dt>{t('eventActions.tickets')}</dt>{groups.map(([name, count]) => <dd key={name} className="tk-big">{count} × {name}</dd>)}</div>
      </dl>
    </EventTicket>
  </>
}
