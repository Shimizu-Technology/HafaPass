import { useRef, useState } from 'react'
import { Link, useSearchParams } from 'react-router-dom'
import { Download, FileJson, Loader2 } from 'lucide-react'
import apiClient from '../../api/client'
import AdminLayout from './AdminLayout'
import AdminSessionGate from './AdminSessionGate'
import OperationalSearch from '../../components/OperationalSearch'
import OperationalPagination from '../../components/OperationalPagination'
import { saveBlob } from '../../utils/download'
import { adminLabel } from './adminLabels'
import { compactParams, foldCell, foldRow, foldTable, formatDate, money, readFilters, statusTone, useAdminList } from './adminOperations'

const STATUSES = ['open', 'won', 'lost']
const REASONS = {
  fraudulent: 'Fraudulent', product_not_received: 'Not received', duplicate: 'Duplicate charge', credit_not_processed: 'Refund not processed',
  subscription_canceled: 'Subscription canceled', product_unacceptable: 'Not as described', unrecognized: 'Unrecognized charge', general: 'General',
}

function filenameFromDisposition(disposition, fallback) {
  if (!disposition) return fallback
  const match = String(disposition).match(/filename="?([^";]+)"?/i)
  return match?.[1] || fallback
}

function defaultExportFilename(dispute, format) {
  const safeRef = String(dispute.provider_dispute_id || '').replace(/[^a-zA-Z0-9_-]/g, '') || `dispute-${dispute.id}`
  return `hafapass-dispute-evidence-${safeRef}.${format}`
}

function readBlobText(blob) {
  if (typeof blob.text === 'function') return blob.text()
  return new Promise((resolve, reject) => {
    const reader = new FileReader()
    reader.onload = () => resolve(String(reader.result))
    reader.onerror = () => reject(reader.error)
    reader.readAsText(blob)
  })
}

// Blob requests return error bodies as a Blob. Decode a JSON body so callers can read
// response.data.error, including the admin-authority check in request.handleError.
async function decodeBlobFailure(failure) {
  const data = failure?.response?.data
  if (!(data instanceof Blob)) return failure
  try {
    const parsed = JSON.parse(await readBlobText(data))
    if (parsed && typeof parsed === 'object') return { ...failure, response: { ...failure.response, data: parsed } }
  } catch {
    // An unreadable body keeps the original failure and the generic message.
  }
  return failure
}

function exportFailureMessage(failure, fallback) {
  const message = failure?.response?.data?.error
  return typeof message === 'string' && message.trim() ? message : fallback
}

