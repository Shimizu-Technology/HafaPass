import { formatMoneyCents } from '../utils/money'
import { useTranslation } from 'react-i18next'
import { useEffect, useMemo, useState, useRef } from 'react'
import { Accessibility, EyeOff, Loader2 } from 'lucide-react'
import apiClient from '../api/client'
import { apiErrorMessage, buyerApiErrorMessage } from '../api/errors'
import PaidCheckoutGate from './PaidCheckoutGate'
import usePaidCheckoutAdminOnly from '../hooks/usePaidCheckoutAdminOnly'

import { getWaitingRoomAdmission, waitingRoomRequired } from '../utils/checkoutWaitingRoom'

// `code`: the buyer's applied access code, which lets the map show and hold
// seats of the hidden ticket types it unlocks. Box office staff see them all.
// `beforeReserve`: asked first; an answer of false holds nothing.
export default function SeatSelector({ event, onReserved, beforeReserve, onWaitingRoomRequired, source = 'online', reserveLabel, code = null }) {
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

  useEffect(() => {
    let active = true
    setLoading(true)
    const params = source === 'box_office' ? { source } : code ? { code } : {}
    apiClient.get(`/events/${event.slug}/seating`, { params })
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
  }, [event.slug, source, code, isStaff])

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
  const paidOnline = allIn && totalCents > 0
  const paidAdminOnly = usePaidCheckoutAdminOnly(paidOnline) && paidOnline
  const requiresAttestation = selected.some(seat => seat.requires_accessibility_attestation)

  const toggleSeat = (seat) => {
    if (seat.status !== 'available') return
    setError(null)
    setSelectedIds(current => current.includes(seat.id)
      ? current.filter(id => id !== seat.id)
      : [...current, seat.id])
  }

  const reserve = async () => {
    if (selected.length === 0 || (requiresAttestation && !attested)) return
    setReserving(true)
    setError(null)
    try {
      if (beforeReserve && !(await beforeReserve())) return
      const admission = getWaitingRoomAdmission(event.slug)
      const response = await apiClient.post(`/events/${event.slug}/seat_holds`, {
        event_seat_ids: selected.map(seat => seat.id),
        accessibility_attested: attested,
        source,
        ...(code && source !== 'box_office' && { code }),
        ...(admission && { waiting_room_token: admission }),
      })
      const grouped = selected.reduce((lines, seat) => {
        lines[seat.ticket_type_id] = (lines[seat.ticket_type_id] || 0) + 1
        return lines
      }, {})
      onReserved({
        lineItems: Object.entries(grouped).map(([ticketTypeId, quantity]) => ({
          ticket_type_id: Number(ticketTypeId), quantity,
        })),
        seatHoldToken: response.data.token,
        seatHoldExpiresAt: response.data.expires_at,
        seats: selected,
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
      setReserving(false)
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
                          disabled={unavailable}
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
              <input type="checkbox" checked={attested} onChange={event => setAttested(event.target.checked)} className="mt-1 h-4 w-4" />
              <span>{t('buyer.SeatSelector.iAttestThatAnAccessibleSeatingLocationIs')}</span>
            </label>
          )}
          {error && <p className="mt-3 text-sm text-red-700" role="alert">{error}</p>}
          <PaidCheckoutGate active={paidAdminOnly}><button
            type="button"
            onClick={reserve}
            disabled={reserving || map?.suspended || (requiresAttestation && !attested)}
            className="btn-primary mt-4 w-full disabled:cursor-not-allowed disabled:opacity-50"
          >
            {reserving ? t('buyer.SeatSelector.reserving') : (reserveLabel || t('buyer.SeatSelector.reserve'))}
          </button>
          <p className="mt-2 text-center text-xs text-neutral-500">{t('buyer.SeatSelector.holdDuration', { minutes: Math.round((map?.hold_duration_seconds || 600) / 60) })}</p></PaidCheckoutGate>
        </div>
      )}
      {error && selected.length === 0 && <p className="mt-3 text-sm text-red-700" role="alert">{error}</p>}
    </div>
  )
}
