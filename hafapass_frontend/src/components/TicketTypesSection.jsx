import TranslatedTicketContent from './TranslatedTicketContent'
import MachineTranslationNotice from './MachineTranslationNotice'
import { useState, useEffect } from 'react'
import { selectionAction, nextSalesOpening } from '../utils/eventPrimaryAction'
import { useTranslation } from 'react-i18next'
import { Minus, Plus, ShoppingCart, Clock, Zap, ChevronDown, Sparkles } from 'lucide-react'
import PaidCheckoutGate from './PaidCheckoutGate'
import usePaidCheckoutAdminOnly from '../hooks/usePaidCheckoutAdminOnly'
import useCodeDiscount, { knownFree, leftToPay } from '../hooks/useCodeDiscount'
import { formatTicketPrice, ticketPriceCents, ticketAllInCents, ticketServiceFeeCents, remainingTickets, isTicketSaleUnavailable } from '../utils/ticketPricing'
import { lowerCounts, maxTickets } from '../utils/orderChanges'
import { formatScheduleTime, getServerNow } from '../utils/serverClock'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDate } from '../utils/eventTime'
import { AgeBadge, PassAgeNotice } from './AgeDisclosureBadge'
import TicketFan from './TicketFan'
import { readPicks } from '../utils/ticketPicks'

