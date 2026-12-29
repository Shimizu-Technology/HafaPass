import { getServerNow } from './serverClock'

const NOT_HELD = ['cancelled', 'archived']
const time = value => {
  const at = Date.parse(value)
  return Number.isFinite(at) ? at : null
}

/** When this one night is over, whatever passes are sold on its page: its own
 *  end, or four hours after the start when none is given. Null when unknown. */
export function ownEnd(event) {
  const start = time(event?.starts_at)
  return time(event?.ends_at) ?? (start === null ? null : start + 4 * 3600000)
}

/** When the door stops admitting to this one night: its own end, or twelve
 *  hours after the start when none is given (Event#admit_now_window). Tickets
 *  go by this, so one the door still takes is never called past. */
export function doorCloses(event) {
  const start = time(event?.starts_at)
  return time(event?.ends_at) ?? (start === null ? null : start + 12 * 3600000)
}

/** When an event is really over, the way the API works it out: a pass runs
 *  until its last night that is still on, whatever the pass's own page says.
 *  With no end time given, four hours after the start. Null when unknown. */
export function eventEnd(event) {
  const start = time(event?.starts_at)
  const own = ownEnd(event)
  const types = event?.ticket_types || []
  const passes = types.filter(type => type.is_pass)
  const nights = passes.flatMap(pass => pass.included_events || [])
  if (!nights.length) return own
  const passOnly = passes.length === types.length
  const ends = nights.filter(night => !NOT_HELD.includes(night.status)).map(night => time(night.ends_at) ?? time(night.starts_at)).filter(at => at !== null)
  if (!ends.length) return passOnly ? start ?? own : own
  return Math.max(...ends, (passOnly ? start : own) ?? -Infinity)
}

export function hasEnded(event, now = getServerNow()) {
  if (event?.status === 'completed') return true
  const end = eventEnd(event)
  return end !== null && end <= now
}
