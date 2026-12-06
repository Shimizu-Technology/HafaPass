const NON_PHYSICAL_VENUE_PATTERN = /^(?:online|virtual|remote|livestream|live\s+stream|zoom|tba|tbd|to\s+be\s+announced|secret\s+location)$/i

export function isApplePlatform(nav = typeof navigator === 'undefined' ? undefined : navigator) {
  const userAgent = nav?.userAgent || ''
  const platform = nav?.userAgentData?.platform || ''
  if (/Android/i.test(userAgent)) return false
  if (/iPhone|iPad|iPod|Macintosh/.test(userAgent)) return true
  if (userAgent) return false
  return /^(?:macOS|iOS)$/i.test(platform)
}

export function normalizeGoogleMapsLocale(locale) {
  if (!locale || typeof locale !== 'string') return null
  const normalized = locale.trim().replace(/_/g, '-')
  if (!/^[a-z]{2,3}(?:-[a-z0-9]{2,8})*$/i.test(normalized)) return null
  const parts = normalized.toLowerCase().split('-')
  const primary = parts[0]
  if (primary === 'zh') {
    if (parts.includes('hant') || parts.includes('tw') || parts.includes('hk') || parts.includes('mo')) {
      return 'zh-TW'
    }
    return 'zh-CN'
  }
  if (primary === 'fil') return 'tl'
  return primary
}

function formatCoord(value) {
  if (value === null || value === undefined || value === '') return null
  const num = Number(value)
  if (!Number.isFinite(num)) return null
  const rounded = Number(num.toFixed(6))
  return Object.is(rounded, -0) ? '0' : String(rounded)
}

export function normalizeCoordinates(location) {
  if (!location) return null
  // Use only the server's effective top-level coordinates; never fall back to raw venue coordinates.
  const rawLat = location.effective_latitude ?? location.latitude
  const rawLng = location.effective_longitude ?? location.longitude
  if (rawLat === null || rawLat === undefined || rawLat === '' || rawLng === null || rawLng === undefined || rawLng === '') {
    return null
  }
  const lat = Number(rawLat)
  const lng = Number(rawLng)
  if (!Number.isFinite(lat) || !Number.isFinite(lng)) return null
  if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return null
  const latText = formatCoord(lat)
  const lngText = formatCoord(lng)
  return {
    lat: Number(latText),
    lng: Number(lngText),
    formatted: `${latText},${lngText}`,
    display: `${latText}, ${lngText}`,
  }
}

export function extractVenueFields(location) {
  if (!location) return { name: '', address: '', city: '' }
  const name = String(location.venue_name ?? location.venueName ?? location.name ?? '').trim()
  const address = String(location.venue_address ?? location.venueAddress ?? location.address ?? '').trim()
  const city = String(location.venue_city ?? location.venueCity ?? location.village ?? '').trim()
  return { name, address, city }
}

export function formatVenueAddress(location) {
  const { name, address, city } = extractVenueFields(location)
  const dedupedCity = city && address.toLowerCase().includes(city.toLowerCase()) ? '' : city
  return [name, address, dedupedCity].filter(Boolean).join(', ')
}

export function hasDirections(location) {
  if (!location) return false
  const { name, address, city } = extractVenueFields(location)
  // Check non-physical/withheld venue names before coordinates or address so TBA/Online
  // events never expose directions even if stale fields or coordinates were attached.
  if (name && NON_PHYSICAL_VENUE_PATTERN.test(name)) return false
  if (address && NON_PHYSICAL_VENUE_PATTERN.test(address)) return false
  if (normalizeCoordinates(location)) return true
  if (address || city) return true
  return Boolean(name)
}

export function buildDirectionsUrls(location, { locale } = {}) {
  if (!hasDirections(location)) return null
  const coords = normalizeCoordinates(location)
  const query = formatVenueAddress(location)
  const copyText = query || coords?.display || ''
  const hl = normalizeGoogleMapsLocale(locale)
  const hlParam = hl ? `&hl=${encodeURIComponent(hl)}` : ''

  const google = coords
    ? `https://www.google.com/maps/dir/?api=1&destination=${coords.formatted}${hlParam}`
    : `https://www.google.com/maps/dir/?api=1&destination=${encodeURIComponent(query)}${hlParam}`

  // When coordinates exist, use daddr=<lat,lng> without q= so Apple Maps routes directly
  // to the exact pin rather than overriding coordinates with a text search.
  const apple = coords
    ? `https://maps.apple.com/?daddr=${coords.formatted}`
    : `https://maps.apple.com/?q=${encodeURIComponent(query)}`

  const waze = coords
    ? `https://waze.com/ul?ll=${coords.formatted}&navigate=yes`
    : `https://waze.com/ul?q=${encodeURIComponent(query)}`

  return { google, apple, waze, copyText, coords }
}

export function buildDirectionsOptions(location, nav = typeof navigator === 'undefined' ? undefined : navigator, options = {}) {
  const urls = buildDirectionsUrls(location, options)
  if (!urls) return []
  const google = { id: 'google', labelKey: 'directions.googleMaps', href: urls.google }
  const apple = { id: 'apple', labelKey: 'directions.appleMaps', href: urls.apple }
  const waze = { id: 'waze', labelKey: 'directions.waze', href: urls.waze }
  return isApplePlatform(nav) ? [apple, google, waze] : [google, apple, waze]
}

export function buildGoogleMapsCheckUrl(latitude, longitude) {
  const coords = normalizeCoordinates({ latitude, longitude })
  if (!coords) return null
  return `https://www.google.com/maps/search/?api=1&query=${coords.formatted}`
}
