import { describe, expect, it } from 'vitest'
import {
  buildDirectionsOptions,
  buildDirectionsUrls,
  buildGoogleMapsCheckUrl,
  hasDirections,
  isApplePlatform,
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

  it('builds Google, Apple, and Waze coordinate URLs when coordinates exist', () => {
    const urls = buildDirectionsUrls(pinnedEvent)
    expect(urls.google).toBe('https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543')
    expect(urls.apple).toBe('https://maps.apple.com/?daddr=13.514321,144.806543&q=Tumon%20Bay%20Pavilion')
    expect(urls.waze).toBe('https://waze.com/ul?ll=13.514321,144.806543&navigate=yes')
    expect(urls.copyText).toBe('Tumon Bay Pavilion, 123 Pale San Vitores Rd, Tumon')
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

  it('skips directions for hidden, online, or TBA-only events', () => {
    expect(hasDirections({ venue_name: 'Online' })).toBe(false)
    expect(hasDirections({ venue_name: 'TBA' })).toBe(false)
    expect(hasDirections({ venue_name: 'Secret Loft', venue_address: '123 Main', venue_hidden: true })).toBe(false)
    expect(hasDirections({ venue_name: 'Live Stream', venue_address: '123 Main', is_online: true })).toBe(false)
    expect(buildDirectionsUrls({ venue_name: 'Online' })).toBeNull()
  })

  it('supports venue fallback coordinates and Google Maps check URL', () => {
    const withVenue = {
      venue_name: 'Calvo Field House',
      venue: { latitude: 13.4312, longitude: 144.8001 },
    }
    const urls = buildDirectionsUrls(withVenue)
    expect(urls.google).toBe('https://www.google.com/maps/dir/?api=1&destination=13.4312,144.8001')
    expect(buildGoogleMapsCheckUrl(13.4312, 144.8001)).toBe('https://www.google.com/maps/search/?api=1&query=13.4312,144.8001')
  })
})
