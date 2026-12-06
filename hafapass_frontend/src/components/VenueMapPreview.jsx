import { useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Navigation } from 'lucide-react'
import apiClient from '../api/client'
import { extractVenueFields, getMapPreview } from '../utils/directions'

export default function VenueMapPreview({
  event,
  expanded = false,
  onOpenDirections,
  className = '',
}) {
  const { t } = useTranslation()
  const [failedUrl, setFailedUrl] = useState(null)
  const buttonRef = useRef(null)

  const preview = getMapPreview(event, apiClient?.defaults?.baseURL)
  if (!preview) return null

  const { name, address } = extractVenueFields(event)
  const venueLabel = name || address
  const altText = venueLabel
    ? t('directions.mapPreviewAlt', { venue: venueLabel })
    : t('directions.mapPreviewAltGeneric')

  if (failedUrl === preview.url) {
    return (
      <div className={className}>
        <div
          aria-hidden="true"
          data-testid="venue-map-preview-placeholder"
          className="aspect-[2/1] w-full rounded-xl border border-neutral-200 bg-neutral-100"
        />
      </div>
    )
  }

  return (
    <div className={className}>
      <button
        ref={buttonRef}
        type="button"
        aria-haspopup="dialog"
        aria-expanded={Boolean(expanded)}
        onClick={() => onOpenDirections?.(buttonRef.current)}
        className="group relative block min-h-11 w-full cursor-pointer overflow-hidden rounded-xl border border-neutral-200 bg-neutral-100 text-left transition-colors hover:border-brand-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2"
      >
        <img
          src={preview.url}
          alt={altText}
          width={preview.width}
          height={preview.height}
          loading="lazy"
          decoding="async"
          onError={() => setFailedUrl(preview.url)}
          className="block aspect-[2/1] h-auto w-full"
        />
        <span
          aria-hidden="true"
          className="pointer-events-none absolute right-2.5 top-2.5 inline-flex items-center gap-1.5 rounded-full bg-white/95 px-2.5 py-1 text-xs font-semibold text-neutral-900 shadow-sm ring-1 ring-black/10 transition-colors group-hover:bg-brand-50 group-hover:text-brand-900"
        >
          <Navigation className="h-3.5 w-3.5 text-brand-700" />
          <span>{t('directions.mapPreviewBadge')}</span>
        </span>
      </button>
      <p className="mt-1 text-right text-xs text-neutral-500">
        {t('directions.mapPreviewAttribution')}
      </p>
    </div>
  )
}
