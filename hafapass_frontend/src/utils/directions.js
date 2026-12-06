const NON_PHYSICAL_VENUE_PATTERN = /^(?:online|virtual|remote|livestream|live\s+stream|zoom|tba|tbd|to\s+be\s+announced|secret\s+location)$/i

export function isApplePlatform(nav = typeof navigator === 'undefined' ? undefined : navigator) {
  const userAgent = nav?.userAgent || ''
  const platform = nav?.userAgentData?.platform || ''
  if (/Android/i.test(userAgent)) return false
  if (/iPhone|iPad|iPod|Macintosh/.test(userAgent)) return true
  if (userAgent) return false
  return /^(?:macOS|iOS)$/i.test(platform)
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
  const rawLat = location.effective_latitude ?? location.latitude ?? location.venue?.latitude
  const rawLng = location.effective_longitude ?? location.longitude ?? location.venue?.longitude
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
  if (location.venue_hidden || location.venueHidden || location.is_online || location.isOnline || location.online) {
    return false
  }
  if (normalizeCoordinates(location)) return true
  const { name, address, city } = extractVenueFields(location)
  if (address || city) return true
  if (!name || NON_PHYSICAL_VENUE_PATTERN.test(name)) return false
  return true
}

export function buildDirectionsUrls(location) {
  if (!hasDirections(location)) return null
  const coords = normalizeCoordinates(location)
  const { name } = extractVenueFields(location)
  const query = formatVenueAddress(location)
  const copyText = query || coords?.display || ''

  const google = coords
    ? `https://www.google.com/maps/dir/?api=1&destination=${coords.formatted}`
    : `https://www.google.com/maps/dir/?api=1&destination=${encodeURIComponent(query)}`

  const apple = coords
    ? `https://maps.apple.com/?daddr=${coords.formatted}${name ? `&q=${encodeURIComponent(name)}` : ''}`
    : `https://maps.apple.com/?q=${encodeURIComponent(query)}`

  const waze = coords
    ? `https://waze.com/ul?ll=${coords.formatted}&navigate=yes`
    : `https://waze.com/ul?q=${encodeURIComponent(query)}`

  return { google, apple, waze, copyText, coords }
}

export function buildDirectionsOptions(location, nav = typeof navigator === 'undefined' ? undefined : navigator) {
  const urls = buildDirectionsUrls(location)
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
