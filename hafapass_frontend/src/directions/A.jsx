import { ArrowRight } from 'lucide-react'
import { Link } from 'react-router-dom'
import TearTicket from '../components/TearTicket'
import EventAlertsSignup from '../components/EventAlertsSignup'
import { SITE, COLORS, clock, day, part, price, useListing } from './shared'
import './A.css'

const LABELS = { sample: 'Sample', wait: 'Your ticket lands here', valid: 'Valid', tear: 'Tear here', stubNote: 'Go on,\nit’s a sample', tearLabel: 'Tear the sample ticket', done: 'The sample ticket is on the phone, with its QR code.', again: 'Tear it again' }

function Card({ event }) {
  const [bg, ink] = COLORS[event.category] || COLORS.other
  return <Link to={`/events/${event.slug}`} className="da-card">
    <div className="da-card-art">{event.cover_image_url
      ? <img src={event.cover_image_url} alt="" loading="lazy" width="1120" height="630" />
      : <div aria-hidden="true" className="da-noart font-display" style={{ background: bg, color: ink }}><span>{event.title}</span></div>}</div>
    <div className="da-card-body">
      <div className="da-date"><span>{part(event, { weekday: 'short' })}</span><b className="font-display tabular-nums">{part(event, { day: 'numeric' })}</b><span>{part(event, { month: 'short' })}</span></div>
      <div className="min-w-0"><h3 className="font-display">{event.title}</h3><p>{clock(event)} · {event.venue_name}</p><p><b>{price(event)}</b></p></div>
    </div>
  </Link>
}

export default function DirectionA() {
  const { loading, events, featured, config } = useListing()
  if (loading) return <div className="da" style={{ minHeight: '60rem' }} />
  const count = events.length
  const one = count === 1 ? events[0] : null
  const show = featured
  return <div className="da pass-public">
    <section className="da-hero" data-header-band="dark">
      <picture className="da-photo"><source media="(min-width: 900px)" srcSet="/images/guam/night-market-wide-1600.webp 1600w, /images/guam/night-market-wide-2400.webp 2400w" /><img src="/images/guam/night-market-tall-780.webp" alt="" /></picture>
      <div className="da-wrap da-hero-grid">
        <div>
          {one && <p className="mb-3 text-base font-bold text-[#ffb12e]">On sale now</p>}
          <h1 className="da-h1 font-display">{one ? one.title : <>Get your ticket. Walk right in.</>}</h1>
          <p className="da-lede">{one
            ? <>{one.short_description} {day(one, { weekday: 'long', month: 'long' })}, {clock(one)}, {one.venue_name}.</>
            : count ? <>{count} events on sale around Guam. Pay on your phone, then show your phone at the door.</>
              : <>Tickets for Guam events, on your phone. No public events are on sale right now, so go ahead and tear this sample.</>}</p>
          <div className="da-actions">
            {one ? <Link to={`/events/${one.slug}`} className="btn-primary gap-2 text-lg">Get tickets <ArrowRight className="h-5 w-5" /></Link>
              : count ? <a href="#on-sale" className="btn-primary gap-2 text-lg">See what’s on <ArrowRight className="h-5 w-5" /></a>
                : <a href="#alerts" className="btn-primary gap-2 text-lg">Tell me what’s next</a>}
            {one ? <span className="text-lg font-bold">{price(one)}</span> : <Link to="/host" className="da-link">Sell tickets</Link>}
          </div>
        </div>
        <TearTicket art={show?.cover_image_url || '/images/guam/night-market-wide-1000.webp'} title={show ? show.title : 'Your night out'}
          date={show ? day(show, { weekday: 'short', month: 'short' }) : 'Tonight'} time={show ? clock(show) : '7:00 PM'} place={show ? show.venue_name : 'Guam'}
          ticketType={show ? show.ticket_types[0].name : 'General admission'} qrValue={SITE} labels={LABELS} />
      </div>
    </section>

    {count > 1 && <section id="on-sale" className="da-sec"><div className="da-wrap">
      <div className="mb-6 flex items-end justify-between gap-4"><h2 className="da-h2 font-display">Next on Guam</h2><Link to="/events" className="da-link shrink-0">All {count} events</Link></div>
      <div className="da-rail">{events.slice(0, 9).map(event => <Card key={event.id} event={event} />)}</div>
    </div></section>}

    <section id="alerts" className={count > 1 ? 'hidden' : 'da-sec !pb-4 !pt-8'}><div className="da-wrap">
      {!count && <h2 className="da-h2 font-display max-w-3xl">Be the first to hear when tickets go on sale.</h2>}
      <EventAlertsSignup source="home" ticketStock />
    </div></section>

    <section className="da-dark da-sec"><div className="da-wrap">
      <h2 className="da-h2 font-display max-w-3xl">Three screens between you and the door.</h2>
      <div className="da-shots">
        {[['event', 'Pick', 'The price you see is the price you pay, fee included.'], ['ticket', 'Keep', 'Your ticket arrives by email. No account needed.'], ['door', 'Show', 'Door staff scan it from your phone and you’re in.']].map(([name, title, body]) => <div key={name} className="da-shot">
          <div className="da-shot-img"><img src={`/_directions/${name}.png`} alt={`HåfaPass ${name} screen with a sample event`} loading="lazy" /></div>
          <h3 className="font-display">{title}</h3><p>{body}</p></div>)}
      </div>
      <p className="mt-8 text-sm text-[#c8fff5]">Real HåfaPass screens with a sample event.</p>
    </div></section>

    <section className="da-host"><picture><source media="(min-width: 900px)" srcSet="/images/guam/tumon-sunset-2400.webp" /><img src="/images/guam/tumon-sunset-tall-900.webp" alt="" loading="lazy" /></picture>
      <div className="da-wrap da-host-in">
        <h2 className="da-h1 font-display max-w-4xl">You bring the crowd. We’ll do the tickets.</h2>
        <div><p className="da-fee">{(config.service_fee_percent ?? 5)}% + $1.00 per paid ticket. Free events are free.</p>
          <div className="da-actions"><Link to="/host" className="btn-primary gap-2 text-lg">Host an event <ArrowRight className="h-5 w-5" /></Link></div></div>
      </div></section>
  </div>
}
