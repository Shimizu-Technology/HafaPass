import { AlertCircle, BarChart3, Loader2 } from 'lucide-react'
import { useEffect, useState } from 'react'
import { useTranslation } from 'react-i18next'

function formatMoney(cents) {
  return `$${(Number(cents) / 100).toFixed(2)}`
}

function Stat({ label, value }) {
  return (
    <div className="rounded-xl border border-neutral-200 bg-white p-4">
      <p className="text-xs font-medium text-neutral-500">{label}</p>
      <p className="mt-1 text-lg font-bold text-neutral-900">{value}</p>
    </div>
  )
}

function DateTable({ title, rows, columns }) {
  if (!rows || rows.length === 0) return null
  return (
    <section className="mt-6">
      <h3 className="mb-2 text-sm font-semibold text-neutral-700">{title}</h3>
      <div className="overflow-x-auto rounded-lg border border-neutral-200">
        <table className="w-full text-left text-sm">
          <thead className="bg-neutral-50 text-xs font-medium text-neutral-500">
            <tr>{columns.map(col => <th key={col.key} className="px-3 py-2">{col.label}</th>)}</tr>
          </thead>
          <tbody className="divide-y divide-neutral-100">
            {rows.map((row, i) => (
              <tr key={i}>{columns.map(col => <td key={col.key} className="px-3 py-2 tabular-nums">{col.format ? col.format(row[col.key]) : row[col.key]}</td>)}</tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  )
}

export default function PartnerStatsPage() {
  const { t } = useTranslation()
  const [data, setData] = useState(null)
  const [error, setError] = useState(null)
  const [loading, setLoading] = useState(true)

  useEffect(() => {
    function fetchStats() {
      const hash = window.location.hash.replace(/^#/, '')
      setData(null)
      setError(null)
      setLoading(true)

      if (!hash) {
        setError('noCredential')
        setLoading(false)
        return null
      }

      const controller = new AbortController()
      const baseUrl = import.meta.env.VITE_API_URL || 'http://localhost:3000/api/v1'
      fetch(`${baseUrl}/partner_stats/lookup`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        referrerPolicy: 'no-referrer',
        body: JSON.stringify({ credential: hash }),
        signal: controller.signal,
      })
        .then(async res => {
          const body = await res.json()
          if (res.ok) {
            setData(body)
          } else if (res.status === 503 || res.status === 429) {
            setError('errorLoading')
          } else {
            setError('invalidLink')
          }
        })
        .catch(err => {
          if (err.name !== 'AbortError') setError('errorLoading')
        })
        .finally(() => { if (!controller.signal.aborted) setLoading(false) })

      return controller
    }

    let controller = fetchStats()

    function handleHashChange() {
      controller?.abort()
      controller = fetchStats()
    }

    window.addEventListener('hashchange', handleHashChange)
    return () => {
      controller?.abort()
      window.removeEventListener('hashchange', handleHashChange)
    }
  }, [])

  if (loading) {
    return (
      <div className="flex min-h-[60vh] items-center justify-center p-6">
        <Loader2 className="h-6 w-6 animate-spin text-brand-600" />
        <span className="ml-2 text-sm text-neutral-600">{t('partnerStats.loadingStats')}</span>
      </div>
    )
  }

  if (error) {
    return (
      <div className="mx-auto max-w-lg p-6 text-center">
        <AlertCircle className="mx-auto h-10 w-10 text-red-400" />
        <p className="mt-3 text-sm text-neutral-700">{t(`partnerStats.${error}`)}</p>
      </div>
    )
  }

  if (!data) return null

  const { partner, totals, event, calculated_at, commission_base, expires_at } = data

  return (
    <div className="mx-auto max-w-3xl px-4 py-8">
      <div className="mb-6 flex items-center gap-3">
        <BarChart3 className="h-6 w-6 text-brand-600" />
        <div>
          <h1 className="text-xl font-bold text-neutral-900">{partner.name}</h1>
          {partner.code && <p className="text-sm text-neutral-500">{partner.code}{partner.category ? ` · ${partner.category}` : ''}</p>}
        </div>
      </div>

      <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-4">
        <Stat label={t('partnerStats.visits')} value={totals.visits} />
        <Stat label={t('partnerStats.sales')} value={totals.sales} />
        <Stat label={t('partnerStats.grossCharged')} value={formatMoney(totals.gross_charged_cents)} />
        <Stat label={t('partnerStats.refunds')} value={totals.refunds} />
        <Stat label={t('partnerStats.refunded')} value={formatMoney(totals.refunded_cents)} />
        <Stat label={t('partnerStats.netCharged')} value={formatMoney(totals.net_charged_cents)} />
        <Stat label={t('partnerStats.unitsSold')} value={totals.units_sold} />
        <Stat label={t('partnerStats.unitsReturned')} value={totals.units_returned} />
        <Stat label={t('partnerStats.netUnits')} value={totals.net_units} />
        <Stat label={t('partnerStats.admissionCredentials')} value={totals.admission_credentials} />
        <Stat label={t('partnerStats.admitted')} value={totals.admitted} />
      </div>

      {totals.commission && (
        <div className="mt-6 rounded-xl border-2 border-brand-200 bg-brand-50 p-5">
          <p className="text-xs font-medium text-brand-600">{t('partnerStats.bookedCommission')}</p>
          <p className="mt-1 text-2xl font-bold text-brand-900">{formatMoney(totals.commission.booked_cents)}</p>
          <p className="mt-2 text-xs text-neutral-500" title={commission_base}>{commission_base}</p>
        </div>
      )}

      <DateTable
        title={t('partnerStats.visitsByDate')}
        rows={data.visits_by_date}
        columns={[
          { key: 'date', label: t('partnerStats.date') },
          { key: 'visits', label: t('partnerStats.visits') },
        ]}
      />

      <DateTable
        title={t('partnerStats.salesByDate')}
        rows={data.sales_by_completion_date}
        columns={[
          { key: 'date', label: t('partnerStats.date') },
          { key: 'sales', label: t('partnerStats.sales') },
          { key: 'gross_charged_cents', label: t('partnerStats.grossCharged'), format: formatMoney },
        ]}
      />

      <DateTable
        title={t('partnerStats.refundsByDate')}
        rows={data.refunds_by_refund_date}
        columns={[
          { key: 'date', label: t('partnerStats.date') },
          { key: 'refunds', label: t('partnerStats.refunds') },
          { key: 'refunded_cents', label: t('partnerStats.refunded'), format: formatMoney },
        ]}
      />

      <div className="mt-8 text-xs text-neutral-400">
        {event && <p>{t('partnerStats.event')} #{event.id} · {event.timezone}</p>}
        {calculated_at && <p>{t('partnerStats.calculated')} {calculated_at}</p>}
        {expires_at && <p>{t('partnerStats.expiresAt')} {new Date(expires_at).toLocaleDateString()}</p>}
      </div>
    </div>
  )
}
