import { useState } from 'react'
import { ExternalLink, Loader2, MapPin, X } from 'lucide-react'
import apiClient from '../api/client'
import { buildGoogleMapsCheckUrl, normalizeCoordinates } from '../utils/directions'

export default function MapLocationField({
  id = 'map_location',
  latitude,
  longitude,
  inheritedLatitude = null,
  inheritedLongitude = null,
  onChange,
  disabled = false,
  requestConfig,
}) {
  const [input, setInput] = useState('')
  const [parsing, setParsing] = useState(false)
  const [error, setError] = useState(null)

  const ownCoords = normalizeCoordinates({ latitude, longitude })
  const inheritedCoords = !ownCoords ? normalizeCoordinates({ latitude: inheritedLatitude, longitude: inheritedLongitude }) : null
  const activeCoords = ownCoords || inheritedCoords
  const checkUrl = activeCoords ? buildGoogleMapsCheckUrl(activeCoords.lat, activeCoords.lng) : null

  const parseInput = async () => {
    const trimmed = input.trim()
    if (!trimmed || parsing || disabled) return
    setParsing(true)
    setError(null)
    try {
      const response = await apiClient.post('/map_locations/parse', { input: trimmed }, requestConfig)
      onChange({ latitude: response.data.latitude, longitude: response.data.longitude })
      setInput('')
    } catch (err) {
      setError(err.response?.data?.error || 'Could not parse that map location. Paste a Google Maps or Apple Maps link, or latitude, longitude.')
    } finally {
      setParsing(false)
    }
  }

  return (
    <div>
      <label htmlFor={id} className="block text-sm font-medium text-neutral-700 mb-1">
        Map location
      </label>
      <div className="flex flex-col gap-2 sm:flex-row">
        <input
          id={id}
          type="text"
          value={input}
          onChange={(e) => { setInput(e.target.value); if (error) setError(null) }}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && input.trim()) {
              e.preventDefault()
              parseInput()
            }
          }}
          className={`input flex-1 ${error ? 'input-error' : ''}`}
          placeholder="Paste a Google Maps or Apple Maps link, or 13.5143, 144.8065"
          aria-invalid={Boolean(error)}
          aria-describedby={`${id}-help${error ? ` ${id}-error` : ''}`}
          disabled={disabled || parsing}
        />
        <button
          type="button"
          onClick={parseInput}
          disabled={disabled || parsing || !input.trim()}
          className="btn-secondary min-h-11 shrink-0 whitespace-nowrap disabled:opacity-50"
        >
          {parsing ? (
            <span className="inline-flex items-center gap-1.5">
              <Loader2 aria-hidden="true" className="h-4 w-4 animate-spin" />
              Checking…
            </span>
          ) : 'Set pin'}
        </button>
      </div>
      <p id={`${id}-help`} className="mt-1 text-xs text-neutral-500">
        Optional precise pin for Guam venues. Paste a Google Maps, Apple Maps, or maps.app.goo.gl link, or latitude, longitude.
      </p>
      {error && (
        <p id={`${id}-error`} role="alert" className="mt-1.5 text-sm text-red-600">
          {error}
        </p>
      )}
      {activeCoords && (
        <div className="mt-2 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-brand-200 bg-brand-50/60 px-3.5 py-2.5 text-sm">
          <div className="min-w-0">
            <p className="flex items-center gap-1.5 font-medium text-neutral-900 tabular-nums">
              <MapPin aria-hidden="true" className="h-4 w-4 shrink-0 text-brand-700" />
              <span>
                {ownCoords ? 'Pinned at' : 'Using venue pin:'} {activeCoords.display}
              </span>
            </p>
            {checkUrl && (
              <a
                href={checkUrl}
                target="_blank"
                rel="noopener noreferrer"
                className="mt-1 inline-flex min-h-11 items-center gap-1 text-xs font-semibold text-brand-800 underline underline-offset-2 hover:text-brand-950"
              >
                <span>Open in Google Maps to check</span>
                <ExternalLink aria-hidden="true" className="h-3.5 w-3.5" />
              </a>
            )}
          </div>
          {ownCoords && (
            <button
              type="button"
              onClick={() => onChange({ latitude: null, longitude: null })}
              disabled={disabled || parsing}
              className="inline-flex min-h-11 items-center gap-1 rounded-lg px-2.5 text-xs font-semibold text-neutral-700 hover:bg-white hover:text-red-700"
            >
              <X aria-hidden="true" className="h-3.5 w-3.5" />
              Clear pin
            </button>
          )}
        </div>
      )}
    </div>
  )
}
