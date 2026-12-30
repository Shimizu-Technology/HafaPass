import { useState } from 'react'
import { useTranslation } from 'react-i18next'
import PaidCheckoutGate from './PaidCheckoutGate'
import usePaidCheckoutAdminOnly from '../hooks/usePaidCheckoutAdminOnly'
import useCodeDiscount, { knownFree, leftToPay } from '../hooks/useCodeDiscount'
import useWhenPassed from '../hooks/useWhenPassed'
import { anyChange, changeText } from '../utils/orderChanges'
import { formatEventTime } from '../utils/eventTime'
import { getServerNow } from '../utils/serverClock'

// Seats already held for this buyer. Shown while the event is checked once more
// and, when something changed, until the buyer has read it and goes on. The hold
// fixed their price. If it changed just before that, the order is refused and
// checkout shows the new total before anyone pays.
export default function HeldSeats({ event, held, changes, extrasCents, busy, unanswered, onContinue, onPickAgain }) {
  const { t } = useTranslation()
  const expires = Date.parse(held.seatHoldExpiresAt)
  useWhenPassed([expires])
  const lost = changes.gone.length > 0 || expires <= getServerNow()
  const subtotalCents = held.seats.reduce((sum, seat) => sum + seat.price_cents, 0)
  const totalCents = held.seats.reduce((sum, seat) => sum + (seat.all_in_price_cents ?? seat.price_cents), 0)
  const paid = !lost && totalCents + extrasCents > 0
  const adminOnly = usePaidCheckoutAdminOnly(paid) && paid
  const discountCents = useCodeDiscount(event, held.lineItems, { subtotalCents, totalCents }, adminOnly)
  const [blocked, setBlocked] = useState(false)

  return <div>
    {anyChange(changes) && <p role="status" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-base text-amber-950">{changeText(t, changes)}</p>}
    <p className="text-base text-ink">{lost ? t('public.event.seatsLetGo') : t('public.event.seatsHeld', { time: formatEventTime(held.seatHoldExpiresAt, event.timezone) })}</p>
    {lost ? <button type="button" className="btn-primary mt-4 min-h-11 w-full" onClick={onPickAgain}>{t('buyer.SeatSelector.chooseYourSeats')}</button> : <>
      <PaidCheckoutGate active={adminOnly && leftToPay(totalCents, discountCents, extrasCents)} onBlocked={setBlocked}>
        <button type="button" disabled={busy} className="btn-primary mt-4 min-h-11 w-full" onClick={onContinue}>
          {busy ? t('public.event.checking') : unanswered ? t('public.event.tryAgain') : t('public.event.toCheckout')}
        </button>
        {unanswered && !busy && <p role="alert" className="mt-2 text-sm text-neutral-800">{t('public.event.noAnswerHeld')}</p>}
      </PaidCheckoutGate>
      {blocked && extrasCents > 0 && knownFree(totalCents, discountCents) && <p className="mt-2 text-sm text-neutral-700">{t('public.event.freeWithoutExtras')}</p>}
    </>}
  </div>
}