function AdminDisputesSession({ identity, resourcePath }) {
  const [searchParams, setSearchParams] = useSearchParams()
  const filters = readFilters(searchParams, ['status', 'q', 'page'])
  const setFilter = changes => setSearchParams(compactParams({ ...filters, ...changes }), { replace: true })
  const list = useAdminList(identity, resourcePath, '/admin/disputes', compactParams({ ...filters, page: filters.page || 1 }))
  const [exportingKey, setExportingKey] = useState('')
  const exportInFlight = useRef(false)
  const [exportError, setExportError] = useState('')
  const disputes = list.data?.disputes || []
  const counts = list.data?.status_counts || {}
  const filtered = filters.status || filters.q
  const exportBusy = Boolean(exportingKey)

  const exportEvidencePacket = async (dispute, format) => {
    if (exportingKey || exportInFlight.current) return
    const request = list.beginRequest()
    if (!request) return
    exportInFlight.current = true
    const key = `${dispute.id}:${format}`
    setExportingKey(key)
    setExportError('')
    try {
      const response = await apiClient.get(`/admin/disputes/${encodeURIComponent(dispute.id)}/evidence_packet`, {
        ...request.config,
        params: { format },
        responseType: 'blob',
      })
      if (!request.current()) return
      const mimeType = format === 'pdf' ? 'application/pdf' : 'application/json'
      const blob = response.data instanceof Blob ? response.data : new Blob([response.data], { type: mimeType })
      const filename = filenameFromDisposition(
        response.headers?.['content-disposition'],
        defaultExportFilename(dispute, format),
      )
      saveBlob(blob, filename)
    } catch (failure) {
      if (!request.current()) return
      const decoded = await decodeBlobFailure(failure)
      if (!request.current() || request.handleError(decoded)) return
      setExportError(exportFailureMessage(decoded, 'The dispute evidence packet could not be exported. Try again.'))
    } finally {
      exportInFlight.current = false
      setExportingKey('')
      request.release()
    }
  }

  return (
    <AdminLayout>
      <p className="mb-5 max-w-3xl text-sm text-content-muted">Chargebacks reported by Stripe. Export an evidence packet to support your response in the Stripe Dashboard. A lost dispute is deducted from the organizer’s next settlement.</p>
      <div className="mb-4 flex flex-wrap gap-2" role="group" aria-label="Filter disputes by status">
        {['', ...STATUSES].map(status => (
          <button key={status || 'all'} type="button" aria-pressed={filters.status === status} onClick={() => setFilter({ status, page: '' })}
            className={`min-h-11 rounded-full px-4 text-sm font-medium ring-1 transition-[background-color,transform] duration-150 ease-out-strong active:scale-[0.97] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus ${filters.status === status ? 'bg-neutral-900 text-white ring-neutral-900' : 'bg-white text-neutral-700 ring-neutral-200 hover:bg-neutral-50'}`}>
            {status ? adminLabel(status) : 'All'}{status && list.data ? ` (${counts[status] || 0})` : ''}
          </button>
        ))}
      </div>
      <OperationalSearch label="Find a dispute" hint="Search by order number, buyer, event, organizer or Stripe dispute ID." query={filters.q} onSearch={q => setFilter({ q, page: '' })} busy={list.loading} />
      {exportError && (
        <div role="alert" className="mb-4 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-800">
          <span>{exportError}</span>
          <button type="button" onClick={() => setExportError('')} className="min-h-11 rounded px-2 font-semibold underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus">Dismiss</button>
        </div>
      )}
      <div className="card overflow-hidden" aria-busy={list.loading}>
        {list.loading && !list.data ? <div className="flex justify-center py-12"><Loader2 aria-label="Loading disputes" className="h-6 w-6 animate-spin text-brand-500" /></div>
          : list.error && !list.data ? <div role="alert" className="p-5 text-sm text-red-700">{list.error} <button type="button" onClick={list.reload} className="min-h-11 rounded px-2 font-semibold underline">Try again</button></div>
            : !disputes.length ? <div className="px-5 py-10 text-center">
              <p className="font-medium text-neutral-900">{filtered ? 'No disputes match these filters.' : 'No disputes recorded.'}</p>
              <p className="mt-1 text-sm text-content-muted">{filtered ? 'Clear the search or choose another status.' : 'Disputes appear here when Stripe reports a chargeback.'}</p>
            </div>
              : <table className={foldTable}>
                <thead><tr className="border-b border-neutral-100 text-left text-content-muted">
                  <th scope="col" className="px-3 py-3 font-medium">Opened</th><th scope="col" className="px-3 py-3 font-medium">Order</th><th scope="col" className="px-3 py-3 font-medium">Event and organizer</th>
                  <th scope="col" className="px-3 py-3 text-right font-medium">Amount</th><th scope="col" className="px-3 py-3 font-medium">Status</th><th scope="col" className="px-3 py-3 font-medium">Reason</th><th scope="col" className="px-3 py-3 font-medium">Evidence</th>
                </tr></thead>
                <tbody>
                  {disputes.map(dispute => {
                    const pdfKey = `${dispute.id}:pdf`
                    const jsonKey = `${dispute.id}:json`
                    return (
                      <tr key={dispute.id} className={foldRow}>
                        <td data-label="Opened" className={foldCell}><span><span className="block text-neutral-900">{formatDate(dispute.opened_at)}</span><span className="block font-mono text-xs text-content-muted [overflow-wrap:anywhere]">{dispute.provider_dispute_id}</span></span></td>
                        <td data-label="Order" className={foldCell}><span className="min-w-0">
                          <Link to={`/admin/orders?search=${encodeURIComponent(`#${dispute.order.id}`)}`} className="font-medium text-brand-700 underline underline-offset-2 hover:text-brand-900">Order #{dispute.order.id}</Link>
                          <span className="block text-xs text-content-muted [overflow-wrap:anywhere]">{dispute.order.buyer_name} · {dispute.order.buyer_email}</span>
                        </span></td>
                        <td data-label="Event" className={foldCell}><span className="min-w-0"><span className="block text-neutral-900 [overflow-wrap:anywhere]">{dispute.event.title}</span><span className="block text-xs text-content-muted [overflow-wrap:anywhere]">{dispute.organization.name}</span></span></td>
                        <td data-label="Amount" className={`${foldCell} md:text-right`}><span className="font-semibold text-neutral-900">{money(dispute.amount_cents, dispute.currency)}</span></td>
                        <td data-label="Status" className={foldCell}><span><span className={`inline-flex rounded-full px-2 py-0.5 text-xs font-medium ring-1 ${statusTone[dispute.status]}`}>{adminLabel(dispute.status)}</span>{dispute.closed_at && <span className="block text-xs text-content-muted">Closed {formatDate(dispute.closed_at)}</span>}</span></td>
                        <td data-label="Reason" className={foldCell}><span className="text-neutral-700">{REASONS[dispute.reason] || adminLabel(dispute.reason) || 'Not given'}</span></td>
                        <td data-label="Evidence" className={foldCell}>
                          <div className="flex flex-wrap gap-2">
                            <button
                              type="button"
                              disabled={exportBusy}
                              onClick={() => exportEvidencePacket(dispute, 'pdf')}
                              aria-label={`Download Evidence Packet (PDF) for ${dispute.provider_dispute_id}`}
                              className="inline-flex min-h-11 items-center gap-1.5 rounded-lg bg-neutral-900 px-3 py-1.5 text-xs font-medium text-white transition-colors hover:bg-neutral-800 disabled:cursor-not-allowed disabled:opacity-60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus"
                            >
                              {exportingKey === pdfKey ? <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" /> : <Download className="h-3.5 w-3.5" aria-hidden="true" />}
                              <span>Download Evidence Packet (PDF)</span>
                            </button>
                            <button
                              type="button"
                              disabled={exportBusy}
                              onClick={() => exportEvidencePacket(dispute, 'json')}
                              aria-label={`Export JSON for ${dispute.provider_dispute_id}`}
                              className="inline-flex min-h-11 items-center gap-1.5 rounded-lg bg-white px-3 py-1.5 text-xs font-medium text-neutral-700 ring-1 ring-neutral-200 transition-colors hover:bg-neutral-50 disabled:cursor-not-allowed disabled:opacity-60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus"
                            >
                              {exportingKey === jsonKey ? <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" /> : <FileJson className="h-3.5 w-3.5" aria-hidden="true" />}
                              <span>Export JSON</span>
                            </button>
                          </div>
                        </td>
                      </tr>
                    )
                  })}
                </tbody>
              </table>}
      </div>
      <OperationalPagination meta={list.data?.meta} page={Number(filters.page) || 1} onPage={page => setFilter({ page: String(page) })} busy={list.loading} label="Dispute pages" />
    </AdminLayout>
  )
}

export default function AdminDisputesPage() {
  return <AdminSessionGate resourcePath="/admin/disputes" Session={AdminDisputesSession} />
}
