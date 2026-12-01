import { useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Plus, X } from 'lucide-react'
import { normalizeLocations } from '../../utils/cashTender'

const MAX_LOCATIONS = 20

export default function SalesLocationsSettings({ locations, onChange, disabled = false }) {
  const { t } = useTranslation()
  const [draft, setDraft] = useState('')
  const items = normalizeLocations(locations)

  const addLocation = () => {
    const cleaned = draft.trim().replace(/\s+/g, ' ')
    if (!cleaned || items.length >= MAX_LOCATIONS) return
    if (items.some(existing => existing.toLowerCase() === cleaned.toLowerCase())) {
      setDraft('')
      return
    }
    onChange([...items, cleaned])
    setDraft('')
  }

  const removeLocation = target => {
    const next = items.filter(loc => loc !== target)
    onChange(next.length > 0 ? next : ['Door'])
  }

  return (
    <div className="rounded-xl border border-neutral-200 bg-neutral-50/70 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">
        {t('boxOfficeCashTable.locationsSettingsTitle')}
      </h3>
      <p className="mt-1 text-xs text-neutral-600">
        {t('boxOfficeCashTable.locationsSettingsHelp')}
      </p>

      <div className="mt-3 flex flex-wrap gap-2">
        {items.map(loc => (
          <span
            key={loc}
            className="inline-flex items-center gap-1.5 rounded-full border border-neutral-300 bg-white px-3 py-1 text-sm font-medium text-neutral-800"
          >
            {loc}
            {items.length > 1 && (
              <button
                type="button"
                disabled={disabled}
                onClick={() => removeLocation(loc)}
                aria-label={t('boxOfficeCashTable.removeLocation', { location: loc })}
                className="rounded-full p-0.5 text-neutral-500 hover:bg-neutral-100 hover:text-neutral-900 disabled:opacity-40"
              >
                <X aria-hidden="true" className="h-3.5 w-3.5" />
              </button>
            )}
          </span>
        ))}
      </div>

      <div className="mt-3 flex gap-2">
        <input
          type="text"
          value={draft}
          onChange={e => setDraft(e.target.value)}
          onKeyDown={e => {
            if (e.key === 'Enter') {
              e.preventDefault()
              addLocation()
            }
          }}
          maxLength={60}
          disabled={disabled || items.length >= MAX_LOCATIONS}
          placeholder={t('boxOfficeCashTable.addLocationPlaceholder')}
          aria-label={t('boxOfficeCashTable.locationsSettingsTitle')}
          className="input min-h-11 flex-1 text-sm"
        />
        <button
          type="button"
          onClick={addLocation}
          disabled={disabled || !draft.trim() || items.length >= MAX_LOCATIONS}
          className="btn-secondary min-h-11 shrink-0 gap-1.5 !px-4 text-sm"
        >
          <Plus aria-hidden="true" className="h-4 w-4" />
          {t('boxOfficeCashTable.addLocation')}
        </button>
      </div>
    </div>
  )
}
