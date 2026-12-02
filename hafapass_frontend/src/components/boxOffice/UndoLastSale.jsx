import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { RefreshCw, RotateCcw } from 'lucide-react'
import { eventTimeZone, formatEventTime } from '../../utils/eventTime'
import { formatMoneyCents } from '../../utils/money'

// "Undo last sale": the seller's own most recent cash sale, for a few minutes,
// before anyone scans its tickets. The API decides; this only offers it.
//
// Cash safety: "Hand back $X" is shown at most once per sale on this device.
// A replayed undo says the return was already recorded. A lost response keeps
// the sale on screen so the cashier can check what happened to it.
const formatRemaining = ms => {
  const seconds = Math.max(0, Math.ceil(ms / 1000))
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
}

const shownKey = eventId => `hafapass:undo-hand-back-shown:${eventId}`
const readShown = eventId => {
  try { return new Set(JSON.parse(window.sessionStorage.getItem(shownKey(eventId)) || '[]')) } catch { return new Set() }
}
const writeShown = (eventId, set) => {
  try { window.sessionStorage.setItem(shownKey(eventId), JSON.stringify([...set].slice(-20))) } catch { /* Shown state stays in memory. */ }
}

export default function UndoLastSale({ eventId, requestApi, current, refreshToken = 0, onUndone }) {
  const { t } = useTranslation()
  const [sale, setSale] = useState(null)
  const [deadline, setDeadline] = useState(null)
  const [now, setNow] = useState(() => Date.now())
  const [confirming, setConfirming] = useState(false)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState(null)
  const [loadError, setLoadError] = useState(false)
  const [unconfirmed, setUnconfirmed] = useState(null)
  const [checking, setChecking] = useState(false)
  const shown = useRef(null)
  const versionRef = useRef(0)
  const path = `/organizer/events/${eventId}/box_office_undo`
  if (shown.current === null) shown.current = readShown(eventId)

  const applyOffer = useCallback(data => {
    const next = data?.sale?.can_undo ? data.sale : null
    setSale(next)
    setConfirming(false)
    // Count down from the server's own clock so a phone with the wrong time still shows the right window.
    const serverNow = Date.parse(data?.checked_at)
    const until = Date.parse(next?.undo_until)
    setDeadline(next && Number.isFinite(until) ? Date.now() + (until - (Number.isFinite(serverNow) ? serverNow : Date.now())) : null)
    setNow(Date.now())
  }, [])

  const load = useCallback(async () => {
    const version = ++versionRef.current
    try {
      const { data } = await requestApi('get', path)
      if (!current() || versionRef.current !== version) return
      setLoadError(false)
      applyOffer(data)
    } catch (err) {
      if (!current() || versionRef.current !== version) return
      if (err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setLoadError(true)
    }
  }, [applyOffer, current, path, requestApi])

  useEffect(() => { load() }, [load, refreshToken])

  useEffect(() => {
    if (!deadline) return undefined
    const timer = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(timer)
  }, [deadline])

  const money = cents => formatMoneyCents(cents)
  const timeOf = (value, timezone) => formatEventTime(value, eventTimeZone(timezone), { locale: 'en-US' })

  // Say how much cash to hand back the first time this device learns of the
  // return; after that, say it was already returned.
  const reportReturn = (target, record, { replayed }) => {
    const firstTime = !replayed && !shown.current.has(target.order_id)
    if (firstTime) {
      shown.current.add(target.order_id)
      writeShown(eventId, shown.current)
      setStatus({
        tone: 'success',
        message: record.returned_cents > 0
          ? t('doorKit.undo.done', { reference: target.reference, amount: money(record.returned_cents) })
          : t('doorKit.undo.doneFree', { reference: target.reference }),
      })
      return
    }
    const details = { reference: target.reference, time: timeOf(record.recorded_at, record.timezone), name: record.recorded_by }
    setStatus({
      tone: 'warning',
      message: record.returned_cents > 0
        ? t('doorKit.undo.alreadyReturned', { ...details, amount: money(record.returned_cents) })
        : t('doorKit.undo.alreadyUndoneFree', details),
    })
  }

  const undo = async () => {
    if (!sale || busy) return
    const target = sale
    setBusy(true)
    setStatus(null)
    try {
      const { data } = await requestApi('post', path, { order_id: target.order_id })
      if (!current()) return
      setSale(null)
      setConfirming(false)
      setUnconfirmed(null)
      reportReturn(target, data, { replayed: data?.replayed === true })
      onUndone?.()
    } catch (err) {
      if (!current() || err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setConfirming(false)
      if (!err?.response) {
        // The undo may have been saved. Keep the sale and check it instead of retrying blind.
        setUnconfirmed(target)
        setStatus({ tone: 'error', message: t('doorKit.undo.unconfirmed', { reference: target.reference }) })
        return
      }
      setStatus({ tone: 'error', message: err.response?.data?.error || t('doorKit.undo.error') })
      load()
    } finally {
      if (current()) setBusy(false)
    }
  }

  const checkSale = async () => {
    if (!unconfirmed || checking) return
    const target = unconfirmed
    setChecking(true)
    try {
      const { data } = await requestApi('get', path, { params: { order_id: target.order_id } })
      if (!current()) return
      const checked = data?.sale
      if (checked?.void) {
        setUnconfirmed(null)
        setSale(null)
        reportReturn(target, { ...checked.void, timezone: data?.timezone }, { replayed: false })
        onUndone?.()
      } else if (checked?.can_undo) {
        setUnconfirmed(null)
        setStatus({ tone: 'info', message: t('doorKit.undo.notUndone', { reference: target.reference }) })
        applyOffer(data)
      } else {
        setUnconfirmed(null)
        setStatus({ tone: 'error', message: checked?.unavailable_reason || t('doorKit.undo.error') })
      }
    } catch (err) {
      if (!current() || err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setStatus({ tone: 'error', message: t('doorKit.undo.unconfirmed', { reference: target.reference }) })
    } finally {
      if (current()) setChecking(false)
    }
  }

  const remaining = deadline ? deadline - now : 0
  const open = sale && remaining > 0 && !unconfirmed

  if (!open && !status && !loadError && !unconfirmed) return null

  const tickets = (sale?.lines || [])
    .map(line => t('doorKit.undo.ticketLine', { quantity: line.quantity, name: line.name }))
    .join(', ')
  const statusClass = {
    error: 'text-red-700', warning: 'text-amber-950', info: 'text-neutral-800', success: 'text-emerald-800',
  }[status?.tone] || 'text-neutral-800'

  return (
    <section aria-labelledby={open ? 'undo-last-sale-title' : undefined} aria-label={open ? undefined : t('doorKit.undo.title')}
      className="rounded-xl border border-amber-200 bg-amber-50 p-4 sm:p-5" data-testid="undo-last-sale">
      {open && <>
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
            <h3 id="undo-last-sale-title" className="text-sm font-semibold text-amber-950">{t('doorKit.undo.title')}</h3>
            <p className="mt-1 text-sm text-amber-950">
              <span className="font-mono text-xs font-semibold">{sale.reference}</span>
              {' · '}{tickets}
              {sale.total_cents > 0 && <> · <span className="font-semibold tabular-nums">{money(sale.total_cents)}</span></>}
              {sale.admitted_count > 0 && <> · {t('doorKit.undo.admitted', { count: sale.admitted_count })}</>}
            </p>
            <p className="mt-1 text-xs text-amber-900" aria-live="off">
              {t('doorKit.undo.timeLeft', { time: formatRemaining(remaining) })}
            </p>
          </div>
          {!confirming && <button type="button" onClick={() => { setStatus(null); setConfirming(true) }}
            className="btn-secondary min-h-11 shrink-0 gap-1.5 !px-3 !py-2 text-sm">
            <RotateCcw aria-hidden="true" className="h-4 w-4" />
            {t('doorKit.undo.button')}
          </button>}
        </div>
        {confirming && <div role="group" aria-labelledby="undo-confirm-title" className="mt-3 rounded-lg border border-amber-300 bg-white p-3">
          <p id="undo-confirm-title" className="text-sm font-semibold text-neutral-950">{t('doorKit.undo.confirmTitle')}</p>
          <p className="mt-1 text-sm text-neutral-700">
            {sale.total_cents > 0
              ? t('doorKit.undo.confirmBody', { amount: money(sale.total_cents) })
              : t('doorKit.undo.confirmBodyFree')}
          </p>
          <div className="mt-3 grid grid-cols-1 gap-2 sm:flex">
            <button type="button" onClick={undo} disabled={busy} className="btn-danger min-h-11 !px-4 text-sm">
              {busy ? t('doorKit.undo.working') : t('doorKit.undo.confirm')}
            </button>
            <button type="button" onClick={() => setConfirming(false)} disabled={busy} className="btn-secondary min-h-11 !px-4 text-sm">
              {t('doorKit.undo.keep')}
            </button>
          </div>
        </div>}
        <p className="mt-2 text-xs text-amber-900">{t('doorKit.undo.help')}</p>
      </>}
      {status && <p role={status.tone === 'error' || status.tone === 'warning' ? 'alert' : 'status'}
        className={`${open ? 'mt-2 ' : ''}text-sm font-medium ${statusClass}`}>
        {status.message}
      </p>}
      {unconfirmed && <button type="button" onClick={checkSale} disabled={checking}
        className="btn-secondary mt-3 min-h-11 gap-1.5 !px-4 text-sm">
        <RefreshCw aria-hidden="true" className={`h-4 w-4 ${checking ? 'animate-spin' : ''}`} />
        {checking ? t('doorKit.undo.checking') : t('doorKit.undo.checkSale', { reference: unconfirmed.reference })}
      </button>}
      {loadError && !open && !unconfirmed && <div className={status ? 'mt-3' : ''}>
        <p role="alert" className="text-sm text-neutral-800">{t('doorKit.undo.loadError')}</p>
        <button type="button" onClick={load} className="btn-secondary mt-2 min-h-11 gap-1.5 !px-4 text-sm">
          <RefreshCw aria-hidden="true" className="h-4 w-4" />{t('doorKit.undo.retry')}
        </button>
      </div>}
    </section>
  )
}
