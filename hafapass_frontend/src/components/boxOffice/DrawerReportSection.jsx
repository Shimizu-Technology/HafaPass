import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Download, Loader2, RefreshCw } from 'lucide-react'
import { formatMoneyCents } from '../../utils/money'
import { saveBlob } from '../../utils/download'

export default function DrawerReportSection({
  eventId,
  eventSlug,
  eventTimezone,
  requestApi,
  current,
  refreshToken = 0,
  defaultExpanded = false,
}) {
  const { t } = useTranslation()
  const [expanded, setExpanded] = useState(defaultExpanded)
  const [loaded, setLoaded] = useState(null)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState('')
  const [exporting, setExporting] = useState(false)
  const [exportError, setExportError] = useState('')
  const [fromInput, setFromInput] = useState('')
  const [toInput, setToInput] = useState('')
  const [applied, setApplied] = useState({ from: '', to: '' })
  const [voiding, setVoiding] = useState(null)
  const [voidReason, setVoidReason] = useState('')
  const [voidBusy, setVoidBusy] = useState(false)
  const [voidError, setVoidError] = useState('')
  const voidRequest = useRef(false)
  const loadVersion = useRef(0)

  const report = loaded?.filters === applied ? loaded.report : null
  const displayTimezone = eventTimezone || report?.timezone || 'Pacific/Guam'

  const fetchReport = useCallback(async (filters = applied) => {
    const version = ++loadVersion.current
    setLoading(true)
    setLoaded(null)
    setError('')
    setExportError('')
    try {
      const params = {}
      if (filters.from) params.from = filters.from
      if (filters.to) params.to = filters.to
      const { data } = await requestApi('get', `/organizer/events/${eventId}/box_office/drawer_report`, { params })
      if (!current() || loadVersion.current !== version) return
      setLoaded({ filters, report: data })
    } catch (err) {
      if (!current() || loadVersion.current !== version) return
      if (err?.name === 'AbortError' || err?.name === 'CanceledError') return
      setError(err.response?.data?.error || t('boxOfficeCashTable.drawerError'))
    } finally {
      if (current() && loadVersion.current === version) setLoading(false)
    }
  }, [applied, current, eventId, requestApi, t])

  useEffect(() => {
    if (!expanded) return
    fetchReport(applied)
  }, [expanded, applied, refreshToken, fetchReport])

  const handleApply = event => {
    event.preventDefault()
    setApplied({ from: fromInput, to: toInput })
  }

  const handleClear = () => {
    setFromInput('')
    setToInput('')
    setApplied({ from: '', to: '' })
  }

  const handleDownloadCsv = async () => {
    if (!report || loading || exporting) return
    setExporting(true)
    setExportError('')
    try {
      const params = {}
      if (applied.from) params.from = applied.from
      if (applied.to) params.to = applied.to
      const res = await requestApi('get', `/organizer/events/${eventId}/box_office/drawer_report_export`, {
        params,
        responseType: 'blob',
      })
      if (current()) saveBlob(res.data, `${eventSlug || `event-${eventId}`}-drawer-report.csv`)
    } catch (err) {
      if (current() && err?.name !== 'AbortError' && err?.name !== 'CanceledError') {
        setExportError(err.response?.data?.error || t('boxOfficeCashTable.drawerExportError'))
      }
    } finally {
      if (current()) setExporting(false)
    }
  }

  const voidPack = async event => {
    event.preventDefault()
    if (voidRequest.current || !voidReason.trim()) return
    voidRequest.current = true
    setVoidBusy(true)
    setVoidError('')
    try {
      await requestApi('post', `/organizer/events/${eventId}/box_office/offline_packs/${voiding}/void`, { reason: voidReason.trim() })
      if (!current()) return
      setVoiding(null)
      await fetchReport(applied)
    } catch {
      if (current()) setVoidError(t('offlineCash.voidError'))
    } finally {
      voidRequest.current = false
      if (current()) setVoidBusy(false)
    }
  }

  const currency = report?.currency || 'USD'
  const money = cents => formatMoneyCents(cents || 0, currency)

  return (
    <section
      aria-labelledby="box-office-drawer-report-title"
      className="rounded-xl border border-neutral-200 bg-white p-4 sm:p-5"
      data-testid="drawer-report-section"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 id="box-office-drawer-report-title" className="text-base font-semibold text-neutral-900">
            {t('boxOfficeCashTable.drawerTitle')}
          </h3>
          {report && (
            <p className="text-xs text-neutral-600">
              {report.scope === 'all'
                ? t('boxOfficeCashTable.drawerSubtitleAll')
                : t('boxOfficeCashTable.drawerSubtitleOwn')}
            </p>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {expanded && (
            <>
              <button
                type="button"
                onClick={() => fetchReport(applied)}
                disabled={loading}
                className="btn-secondary min-h-11 gap-1.5 !px-3 !py-2 text-xs"
              >
                <RefreshCw aria-hidden="true" className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
                {t('boxOfficeCashTable.recentSalesRefresh')}
              </button>
              <button
                type="button"
                onClick={handleDownloadCsv}
                disabled={exporting || loading || !report}
                className="btn-secondary min-h-11 gap-1.5 !px-3 !py-2 text-xs"
              >
                {exporting
                  ? <Loader2 aria-hidden="true" className="h-4 w-4 animate-spin" />
                  : <Download aria-hidden="true" className="h-4 w-4" />}
                {t('boxOfficeCashTable.downloadCsv')}
              </button>
            </>
          )}
          {!defaultExpanded && (
            <button
              type="button"
              aria-expanded={expanded}
              onClick={() => setExpanded(value => !value)}
              className="btn-secondary min-h-11 !px-3 !py-2 text-xs"
            >
              {expanded ? t('boxOfficeReceipt.close') : t('boxOfficeCashTable.drawerTitle')}
            </button>
          )}
        </div>
      </div>

      {expanded && (
        <div className="mt-4 space-y-5">
          <form onSubmit={handleApply} className="space-y-2">
            <p className="text-xs text-neutral-600" data-testid="drawer-shift-timezone-note">
              {t('boxOfficeCashTable.shiftTimezoneNote', { timezone: displayTimezone })}
            </p>
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-4 items-end">
              <div>
                <label htmlFor={`drawer-from-${eventId}`} className="mb-1 block text-xs font-medium text-neutral-700">
                  {t('boxOfficeCashTable.shiftFrom')} ({displayTimezone})
                </label>
                <input
                  id={`drawer-from-${eventId}`}
                  type="datetime-local"
                  value={fromInput}
                  onChange={e => setFromInput(e.target.value)}
                  className="input min-h-11 text-sm"
                />
              </div>
              <div>
                <label htmlFor={`drawer-to-${eventId}`} className="mb-1 block text-xs font-medium text-neutral-700">
                  {t('boxOfficeCashTable.shiftTo')} ({displayTimezone})
                </label>
                <input
                  id={`drawer-to-${eventId}`}
                  type="datetime-local"
                  value={toInput}
                  onChange={e => setToInput(e.target.value)}
                  className="input min-h-11 text-sm"
                />
              </div>
              <div className="flex gap-2 sm:col-span-2">
                <button type="submit" disabled={loading} className="btn-primary min-h-11 !px-4 !py-2 text-sm">
                  {t('boxOfficeCashTable.applyShift')}
                </button>
                {(applied.from || applied.to || fromInput || toInput) && (
                  <button type="button" onClick={handleClear} disabled={loading} className="btn-secondary min-h-11 !px-3 !py-2 text-sm">
                    {t('boxOfficeCashTable.clearShift')}
                  </button>
                )}
              </div>
            </div>
          </form>

          {error && <p role="alert" className="rounded-lg border border-red-200 bg-red-50 p-3 text-sm text-red-800">{error}</p>}
          {exportError && <p role="alert" className="rounded-lg border border-red-200 bg-red-50 p-3 text-sm text-red-800">{exportError}</p>}

          {loading && !report && (
            <p role="status" className="text-sm text-neutral-600">{t('boxOfficeReceipt.loading')}</p>
          )}

          {report?.offline_devices_unconfirmed > 0 && (
            <p role="status" className="rounded-lg bg-amber-50 p-3 text-sm font-medium text-amber-950">
              {t('offlineCash.drawerWarning', { count: report.offline_devices_unconfirmed })}
            </p>
          )}
          {report?.offline_over_allotment_orders > 0 && (
            <p role="status" className="rounded-lg bg-amber-50 p-3 text-sm font-medium text-amber-950">
              {t('offlineCash.overAllotment', { count: report.offline_over_allotment_orders })}
            </p>
          )}

          {[
            ['offline_capacity_extended_orders', 'capacityWarning'],
            ['offline_after_void_orders', 'afterVoidWarning'],
            ['offline_after_cancellation_orders', 'afterCancellationWarning'],
          ].map(([field, key]) => report?.[field] > 0 && (
            <p key={field} role="status" className="rounded-lg bg-amber-50 p-3 text-sm font-medium text-amber-950">
              {t(`offlineCash.${key}`, { count: report[field] })}
            </p>
          ))}
          {report?.offline_open_packs?.length > 0 && (
            <div className="space-y-2">
              <h4 className="font-semibold">{t('offlineCash.openPacks')}</h4>
              {report.offline_open_packs.map(pack => (
                <div key={pack.id} className="space-y-2 rounded-lg border border-neutral-200 p-3 text-sm">
                  <p>{t('offlineCash.packLabel', { id: pack.id, seller: pack.seller_name ?? t('offlineCash.unknownSeller'), location: pack.sales_location })}</p>
                  {voiding === pack.id ? (
                    <form className="space-y-2" onSubmit={voidPack}>
                      <p>{t('offlineCash.voidHelp')}</p>
                      <label className="block">
                        {t('offlineCash.voidReason')}
                        <textarea className="input mt-1 block w-full text-base" required maxLength={500} value={voidReason}
                          onChange={event => setVoidReason(event.target.value)} disabled={voidBusy} />
                      </label>
                      {voidError && <p role="alert" className="text-red-800">{voidError}</p>}
                      <div className="flex flex-wrap gap-2">
                        <button className="btn-primary min-h-11" disabled={voidBusy || !voidReason.trim()}>{t('offlineCash.confirmVoid')}</button>
                        <button type="button" className="btn-secondary min-h-11" disabled={voidBusy}
                          onClick={() => setVoiding(null)}>{t('offlineCash.cancelVoid')}</button>
                      </div>
                    </form>
                  ) : (
                    <button type="button" className="btn-secondary min-h-11" disabled={voidBusy}
                      onClick={() => { setVoidReason(''); setVoidError(''); setVoiding(pack.id) }}>{t('offlineCash.voidPack')}</button>
                  )}
                </div>
              ))}
            </div>
          )}

          {report && report.totals.orders_count === 0 && (
            <p className="text-sm text-neutral-600">{t('boxOfficeCashTable.drawerEmpty')}</p>
          )}

          {report && report.totals.orders_count > 0 && (
            <>
              <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
                <SummaryTile label={t('boxOfficeCashTable.orders')} value={String(report.totals.orders_count)} />
                <SummaryTile label={t('boxOfficeCashTable.tickets')} value={String(report.totals.tickets_count)} />
                <SummaryTile
                  label={t('boxOfficeCashTable.cash')}
                  value={money(report.totals.cash_cents)}
                  note={report.totals.cash_refunded_cents > 0 ? t('boxOfficeCashTable.refundedNote', { amount: money(report.totals.cash_refunded_cents) }) : null}
                />
                <SummaryTile
                  label={t('boxOfficeCashTable.card')}
                  value={money(report.totals.card_cents)}
                  note={report.totals.card_refunded_cents > 0 ? t('boxOfficeCashTable.refundedNote', { amount: money(report.totals.card_refunded_cents) }) : null}
                />
              </div>

              <BreakdownTable
                title={t('boxOfficeCashTable.bySeller')}
                firstColLabel={t('boxOfficeCashTable.seller')}
                rows={report.by_seller.map(row => ({ key: `${row.seller_id ?? 'none'}-${row.seller_name}`, label: row.seller_name, ...row }))}
                totals={report.totals}
                money={money}
                t={t}
              />

              <BreakdownTable
                title={t('boxOfficeCashTable.byLocation')}
                firstColLabel={t('boxOfficeCashTable.location')}
                rows={report.by_location.map(row => ({ key: row.location, label: row.location, ...row }))}
                totals={report.totals}
                money={money}
                t={t}
              />
            </>
          )}
        </div>
      )}
    </section>
  )
}

function SummaryTile({ label, value, note }) {
  return (
    <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
      <p className="text-xs font-medium text-neutral-600">{label}</p>
      <p className="mt-1 text-lg font-bold tabular-nums text-neutral-950">{value}</p>
      {note && <p className="mt-0.5 text-xs text-neutral-600">{note}</p>}
    </div>
  )
}

function BreakdownTable({ title, firstColLabel, rows, totals, money, t }) {
  return (
    <div>
      <h4 className="mb-2 text-xs font-semibold uppercase tracking-wide text-neutral-500">{title}</h4>
      <div className="overflow-x-auto">
        <table role="table" aria-label={title} className="w-full text-sm max-sm:block sm:min-w-[440px] print:table print:min-w-0">
          <thead className="max-sm:sr-only print:not-sr-only" role="rowgroup">
            <tr role="row" className="border-b border-neutral-200 text-left text-xs text-neutral-600">
              <th role="columnheader" scope="col" className="pb-2 pr-3 font-medium">{firstColLabel}</th>
              <th role="columnheader" scope="col" className="pb-2 px-2 text-right font-medium">{t('boxOfficeCashTable.orders')}</th>
              <th role="columnheader" scope="col" className="pb-2 px-2 text-right font-medium">{t('boxOfficeCashTable.tickets')}</th>
              <th role="columnheader" scope="col" className="pb-2 px-2 text-right font-medium">{t('boxOfficeCashTable.cash')}</th>
              <th role="columnheader" scope="col" className="pb-2 px-2 text-right font-medium">{t('boxOfficeCashTable.card')}</th>
              <th role="columnheader" scope="col" className="pb-2 pl-2 text-right font-medium">{t('boxOfficeCashTable.total')}</th>
            </tr>
          </thead>
          <tbody role="rowgroup" className="divide-y divide-neutral-100 max-sm:block max-sm:space-y-2 max-sm:divide-y-0 print:table-row-group">
            {rows.map(row => (
              <tr role="row" key={row.key} className="max-sm:grid max-sm:grid-cols-2 max-sm:gap-x-3 max-sm:rounded-lg max-sm:border max-sm:border-neutral-200 max-sm:p-3 print:table-row">
                <th role="rowheader" scope="row" className="font-[inherit] py-2 pr-3 font-medium text-neutral-900 break-words [overflow-wrap:anywhere] text-left max-sm:col-span-2 max-sm:p-0 print:table-cell">{row.label}</th>
                <td role="cell" className="py-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.orders')}</span>
                  {row.orders_count}
                </td>
                <td role="cell" className="py-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.tickets')}</span>
                  {row.tickets_count}
                </td>
                <td role="cell" className="py-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.cash')}</span>
                  {money(row.cash_cents)}
                  {row.cash_refunded_cents > 0 && (
                    <span className="block text-xs text-neutral-500">
                      {t('boxOfficeCashTable.refundedNote', { amount: money(row.cash_refunded_cents) })}
                    </span>
                  )}
                </td>
                <td role="cell" className="py-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.card')}</span>
                  {money(row.card_cents)}
                </td>
                <td role="cell" className="py-2 pl-2 text-right font-semibold tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.total')}</span>
                  {money(row.total_cents)}
                </td>
              </tr>
            ))}
          </tbody>
          <tfoot role="rowgroup" className="max-sm:mt-2 max-sm:block print:table-footer-group">
            <tr role="row" className="max-sm:grid max-sm:grid-cols-2 max-sm:gap-x-3 max-sm:rounded-lg max-sm:border max-sm:border-neutral-200 max-sm:p-3 print:table-row border-t border-neutral-200 font-semibold text-neutral-950">
              <th role="rowheader" scope="row" className="pt-2 pr-3 text-left max-sm:col-span-2 max-sm:p-0 print:table-cell">{t('boxOfficeCashTable.total')}</th>
              <td role="cell" className="pt-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.orders')}</span>
                  {totals.orders_count}
                </td>
              <td role="cell" className="pt-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.tickets')}</span>
                  {totals.tickets_count}
                </td>
              <td role="cell" className="pt-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.cash')}</span>
                  {money(totals.cash_cents)}
                </td>
              <td role="cell" className="pt-2 px-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.card')}</span>
                  {money(totals.card_cents)}
                </td>
              <td role="cell" className="pt-2 pl-2 text-right tabular-nums max-sm:py-1 max-sm:px-0 max-sm:text-left print:table-cell">
                  <span aria-hidden="true" className="block text-xs font-medium text-neutral-600 sm:hidden print:hidden">{t('boxOfficeCashTable.total')}</span>
                  {money(totals.total_cents)}
                </td>
            </tr>
          </tfoot>
        </table>
      </div>
    </div>
  )
}
