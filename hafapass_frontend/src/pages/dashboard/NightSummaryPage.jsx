import { useCallback, useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { Link, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import { AlertTriangle, CheckCircle2, Download, Loader2, Printer, RefreshCw } from 'lucide-react'
import apiClient from '../../api/client'
import EventWorkspace from '../../components/EventWorkspace'
import NoAccessNotice from '../../components/NoAccessNotice'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import { saveBlob } from '../../utils/download'
import { eventTimeZone, formatEventDateTime } from '../../utils/eventTime'
import { formatMoneyCents } from '../../utils/money'
import './doorKitPrint.css'

// End-of-night summary. Every amount comes from the API, which regroups the
// drawer report and payout statement; this page only lays them out.

export default function NightSummaryPage() {
  const { id } = useParams()
  const path = `/dashboard/events/${id}/night-summary`
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(path)
  if (!visit.active) return null
  if (!identity.ready) return <p role="status" className="p-6">Preparing your account…</p>
  return <NightSummarySession key={`${identity.accountKey}:${identity.organizationId}:${id}:${visit.generation}`} id={id} path={path} identity={identity} />
}

function NightSummarySession({ id, path, identity }) {
  const { t } = useTranslation()
  const { current, beginRequest } = useOrganizerRequests(identity, path)
  const [state, setState] = useState({ status: 'loading', data: null, error: null })
  const [exporting, setExporting] = useState(false)
  const [exportError, setExportError] = useState('')
  const loadRequest = useRef(null)

  const load = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    loadRequest.current?.controller.abort()
    loadRequest.current = request
    const applies = () => request.current() && loadRequest.current === request
    setState(previous => ({ status: previous.data ? 'refreshing' : 'loading', data: previous.data, error: null }))
    try {
      const response = await apiClient.get(`/organizer/events/${id}/night_summary`, request.config)
      if (applies()) setState({ status: 'ready', data: response.data, error: null })
    } catch (error) {
      if (!applies() || error?.name === 'AbortError' || error?.name === 'CanceledError') return
      setState({ status: 'error', data: null, error: error.response?.status === 403 ? 'denied' : 'failed' })
    } finally { request.release() }
  }, [beginRequest, id])
  useEffect(() => { load() }, [load])

  const download = async () => {
    if (exporting) return
    const request = beginRequest()
    if (!request) return
    setExporting(true); setExportError('')
    try {
      const response = await apiClient.get(`/organizer/events/${id}/night_summary/export`, { ...request.config, responseType: 'blob' })
      if (request.current()) saveBlob(response.data, `${state.data?.event?.slug || `event-${id}`}-night-summary.csv`)
    } catch (error) {
      if (request.current() && error?.name !== 'AbortError' && error?.name !== 'CanceledError') setExportError(t('doorKit.summary.downloadError'))
    } finally {
      request.release()
      if (current()) setExporting(false)
    }
  }

  const data = state.data
  let body
  if (!data && state.status === 'loading') {
    body = <div aria-busy="true"><p role="status" className="sr-only">{t('doorKit.summary.loading')}</p><div className="h-64 animate-pulse rounded-2xl bg-neutral-100 motion-reduce:animate-none" /></div>
  } else if (state.status === 'error') {
    body = state.error === 'denied'
      ? <NoAccessNotice title={t('doorKit.summary.title')} detail={t('doorKit.summary.denied')} />
      : <div role="alert" className="rounded-2xl border border-neutral-200 bg-white p-6 text-sm text-neutral-700">
        <p>{t('doorKit.summary.error')}</p>
        <button type="button" onClick={load} className="btn-secondary mt-4 min-h-11 !px-4 text-sm">{t('doorKit.summary.retry')}</button>
      </div>
  } else {
    body = <>
      <div className="mb-5 grid grid-cols-1 gap-2 sm:flex sm:flex-wrap" data-print="hide">
        <button type="button" onClick={() => window.print()} className="btn-secondary min-h-11 gap-2 !px-4 text-sm"><Printer aria-hidden="true" className="h-4 w-4" />{t('doorKit.summary.print')}</button>
        <button type="button" onClick={download} disabled={exporting} className="btn-secondary min-h-11 gap-2 !px-4 text-sm">
          {exporting ? <Loader2 aria-hidden="true" className="h-4 w-4 animate-spin" /> : <Download aria-hidden="true" className="h-4 w-4" />}{t('doorKit.summary.download')}
        </button>
        <button type="button" onClick={load} disabled={state.status === 'refreshing'} className="btn-secondary min-h-11 gap-2 !px-4 text-sm">
          <RefreshCw aria-hidden="true" className={`h-4 w-4 ${state.status === 'refreshing' ? 'animate-spin' : ''}`} />{t('doorKit.summary.refresh')}
        </button>
      </div>
      {exportError && <p role="alert" className="mb-4 text-sm text-red-700">{exportError}</p>}
      <SummaryBody data={data} eventId={id} t={t} />
      {createPortal(
        <div className="door-kit-print" aria-hidden="true">
          <div className="night-summary-page">
            <h1 className="text-2xl font-bold">{t('doorKit.summary.title')}</h1>
            <SummaryBody data={data} eventId={id} t={t} print />
          </div>
        </div>,
        document.body,
      )}
    </>
  }

  return <EventWorkspace eventId={id}>
    <div className="mx-auto max-w-4xl" data-testid="night-summary">
      <header className="mb-5">
        <h1 className="text-2xl font-bold text-neutral-950 sm:text-3xl">{t('doorKit.summary.title')}</h1>
        <p className="mt-1 text-sm text-neutral-600">{t('doorKit.summary.description')}</p>
      </header>
      {body}
    </div>
  </EventWorkspace>
}

