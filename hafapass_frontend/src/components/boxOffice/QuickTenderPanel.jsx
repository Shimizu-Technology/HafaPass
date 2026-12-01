import { useTranslation } from 'react-i18next'
import { formatMoneyCents } from '../../utils/money'
import { TENDER_PRESETS, calculateTender, parseDollarInput } from '../../utils/cashTender'

/**
 * Quick tender calculator for cash table sales.
 * Never mutates order money totals; purely helps staff compute change due.
 */
export default function QuickTenderPanel({
  totalCents,
  tenderMode,
  tenderCents,
  customInput,
  disabled,
  onSelectExact,
  onSelectPreset,
  onCustomChange,
  onClear,
}) {
  const { t } = useTranslation()
  if (totalCents <= 0) return null

  const effectiveTenderCents = tenderMode === 'exact'
    ? totalCents
    : tenderMode === 'preset'
      ? tenderCents
      : tenderMode === 'custom'
        ? parseDollarInput(customInput)
        : null

  const invalidCustom = tenderMode === 'custom' && customInput.trim() !== '' && Number.isNaN(effectiveTenderCents)
  const result = calculateTender({
    totalCents,
    tenderedCents: invalidCustom ? null : effectiveTenderCents,
  })

  return (
    <fieldset className="mt-5 rounded-xl border border-neutral-200 bg-neutral-50 p-4" disabled={disabled}>
      <div className="flex items-center justify-between gap-2">
        <legend className="text-sm font-semibold text-neutral-900">
          {t('boxOfficeCashTable.tenderTitle')}
        </legend>
        {tenderMode !== 'none' && (
          <button
            type="button"
            onClick={onClear}
            className="min-h-11 px-2 text-xs font-semibold text-neutral-600 underline underline-offset-2 hover:text-neutral-900"
          >
            {t('boxOfficeCashTable.clearTender')}
          </button>
        )}
      </div>

      <div className="mt-3 grid grid-cols-2 gap-2 sm:grid-cols-4" role="group" aria-label={t('boxOfficeCashTable.tenderTitle')}>
        <button
          type="button"
          aria-pressed={tenderMode === 'exact'}
          onClick={onSelectExact}
          className={`min-h-12 rounded-xl border-2 px-3 py-2 text-base font-semibold transition ${
            tenderMode === 'exact'
              ? 'border-brand-500 bg-brand-50 text-brand-800'
              : 'border-neutral-200 bg-white text-neutral-800 hover:border-neutral-300'
          }`}
        >
          {t('boxOfficeCashTable.exact')}
        </button>
        {TENDER_PRESETS.map(cents => (
          <button
            key={cents}
            type="button"
            aria-pressed={tenderMode === 'preset' && tenderCents === cents}
            onClick={() => onSelectPreset(cents)}
            className={`min-h-12 rounded-xl border-2 px-3 py-2 text-base font-semibold tabular-nums transition ${
              tenderMode === 'preset' && tenderCents === cents
                ? 'border-brand-500 bg-brand-50 text-brand-800'
                : 'border-neutral-200 bg-white text-neutral-800 hover:border-neutral-300'
            }`}
          >
            ${cents / 100}
          </button>
        ))}
      </div>

      <div className="mt-3">
        <label htmlFor="box-office-custom-tender" className="mb-1 block text-xs font-medium text-neutral-700">
          {t('boxOfficeCashTable.customAmount')}
        </label>
        <div className="relative">
          <span aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 -translate-y-1/2 text-base font-medium text-neutral-500">
            $
          </span>
          <input
            id="box-office-custom-tender"
            type="text"
            inputMode="decimal"
            autoComplete="off"
            placeholder={t('boxOfficeCashTable.customPlaceholder')}
            value={customInput}
            onChange={event => onCustomChange(event.target.value)}
            aria-invalid={invalidCustom}
            className="min-h-12 w-full rounded-xl border border-neutral-300 bg-white pl-8 pr-4 text-base tabular-nums focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500/20"
          />
        </div>
        {invalidCustom && (
          <p role="alert" className="mt-1 text-xs font-medium text-red-700">
            {t('boxOfficeCashTable.invalidAmount')}
          </p>
        )}
      </div>

      <div aria-live="polite" aria-atomic="true" className="mt-3">
        {result.status === 'change' && (
          <div
            data-testid="tender-readout"
            className="flex items-baseline justify-between gap-3 rounded-xl border border-emerald-300 bg-emerald-50 px-4 py-3 text-emerald-950"
          >
            <span className="text-sm font-semibold">{t('boxOfficeCashTable.changeDue')}</span>
            <span className="text-2xl font-bold tabular-nums">{formatMoneyCents(result.changeDueCents)}</span>
          </div>
        )}
        {result.status === 'exact' && (
          <div
            data-testid="tender-readout"
            className="flex items-baseline justify-between gap-3 rounded-xl border border-emerald-200 bg-emerald-50 px-4 py-3 text-emerald-950"
          >
            <span className="text-sm font-semibold">{t('boxOfficeCashTable.exactAmount')}</span>
            <span className="text-xl font-bold tabular-nums">{formatMoneyCents(0)}</span>
          </div>
        )}
        {result.status === 'short' && (
          <div
            data-testid="tender-readout"
            className="flex items-baseline justify-between gap-3 rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 text-amber-950"
          >
            <span className="text-sm font-semibold">{t('boxOfficeCashTable.amountShort')}</span>
            <span className="text-2xl font-bold tabular-nums">{formatMoneyCents(result.amountShortCents)}</span>
          </div>
        )}
      </div>
    </fieldset>
  )
}
