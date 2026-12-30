import { useEffect, useMemo, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Heart, Minus, Plus, ShoppingBag } from 'lucide-react'
import { formatMoneyCents } from '../utils/money'
import PaidCheckoutGate from './PaidCheckoutGate'
import usePaidCheckoutAdminOnly from '../hooks/usePaidCheckoutAdminOnly'
import { lowerCounts, maxExtras } from '../utils/orderChanges'

const MINIMUM_CARD_CENTS = 50
const DEFAULT_PRESET_CENTS = [1000, 2500, 5000]

function donationBounds(item) {
  const minCents = Math.max(item.minimum_price_cents || 0, MINIMUM_CARD_CENTS)
  const maxCents = item.maximum_price_cents || null
  return { minCents, maxCents }
}

function presetsForDonation(item) {
  const { minCents, maxCents } = donationBounds(item)
  const candidates = [item.price_cents, ...DEFAULT_PRESET_CENTS]
    .filter(amount => Number.isInteger(amount) && amount >= minCents && (maxCents === null || amount <= maxCents))
  return [...new Set(candidates)].sort((a, b) => a - b).slice(0, 3)
}

// `draft` is what someone had already chosen when the section starts over.
export default function EventCatalogSection({ items = [], onCheckout, onDraftChange, draft = {}, busy = false, unanswered = false }) {
  const { t } = useTranslation()
  const [quantities, setQuantities] = useState(() => Object.fromEntries(Object.entries(draft).map(([id, { quantity }]) => [id, quantity])))
  const [donationText, setDonationText] = useState(() => Object.fromEntries(Object.entries(draft).map(([id, { amount_cents }]) => [id, String(amount_cents / 100)])))

  const activeItems = useMemo(() => (Array.isArray(items) ? items : []), [items])
  const lowered = lowerCounts(quantities, activeItems.filter(item => item.kind !== 'donation'), maxExtras)
  if (lowered !== quantities) setQuantities(lowered)

  const hasDonations = activeItems.some(item => item.kind === 'donation')
  const hasNonDonations = activeItems.some(item => item.kind !== 'donation')
  const heading = hasDonations && hasNonDonations
    ? t('buyer.EventDetail.donationsAndExtras')
    : hasDonations
      ? t('buyer.EventDetail.donationsHeading')
      : t('buyer.EventDetail.extrasHeading')

  const selections = buildSelections(activeItems, quantities, donationText)
  const selectedEntries = Object.entries(selections)
  // The page is told what is shown here, also when a refresh changes the items.
  const draftKey = JSON.stringify(selections)
  useEffect(() => { onDraftChange?.(JSON.parse(draftKey)) }, [onDraftChange, draftKey])

  const validationErrors = {}
  activeItems.forEach(item => {
    if (item.kind !== 'donation') return
    const raw = (donationText[item.id] ?? '').trim()
    if (!raw) return
    const cents = Math.round(Number(raw) * 100)
    const { minCents, maxCents } = donationBounds(item)
    if (!Number.isFinite(cents) || cents < minCents) {
      validationErrors[item.id] = t('buyer.EventDetail.donationBelowMinimum', { amount: formatMoneyCents(minCents) })
    } else if (maxCents !== null && cents > maxCents) {
      validationErrors[item.id] = t('buyer.EventDetail.donationAboveMaximum', { amount: formatMoneyCents(maxCents) })
    }
  })

  const hasErrors = Object.keys(validationErrors).length > 0
  const totalCents = selectedEntries.reduce((sum, [id, selection]) => {
    const item = activeItems.find(candidate => candidate.id === Number(id))
    if (!item) return sum
    const unit = item.kind === 'donation' ? (selection.amount_cents || 0) : item.price_cents
    return sum + unit * selection.quantity
  }, 0)

  const onlyDonationsSelected = selectedEntries.length > 0 && selectedEntries.every(([id]) => {
    const item = activeItems.find(candidate => candidate.id === Number(id))
    return item?.kind === 'donation'
  })

  const paidAdminOnly = usePaidCheckoutAdminOnly(totalCents > 0)

  if (activeItems.length === 0) return null

  const updateMerchQuantity = (item, delta) => {
    const current = Math.min(quantities[item.id] || 0, maxExtras(item))
    const next = Math.max(0, Math.min(maxExtras(item), current + delta))
    const nextQuantities = { ...quantities, [item.id]: next }
    setQuantities(nextQuantities)
  }

  const updateDonationAmount = (item, value) => {
    const nextDonationText = { ...donationText, [item.id]: value }
    setDonationText(nextDonationText)
  }

  const handleSubmit = () => {
    if (selectedEntries.length === 0 || hasErrors) return
    onCheckout(selections)
  }

  return (
    <section aria-labelledby="event-catalog-heading" className="mt-5 border-t border-neutral-100 pt-5">
      <div className="mb-3">
        <h3 id="event-catalog-heading" className="flex items-center gap-1.5 text-sm font-semibold text-neutral-900">
          {hasDonations ? <Heart aria-hidden="true" className="h-4 w-4 text-brand-700" /> : <ShoppingBag aria-hidden="true" className="h-4 w-4 text-brand-700" />}
          {heading}
        </h3>
        <p className="mt-1 text-xs text-neutral-600">{t('buyer.EventDetail.noTicketNeeded')}</p>
      </div>

      <div className="space-y-3">
        {activeItems.map(item => {
          if (item.kind === 'donation') {
            const raw = donationText[item.id] ?? ''
            const { minCents, maxCents } = donationBounds(item)
            const presets = presetsForDonation(item)
            const error = validationErrors[item.id]
            const activeCents = raw.trim() ? Math.round(Number(raw) * 100) : null
            const rangeHint = maxCents
              ? t('buyer.EventDetail.donationRange', { min: formatMoneyCents(minCents), max: formatMoneyCents(maxCents) })
              : t('buyer.EventDetail.donationMinimum', { amount: formatMoneyCents(minCents) })

            return (
              <div key={item.id} className="rounded-xl border border-neutral-200 bg-neutral-50/70 p-3.5">
                <div className="min-w-0">
                  <p className="text-sm font-semibold text-neutral-900 break-words">{item.name}</p>
                  {item.description && <p className="mt-0.5 text-xs text-neutral-600 break-words">{item.description}</p>}
                  <p className="mt-1 text-xs text-neutral-500">{rangeHint}</p>
                </div>

                {presets.length > 0 && (
                  <div className="mt-2.5 flex flex-wrap gap-1.5">
                    {presets.map(cents => {
                      const selected = activeCents === cents
                      return (
                        <button
                          key={cents}
                          type="button"
                          aria-pressed={selected}
                          onClick={() => updateDonationAmount(item, selected ? '' : String(cents / 100))}
                          className={`min-h-11 rounded-lg border px-3 text-sm font-semibold transition-colors ${
                            selected
                              ? 'border-brand-700 bg-brand-700 text-white'
                              : 'border-neutral-300 bg-white text-neutral-800 hover:border-brand-400'
                          }`}
                        >
                          {formatMoneyCents(cents)}
                        </button>
                      )
                    })}
                  </div>
                )}

                <div className="mt-2.5 flex items-center gap-2">
                  <div className="relative flex-1 min-w-0">
                    <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 left-3 flex items-center text-sm text-neutral-500">$</span>
                    <input
                      type="number"
                      inputMode="decimal"
                      step="0.01"
                      min={minCents / 100}
                      max={maxCents ? maxCents / 100 : undefined}
                      aria-label={t('buyer.EventDetail.donationAmountLabel', { name: item.name })}
                      aria-invalid={Boolean(error)}
                      placeholder={(item.price_cents > 0 ? item.price_cents / 100 : minCents / 100).toFixed(2)}
                      value={raw}
                      onChange={e => updateDonationAmount(item, e.target.value)}
                      className={`input min-h-11 w-full !pl-7 text-sm ${error ? 'input-error' : ''}`}
                    />
                  </div>
                  {raw !== '' && (
                    <button
                      type="button"
                      onClick={() => updateDonationAmount(item, '')}
                      className="min-h-11 shrink-0 rounded-lg px-2.5 text-xs font-semibold text-neutral-600 hover:bg-neutral-200/70"
                    >
                      {t('buyer.EventDetail.clearDonation')}
                    </button>
                  )}
                </div>
                {error && <p role="alert" className="mt-1.5 text-xs font-medium text-danger-700">{error}</p>}
              </div>
            )
          }

          const qty = Math.min(quantities[item.id] || 0, maxExtras(item))
          const soldOut = item.quantity_remaining !== null && item.quantity_remaining <= 0
          const maxQty = item.quantity_remaining == null ? 10 : Math.min(item.quantity_remaining, 10)

          return (
            <div key={item.id} className="rounded-xl border border-neutral-200 bg-white p-3.5">
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0 flex-1">
                  <p className="text-sm font-semibold text-neutral-900 break-words">{item.name}</p>
                  {item.description && <p className="mt-0.5 text-xs text-neutral-600 break-words">{item.description}</p>}
                  <p className="mt-1 text-sm font-semibold text-neutral-900">
                    {formatMoneyCents(item.price_cents)}
                    {item.quantity_remaining !== null && !soldOut && (
                      <span className="ml-2 text-xs font-normal text-neutral-500">
                        {t('buyer.EventDetail.remainingCount', { count: item.quantity_remaining })}
                      </span>
                    )}
                  </p>
                </div>

                {soldOut ? (
                  <span className="shrink-0 rounded-full bg-neutral-100 px-2.5 py-1 text-xs font-semibold text-neutral-600">
                    {t('buyer.EventDetail.soldOutItem')}
                  </span>
                ) : (
                  <div className="flex shrink-0 items-center gap-1">
                    <button
                      type="button"
                      disabled={qty === 0}
                      aria-label={t('buyer.EventDetail.decreaseItemQuantity', { name: item.name })}
                      onClick={() => updateMerchQuantity(item, -1)}
                      className="inline-flex h-11 w-11 items-center justify-center rounded-xl border border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50 disabled:opacity-40"
                    >
                      <Minus aria-hidden="true" className="h-4 w-4" />
                    </button>
                    <span className="w-7 text-center text-sm font-semibold tabular-nums text-neutral-900" aria-live="polite">{qty}</span>
                    <button
                      type="button"
                      disabled={qty >= maxQty}
                      aria-label={t('buyer.EventDetail.increaseItemQuantity', { name: item.name })}
                      onClick={() => updateMerchQuantity(item, 1)}
                      className="inline-flex h-11 w-11 items-center justify-center rounded-xl border border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50 disabled:opacity-40"
                    >
                      <Plus aria-hidden="true" className="h-4 w-4" />
                    </button>
                  </div>
                )}
              </div>
            </div>
          )
        })}
      </div>

      {selectedEntries.length > 0 && (
        <div className="mt-3">
          <PaidCheckoutGate active={paidAdminOnly && totalCents > 0}>
            <button
              type="button"
              disabled={hasErrors || busy}
              onClick={handleSubmit}
              className="btn-primary min-h-11 w-full text-sm disabled:opacity-50"
            >
              {busy ? t('public.event.checking') : unanswered ? t('public.event.tryAgain') : onlyDonationsSelected
                ? t('buyer.EventDetail.donateTotal', { total: formatMoneyCents(totalCents) })
                : t('buyer.EventDetail.checkoutExtrasTotal', { total: formatMoneyCents(totalCents) })}
            </button>
            {unanswered && !busy && <p role="alert" className="mt-2 text-sm text-neutral-800">{t('public.event.noAnswer')}</p>}
          </PaidCheckoutGate>
          <p className="mt-1.5 text-center text-xs text-neutral-500">{t('buyer.EventDetail.noServiceFeeOnExtras')}</p>
        </div>
      )}
    </section>
  )
}

function buildSelections(items, quantities, donationText) {
  const result = {}
  items.forEach(item => {
    if (item.kind === 'donation') {
      const raw = (donationText[item.id] ?? '').trim()
      if (!raw) return
      const cents = Math.round(Number(raw) * 100)
      if (Number.isFinite(cents) && cents > 0) {
        result[item.id] = { quantity: 1, amount_cents: cents }
      }
    } else {
      const qty = Math.min(quantities[item.id] || 0, maxExtras(item))
      if (qty > 0) {
        result[item.id] = { quantity: qty, amount_cents: item.price_cents }
      }
    }
  })
  return result
}