const CHANNELS = ['online', 'online_free', 'door_card', 'door_cash', 'comps']

function Section({ title, children, help, print }) {
  return <section className={`mt-5 rounded-2xl border border-neutral-200 bg-white ${print ? 'p-3' : 'p-4 sm:p-5'}`}>
    <h2 className="text-base font-semibold text-neutral-950">{title}</h2>
    {help && <p className="mt-1 text-sm text-neutral-600">{help}</p>}
    {children}
  </section>
}

function Figure({ label, value, detail }) {
  return <div className="rounded-xl bg-neutral-50 p-3">
    <dt className="text-xs font-medium text-neutral-600">{label}</dt>
    <dd className="mt-1 text-xl font-bold tabular-nums text-neutral-950">{value}</dd>
    {detail && <dd className="mt-0.5 text-xs text-neutral-600">{detail}</dd>}
  </div>
}

const cellClass = 'py-2 pr-3 text-left align-top'
const numberClass = 'py-2 pl-3 text-right align-top tabular-nums'

function SummaryBody({ data, eventId, t, print = false }) {
  const money = cents => (cents == null ? '—' : formatMoneyCents(cents, data.currency || 'USD'))
  const amounts = data.includes_amounts
  const zone = eventTimeZone(data.event?.timezone)
  const channels = Object.fromEntries((data.channels || []).map(row => [row.key, row]))
  return <>
    <p className="text-sm text-neutral-700">
      <span className="font-semibold text-neutral-900">{data.event?.title}</span>
      {' · '}{t('doorKit.summary.generatedAt', { time: formatEventDateTime(data.generated_at, zone, { locale: 'en-US' }) })}
    </p>
    {amounts && (data.reconciles
      ? <p className="mt-3 flex items-start gap-2 rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900"><CheckCircle2 aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />{t('doorKit.summary.reconciles')}</p>
      : <p role={print ? undefined : 'alert'} className="mt-3 flex items-start gap-2 rounded-xl border border-red-300 bg-red-50 p-3 text-sm text-red-900"><AlertTriangle aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />{t('doorKit.summary.doesNotReconcile')}</p>)}
    {!amounts && <p className="mt-3 text-sm text-neutral-600">{t('doorKit.summary.countsOnly')}</p>}

    {amounts && data.payout && <Section title={t('doorKit.summary.payoutTitle')} print={print}>
      <dl className="mt-3 grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
        <Figure label={t('doorKit.summary.doorCash')} value={money(data.payout.door_cash_cents)} detail={t('doorKit.summary.withYou')} />
        {data.payout.organizer_terminal_cents !== 0 && <Figure label={t('doorKit.summary.terminal')} value={money(data.payout.organizer_terminal_cents)}
          detail={`${t('doorKit.summary.terminalDetail')} ${t('doorKit.summary.withYou')}`} />}
        <Figure label={t('doorKit.summary.hafapassHolds')} value={money(data.payout.hafapass_holds_cents)} detail={t('doorKit.summary.hafapassHoldsDetail')} />
        <Figure label={t('doorKit.summary.netProceeds')} value={money(data.payout.net_proceeds_cents)} detail={t('doorKit.summary.netProceedsDetail')} />
        <Figure label={t('doorKit.summary.transferred')} value={money(data.payout.transferred_cents)}
          detail={data.payout.in_progress_cents > 0 ? `${t('doorKit.summary.inProgress')}: ${money(data.payout.in_progress_cents)}` : null} />
        {data.payout.reserve_held_cents > 0 && <Figure label={t('doorKit.summary.reserve')} value={money(data.payout.reserve_held_cents)} />}
        <Figure label={data.payout.still_to_come_cents < 0 ? t('doorKit.summary.youOwe') : t('doorKit.summary.stillToCome')}
          value={money(Math.abs(data.payout.still_to_come_cents))} detail={data.payout.status_label} />
      </dl>
      {!print && <p className="mt-3 flex flex-wrap gap-x-4 text-sm">
        <Link to={`/dashboard/events/${eventId}/statement`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline underline-offset-2">{t('doorKit.summary.statementLink')}</Link>
        <Link to={`/dashboard/events/${eventId}/box-office`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline underline-offset-2">{t('doorKit.summary.drawerLink')}</Link>
      </p>}
    </Section>}

    <Section title={t('doorKit.summary.channelsTitle')} print={print}>
      <div className="mt-3 overflow-x-auto">
        <table className="w-full min-w-[18rem] text-sm">
          <thead><tr className="text-left text-xs text-neutral-600">
            <th scope="col" className={`${cellClass} font-medium`}>{t('doorKit.summary.columnChannel')}</th>
            <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnTickets')}</th>
            <th scope="col" className={`${numberClass} hidden font-medium sm:table-cell`}>{t('doorKit.summary.columnOrders')}</th>
            {amounts && <th scope="col" className={`${numberClass} hidden font-medium sm:table-cell`}>{t('doorKit.summary.columnRefunded')}</th>}
            {amounts && <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnNet')}</th>}
          </tr></thead>
          <tbody className="divide-y divide-neutral-100">
            {CHANNELS.map(key => channels[key] && <tr key={key}>
              <th scope="row" className={`${cellClass} font-medium text-neutral-900`}>{t(`doorKit.summary.channel.${key}`)}</th>
              <td className={numberClass}>{channels[key].tickets_count}</td>
              <td className={`${numberClass} hidden sm:table-cell`}>{channels[key].orders_count}</td>
              {amounts && <td className={`${numberClass} hidden sm:table-cell`}>{money(channels[key].refunded_cents)}</td>}
              {amounts && <td className={`${numberClass} font-semibold`}>{money(channels[key].net_cents)}</td>}
            </tr>)}
          </tbody>
          {data.channel_totals && <tfoot><tr className="border-t border-neutral-300 font-semibold">
            <th scope="row" className={cellClass}>{t('doorKit.summary.total')}</th>
            <td className={numberClass}>{data.channel_totals.tickets_count}</td>
            <td className={`${numberClass} hidden sm:table-cell`}>{data.channel_totals.orders_count}</td>
            {amounts && <td className={`${numberClass} hidden sm:table-cell`}>{money(data.channel_totals.refunded_cents)}</td>}
            {amounts && <td className={numberClass}>{money(data.channel_totals.net_cents)}</td>}
          </tr></tfoot>}
        </table>
      </div>
    </Section>

    <Section title={t('doorKit.summary.typesTitle')} help={t('doorKit.summary.typesNote')} print={print}>
      <div className="mt-3 overflow-x-auto">
        <table className="w-full min-w-[18rem] text-sm">
          <thead><tr className="text-left text-xs text-neutral-600">
            <th scope="col" className={`${cellClass} font-medium`}>{t('doorKit.summary.columnType')}</th>
            <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnSold')}</th>
            <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnValid')}</th>
            {amounts && <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnGross')}</th>}
          </tr></thead>
          <tbody className="divide-y divide-neutral-100">
            {(data.ticket_types || []).map(row => <tr key={row.name}>
              <th scope="row" className={`${cellClass} break-words font-medium text-neutral-900 [overflow-wrap:anywhere]`}>
                {row.name}
                {row.free && <span className="ml-2 rounded bg-neutral-100 px-1.5 py-0.5 text-xs font-semibold text-neutral-700">{t('doorKit.summary.typeFree')}</span>}
                {row.pass && <span className="ml-2 rounded bg-brand-50 px-1.5 py-0.5 text-xs font-semibold text-brand-800">{t('doorKit.summary.typePass')}</span>}
              </th>
              <td className={numberClass}>{row.sold_count}</td>
              <td className={numberClass}>{row.active_count}</td>
              {amounts && <td className={numberClass}>{money(row.gross_cents)}</td>}
            </tr>)}
          </tbody>
        </table>
      </div>
    </Section>

    {amounts && data.drawer && <Section title={t('doorKit.summary.drawerTitle')} help={t('doorKit.summary.drawerHelp')} print={print}>
      {data.drawer.totals?.orders_count > 0 ? <div className="mt-3 grid grid-cols-1 gap-5 lg:grid-cols-2">
        <CashTable title={t('doorKit.summary.bySeller')} column={t('doorKit.summary.columnSeller')} rows={data.drawer.by_seller}
          label={row => row.seller_name} money={money} t={t} />
        <CashTable title={t('doorKit.summary.byLocation')} column={t('doorKit.summary.columnLocation')} rows={data.drawer.by_location}
          label={row => row.location} money={money} t={t} />
      </div> : <p className="mt-2 text-sm text-neutral-600">{t('doorKit.summary.drawerEmpty')}</p>}
    </Section>}

    {data.check_ins && <Section title={t('doorKit.summary.checkInsTitle')} print={print}>
      <dl className="mt-3 grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5">
        <Figure label={t('doorKit.summary.admitted')} value={data.check_ins.admitted_count} />
        <Figure label={t('doorKit.summary.doorSoldAdmitted')} value={data.check_ins.door_sold_admitted_count} />
        <Figure label={t('doorKit.summary.onlineAdmitted')} value={data.check_ins.online_admitted_count} />
        <Figure label={t('doorKit.summary.guestListAdmitted')} value={data.check_ins.guest_list_admitted_count} />
        <Figure label={t('doorKit.summary.reEntries')} value={data.check_ins.re_entry_count} />
      </dl>
    </Section>}

    {data.id_checks && <Section title={t('doorKit.summary.idChecksTitle')} help={t('doorKit.summary.idChecksHelp')} print={print}>
      <dl className="mt-3 grid grid-cols-2 gap-3 sm:grid-cols-4">
        <Figure label={t('doorKit.summary.idPassed')} value={data.id_checks.passed_count ?? 0} />
        <Figure label={t('doorKit.summary.idDenied')} value={data.id_checks.denied_count ?? 0} />
        <Figure label={t('doorKit.summary.idNotRecorded')} value={data.id_checks.not_recorded_count ?? 0} />
        <Figure label={t('doorKit.summary.idLegacy')} value={data.id_checks.legacy_count ?? 0} />
      </dl>
    </Section>}

    <Section title={t('doorKit.summary.refundsTitle')} print={print}>
      <dl className="mt-3 grid grid-cols-1 gap-3 sm:grid-cols-2">
        <Figure label={t('doorKit.summary.refunds')} value={data.refunds?.refunds_count ?? 0}
          detail={amounts ? money(data.refunds?.refunded_cents) : null} />
        <Figure label={t('doorKit.summary.voids')} value={data.refunds?.voids_count ?? 0}
          detail={amounts ? money(data.refunds?.voided_cents) : null} />
      </dl>
    </Section>
  </>
}

function CashTable({ title, column, rows, label, money, t }) {
  return <div>
    <h3 className="text-sm font-semibold text-neutral-800">{title}</h3>
    <table className="mt-2 w-full text-sm">
      <thead><tr className="text-left text-xs text-neutral-600">
        <th scope="col" className={`${cellClass} font-medium`}>{column}</th>
        <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnCashOrders')}</th>
        <th scope="col" className={`${numberClass} font-medium`}>{t('doorKit.summary.columnCash')}</th>
      </tr></thead>
      <tbody className="divide-y divide-neutral-100">
        {(rows || []).map(row => <tr key={label(row)}>
          <th scope="row" className={`${cellClass} break-words font-medium text-neutral-900 [overflow-wrap:anywhere]`}>{label(row)}</th>
          <td className={numberClass}>{row.cash_orders_count}</td>
          <td className={`${numberClass} font-semibold`}>{money(row.cash_cents)}</td>
        </tr>)}
      </tbody>
    </table>
  </div>
}
