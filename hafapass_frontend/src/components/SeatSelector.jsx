import { formatMoneyCents } from '../utils/money'
import { useTranslation } from 'react-i18next'
import { useCallback, useEffect, useMemo, useState, useRef } from 'react'
import { Accessibility, EyeOff, Loader2 } from 'lucide-react'
import apiClient from '../api/client'
import { apiErrorMessage, buyerApiErrorMessage } from '../api/errors'
import PaidCheckoutGate from './PaidCheckoutGate'
import usePaidCheckoutAdminOnly from '../hooks/usePaidCheckoutAdminOnly'
import useCodeDiscount, { knownFree, leftToPay } from '../hooks/useCodeDiscount'

import { getWaitingRoomAdmission, waitingRoomRequired } from '../utils/checkoutWaitingRoom'

// `code`: the buyer's applied access code, which lets the map show and hold
// seats of the hidden ticket types it unlocks. Box office staff see them all.
// `beforeReserve`: asked first, with what was picked and how to read the map
// again. It answers { go }, and when that is false nothing is held: either it got
// no answer (`unanswered`), or `closedIds` can't be bought on the newer `map`.
// `extrasCents`: a donation or extras on the page that go to the same checkout.
export default function SeatSelector({ event, onReserved, beforeReserve, onSettled, onCountChange, extrasCents = 0, onWaitingRoomRequired, source = 'online', reserveLabel, code = null }) {
  const { t, i18n } = useTranslation()
  const isStaff = source === 'box_office'
  const translation = useRef({ t, language: i18n.resolvedLanguage || i18n.language })
  translation.current = { t, language: i18n.resolvedLanguage || i18n.language }
  const money = cents => cents === 0 ? t('events.free') : formatMoneyCents(cents)
  const [map, setMap] = useState(null)
  const [selectedIds, setSelectedIds] = useState([])
  const [attested, setAttested] = useState(false)
  const [loading, setLoading] = useState(true)
  const [reserving, setReserving] = useState(false)
  const [error, setError] = useState(null)
  // Only while `beforeReserve` is being asked; then the hold itself is made.
  const [checking, setChecking] = useState(false)
  const [unanswered, setUnanswered] = useState(false)
  const [takenOff, setTakenOff] = useState(null)
  // A buyer's hold is exactly what they pressed Reserve for.
  const locked = reserving && !isStaff

  const readMap = useCallback(() => {
    const params = source === 'box_office' ? { source } : code ? { code } : {}
    return apiClient.get(`/events/${event.slug}/seating`, { params })
  }, [event.slug, source, code])

  useEffect(() => {
    let active = true
    setLoading(true)
    readMap()
      .then(response => {
        if (!active) return
        setMap(response.data)
        // Seats that stopped being available with this code are dropped from the selection.
        const open = new Set(response.data.sections.flatMap(section => section.rows.flatMap(row =>
          row.seats.filter(seat => seat.status === 'available').map(seat => seat.id))))
        setSelectedIds(current => current.filter(id => open.has(id)))
        setLoading(false)
      })
      .catch(err => {
        if (active) {
          const fallback = translation.current.t('buyer.SeatSelector.unableToLoadTheSeatMap')
          setError(isStaff
            ? (err.response?.data?.error || apiErrorMessage(err, fallback, translation.current.t))
            : buyerApiErrorMessage(err, fallback, translation.current.t, { language: translation.current.language }))
          setLoading(false)
        }
      })
    return () => { active = false }
  }, [readMap, isStaff])

  const seats = useMemo(() => map?.sections.flatMap(section =>
    section.rows.flatMap(row => row.seats.map(seat => ({ ...seat, section: section.name, row: row.label })))
  ) || [], [map])
  const selected = seats.filter(seat => selectedIds.includes(seat.id))
  // Online buyers see all-in seat prices (seat + their service fee); door
  // sales carry no service fee, so the box office sees the seat price.
  const allIn = source === 'online'
  const seatPrice = seat => allIn && Number.isSafeInteger(seat.all_in_price_cents) ? seat.all_in_price_cents : seat.price_cents
  const totalCents = selected.reduce((sum, seat) => sum + seatPrice(seat), 0)
  const totalFeeCents = allIn ? selected.reduce((sum, seat) => sum + (Number.isSafeInteger(seat.service_fee_cents) ? seat.service_fee_cents : 0), 0) : 0
  const extras = allIn && selected.length > 0 ? extrasCents : 0
  const paidOnline = allIn && totalCents + extras > 0
  const count = selected.length
  useEffect(() => { onCountChange?.(count) }, [onCountChange, count])
  const adminOnly = usePaidCheckoutAdminOnly(paidOnline) && paidOnline
  const lineItems = Object.entries(selected.reduce((lines, seat) => {
    lines[seat.ticket_type_id] = (lines[seat.ticket_type_id] || 0) + 1
    return lines
  }, {})).map(([ticketTypeId, quantity]) => ({ ticket_type_id: Number(ticketTypeId), quantity }))
  const discountCents = useCodeDiscount(event, lineItems, { subtotalCents: totalCents - totalFeeCents, totalCents }, adminOnly)
  const paidAdminOnly = adminOnly && leftToPay(totalCents, discountCents, extras)
  const [blocked, setBlocked] = useState(false)
  const requiresAttestation = selected.some(seat => seat.requires_accessibility_attestation)

  const toggleSeat = (seat) => {
    if (seat.status !== 'available' || locked) return
    setError(null)
    setUnanswered(false)
    setTakenOff(null)
    setSelectedIds(current => current.includes(seat.id)
      ? current.filter(id => id !== seat.id)
      : [...current, seat.id])
  }

  const reserve = async () => {
    if (selected.length === 0 || locked || (requiresAttestation && !attested)) return
    setReserving(true)
    setError(null)
    setUnanswered(false)
    setTakenOff(null)
    try {
      let checked
      if (beforeReserve) {
        setChecking(true)
        checked = await beforeReserve({ seats: selected, lineItems, readMap })
        setChecking(false)
        if (!checked.go) {
          if (checked.unanswered) setUnanswered(true)
          if (checked.closedIds?.length) {
            const closed = new Set(checked.closedIds)
            setMap(checked.map)
            setSelectedIds(ids => ids.filter(id => !closed.has(id)))
            setTakenOff({ names: selected.filter(seat => closed.has(seat.id)).map(seat => seat.display_label), left: selected.length > closed.size })
          }
          return
        }
      }
      const admission = getWaitingRoomAdmission(event.slug)
      const response = await apiClient.post(`/events/${event.slug}/seat_holds`, {
        event_seat_ids: selected.map(seat => seat.id),
        accessibility_attested: attested,
        source,
        ...(code && source !== 'box_office' && { code }),
        ...(admission && { waiting_room_token: admission }),
      })
      onReserved({
        lineItems,
        seatHoldToken: response.data.token,
        seatHoldExpiresAt: response.data.expires_at,
        seats: selected,
        ...(checked && { checked }),
      })
    } catch (err) {
      if (onWaitingRoomRequired && waitingRoomRequired(err)) {
        onWaitingRoomRequired()
        return
      }
      const fallback = t('buyer.SeatSelector.thoseSeatsCouldNotBeReservedRefreshThe')
      setError(isStaff
        ? (err.response?.data?.error || apiErrorMessage(err, fallback, t))
        : buyerApiErrorMessage(err, fallback, t, { language: i18n.resolvedLanguage || i18n.language }))
    } finally {
      setChecking(false)
      setReserving(false)
      onSettled?.()
    }
  }

  if (loading) return <div className="flex justify-center py-8"><Loader2 className="h-6 w-6 animate-spin text-brand-600" aria-label={t('buyer.SeatSelector.loadingSeatMap')} /></div>
  if (error && !map) return <p className="rounded-xl bg-red-50 p-4 text-sm text-red-700" role="alert">{error}</p>

  return (
    <div>
      <div className="mb-4">
        <h2 className="text-lg font-semibold text-neutral-900">{t('buyer.SeatSelector.chooseYourSeats')}</h2>
        <p className="mt-1 text-sm text-neutral-600">{t('buyer.SeatSelector.everySeatIsAvailableThroughTheSameKeyboardfriendly')}</p>
      </div>

      {takenOff && <p role="status" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-base text-amber-950">
        {t('public.event.takenOff', { count: takenOff.names.length, names: takenOff.names.join(', ') })}{' '}
        {takenOff.left ? t('public.event.restKept') : !map?.suspended && t('public.event.pickAgain')}
      </p>}

      {map?.suspended && (
        <p className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-900" role="status">{t('buyer.SeatSelector.salesAreTemporarilyPaused')}{map.suspension_reason}
        </p>
      )}

      <div className="mb-4 flex flex-wrap gap-3 text-xs text-neutral-600" aria-label={t('buyer.SeatSelector.seatMapLegend')}>
        <span><span className="mr-1 inline-block h-3 w-3 rounded-full border border-brand-500 bg-white" />{t('buyer.SeatSelector.available')}</span>
        <span><span className="mr-1 inline-block h-3 w-3 rounded-full bg-brand-600" />{t('buyer.SeatSelector.selected')}</span>
        <span><span className="mr-1 inline-block h-3 w-3 rounded-full bg-neutral-300" />{t('buyer.SeatSelector.unavailable')}</span>
        <span className="inline-flex items-center gap-1"><Accessibility className="h-3.5 w-3.5" />{t('buyer.SeatSelector.accessible')}</span>
      </div>

      <div className="max-h-[32rem] space-y-6 overflow-auto rounded-2xl border border-neutral-200 bg-neutral-50 p-4">
        {map?.sections.map(section => (
          <section key={section.id} aria-labelledby={`seat-section-${section.id}`}>
            <h3 id={`seat-section-${section.id}`} className="mb-3 text-center text-sm font-semibold uppercase tracking-wide text-neutral-700">
              {section.name}
            </h3>
            <div className="space-y-3">
              {section.rows.map(row => (
                <div key={row.id} className="flex items-center gap-3">
                  <span className="w-8 shrink-0 text-center text-xs font-semibold text-neutral-500" aria-hidden="true">{row.label}</span>
                  <div className="flex flex-wrap gap-2" role="group" aria-label={t('buyer.SeatSelector.row', { value1: section.name, value2: row.label })}>
                    {row.seats.map(seat => {
                      const isSelected = selectedIds.includes(seat.id)
                      const unavailable = seat.status !== 'available' || map.suspended
                      const accessible = seat.accessibility_kind !== 'standard'
                      const description = [
                        t('buyer.SeatSelector.seatLabel', { section: section.name, row: row.label, seat: seat.label }),
                        seat.ticket_type_name,
                        Number.isSafeInteger(seat.price_cents) ? money(seatPrice(seat)) : null,
                        accessible ? t(`buyer.SeatSelector.accessibility.${seat.accessibility_kind}`, { defaultValue: seat.accessibility_kind.replace('_', ' ') }) : null,
                        seat.obstructed_view ? t('buyer.SeatSelector.obstructedView', { value1: seat.view_note ? `: ${seat.view_note}` : '' }) : null,
                        t(`buyer.SeatSelector.status.${unavailable ? seat.status : 'available'}`),
                      ].filter(Boolean).join(', ')
                      return (
                        <button
                          key={seat.id}
                          type="button"
                          onClick={() => toggleSeat(seat)}
                          disabled={unavailable || locked}
                          aria-label={description}
                          aria-pressed={isSelected}
                          title={description}
                          className={`relative flex h-11 min-w-11 items-center justify-center rounded-full border px-3 text-xs font-semibold transition focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 ${
                            isSelected
                              ? 'border-brand-700 bg-brand-700 text-white'
                              : unavailable
                                ? 'cursor-not-allowed border-neutral-300 bg-neutral-300 text-neutral-600'
                                : 'border-brand-500 bg-white text-brand-800 hover:bg-brand-50'
                          }`}
                        >
                          {seat.label}
                          {accessible && <Accessibility className="absolute -right-1 -top-1 h-3.5 w-3.5 rounded-full bg-white text-blue-700" aria-hidden="true" />}
                          {seat.obstructed_view && <EyeOff className="absolute -bottom-1 -right-1 h-3.5 w-3.5 rounded-full bg-white text-amber-700" aria-hidden="true" />}
                        </button>
                      )
                    })}
                  </div>
                </div>
              ))}
            </div>
          </section>
        ))}
      </div>

      {selected.length > 0 && (
        <div className="mt-4 rounded-xl border border-neutral-200 bg-white p-4" aria-live="polite">
          <div className="flex items-start justify-between gap-4">
            <div>
              <p className="font-semibold text-neutral-900">{t('buyer.SeatSelector.seatsSelected', { count: selected.length })}</p>
              <ul className="mt-1 text-sm text-neutral-600">
                {selected.map(seat => <li key={seat.id}>{seat.display_label} · {money(seatPrice(seat))}</li>)}
              </ul>
            </div>
            <div className="text-right">
              <p className="font-semibold text-neutral-900">{money(totalCents)}</p>
              {totalFeeCents > 0 && <p className="text-xs text-neutral-500">{t('buyer.SeatSelector.feeIncluded', { fee: money(totalFeeCents) })}</p>}
            </div>
          </div>
          {requiresAttestation && (
            <label className="mt-4 flex items-start gap-3 rounded-xl bg-blue-50 p-3 text-sm text-blue-950">
              <input type="checkbox" checked={attested} disabled={locked} onChange={event => setAttested(event.target.checked)} className="mt-1 h-4 w-4" />
              <span>{t('buyer.SeatSelector.iAttestThatAnAccessibleSeatingLocationIs')}</span>
            </label>
          )}
          {error && <p className="mt-3 text-sm text-red-700" role="alert">{error}</p>}
          <PaidCheckoutGate active={paidAdminOnly} onBlocked={setBlocked}><button
            type="button"
            onClick={reserve}
            disabled={reserving || map?.suspended || (requiresAttestation && !attested)}
            className="btn-primary mt-4 w-full disabled:cursor-not-allowed disabled:opacity-50"
          >
            {checking ? t('public.event.checking') : reserving ? t('buyer.SeatSelector.reserving') : unanswered ? t('public.event.tryAgain') : (reserveLabel || t('buyer.SeatSelector.reserve'))}
          </button>
          {unanswered && <p role="alert" className="mt-2 text-sm text-neutral-800">{t('public.event.noAnswer')}</p>}
          <p className="mt-2 text-center text-xs text-neutral-500">{t('buyer.SeatSelector.holdDuration', { minutes: Math.round((map?.hold_duration_seconds || 600) / 60) })}</p></PaidCheckoutGate>
          {blocked && extras > 0 && knownFree(totalCents, discountCents) && <p className="mt-2 text-sm text-neutral-700">{t('public.event.freeWithoutExtras')}</p>}
        </div>
      )}
      {error && selected.length === 0 && <p className="mt-3 text-sm text-red-700" role="alert">{error}</p>}
    </div>
  )
}
