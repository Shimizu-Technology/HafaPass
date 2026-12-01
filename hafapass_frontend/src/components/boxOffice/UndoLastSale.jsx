import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { RotateCcw } from 'lucide-react'
import { formatMoneyCents } from '../../utils/money'

// "Undo last sale": the seller's own most recent cash sale, for a few minutes,
// before anyone scans its tickets. The API decides; this only offers it.
const formatRemaining = ms => {
  const seconds = Math.max(0, Math.ceil(ms / 1000))
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
}

export default function UndoLastSale({ eventId, requestApi, current, refreshToken = 0, onUndone }) {
  const { t } = useTranslation()
  const [sale, setSale] = useState(null)
  const [deadline, setDeadline] = useState(null)
  const [now, setNow] = useState(() => Date.now())
  const [confirming, setConfirming] = useState(false)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState(null)
  const versionRef = useRef(0)
  const path = `/organizer/events/${eventId}/box_office_undo`

  const load = useCallback(async () => {
    const version = ++versionRef.current
    try {
      const { data } = await requestApi('get', path)
      if (!current() || versionRef.current !== version) return
      const next = data?.sale?.can_undo ? data.sale : null
      setSale(next)
      setConfirming(false)
      // Count down from the server's own clock so a phone with the wrong time still shows the right window.
      const serverNow = Date.parse(data?.checked_at)
      const until = Date.parse(next?.undo_until)
      setDeadline(next && Number.isFinite(until) ? Date.now() + (until - (Number.isFinite(serverNow) ? serverNow : Date.now())) : null)
      setNow(Date.now())
    } catch (err) {
      if (!current() || versionRef.current !== version) return
      if (err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setSale(null)
    }
  }, [current, path, requestApi])

  useEffect(() => { load() }, [load, refreshToken])

  useEffect(() => {
    if (!deadline) return undefined
    const timer = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(timer)
  }, [deadline])

  const remaining = deadline ? deadline - now : 0
  const open = sale && remaining > 0

  const undo = async () => {
    if (!sale || busy) return
    setBusy(true)
    setStatus(null)
    try {
      await requestApi('post', path, { order_id: sale.order_id })
      if (!current()) return
      const amount = sale.total_cents > 0 ? formatMoneyCents(sale.total_cents) : null
      setStatus({
        tone: 'success',
        message: amount
          ? t('doorKit.undo.done', { reference: sale.reference, amount })
          : t('doorKit.undo.doneFree', { reference: sale.reference }),
      })
      setSale(null)
      setConfirming(false)
      onUndone?.()
    } catch (err) {
      if (!current() || err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setStatus({ tone: 'error', message: err.response?.data?.error || t('doorKit.undo.error') })
      setConfirming(false)
      load()
    } finally {
      if (current()) setBusy(false)
    }
  }

  if (!open && !status) return null

  const tickets = (sale?.lines || [])
    .map(line => t('doorKit.undo.ticketLine', { quantity: line.quantity, name: line.name }))
    .join(', ')

  return (
    <section aria-labelledby={open ? 'undo-last-sale-title' : undefined} aria-label={open ? undefined : t('doorKit.undo.title')} className="rounded-xl border border-amber-200 bg-amber-50 p-4 sm:p-5" data-testid="undo-last-sale">
      {open && <>
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
            <h3 id="undo-last-sale-title" className="text-sm font-semibold text-amber-950">{t('doorKit.undo.title')}</h3>
            <p className="mt-1 text-sm text-amber-950">
              <span className="font-mono text-xs font-semibold">{sale.reference}</span>
              {' · '}{tickets}
              {sale.total_cents > 0 && <> · <span className="font-semibold tabular-nums">{formatMoneyCents(sale.total_cents)}</span></>}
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
              ? t('doorKit.undo.confirmBody', { amount: formatMoneyCents(sale.total_cents) })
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
      {status && <p role={status.tone === 'error' ? 'alert' : 'status'}
        className={`${open ? 'mt-2 ' : ''}text-sm font-medium ${status.tone === 'error' ? 'text-red-700' : 'text-emerald-800'}`}>
        {status.message}
      </p>}
    </section>
  )
}
