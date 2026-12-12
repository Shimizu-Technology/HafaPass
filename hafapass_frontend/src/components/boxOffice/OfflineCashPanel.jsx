import { useEffect, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Minus, Plus } from 'lucide-react'
import { formatMoneyCents } from '../../utils/money'
import { parseDollarInput } from '../../utils/cashTender'
import { packSaleTime } from '../../utils/offlineCashJournal'
import { saveBlob } from '../../utils/download'
import QuickTenderPanel from './QuickTenderPanel'

export default function OfflineCashPanel({
  offline, event, location, admittingLocation, pendingSale, onRecover, current,
}) {
  const { t } = useTranslation()
  const [allotments, setAllotments] = useState({})
  const [preparing, setPreparing] = useState(false)
  const [cart, setCart] = useState({})
  const [tender, setTender] = useState({ mode: 'none', cents: null, custom: '' })
  const [last, setLast] = useState(null)
  const [exported, setExported] = useState({})
  const [confirming, setConfirming] = useState(null)
  const [clock, setClock] = useState(Date.now)
  const { journal, online, active, setActive, busy, saving, error, prepare, queueCash, sync, close, handoff, resolveAttention, releaseUndone } = offline
  const pack = journal?.pack
  // Match the server-side pack issue rule: offline cash packs are only
  // allowed for events with an all-ages effective rule. Restricted events
  // (18+/21+) hide the prepare form before issue even fires.
  const eventIsRestricted = event?.age_restriction && event.age_restriction !== 'all_ages'
  const prepareTypes = eventIsRestricted ? [] : event?.ticket_types?.flatMap(type => {
    const holds = event.box_office_held_inventory?.[type.id] ?? []
    const available = holds.filter(hold => hold.sales_location === location)
      .reduce((sum, hold) => sum + hold.remaining_quantity, 0)
    return available > 0 && !type.is_pass && type.door_check_mode !== 'verify' ? [{ ...type, available }] : []
  }) ?? []

  useEffect(() => {
    if (!pack || !active) return
    const timer = window.setInterval(() => setClock(Date.now()), 1000)
    return () => window.clearInterval(timer)
  }, [active, pack])

  const closeTime = Date.parse(pack?.expires_at)
  const packTime = clock + (pack?.clockOffset ?? 0)
  // A sealed handoff (locally pending OR server-confirmed) also freezes
  // sales (design-p1.md:122).
  // Sales that synced but were routed to manager review: the cash was taken
  // and the order exists, but nobody was admitted automatically. Kept apart
  // from upload failures so these completed orders are never re-submitted.
  const reviewSales = [journal?.synced, ...(journal?.archives ?? []).map(archive => archive.synced)]
    .flatMap(synced => Object.values(synced ?? {}))
    .filter(sale => sale?.manager_review)
  const sealPending = Boolean(pack && journal?.handoffPending?.packId === pack.id)
  const sealed = Boolean(pack?.handoff_confirmed_at) || sealPending
  const unavailable = !pack || pack.voided || pack.terminal || journal.closing || sealed ||
    packTime >= closeTime || packTime < Date.parse(pack.opens_at)
  const recoverable = pendingSale?.payload?.payment_method === 'door_cash' && pendingSale.payload.admit_now &&
    !pendingSale.payload.seat_hold_token && pendingSale.payload.sales_location === pack?.sales_location
  const quantities = recoverable
    ? Object.fromEntries(pendingSale.payload.line_items.map(item => [item.ticket_type_id, item.quantity]))
    : cart
  const total = pack?.items.reduce((sum, type) => sum + type.unit_price_cents * (quantities[type.ticket_type_id] ?? 0), 0) ?? 0
  const count = Object.values(quantities).reduce((sum, value) => sum + value, 0)
  const validCart = Boolean(pack && count > 0 && count <= 100 && Object.entries(quantities).every(([id, quantity]) => {
    if (!quantity) return true
    const item = pack.items.find(type => String(type.ticket_type_id) === id)
    return item && quantity <= item.remaining && (!item.max_per_order || quantity <= item.max_per_order)
  }) && (!recoverable || total === pendingSale.total_cents))
  const tendered = tender.mode === 'exact' ? total : tender.mode === 'custom' ? parseDollarInput(tender.custom) : tender.cents
  const attention = journal?.attention ?? []
  const pending = [...(journal?.queue ?? []), ...attention]
  const pendingCount = pending.length
  const pendingTotal = pending.reduce((sum, sale) => sum + sale.total_cents, 0)
  const exportAttention = () => {
    saveBlob(new Blob([JSON.stringify(attention, null, 2)], { type: 'application/json' }),
      `offline-cash-attention-${pack.event_id}-${pack.id}.json`)
    setExported(previous => ({ ...previous, ...Object.fromEntries(attention.map(sale => [sale.key, true])) }))
  }
  const disabled = unavailable || saving || Boolean(pendingSale && !recoverable)
  const setQuantity = (id, quantity) => setCart(previous => ({ ...previous, [id]: quantity }))
  const resetTender = () => setTender({ mode: 'none', cents: null, custom: '' })
  const sell = async () => {
    if (disabled || !validCart || packSaleTime(pack) === null) return
    const sale = await queueCash(quantities, total === 0 ? 0 : tendered, recoverable ? pendingSale : null)
    if (!sale || !current()) return
    if (recoverable) onRecover()
    setLast({ count, change: sale.change_cents })
    setCart({})
    resetTender()
  }

  if (!active && !pack && (!event || event.assigned_seating)) return null

  return (
    <section className="mb-4 space-y-3 rounded-xl border border-neutral-200 bg-white p-4" aria-label={t('offlineCash.title')}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h2 className="font-semibold">{t('offlineCash.title')}</h2>
          {pack && <p className="text-sm text-neutral-600">{pack.event_title} · {pack.sales_location}</p>}
        </div>
        {pack && !active && <button type="button" className="btn-secondary min-h-11" onClick={() => { setClock(Date.now()); setActive(true) }}>{t('offlineCash.useOffline')}</button>}
        {active && online && <button type="button" className="btn-secondary min-h-11" onClick={() => setActive(false)}>{t('offlineCash.useOnline')}</button>}
        {!pack && !active && admittingLocation && online && journal && (
          <button type="button" className="btn-secondary min-h-11" disabled={busy || Boolean(pendingSale)}
            aria-expanded={preparing} onClick={() => setPreparing(value => !value)}>{t('offlineCash.prepare')}</button>
        )}
      </div>

      {!pack && !active && preparing && admittingLocation && (
        <form className="space-y-3" key={location} onSubmit={e => {
          e.preventDefault()
          void prepare(location, prepareTypes.filter(type => allotments[type.id] > 0)
            .map(type => ({ ticket_type_id: type.id, quantity: Number(allotments[type.id]) })))
        }}>
          <p className="text-sm text-neutral-700">{t('offlineCash.prepareHelp', { location })}</p>
          {prepareTypes.length ? prepareTypes.map(type => (
            <label key={type.id} className="flex items-center justify-between gap-2 text-sm">
              <span>{type.name} · {t('offlineCash.available', { count: type.available })}</span>
              <input type="number" min="0" max={type.available} inputMode="numeric" value={allotments[type.id] ?? ''}
                onChange={e => setAllotments(previous => ({ ...previous, [type.id]: e.target.value }))}
                className="input min-h-11 w-24 text-base" />
            </label>
          )) : <p className="text-sm text-neutral-700">{t('offlineCash.noHold')}</p>}
          <button className="btn-primary min-h-11" disabled={busy || !prepareTypes.some(type => allotments[type.id] > 0)}>
            {t('offlineCash.download')}
          </button>
        </form>
      )}

      {error && <p role="alert" className="text-sm text-red-800">
        {t(`offlineCash.${error}`, { defaultValue: t('offlineCash.genericError', { defaultValue: 'Something went wrong. Try again.' }) })}
      </p>}
      {pack && (
        <div className="space-y-2">
          <p role="status" className="text-sm font-medium">{t('offlineCash.pending', { count: pendingCount, total: formatMoneyCents(pendingTotal) })}</p>
          {pack.handoff_confirmed_at && (
            <p role="status" className="rounded-lg bg-emerald-50 p-2 text-sm text-emerald-950">
              {t('offlineCash.handoffConfirmed', { defaultValue: 'Stopped and handed off.' })}
            </p>
          )}
          {sealPending && !pack.handoff_confirmed_at && (
            <p role="status" className="rounded-lg bg-amber-50 p-2 text-sm text-amber-950">
              {t('offlineCash.handoffPending', { defaultValue: 'Stop queued. Sealing journal and handing off…' })}
            </p>
          )}
          <div className="flex flex-wrap gap-2">
            {journal.queue.length > 0 && <button type="button" className="btn-secondary min-h-11" disabled={!online || busy} onClick={sync}>{t('offlineCash.sync')}</button>}
            {online && !pack.handoff_confirmed_at && (
              <button type="button" className="btn-secondary min-h-11" data-testid="handoff-offline-pack" disabled={busy || saving}
                onClick={async () => { setPreparing(false); setAllotments({}); await handoff() }}>
                {t('offlineCash.handoff', { defaultValue: 'Stop and hand off' })}
              </button>
            )}
            {online && pendingCount === 0 && pack.handoff_confirmed_at && (
              <button type="button" className="btn-secondary min-h-11" disabled={busy || saving}
                onClick={() => { setPreparing(false); setAllotments({}); void close() }}>{t('offlineCash.close')}</button>
            )}
          </div>
        </div>
      )}

      {reviewSales.length > 0 && (
        <div role="alert" data-testid="manager-review-sales" className="space-y-1 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
          <h3 className="font-semibold">
            {t('offlineCash.managerReview', { count: reviewSales.length, defaultValue: 'Needs manager review: nobody was admitted automatically' })}
          </h3>
          <p>{t('offlineCash.managerReviewHelp', { defaultValue: 'These sales synced and the cash is recorded, but the age rule changed or the sale time could not be proven. Do not sell again. A manager admits these buyers after checking ID.' })}</p>
          <ul className="list-disc pl-5">
            {reviewSales.map(sale => (
              <li key={sale.key}>
                {sale.order_reference ?? `#${sale.order_id}`} · {formatMoneyCents(sale.total_cents ?? 0)}
              </li>
            ))}
          </ul>
        </div>
      )}

      {attention.length > 0 && (
        <div className="space-y-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
          <h3 className="font-semibold">{t('offlineCash.attention', { count: attention.length })}</h3>
          <p>{t('offlineCash.attentionHelp')}</p>
          <ul className="divide-y divide-amber-200">
            {attention.map(sale => (
              <li key={sale.key} className="space-y-1 py-2">
                <p className="font-semibold">{sale.sales_location} · {formatMoneyCents(sale.total_cents)}</p>
                <p>{new Date(sale.occurred_at).toLocaleString(undefined, { timeZoneName: 'short' })}</p>
                <p>{sale.line_items.map(item => `${item.quantity} × ${pack.items.find(type => type.ticket_type_id === item.ticket_type_id)?.name ?? item.ticket_type_id} (${formatMoneyCents(item.unit_price_cents)})`).join(', ')}</p>
                <p>{t('offlineCash.attentionTender', { tender: formatMoneyCents(sale.tendered_cents), change: formatMoneyCents(sale.change_cents) })}</p>
                <p className="break-all font-mono text-xs">{sale.key}</p>
                <p>{sale.refusal.message || t(`offlineCash.refusals.${sale.refusal.code}`, {
                  defaultValue: t('offlineCash.refusals.generic', { status: sale.refusal.status }),
                })}</p>
                {sale.refusal?.reason === 'sale_undone' ? (
                  <button type="button" className="btn-secondary min-h-11" disabled={busy}
                    onClick={() => releaseUndone(sale.key)}>{t('offlineCash.releaseUndone')}</button>
                ) : exported[sale.key] && (confirming === sale.key ? (
                  <div className="space-y-2">
                    <p>{t('offlineCash.confirmRecorded')}</p>
                    <div className="flex flex-wrap gap-2">
                      <button type="button" className="btn-primary min-h-11" disabled={busy}
                        onClick={async () => { await resolveAttention(sale.key); setConfirming(null) }}>{t('offlineCash.recordedByHand')}</button>
                      <button type="button" className="btn-secondary min-h-11"
                        onClick={() => setConfirming(null)}>{t('offlineCash.cancelVoid')}</button>
                    </div>
                  </div>
                ) : (
                  <button type="button" className="btn-secondary min-h-11"
                    onClick={() => setConfirming(sale.key)}>{t('offlineCash.resolve')}</button>
                ))}
              </li>
            ))}
          </ul>
          <button type="button" className="btn-secondary min-h-11" onClick={exportAttention}>{t('offlineCash.exportAttention')}</button>
        </div>
      )}

      {active && (
        <div className="space-y-3">
          <p role="status" className="rounded-lg bg-amber-50 p-3 text-sm font-semibold text-amber-950">{t('offlineCash.mode')}</p>
          {!pack && <p className="text-sm text-neutral-700">{t('offlineCash.noPack')}</p>}
          {pack && unavailable && <p role="status" className="text-sm text-neutral-700">
            {sealed
              ? t('offlineCash.sealed', { defaultValue: 'Offline sales are stopped while the handoff lands.' })
              : t(pack.voided || pack.terminal === 'voided' ? 'offlineCash.voided' : pack.terminal || journal.closing ? 'offlineCash.closing' : packTime >= closeTime ? 'offlineCash.expired' : 'offlineCash.early')}
          </p>}
          {pack && !unavailable && pack.items.every(type => type.remaining === 0) &&
            <p role="status" className="text-sm font-medium text-amber-950">{t('offlineCash.exhausted')}</p>}
          {pendingSale && <p role="status" className="text-sm text-amber-950">{t(recoverable && validCart ? 'offlineCash.recover' : 'offlineCash.unresolved')}</p>}
          {last && <p role="status" className="rounded-lg bg-emerald-50 p-3 font-semibold text-emerald-950">
            {t('offlineCash.admitted', { count: last.count, change: formatMoneyCents(last.change) })}
          </p>}
          {pack?.items.map(type => {
            const id = type.ticket_type_id
            const quantity = quantities[id] ?? 0
            return (
              <div key={id} className="flex items-center justify-between gap-2 border-b border-neutral-200 py-2">
                <div className="min-w-0 break-words">
                  <p className="font-medium">{type.name}</p>
                  <p className="text-sm">{formatMoneyCents(type.unit_price_cents)} · {t('offlineCash.available', { count: type.remaining })}</p>
                </div>
                <div className="flex shrink-0 items-center gap-2">
                  <button type="button" className="btn-secondary h-11 w-11 !p-0" aria-label={t('offlineCash.remove', { name: type.name })}
                    disabled={disabled || recoverable || quantity <= 0} onClick={() => setQuantity(id, quantity - 1)}><Minus size={18} /></button>
                  <span className="min-w-5 text-center tabular-nums">{quantity}</span>
                  <button type="button" className="btn-secondary h-11 w-11 !p-0" aria-label={t('offlineCash.add', { name: type.name })}
                    disabled={disabled || recoverable || quantity >= Math.min(type.remaining, type.max_per_order ?? 100) || count >= 100}
                    onClick={() => setQuantity(id, quantity + 1)}><Plus size={18} /></button>
                </div>
              </div>
            )
          })}
          {validCart && !unavailable && (
            <>
              <QuickTenderPanel totalCents={total} tenderMode={tender.mode} tenderCents={tender.cents} customInput={tender.custom}
                disabled={disabled} onSelectExact={() => setTender({ mode: 'exact', cents: total, custom: '' })}
                onSelectPreset={cents => setTender({ mode: 'preset', cents, custom: '' })}
                onCustomChange={custom => setTender({ mode: 'custom', cents: null, custom })} onClear={resetTender} />
              <button type="button" className="btn-primary min-h-12 w-full" onClick={sell}
                disabled={disabled || (total > 0 && (!Number.isSafeInteger(tendered) || tendered < total))}>
                {t('offlineCash.sell', { total: formatMoneyCents(total) })}
              </button>
            </>
          )}
        </div>
      )}
    </section>
  )
}
