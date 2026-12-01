import { useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Plus, X } from 'lucide-react'
import { defaultAdmitsAtDoor, normalizeLocationEntries } from '../../utils/cashTender'

const MAX_LOCATIONS = 20

export default function SalesLocationsSettings({ locations, onChange, disabled = false }) {
  const { t } = useTranslation()
  const [draft, setDraft] = useState('')
  const items = normalizeLocationEntries(locations)

  const addLocation = () => {
    const cleaned = draft.trim().replace(/\s+/g, ' ')
    if (!cleaned || items.length >= MAX_LOCATIONS) return
    if (items.some(existing => existing.name.toLowerCase() === cleaned.toLowerCase())) {
      setDraft('')
      return
    }
    onChange([...items, { name: cleaned, admits_at_door: defaultAdmitsAtDoor(cleaned) }])
    setDraft('')
  }

  const toggleAdmitsAtDoor = targetName => {
    onChange(items.map(item => (
      item.name === targetName ? { ...item, admits_at_door: !item.admits_at_door } : item
    )))
  }

  const removeLocation = targetName => {
    const next = items.filter(item => item.name !== targetName)
    onChange(next.length > 0 ? next : [{ name: 'Door', admits_at_door: true }])
  }

  return (
    <div className="rounded-xl border border-neutral-200 bg-neutral-50/70 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">
        {t('boxOfficeCashTable.locationsSettingsTitle')}
      </h3>
      <p className="mt-1 text-xs text-neutral-600">
        {t('boxOfficeCashTable.locationsSettingsHelp')}
      </p>

      <ul className="mt-3 space-y-2">
        {items.map(item => (
          <li
            key={item.name}
            className="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-neutral-200 bg-white px-3 py-2"
          >
            <span className="text-sm font-medium text-neutral-900 break-words [overflow-wrap:anywhere]">
              {item.name}
            </span>
            <div className="flex items-center gap-3">
              <label className="inline-flex min-h-9 cursor-pointer items-center gap-1.5 text-xs font-medium text-neutral-700">
                <input
                  type="checkbox"
                  checked={item.admits_at_door}
                  disabled={disabled}
                  onChange={() => toggleAdmitsAtDoor(item.name)}
                  aria-label={t('boxOfficeCashTable.locationAdmitsAtDoor', { location: item.name })}
                  className="h-4 w-4 rounded border-neutral-300 text-brand-600 focus:ring-brand-500"
                />
                <span>{t('boxOfficeCashTable.admitsAtDoorLabel')}</span>
              </label>
              {items.length > 1 && (
                <button
                  type="button"
                  disabled={disabled}
                  onClick={() => removeLocation(item.name)}
                  aria-label={t('boxOfficeCashTable.removeLocation', { location: item.name })}
                  className="rounded-full p-1 text-neutral-500 hover:bg-neutral-100 hover:text-neutral-900 disabled:opacity-40"
                >
                  <X aria-hidden="true" className="h-4 w-4" />
                </button>
              )}
            </div>
          </li>
        ))}
      </ul>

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
