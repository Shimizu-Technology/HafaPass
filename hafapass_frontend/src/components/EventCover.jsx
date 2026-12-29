import { useState } from 'react'
import { approvedImageUrl, focalPosition } from '../utils/eventPageDesign'
import { eventTimeZone, formatEventDate } from '../utils/eventTime'

// Covers for events that have no artwork yet: ground, three shapes, and the
// ink or paper that reads on the ground.
const PALETTES = [
  ['#ffb12e', '#c9362e', '#032827', '#fff4dc', '#032827'],
  ['#0b6563', '#ffb12e', '#f5f1e8', '#032827', '#ffffff'],
  ['#c9362e', '#ffd9a0', '#032827', '#ff8a5c', '#ffffff'],
  ['#2a1746', '#ff7a59', '#ffb12e', '#8b5fbf', '#ffffff'],
  ['#9fd8ea', '#0b6563', '#fff8e8', '#c9362e', '#032827'],
  ['#f4b8a0', '#7c2a2a', '#fff4dc', '#0b6563', '#032827'],
]

const wave = (y, height) => `M0 ${y} ${Array.from({ length: 5 }, (_, i) => `q10 ${i % 2 ? height : -height} 20 0 t20 0`).join(' ')} V90 H0Z`
const MOTIFS = [
  // Sun over water
  ([, a, b, c]) => <><circle cx="112" cy="46" r="27" fill={b} /><path d={wave(52, 9)} fill={a} /><path d={wave(66, 8)} fill={c} /></>,
  // Rings
  ([, a, b, c]) => <>{[70, 56, 43, 31, 20, 10].map((r, i) => <circle key={r} cx="118" cy="62" r={r} fill={[a, b, c][i % 3]} />)}</>,
  // Rays from the horizon
  ([, a, b]) => <>{Array.from({ length: 11 }, (_, i) => {
    const point = angle => `${80 + 130 * Math.cos(angle)} ${90 - 130 * Math.sin(angle)}`
    return <path key={i} d={`M80 90 L${point((i * 2 * Math.PI) / 22)} L${point(((i * 2 + 1) * Math.PI) / 22)}Z`} fill={a} />
  })}<circle cx="80" cy="90" r="26" fill={b} /></>,
  // Bars, like a sound meter
  ([, a, b, c]) => <>{[34, 58, 44, 72, 52, 80, 62, 40, 66, 30].map((h, i) => <rect key={i} x={6 + i * 15} y={90 - h} width="11" height={h} rx="2" fill={[a, b, c][i % 3]} />)}</>,
  // Half rounds
  ([, a, b, c]) => <>{Array.from({ length: 15 }, (_, i) => {
    const x = (i % 5) * 32; const y = Math.floor(i / 5) * 30
    return <path key={i} d={(i * 7) % 3 ? `M${x} ${y} h32 a16 16 0 0 1 -32 0Z` : `M${x} ${y + 30} a16 16 0 0 1 32 0Z`} fill={[a, b, c][(i * 5) % 3]} />
  })}</>,
]

function hash(text) {
  let value = 7
  for (const letter of String(text)) value = (value * 31 + letter.charCodeAt(0)) >>> 0
  return value
}

const titleSize = title => (title.length <= 12 ? 'xl' : title.length <= 26 ? 'l' : title.length <= 48 ? 'm' : 's')

/** A cover set from the event's own name, date and kind, in shapes and colors
 *  that stay the same for the same event. The page says all of it in text. */
export function DrawnCover({ event, className = '' }) {
  const value = hash(event.slug || event.id)
  const palette = PALETTES[value % PALETTES.length]
  const title = String(event.title || '')
  const date = formatEventDate(event.starts_at, eventTimeZone(event.timezone), { weekday: 'short', year: undefined })
  return <span aria-hidden="true" data-testid="cover-pattern" className={`ev-cover ev-drawn ${className}`} style={{ background: palette[0], color: palette[4] }}>
    <svg viewBox="0 0 160 90" preserveAspectRatio="xMaxYMid slice">{MOTIFS[Math.floor(value / 7) % MOTIFS.length](palette)}</svg>
    <span className="ev-drawn-in" style={{ background: palette[0] }}>
      <span className="ev-drawn-small">{event.category_label}</span>
      <b className="font-display" data-size={titleSize(title)}>{title}</b>
      <span className="ev-drawn-small">{date}</span>
    </span>
  </span>
}

/** The organizer's artwork, or a drawn cover when there is none (or it fails). */
export default function EventCover({ event, alt = '', eager = false, className = '' }) {
  const [failed, setFailed] = useState(null)
  const src = event.cover_image_url
  if (!approvedImageUrl(src, event.image_asset_host) || failed === src) return <DrawnCover event={event} className={className} />
  return <img src={src} alt={alt} width="1600" height="900" loading={eager ? 'eager' : 'lazy'} decoding="async"
    onError={() => setFailed(src)} className={`ev-cover ${className}`} style={{ objectPosition: focalPosition(event.page_customization) }} />
}
