import { guamPhotos } from '../config/photoCredits'

// Decorative photograph behind a section: a tall crop for phones and a wide
// one from 900px. The section supplies the words; the footer credits it.
const WIDE = [1000, 1600, 2400]
const TALL = { 'night-market': 780, 'tumon-sunset': 900 }

export default function GuamPhoto({ photo, priority = false, className }) {
  const { file } = guamPhotos[photo]
  const base = `/images/guam/${file}`
  return (
    <picture className={className}>
      <source media="(min-width: 900px)" srcSet={WIDE.map(width => `${base}-wide-${width}.webp ${width}w`).join(', ')} sizes="100vw" />
      <img src={`${base}-tall-${TALL[file]}.webp`} alt="" loading={priority ? 'eager' : 'lazy'} fetchpriority={priority ? 'high' : undefined} decoding="async" />
    </picture>
  )
}
