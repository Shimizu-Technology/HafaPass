import EventCard from './EventCard'

/** Events as a rack of tickets. A single event gets one long ticket instead. */
export default function EventRack({ events, ...list }) {
  if (events.length === 1) return <EventCard event={events[0]} size="feature" eager />
  return <ul role="list" {...list} className="ev-grid ev-list">
    {events.map((event, index) => <li key={event.id}><EventCard event={event} eager={index < 2} /></li>)}
  </ul>
}

export function RackLoading({ label, count = 3 }) {
  return <div role="status" aria-label={label}>
    <div aria-hidden="true" className="ev-grid ev-list">{Array.from({ length: count }, (_, index) => <div key={index} className="ev-skeleton animate-pulse motion-reduce:animate-none" />)}</div>
  </div>
}
