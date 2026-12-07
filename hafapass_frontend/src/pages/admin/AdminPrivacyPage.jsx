import { useCallback, useEffect, useRef, useState } from 'react'
import apiClient from '../../api/client'
import { usePlatformRequests } from '../../hooks/usePlatformContext'
import AdminLayout from './AdminLayout'
import AdminSessionGate from './AdminSessionGate'

const SCOPES = ['organization', 'event', 'order', 'user', 'buyer_email']

const EXTERNAL_STATUS_LABELS = {
  pending: 'Pending',
  failed: 'Failed',
  uncertain: 'Uncertain (needs verification)',
  held: 'Paused by legal hold',
  settled: 'Settled',
  legacy_reference_missing: 'Manual follow-up required (no stored reference)',
}

function formatReviewDate(iso) {
  if (!iso) return ''
  const parsed = new Date(iso)
  if (Number.isNaN(parsed.getTime())) return iso
  return parsed.toLocaleString('en-US', {
    year: 'numeric',
    month: 'short',
    day: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    timeZone: 'UTC',
    timeZoneName: 'short',
  })
}

function ExternalCleanupPanel({ externalCleanup, deletionDisabled, busy, onRetry }) {
  if (!externalCleanup || externalCleanup.state === 'none') return null
  const allHeld = externalCleanup.state === 'held'
  const providers = [
    externalCleanup.providers?.clerk && { key: 'clerk', label: 'Clerk account', data: externalCleanup.providers.clerk },
    externalCleanup.providers?.s3 && { key: 's3', label: 'S3 uploads', data: externalCleanup.providers.s3 },
  ].filter(Boolean)

  return <section className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3" aria-labelledby="external-cleanup-heading">
    <div className="flex flex-wrap items-center justify-between gap-2">
      <h3 id="external-cleanup-heading" className="font-semibold">External cleanup</h3>
      {externalCleanup.review_overdue && <span className="rounded-full bg-red-100 px-2.5 py-0.5 text-xs font-semibold text-red-900">Review overdue</span>}
    </div>
    {externalCleanup.review_overdue && <p role="alert" className="rounded bg-red-50 p-2 text-red-900">Review overdue — operator follow-up required. Passing the review date does not automatically retry or remove stored references.</p>}
    {externalCleanup.review_at && <p className="text-content-muted">Operator review date (UTC): {formatReviewDate(externalCleanup.review_at)}</p>}
    {externalCleanup.legacy_reference_missing && <p className="rounded bg-amber-50 p-2 text-amber-900">Older case without stored encrypted references — manual follow-up required ({externalCleanup.legacy_missing_steps?.join(', ')}).</p>}
    {externalCleanup.in_progress && <p className="text-content-muted">External cleanup is currently in progress.</p>}
    {allHeld && <p className="text-content-muted">All outstanding external cleanup targets are currently paused by a legal hold.</p>}
    {providers.length > 0 && <ul className="space-y-1">
      {providers.map(({ key, label, data }) => <li key={key}>
        <strong>{label}:</strong> {EXTERNAL_STATUS_LABELS[data.status] || data.status}
        {data.total > 0 && ` (${data.settled}/${data.total} settled${data.attempts > 0 ? ` · ${data.attempts} attempt${data.attempts === 1 ? '' : 's'}` : ''})`}
      </li>)}
    </ul>}
    {externalCleanup.retry_eligible && <div className="pt-1">
      <button type="button" disabled={busy || deletionDisabled || externalCleanup.in_progress} onClick={onRetry} className="btn-primary">
        Retry external cleanup
      </button>
    </div>}
  </section>
}

