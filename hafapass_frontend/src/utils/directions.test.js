import { describe, expect, it } from 'vitest'
import {
  buildDirectionsOptions,
  buildDirectionsUrls,
  buildGoogleMapsCheckUrl,
  getMapPreview,
  hasDirections,
  isApplePlatform,
  normalizeCoordinates,
  normalizeGoogleMapsLocale,
  resolveMapPreviewUrl,
} from './directions'

describe('directions utilities', () => {
  const pinnedEvent = {
    venue_name: 'Tumon Bay Pavilion',
    venue_address: '123 Pale San Vitores Rd, Tumon',
    venue_city: 'Tumon',
    latitude: 13.514321,
    longitude: 144.806543,
  }

  const addressOnlyEvent = {
    venue_name: 'Tumon Bay Pavilion',
    venue_address: '123 Pale San Vitores Rd, Tumon',
    venue_city: 'Tumon',
  }

  it('builds Google, Apple (pin-preserving daddr without q), and Waze coordinate URLs when coordinates exist', () => {
    const urls = buildDirectionsUrls(pinnedEvent)
    expect(urls.google).toBe('https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543')
    expect(urls.apple).toBe('https://maps.apple.com/?daddr=13.514321,144.806543')
    expect(urls.waze).toBe('https://waze.com/ul?ll=13.514321,144.806543&navigate=yes')
    expect(urls.copyText).toBe('Tumon Bay Pavilion, 123 Pale San Vitores Rd, Tumon')
  })

  it('appends buyer locale as hl= on Google Maps URLs', () => {
    expect(normalizeGoogleMapsLocale('ja')).toBe('ja')
    expect(normalizeGoogleMapsLocale('zh-Hant')).toBe('zh-TW')
    expect(normalizeGoogleMapsLocale('zh')).toBe('zh-CN')
    expect(normalizeGoogleMapsLocale('fil')).toBe('tl')
    expect(normalizeGoogleMapsLocale('en-US')).toBe('en')

    const jaUrls = buildDirectionsUrls(pinnedEvent, { locale: 'ja' })
    expect(jaUrls.google).toBe('https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=ja')
    const zhHantUrls = buildDirectionsUrls(addressOnlyEvent, { locale: 'zh-Hant' })
    expect(zhHantUrls.google).toContain('&hl=zh-TW')
  })

  it('falls back to encoded name and address without duplicating the village', () => {
    const urls = buildDirectionsUrls(addressOnlyEvent)
    const encoded = encodeURIComponent('Tumon Bay Pavilion, 123 Pale San Vitores Rd, Tumon')
    expect(urls.google).toBe(`https://www.google.com/maps/dir/?api=1&destination=${encoded}`)
    expect(urls.apple).toBe(`https://maps.apple.com/?q=${encoded}`)
    expect(urls.waze).toBe(`https://waze.com/ul?q=${encoded}`)
  })

  it('orders Apple Maps first on Apple platforms and Google Maps first elsewhere', () => {
    const iphone = { userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)' }
    const mac = { userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)' }
    const android = { userAgent: 'Mozilla/5.0 (Linux; Android 15; Pixel 8)' }
    const windows = { userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' }

    expect(isApplePlatform(iphone)).toBe(true)
    expect(isApplePlatform(mac)).toBe(true)
    expect(isApplePlatform(android)).toBe(false)
    expect(isApplePlatform(windows)).toBe(false)

    expect(buildDirectionsOptions(pinnedEvent, iphone).map(o => o.id)).toEqual(['apple', 'google', 'waze'])
    expect(buildDirectionsOptions(pinnedEvent, mac).map(o => o.id)).toEqual(['apple', 'google', 'waze'])
    expect(buildDirectionsOptions(pinnedEvent, android).map(o => o.id)).toEqual(['google', 'apple', 'waze'])
    expect(buildDirectionsOptions(pinnedEvent, windows).map(o => o.id)).toEqual(['google', 'apple', 'waze'])
  })

  it('skips directions for online, TBA, or secret-location events even if coordinates or address are attached', () => {
    expect(hasDirections({ venue_name: 'Online' })).toBe(false)
    expect(hasDirections({ venue_name: 'TBA' })).toBe(false)
    expect(hasDirections({ venue_name: 'TBA', venue_address: '123 Main', latitude: 13.5, longitude: 144.8 })).toBe(false)
    expect(hasDirections({ venue_name: 'Secret location', venue_address: '123 Main', latitude: 13.5, longitude: 144.8 })).toBe(false)
    expect(hasDirections({ venue_name: 'Custom Event', venue_address: 'TBA', latitude: 13.5, longitude: 144.8 })).toBe(false)
    expect(buildDirectionsUrls({ venue_name: 'TBA', latitude: 13.5, longitude: 144.8 })).toBeNull()
  })

  it('never falls back to nested raw venue coordinates and builds Google Maps check URLs', () => {
    const withNestedVenueOnly = {
      venue_name: 'Calvo Field House',
      venue: { latitude: 13.4312, longitude: 144.8001 },
    }
    expect(normalizeCoordinates(withNestedVenueOnly)).toBeNull()
    const urls = buildDirectionsUrls(withNestedVenueOnly)
    expect(urls.google).toBe('https://www.google.com/maps/dir/?api=1&destination=Calvo%20Field%20House')
    expect(buildGoogleMapsCheckUrl(13.4312, 144.8001)).toBe('https://www.google.com/maps/search/?api=1&query=13.4312,144.8001')
  })

  it('resolves first-party map preview URLs and rejects third-party or withheld locations', () => {
    const apiBase = 'https://hafapass-api.onrender.com/api/v1'
    expect(resolveMapPreviewUrl('/api/v1/events/reef-night/map_preview?v=0123456789abcdef', apiBase))
      .toBe('https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=0123456789abcdef')
    expect(resolveMapPreviewUrl('https://maps.geoapify.com/v1/staticmap?apiKey=secret', apiBase)).toBeNull()
    expect(resolveMapPreviewUrl('//maps.geoapify.com/api/v1/events/reef-night/map_preview', apiBase)).toBeNull()
    expect(resolveMapPreviewUrl('/api/v1/orders/1', apiBase)).toBeNull()

    expect(getMapPreview({
      ...pinnedEvent,
      map_preview: { url: '/api/v1/events/reef-night/map_preview?v=0123456789abcdef', width: 1200, height: 600 },
    }, apiBase)).toEqual({
      url: 'https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=0123456789abcdef',
      width: 1200,
      height: 600,
    })

    expect(getMapPreview({
      venue_name: 'TBA',
      latitude: 13.514321,
      longitude: 144.806543,
      map_preview: { url: '/api/v1/events/reef-night/map_preview?v=0123456789abcdef', width: 1200, height: 600 },
    }, apiBase)).toBeNull()
  })
})
