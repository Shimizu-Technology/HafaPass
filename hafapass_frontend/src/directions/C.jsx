import { useState } from 'react'
import { ArrowRight } from 'lucide-react'
import { QRCodeSVG } from 'qrcode.react'
import { Link } from 'react-router-dom'
import { SITE, clock, day, part, price, useListing } from './shared'
import './C.css'

export default function DirectionC() {
  const { loading, events, featured } = useListing()
  const [admitted, setAdmitted] = useState(false)
  if (loading) return <div className="dc" style={{ minHeight: '60rem' }} />
  const n = events.length
  return <div className="dc pass-public">
    <section className="dc-hero" data-in={admitted} data-header-band="dark"><div className="dc-wrap dc-grid">
      <div><h1 className="dc-h1 font-display">{admitted ? 'You’re in.' : 'Doors open.'}</h1>
        <p className="dc-lede">{admitted ? 'That is the whole thing. One scan and you are through the door.' : n ? `Tickets for ${n} Guam ${n === 1 ? 'event' : 'events'}, on your phone. Try the door before you buy.` : 'Tickets for Guam events, on your phone. Nothing is on sale right now, but you can still try the door.'}</p>
        <button type="button" onClick={() => setAdmitted(v => !v)} className="btn-primary mt-5 gap-2 text-lg">{admitted ? 'Next in line' : 'Scan this ticket'}</button></div>
      <div className="dc-stage">
        <div className="dc-ph dc-s"><div className="dc-scan"><div>{admitted ? <><strong className="font-display">Admitted</strong><p className="mt-2 text-sm font-bold">Sample guest</p></> : <><i /><p className="mt-4 text-sm font-bold">Point at the ticket</p></>}</div></div></div>
        <div className="dc-ph dc-t"><div className="dc-ticket"><img src={featured?.cover_image_url || '/images/guam/night-market-wide-1000.webp'} alt="" /><QRCodeSVG value={SITE} /><b className="font-display">{featured?.title || 'Sample ticket'}</b><span>Sample</span></div></div>
      </div></div></section>
    <section className="dc-board"><div className="dc-wrap"><h2 className="mb-6 text-5xl font-bold leading-none font-display md:text-7xl">{n ? 'Next through the door' : 'No public events right now'}</h2>
      {events.slice(0, 8).map(e => <Link key={e.id} to={`/events/${e.slug}`} className="dc-row"><div><b className="font-display">{part(e, { day: 'numeric' })}</b><p className="!mt-0 font-bold">{part(e, { month: 'short' })}</p></div><div><h3 className="font-display">{e.title}</h3><p>{day(e, { weekday: 'short', month: 'short' })}, {clock(e)} · {e.venue_name}</p></div><p className="col-start-2 !mt-0 font-bold !text-brand-950 md:col-start-auto md:text-right md:text-xl">{price(e)}</p></Link>)}
      <Link to={n ? '/events' : '/host'} className="mt-6 inline-flex min-h-11 items-center gap-2 text-lg font-bold underline underline-offset-4">{n ? 'See every event' : 'Host the first one'} <ArrowRight className="h-5 w-5" /></Link></div></section>
    <section className="dc-host"><div className="dc-wrap"><h2 className="dc-h1 font-display">Run the door from your pocket.</h2><Link to="/host" className="mt-7 inline-flex min-h-12 items-center gap-2 rounded-xl bg-white px-5 text-lg font-bold text-brand-950">Host an event <ArrowRight className="h-5 w-5" /></Link></div></section>
  </div>
}
