import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { CheckCircle2, RefreshCw, Search } from 'lucide-react'
import { formatMoneyCents } from '../../utils/money'
import UndoLastSale from './UndoLastSale'

const STATUS_LABELS = {
  completed: 'Paid',
  partially_refunded: 'Partially refunded',
  refunded: 'Refunded',
}

const ONLINE_CARD_METHODS = new Set(['door_card_link', 'door_card_keyed'])

export default function RecentBoxOfficeSales({
  eventId,
  requestApi,
  current,
  refreshToken = 0,
  onOpenReceipt,
  onOpenCardSale,
  onSaleUndone,
}) {
  const { t } = useTranslation()
  const [orders, setOrders] = useState(null)
  const [loading, setLoading] = useState(false)
  const [loadError, setLoadError] = useState(false)
  const [recoverKey, setRecoverKey] = useState('')
  const [recovering, setRecovering] = useState(false)
  const [recoverStatus, setRecoverStatus] = useState(null)
  const versionRef = useRef(0)
  const recoverVersionRef = useRef(0)

  const loadOrders = useCallback(async () => {
    const version = ++versionRef.current
    setLoading(true)
    setLoadError(false)
    try {
      const { data } = await requestApi('get', `/organizer/events/${eventId}/box_office/orders`)
      if (!current() || versionRef.current !== version) return
      setOrders(Array.isArray(data?.orders) ? data.orders : [])
    } catch (err) {
      if (!current() || versionRef.current !== version) return
      if (err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setLoadError(true)
    } finally {
      if (current() && versionRef.current === version) setLoading(false)
    }
  }, [current, eventId, requestApi])

  useEffect(() => {
    loadOrders()
  }, [loadOrders, refreshToken])

  const handleRecoverSubmit = async event => {
    event.preventDefault()
    const trimmed = recoverKey.trim()
    if (!trimmed || recovering) return
    const lookupVersion = ++recoverVersionRef.current
    setRecovering(true)
    setRecoverStatus(null)
    try {
      const { data } = await requestApi('get', `/organizer/events/${eventId}/box_office/recover`, {
        headers: { 'Idempotency-Key': trimmed },
      })
      if (!current() || recoverVersionRef.current !== lookupVersion) return
      const state = data?.state
      const isOnlineCardOrder = ONLINE_CARD_METHODS.has(data?.payment_method)
      if (state === 'completed' && data?.receipt) {
        setRecoverKey('')
        onOpenReceipt({ id: data.order_id, receipt: data.receipt, fresh: true })
      } else if (state === 'pending_payment') {
        if (isOnlineCardOrder && data?.order_id && data?.card_sale_accessible && onOpenCardSale) {
          setRecoverKey('')
          onOpenCardSale(data.order_id)
        } else {
          setRecoverStatus({
            tone: 'warning',
            message: t(isOnlineCardOrder && !data?.card_sale_accessible
              ? 'boxOfficeCashTable.recoverPendingPaymentNoCardAccess'
              : 'boxOfficeCashTable.recoverPendingPayment'),
          })
        }
      } else if (state === 'outcome_unknown') {
        if (data?.reason === 'in_progress') {
          setRecoverStatus({ tone: 'warning', message: t('boxOfficeCashTable.recoverInProgress') })
        } else if (isOnlineCardOrder && data?.order_id && data?.card_sale_accessible && onOpenCardSale) {
          setRecoverKey('')
          onOpenCardSale(data.order_id)
        } else {
          setRecoverStatus({
            tone: 'error',
            message: t(isOnlineCardOrder && !data?.card_sale_accessible
              ? 'boxOfficeCashTable.recoverOutcomeUnknownNoCardAccess'
              : 'boxOfficeCashTable.recoverOutcomeUnknown'),
          })
        }
      } else if (state === 'failed') {
        if (isOnlineCardOrder && data?.order_id && data?.card_sale_accessible && onOpenCardSale) {
          setRecoverKey('')
          onOpenCardSale(data.order_id)
        } else {
          setRecoverStatus({
            tone: 'info',
            message: t('boxOfficeCashTable.recoverFailed'),
          })
        }
      } else {
        setRecoverStatus({ tone: 'info', message: t('boxOfficeCashTable.recoverNotFound') })
      }
    } catch (err) {
      if (current() && recoverVersionRef.current === lookupVersion && err?.name !== 'AbortError' && err?.name !== 'CanceledError') {
        setRecoverStatus({
          tone: 'error',
          message: err.response?.data?.error || t('boxOfficeCashTable.recoverError'),
        })
      }
    } finally {
      if (current() && recoverVersionRef.current === lookupVersion) setRecovering(false)
    }
  }

  return (
    <div className="space-y-4">
      <UndoLastSale
        eventId={eventId}
        requestApi={requestApi}
        current={current}
        refreshToken={refreshToken}
        onUndone={onSaleUndone || loadOrders}
      />
      <section aria-labelledby="recent-box-office-sales-title" className="rounded-xl border border-neutral-200 bg-white p-4 sm:p-5">
        <div className="flex items-center justify-between gap-2">
          <h3 id="recent-box-office-sales-title" className="text-sm font-semibold uppercase tracking-wider text-neutral-600">
            {t('boxOfficeCashTable.recentSalesTitle')}
          </h3>
          <button
            type="button"
            onClick={loadOrders}
            disabled={loading}
            className="btn-secondary min-h-11 gap-1.5 !px-3 !py-1.5 text-xs"
          >
            <RefreshCw aria-hidden="true" className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
            {t('boxOfficeCashTable.recentSalesRefresh')}
          </button>
        </div>

        {loadError && (
          <p role="alert" className="mt-3 text-sm text-red-700">{t('boxOfficeCashTable.recentSalesError')}</p>
        )}
        {!loadError && orders === null && loading && (
          <p role="status" className="mt-3 text-sm text-neutral-600">{t('boxOfficeReceipt.loading')}</p>
        )}
        {!loadError && orders && orders.length === 0 && (
          <p className="mt-3 text-sm text-neutral-600">{t('boxOfficeCashTable.recentSalesEmpty')}</p>
        )}
        {orders && orders.length > 0 && (
          <ul className="mt-3 divide-y divide-neutral-100" data-testid="recent-sales-list">
            {orders.map(order => (
              <li key={order.id} className="flex flex-wrap items-center justify-between gap-3 py-3">
                <div className="min-w-0 flex-1 break-words [overflow-wrap:anywhere]">
                  <div className="flex flex-wrap items-center gap-1.5">
                    <span className="font-mono text-xs font-semibold text-neutral-900">{order.reference}</span>
                    {order.total_cents != null && (
                      <span className="text-sm font-semibold tabular-nums text-neutral-900">
                        {formatMoneyCents(order.total_cents)}
                      </span>
                    )}
                    {order.admitted && (
                      <span className="inline-flex items-center gap-1 rounded-full bg-emerald-100 px-2 py-0.5 text-xs font-semibold text-emerald-900">
                        <CheckCircle2 aria-hidden="true" className="h-3 w-3" />
                        {t('boxOfficeReceipt.admitted')}
                      </span>
                    )}
                  </div>
                  <p className="mt-0.5 text-xs text-neutral-600">
                    {[order.seller_name, order.sales_location, STATUS_LABELS[order.status] || order.status]
                      .filter(Boolean)
                      .join(' · ')}
                  </p>
                </div>
                <button
                  type="button"
                  onClick={() => onOpenReceipt({ id: order.id, fresh: true })}
                  className="btn-secondary min-h-11 shrink-0 !px-3 !py-2 text-xs"
                >
                  {t('boxOfficeCashTable.openReceipt')}
                </button>
              </li>
            ))}
          </ul>
        )}
      </section>

      <section aria-labelledby="recover-box-office-sale-title" className="rounded-xl border border-neutral-200 bg-white p-4 sm:p-5">
        <h3 id="recover-box-office-sale-title" className="text-sm font-semibold text-neutral-900">
          {t('boxOfficeCashTable.recoverTitle')}
        </h3>
        <p className="mt-1 text-xs text-neutral-600">{t('boxOfficeCashTable.recoverHelp')}</p>
        <form onSubmit={handleRecoverSubmit} className="mt-3 flex flex-col gap-2 sm:flex-row">
          <input
            type="text"
            aria-label={t('boxOfficeCashTable.recoverTitle')}
            placeholder={t('boxOfficeCashTable.recoverPlaceholder')}
            value={recoverKey}
            onChange={e => setRecoverKey(e.target.value)}
            maxLength={255}
            className="input min-h-11 flex-1 font-mono text-sm"
          />
          <button
            type="submit"
            disabled={recovering || !recoverKey.trim()}
            className="btn-secondary min-h-11 shrink-0 gap-1.5 !px-4 text-sm"
          >
            <Search aria-hidden="true" className="h-4 w-4" />
            {recovering ? t('boxOfficeCashTable.recoverChecking') : t('boxOfficeCashTable.recoverCheck')}
          </button>
        </form>
        {recoverStatus && (
          <p
            role={recoverStatus.tone === 'error' || recoverStatus.tone === 'warning' ? 'alert' : 'status'}
            className={`mt-2 text-xs ${
              recoverStatus.tone === 'error'
                ? 'text-red-700'
                : recoverStatus.tone === 'warning'
                  ? 'font-medium text-amber-900'
                  : 'text-neutral-700'
            }`}
          >
            {recoverStatus.message}
          </p>
        )}
      </section>
    </div>
  )
}
