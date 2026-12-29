import { ArrowRight } from 'lucide-react'
import { Link } from 'react-router-dom'
import { clock, day, price, useListing } from './shared'
import './B.css'

const TILT = ['-1.6deg', '1.2deg', '.8deg', '-1.1deg', '1.7deg', '-.7deg']
const Tabs = ({ label }) => <div className="db-tabs" aria-hidden="true">{[0, 1, 2, 3, 4].map(i => <span key={i}>{label}</span>)}</div>

export default function DirectionB() {
  const { loading, events } = useListing()
  if (loading) return <div className="db" style={{ minHeight: '60rem' }} />
  const n = events.length
  return <div className="db pass-public">
    <section className="db-wrap db-hero">
      <h1 className="db-h1 font-display">What’s on, Guam?</h1>
      <div className="db-sub"><p>{n > 1 ? `${n} events on the wall. Pick one, pay on your phone, show your phone at the door.` : n ? 'One on the wall right now. Pay on your phone, show your phone at the door.' : 'Nothing on the wall right now. The next flyer could be yours.'}</p>
        <div className="flex flex-wrap gap-3">{n > 1 && <Link to="/events" className="btn-primary gap-2 text-lg">Search events <ArrowRight className="h-5 w-5" /></Link>}<Link to="/host" className="inline-flex min-h-12 items-center rounded-xl border-2 border-[#032827] px-5 text-lg font-bold">Put yours up</Link></div></div>
    </section>
    <section className="db-wrap db-wall">
      {n === 0 && <Link to="/host" className="db-fly db-blank" style={{ '--r': '-1.5deg' }}><h2 className="font-display">Your event here.</h2><p>Set up tickets, share one link, scan phones at the door. Free events are free.</p><Tabs label="Host it" /></Link>}
      {events.slice(0, 12).map((e, i) => <Link key={e.id} to={`/events/${e.slug}`} className={`db-fly ${n === 1 ? 'db-big' : ''}`} style={{ '--r': TILT[i % 6] }}>
        {e.cover_image_url && <img src={e.cover_image_url} alt="" />}<h2 className="font-display">{e.title}</h2><p>{day(e, { weekday: 'short', month: 'short' })}, {clock(e)}<br />{e.venue_name}</p><Tabs label={price(e)} /></Link>)}
    </section>
    <section className="db-host"><div className="db-wrap"><h2 className="font-display">Put up a flyer that sells tickets.</h2><Link to="/host" className="btn-primary mt-7 gap-2 text-lg">Host an event <ArrowRight className="h-5 w-5" /></Link></div></section>
  </div>
}