function AdminPrivacySession({ identity, resourcePath }) {
  const { beginRequest } = usePlatformRequests(identity, resourcePath)
  const [requests, setRequests] = useState([])
  const [holds, setHolds] = useState([])
  const [selected, setSelected] = useState(null)
  const [scope, setScope] = useState('order')
  const [value, setValue] = useState('')
  const [reason, setReason] = useState('')
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const [busy, setBusy] = useState(false)
  // The case the operator most recently chose. Late responses for an earlier case must not replace it.
  const selectionRef = useRef(null)
  const load = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    try {
      const [queue, legal] = await Promise.all([
        apiClient.get('/admin/privacy_requests', request.config), apiClient.get('/admin/legal_holds', request.config),
      ])
      if (request.current()) { setRequests(queue.data.requests || []); setHolds(legal.data.holds || []) }
    } catch (failure) {
      if (request.current() && !request.handleError(failure)) setError('Privacy queue could not be loaded.')
    } finally { request.release() }
  }, [beginRequest])
  useEffect(() => { load() }, [load])
  const choose = async id => {
    selectionRef.current = id
    const request = beginRequest()
    if (!request) return
    try {
      const response = await apiClient.get(`/admin/privacy_requests/${id}`, request.config)
      if (request.current() && selectionRef.current === id) setSelected(response.data)
    } catch (failure) {
      if (request.current() && !request.handleError(failure) && selectionRef.current === id) setError('Preview could not be loaded.')
    } finally { request.release() }
  }
  const refreshSelection = async id => {
    if (id != null && selectionRef.current === id) await choose(id)
  }
  const act = async (path, payload = {}) => {
    const request = beginRequest()
    if (!request) return
    const actedOnId = selected?.request.id
    setBusy(true); setError(''); setNotice('')
    try {
      await apiClient.post(path, payload, request.config)
      if (request.current()) { setNotice('Saved.'); await load(); await refreshSelection(actedOnId) }
      return true
    } catch (failure) {
      if (request.current() && !request.handleError(failure)) {
        setError(failure.response?.data?.error || failure.response?.data?.errors?.join('; ') || 'Action failed.')
        if (failure.response?.status === 409) {
          await load()
          await refreshSelection(actedOnId)
        }
      }
      return false
    } finally { request.release(); setBusy(false) }
  }
  const executeSelected = () => {
    if (!selected) return
    if (selected.preview.deletion_disabled) return
    act(`/admin/privacy_requests/${selected.request.id}/execute`)
  }
  const retryExternalCleanup = () => {
    if (!selected) return
    // The server checks current legal holds; a stored "held" status can outlive a released hold.
    if (selected.preview.deletion_disabled) return
    act(`/admin/privacy_requests/${selected.request.id}/retry_external_cleanup`)
  }
  const place = async event => {
    event.preventDefault()
    if (await act('/admin/legal_holds', { scope_type: scope, scope_value: value, reason })) {
      setValue(''); setReason('')
    }
  }
  const download = async () => {
    const request = beginRequest()
    if (!request || !selected) return
    try {
      const response = await apiClient.get(`/admin/privacy_requests/${selected.request.id}/export`,
        { ...request.config, responseType: 'blob' })
      if (!request.current()) return
      const url = URL.createObjectURL(response.data)
      const link = document.createElement('a')
      link.href = url
      link.download = `hafapass-data-${selected.request.id}.json`
      link.click()
      setTimeout(() => URL.revokeObjectURL(url), 1000)
    } catch (failure) {
      if (request.current() && !request.handleError(failure)) setError('Export could not be downloaded.')
    } finally { request.release() }
  }
  return <AdminLayout>
    <p className="mb-5 max-w-3xl text-sm text-content-muted">Verify identity, review the exact action plan, and resolve blockers before executing a request. Holds pause deletion and scheduled disposal.</p>
    {error && <p role="alert" className="mb-4 rounded-lg bg-red-50 p-3 text-sm text-red-800">{error}</p>}
    {notice && <p role="status" className="mb-4 rounded-lg bg-emerald-50 p-3 text-sm text-emerald-900">{notice}</p>}
    <div className="grid gap-6 xl:grid-cols-2">
      <section className="rounded-xl border border-neutral-200 bg-white p-5">
        <h2 className="text-lg font-semibold">Requests</h2>
        {requests.length ? <ul className="mt-4 divide-y divide-neutral-200">{requests.map(item => <li key={item.id} className="py-3">
          <button type="button" onClick={() => choose(item.id)} className="min-h-11 w-full text-left text-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus">
            <span className="font-semibold capitalize">{item.kind} #{item.id}</span> · {item.status.replaceAll('_', ' ')}
            {item.external_cleanup?.review_overdue && <span className="ml-2 inline-block rounded-full bg-red-100 px-2 py-0.5 text-xs font-semibold text-red-900">Review overdue</span>}
            {item.external_cleanup?.legacy_reference_missing && <span className="ml-2 inline-block rounded-full bg-amber-100 px-2 py-0.5 text-xs font-semibold text-amber-900">Manual follow-up needed</span>}
            <span className="mt-1 block break-all text-content-muted">{item.requester_email}</span>
          </button>
        </li>)}</ul> : <p className="mt-3 text-sm text-content-muted">No requests.</p>}
      </section>
      <section className="rounded-xl border border-neutral-200 bg-white p-5" aria-label="Request preview">
        <h2 className="text-lg font-semibold">Request preview</h2>
        {selected ? <div className="mt-4 space-y-4 text-sm">
          <p className="font-medium capitalize">{selected.request.kind} #{selected.request.id} · {selected.request.status.replaceAll('_', ' ')}</p>
          {selected.preview.deletion_disabled && <p className="rounded-lg bg-amber-50 p-3">Deletion is disabled on this server</p>}
          {selected.preview.blockers.length > 0 && <div role="alert" className="rounded-lg bg-amber-50 p-3 text-amber-900"><strong>Blocked:</strong><ul className="mt-1 list-disc pl-5">{selected.preview.blockers.map(item => <li key={item}>{item}</li>)}</ul></div>}
          {!selected.request.user_id && !selected.request.verified_at && <p>The guest must enter the code sent to the buyer email before this request can be verified.</p>}
          <div><h3 className="font-semibold">Retained and anonymized</h3><ul className="mt-1 space-y-2">{selected.preview.retained.map(item => <li key={item.table}>{item.table}: {item.count} · {item.reason}</li>)}</ul></div>
          <div><h3 className="font-semibold">Deleted</h3><ul className="mt-1 space-y-2">{selected.preview.deleted.map(item => <li key={item.table}>{item.table}: {item.count} · {item.reason}</li>)}</ul></div>
          <div className="flex flex-wrap gap-2">
            {!selected.request.verified_at && selected.request.user_id && <button type="button" disabled={busy} onClick={() => act(`/admin/privacy_requests/${selected.request.id}/verify`)} className="btn-secondary">Verify identity</button>}
            {selected.request.verified_at && !selected.request.executed_at && <button type="button" disabled={busy || selected.preview.deletion_disabled || selected.preview.blockers.length > 0} onClick={executeSelected} className="btn-primary">Execute request</button>}
            {selected.request.kind === 'access' && selected.request.verified_at && <button type="button" onClick={download} className="btn-secondary">Download JSON</button>}
          </div>
          {selected.request.result?.manual_steps?.length > 0 && <p className="rounded-lg bg-amber-50 p-3">Manual completion: {selected.request.result.manual_steps.join(', ')}</p>}
          {selected.request.kind === 'deletion' && selected.request.executed_at && <ExternalCleanupPanel
            externalCleanup={selected.request.external_cleanup}
            deletionDisabled={selected.preview.deletion_disabled}
            busy={busy}
            onRetry={retryExternalCleanup}
          />}
        </div> : <p className="mt-3 text-sm text-content-muted">Select a request to inspect it.</p>}
      </section>
    </div>
    <section className="mt-6 rounded-xl border border-neutral-200 bg-white p-5">
      <h2 className="text-lg font-semibold">Legal holds</h2>
      <form onSubmit={place} className="mt-4 grid gap-3 sm:grid-cols-2">
        <label className="text-sm font-medium">Scope<select value={scope} onChange={event => setScope(event.target.value)} className="input mt-1">{SCOPES.map(item => <option key={item} value={item}>{item.replaceAll('_', ' ')}</option>)}</select></label>
        <label className="text-sm font-medium">ID or buyer email<input required value={value} onChange={event => setValue(event.target.value)} className="input mt-1" /></label>
        <label className="text-sm font-medium sm:col-span-2">Reason<textarea required minLength={10} maxLength={2000} value={reason} onChange={event => setReason(event.target.value)} className="input mt-1" rows={3} /></label>
        <button type="submit" disabled={busy} className="btn-primary justify-self-start">Place hold</button>
      </form>
      {holds.length ? <ul className="mt-5 divide-y divide-neutral-200">{holds.map(hold => <li key={hold.id} className="flex flex-wrap items-center justify-between gap-3 py-3 text-sm">
        <span className="break-all"><strong>{hold.scope_type}</strong> {hold.scope_value} · {hold.reason} {hold.released_at && '(released)'}</span>
        {!hold.released_at && <button type="button" disabled={busy} onClick={() => act(`/admin/legal_holds/${hold.id}/release`)} className="btn-secondary">Release</button>}
      </li>)}</ul> : <p className="mt-3 text-sm text-content-muted">No holds.</p>}
    </section>
  </AdminLayout>
}

export default function AdminPrivacyPage() {
  return <AdminSessionGate resourcePath="/admin/privacy" Session={AdminPrivacySession} />
}