// Rows and the buy button lead with all-in prices (ticket + the buyer's
// service fee), with the breakdown as a smaller secondary line.
// In production test mode free tickets stay buyable for everyone but paid
// ones only for platform admins.
// `picks` starts the quantities at something other than what Back brings back.
// `unanswered`: the check before checkout got no answer, so nothing was sent.
// `showOriginal` follows the event page's "Show original" switch for
// machine-translated ticket names.
export default function TicketTypesSection({ event, ticketTypes = [], onCheckout, showOriginal = false, showTranslationNotice = true, onSelectionChange, primaryAction, onPrimaryAction, picks, extrasCents = 0, busy = false, unanswered = false }) {
  const { t } = useTranslation()
  const [quantities, setQuantities] = useState(() => picks ?? readPicks(event))
  // A paused ticket keeps its count: its row says it can't be bought now.
  const lowered = lowerCounts(quantities, ticketTypes.filter(tt => !isTicketSaleUnavailable(tt)), maxTickets)
  if (lowered !== quantities) setQuantities(lowered)
  const [expandedPasses, setExpandedPasses] = useState({})

  const togglePassSchedule = (id) => setExpandedPasses(prev => ({ ...prev, [id]: !prev[id] }))

  const setQty = (id, qty) => setQuantities(prev => ({ ...prev, [id]: Math.max(0, qty) }))
  const getQty = (id) => quantities[id] || 0

  const formatPrice = (cents) => formatTicketPrice(cents, t('events.free'))

  const getClampedQty = (tt) => Math.min(getQty(tt.id), maxTickets(tt))

  const hasPausedSelection = ticketTypes.some(tt => isTicketSaleUnavailable(tt) && getQty(tt.id) > 0)
  const lineItems = hasPausedSelection ? [] : ticketTypes.flatMap(tt => {
    const quantity = getClampedQty(tt)
    return quantity > 0 ? [{ ticket_type_id: tt.id, quantity }] : []
  })
  const totalSelected = lineItems.reduce((sum, item) => sum + item.quantity, 0)
  const totalCents = totalSelected ? ticketTypes.reduce((sum, tt) => sum + (getClampedQty(tt) * ticketAllInCents(tt)), 0) : 0
  // Extras go to the same checkout, so a free ticket with a donation is a paid one.
  const extras = totalSelected ? extrasCents : 0
  const paid = totalCents + extras > 0
  const adminOnly = usePaidCheckoutAdminOnly(paid) && paid
  const subtotalCents = totalSelected ? ticketTypes.reduce((sum, tt) => sum + (getClampedQty(tt) * ticketPriceCents(tt)), 0) : 0
  const discountCents = useCodeDiscount(event, lineItems, { subtotalCents, totalCents }, adminOnly)
  const paidAdminOnly = adminOnly && leftToPay(totalCents, discountCents, extras)
  // Told to the page, so its other buttons can't skip the rule below.
  const [blocked, setBlocked] = useState(false)

  const handleCheckout = () => {
    if (!lineItems.length) return
    onCheckout(lineItems)
  }

  const selectionKey = JSON.stringify(lineItems)
  useEffect(() => {
    onSelectionChange?.({ lineItems: JSON.parse(selectionKey), count: totalSelected, totalCents, blocked })
  }, [onSelectionChange, selectionKey, totalSelected, totalCents, blocked])
  const submitAction = selectionAction({ count: totalSelected, totalCents, formattedTotal: formatPrice(totalCents) })

  const daysUntil = (dateStr) => {
    if (!dateStr) return null
    const diff = Date.parse(dateStr) - getServerNow()
    return Math.max(0, Math.ceil(diff / (1000 * 60 * 60 * 24)))
  }

  return (
    <div className="tabular-nums">
      <h2 className="pp-h3 font-display mb-2 text-ink">{t('eventActions.tickets')}</h2>
      {primaryAction?.kind === 'notify' && <p className="mb-4 text-sm text-neutral-700">{t('eventActions.salesOpen', { date: formatEventDate(primaryAction.opensAt, ticketTypes[0]?.pricing_schedule?.timezone) })}</p>}
      {primaryAction?.kind === 'notify' && <button type="button" className="btn-primary event-buy mb-4 min-h-12 w-full" onClick={onPrimaryAction}>{t(primaryAction.labelKey)}</button>}
      <div className="divide-y divide-perforation">
        {ticketTypes.map(tt => {
          const saleUnavailable = isTicketSaleUnavailable(tt)
          const available = remainingTickets(tt) ?? 0
          const soldOut = maxTickets(tt) === 0
          const maxQty = maxTickets(tt)
          const qty = saleUnavailable ? getQty(tt.id) : getClampedQty(tt)
          const basePrice = ticketPriceCents(tt)
          const currentPrice = ticketAllInCents(tt)
          const feeCents = ticketServiceFeeCents(tt)
          const regularPrice = Number.isSafeInteger(tt.regular_all_in_price_cents) ? tt.regular_all_in_price_cents : tt.price_cents
          const schedule = tt.pricing_schedule
          const opensAt = nextSalesOpening([tt])
          let unavailableLabel = t('buyer.TicketTypesSection.salesUnavailable')
          if (!saleUnavailable && available <= 0) unavailableLabel = t('events.soldOut')
          else if (opensAt) unavailableLabel = t('buyer.TicketTypesSection.opensOn', {
            date: formatEventDate(opensAt, schedule?.timezone, { month: 'short', year: undefined }),
          })
          const activeTier = schedule ? schedule.active_tier : tt.active_tier
          const hasDiscount = activeTier && basePrice < tt.price_cents
          // The struck-through regular price already says what comes next when
          // the next tier returns to it; don't repeat the same price twice.
          const nextTierPrice = !tt.next_tier ? null
            : Number.isSafeInteger(tt.next_tier.all_in_price_cents) ? tt.next_tier.all_in_price_cents : tt.next_tier.price_cents

          const nextWindow = activeTier?.tier_type === 'quantity_based' ? null : schedule?.next_tier
          const salesClose = schedule?.sales_end_at
          const activeEnd = activeTier?.tier_type === 'time_based' ? activeTier.ends_at : null
          const transitionAt = [activeEnd, nextWindow?.starts_at].filter(Boolean)
            .map(value => [value, Date.parse(value)]).sort((a, b) => a[1] - b[1])[0]
          const showTransition = schedule && transitionAt && (!salesClose || transitionAt[1] < Date.parse(salesClose))
          const activeWindowEnds = activeEnd && transitionAt?.[1] === Date.parse(activeEnd)
          const changesToNext = transitionAt && transitionAt[1] === Date.parse(nextWindow?.starts_at)
          const upcomingTier = changesToNext ? nextWindow : null
          const followingTier = (activeWindowEnds ? tt.next_tier : null) || upcomingTier
          const followingPrice = followingTier ? `${followingTier.name} ${formatPrice(followingTier.all_in_price_cents)}`
            : activeWindowEnds ? t('pricing.basePrice', { price: formatPrice(regularPrice) }) : ''
          const transitionDate = showTransition ? formatScheduleTime(transitionAt[0], schedule.timezone) : null
          const transitionKey = activeWindowEnds
            ? (followingPrice ? 'pricing.scheduleEndsThen' : 'pricing.scheduleEnds')
            : 'pricing.nextWindowStarts'


          return (
            <TranslatedTicketContent key={tt.id} record={tt} showOriginal={showOriginal}>{content => <div data-selected={qty > 0 ? 'true' : 'false'} className={`-mx-3 px-3 py-4 transition-colors duration-200 ${qty > 0 ? 'bg-paper' : ''}`}>
              <div className="flex flex-wrap items-center gap-x-3 gap-y-3">
                <div className="min-w-0 flex-[1_1_9.5rem]">
                  <div className="flex flex-wrap items-center gap-2">
                    <h3 className="text-lg font-semibold leading-snug text-ink break-words max-w-full">{content.name}</h3>
                    {tt.is_pass && tt.included_events?.length > 0 && (
                      <span className="inline-flex items-center gap-1 rounded-full border border-brand-200 bg-brand-50 px-2.5 py-0.5 text-sm font-semibold text-brand-900">
                        <Sparkles aria-hidden="true" className="h-3 w-3" />
                        {t('buyer.TicketTypesSection.multiNightPass', { count: tt.included_events.length })}
                      </span>
                    )}
                    {saleUnavailable && qty > 0 ? (
                      <span role="status" className="rounded-full bg-neutral-100 px-2 py-0.5 text-sm font-medium text-neutral-700">{t('checkout.ticketSelectionUnavailable')}</span>
                    ) : soldOut && (
                      <span className={`text-sm px-2 py-0.5 rounded-full font-medium ${opensAt ? 'bg-amber-50 text-amber-900' : 'bg-neutral-100 text-neutral-700'}`}>{unavailableLabel}</span>
                    )}
                  </div>
                  {content.description && <p className="text-sm text-neutral-600 mt-0.5 break-words">{content.description}</p>}
                  {tt.age_disclosure && (
                    <div className="mt-1.5">
                      {tt.is_pass ? <PassAgeNotice disclosure={tt.age_disclosure} /> : <AgeBadge disclosure={tt.age_disclosure} />}
                    </div>
                  )}

                  {tt.admissions_per_night > 1 && (
                    <p className="text-sm text-neutral-700">{t('familyPass.admissionsPerNight', { count: tt.admissions_per_night })}</p>
                  )}
                  {tt.is_pass && tt.included_events?.length > 0 && (
                    <div className="mt-2 rounded-lg border border-neutral-200/80 bg-neutral-50/70 px-3 py-2">
                      <button
                        type="button"
                        aria-expanded={Boolean(expandedPasses[tt.id])}
                        aria-controls={`pass-nights-${tt.id}`}
                        onClick={() => togglePassSchedule(tt.id)}
                        className="flex min-h-11 w-full items-center justify-between gap-2 text-left text-sm font-semibold text-brand-800 hover:text-brand-950"
                      >
                        <span>
                          {expandedPasses[tt.id]
                            ? t('buyer.TicketTypesSection.hideIncludedNights')
                            : t('buyer.TicketTypesSection.viewIncludedNights', { count: tt.included_events.length })}
                        </span>
                        <ChevronDown
                          aria-hidden="true"
                          className={`h-3.5 w-3.5 shrink-0 transition-transform ${expandedPasses[tt.id] ? 'rotate-180' : ''}`}
                        />
                      </button>
                      {expandedPasses[tt.id] && (
                        <ul id={`pass-nights-${tt.id}`} className="mt-2 space-y-1.5 border-t border-neutral-200/80 pt-2 text-sm text-neutral-700">
                          {tt.included_events.map(night => (
                            <li key={night.id} className="flex flex-wrap items-baseline justify-between gap-x-2 gap-y-1">
                              <span className="flex flex-wrap items-center gap-1.5 font-medium text-neutral-900 [overflow-wrap:anywhere]">
                                <span>{night.title}</span>
                                {night.age_disclosure && <AgeBadge disclosure={night.age_disclosure} />}
                              </span>
                              {night.starts_at && (
                                <span className="shrink-0 text-neutral-600">
                                  {formatEventDate(night.starts_at, night.timezone || DEFAULT_EVENT_TIME_ZONE, { weekday: 'short', year: undefined })}
                                </span>
                              )}
                            </li>
                          ))}
                        </ul>
                      )}
                    </div>
                  )}

                  {showTranslationNotice && content.notice && <MachineTranslationNotice {...content.notice} />}

                  {/* Pricing with tier info */}
                  <div className="mt-1">
                    {activeTier ? (
                      <div>
                        <p className={schedule ? "inline-flex rounded-full bg-brand-50 px-2.5 py-1 text-sm font-semibold text-brand-900" : "text-sm font-semibold text-neutral-900"}>
                          {t(schedule ? 'pricing.scheduledPrice' : 'pricing.currentPrice', { name: activeTier.name, price: formatPrice(currentPrice) })}
                        </p>
                        {hasDiscount && (
                          <p className="text-sm text-neutral-600 line-through">{formatPrice(regularPrice)}</p>
                        )}
                      </div>
                    ) : (
                      <p className="text-lg font-bold text-ink">{formatPrice(currentPrice)}</p>
                    )}
                    {feeCents > 0 && (
                      <p className="text-sm text-neutral-600">
                        {t('pricing.ticketPlusFee', { price: formatTicketPrice(basePrice), fee: formatTicketPrice(feeCents) })}
                      </p>
                    )}
                  </div>

                  {/* Urgency indicators */}
                  {tt.active_tier && (
                    <div className="mt-1.5 space-y-0.5">
                      {tt.active_tier.tier_type === 'quantity_based' && tt.active_tier.remaining != null && tt.active_tier.remaining <= 20 && (
                        <p className="text-sm text-amber-800 font-medium flex items-center gap-1">
                          <Zap className="w-3 h-3" />
                          {t('pricing.onlyLeft', { count: tt.active_tier.remaining })}
                        </p>
                      )}
                      {!schedule && tt.active_tier.tier_type === 'time_based' && tt.active_tier.ends_at && daysUntil(tt.active_tier.ends_at) <= 7 && (
                        <p className="text-sm text-amber-800 font-medium flex items-center gap-1">
                          <Clock className="w-3 h-3" />
                          {t('pricing.endsIn', { count: daysUntil(tt.active_tier.ends_at) })}
                        </p>
                      )}
                    </div>
                  )}

                  {/* Next tier info */}
                  {(!schedule || (activeTier?.tier_type === 'quantity_based' && !nextWindow)) && nextTierPrice !== null && !(hasDiscount && nextTierPrice === regularPrice) && (
                    <p className="text-sm text-neutral-600 mt-1">
                      {t('pricing.regularPrice', { price: formatPrice(nextTierPrice) })}
                    </p>
                  )}
                  {transitionDate && <p className="mt-1 text-sm text-neutral-700">
                    {t(transitionKey, { date: transitionDate, price: followingPrice })}
                  </p>}
                  {salesClose && <p className="mt-1 text-sm text-neutral-700">
                    {t('pricing.salesClose', { date: formatScheduleTime(salesClose, schedule.timezone) })}
                  </p>}
                </div>

                {(!soldOut || (saleUnavailable && qty > 0)) && (
                  <div className="relative ml-auto flex shrink-0 items-center gap-1">
                    <button
                      onClick={() => setQty(tt.id, qty - 1)}
                      disabled={qty === 0}
                      className="tactile-press min-h-12 min-w-12 rounded-xl border-2 border-neutral-300 flex items-center justify-center text-neutral-800 hover:bg-neutral-50 disabled:border-neutral-200 disabled:text-neutral-400" aria-label={t('buyer.TicketTypesSection.decreaseQuantityFor', { value1: tt.name })}
                    >
                      <Minus aria-hidden="true" className="w-5 h-5" />
                    </button>
                    <span className="w-10 text-center text-lg font-semibold text-neutral-900">{qty}</span>
                    <button
                      onClick={() => setQty(tt.id, Math.min(qty + 1, maxQty))}
                      disabled={qty >= maxQty}
                      className="tactile-press min-h-12 min-w-12 rounded-xl border-2 border-brand-700 flex items-center justify-center text-brand-800 hover:bg-brand-50 disabled:border-neutral-200 disabled:text-neutral-400" aria-label={t('buyer.TicketTypesSection.increaseQuantityFor', { value1: tt.name })}
                    >
                      <Plus aria-hidden="true" className="w-5 h-5" />
                    </button>
                    {/* Why plus stopped. It hangs under the buttons so nothing moves. */}
                    <p aria-live="polite" className="absolute right-0 top-full mt-0.5 whitespace-nowrap text-sm text-neutral-700 max-[374px]:w-24 max-[374px]:whitespace-normal max-[374px]:text-right max-[374px]:leading-tight max-[374px]:right-full max-[374px]:top-1/2 max-[374px]:mr-3 max-[374px]:mt-0 max-[374px]:-translate-y-1/2">
                      {!saleUnavailable && qty > 0 && qty >= maxQty && t(maxQty >= available ? 'public.ticket.lastOnes' : 'public.ticket.limit', { count: maxQty })}
                    </p>
                  </div>
                )}
              </div>
            </div>}</TranslatedTicketContent>
          )
        })}
      </div>

      {totalSelected > 0 && <div className="border-t border-perforation pt-4 pb-1"><PaidCheckoutGate active={paidAdminOnly} onBlocked={setBlocked}>
        <button onClick={handleCheckout} disabled={busy} className="w-full event-buy btn-primary text-base !py-4 gap-2">
          <ShoppingCart className="w-5 h-5" />
          {busy ? t('public.event.checking') : unanswered ? t('public.event.tryAgain') : t(submitAction.key, submitAction.values)}
        </button>
        {unanswered && !busy && <p role="alert" className="mt-2 text-sm text-neutral-800">{t('public.event.noAnswer')}</p>}
      </PaidCheckoutGate>
        {blocked && extras > 0 && knownFree(totalCents, discountCents) && <p className="mt-2 text-sm text-neutral-700">{t('public.event.freeWithoutExtras')}</p>}
      </div>}
      {/* Under the controls, so a growing hand never moves the buttons being pressed. */}
      {event && ticketTypes.some(tt => maxTickets(tt) > 0) && <TicketFan event={event} types={ticketTypes} showOriginal={showOriginal}
        quantities={Object.fromEntries(ticketTypes.map(tt => [tt.id, getClampedQty(tt)]))} />}
    </div>
  )
}
