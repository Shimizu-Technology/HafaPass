import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import { formatEventDateTime } from '../utils/eventTime'
import Dialog from './Dialog'

const MAX_LENGTH = 500

export default function EventUpdatesPanel({ event, beginRequest }) {
  const { t } = useTranslation()
  const endpoint = `/organizer/events/${event.id}/event_updates`
  const [history, setHistory] = useState(null)
  const [historyError, setHistoryError] = useState(false)
  const [loadingHistory, setLoadingHistory] = useState(false)
  const [compose, setCompose] = useState(false)
  const [body, setBody] = useState('')
  const [preview, setPreview] = useState(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [queued, setQueued] = useState(false)
  const heading = useRef(null)

  const loadHistory = useCallback(async (beforeId, refresh = false) => {
    const request = beginRequest()
    if (!request) return
    setLoadingHistory(true)
    setHistoryError(false)
    try {
      const { data } = await apiClient.get(endpoint, { ...request.config, params: { before_id: beforeId } })
      if (!request.current()) return
      setHistory(previous => {
        if (beforeId) return { ...data, updates: [...previous.updates, ...data.updates] }
        if (!refresh || !previous) return data

        const current = new Set(data.updates.map(update => update.id))
        return { ...previous, can_send: data.can_send, updates: [...data.updates, ...previous.updates.filter(update => !current.has(update.id))] }
      })
    } catch {
      if (request.current()) setHistoryError(true)
    } finally {
      request.release()
      if (request.current()) setLoadingHistory(false)
    }
  }, [beginRequest, endpoint])

  useEffect(() => { loadHistory() }, [loadHistory])

  const awaitingDispatch = history?.updates.some(update => update.dispatched_at === null)
  useEffect(() => {
    if (!awaitingDispatch || loadingHistory || historyError) return
    const poll = setTimeout(() => loadHistory(undefined, true), 5000)
    return () => clearTimeout(poll)
  }, [awaitingDispatch, loadingHistory, historyError, loadHistory, history])

  const closeComposer = () => {
    setCompose(false)
    setPreview(null)
    setError('')
  }

  const submit = async e => {
    e.preventDefault()
    if (busy || !body.trim()) return
    const request = beginRequest()
    if (!request) return
    setBusy(true)
    setError('')
    try {
      const { data } = await apiClient.post(preview ? endpoint : `${endpoint}/preview`, preview
        ? { body: preview.body, confirmation_token: preview.confirmation_token } : { body }, request.config)
      if (!request.current()) return
      if (!preview) {
        setPreview(data)
        requestAnimationFrame(() => { if (request.current()) heading.current?.focus() })
        return
      }
      closeComposer()
      setBody('')
      setQueued(true)
      await loadHistory()
    } catch (err) {
      if (!request.current()) return
      const { code, error: message } = err.response?.data || {}
      if (code === 'preview_required') setPreview(null)
      setError(message || t('eventUpdates.failed'))
    } finally {
      request.release()
      if (request.current()) setBusy(false)
    }
  }

  return <section aria-labelledby="event-updates-title" className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-6">
    <div className="flex flex-wrap items-center justify-between gap-3">
      <h2 id="event-updates-title" className="text-lg font-semibold text-neutral-950">{t('eventUpdates.title')}</h2>
      {history?.can_send && <button type="button" className="btn-secondary min-h-11" onClick={() => { setQueued(false); setCompose(true) }}>{t('eventUpdates.write')}</button>}
    </div>
    {queued && <p role="status" className="mt-3 text-sm text-emerald-800">{t('eventUpdates.queued')}</p>}
    {loadingHistory && !history && <p role="status" className="mt-3 text-sm text-neutral-600">{t('eventUpdates.loading')}</p>}
    {historyError && <div className="mt-3">
      <p role="alert" className="text-sm text-red-700">{t('eventUpdates.historyError')}</p>
      <button type="button" className="btn-secondary mt-2 min-h-11" onClick={() => loadHistory()}>{t('eventUpdates.retry')}</button>
    </div>}
    {history && (history.updates.length ? <ul className="mt-3 divide-y divide-neutral-100">
      {history.updates.map(update => <li key={update.id} className="py-3">
        <p className="text-sm text-neutral-600">{formatEventDateTime(update.created_at, event.timezone)} · {update.dispatched_at === null
          ? t('eventUpdates.pendingDispatch')
          : t('eventUpdates.recipientCount', { count: update.recipient_count })}</p>
        <p className="mt-1 whitespace-pre-wrap break-words text-sm text-neutral-950">{update.body}</p>
      </li>)}
    </ul> : <p className="mt-3 text-sm text-neutral-600">{t('eventUpdates.empty')}</p>)}
    {history?.next_before_id && <button type="button" className="btn-secondary mt-3 min-h-11" disabled={loadingHistory} onClick={() => loadHistory(history.next_before_id)}>{t('eventUpdates.older')}</button>}
    {compose && <Dialog labelledBy="event-updates-dialog-title" busy={busy} onClose={closeComposer} className="max-w-md">
      <form onSubmit={submit} className="space-y-4">
        <h3 ref={heading} tabIndex={-1} id="event-updates-dialog-title" className="text-lg font-semibold text-neutral-950">{t(preview ? 'eventUpdates.confirmTitle' : 'eventUpdates.write')}</h3>
        {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
        {preview ? <>
          <p className="text-sm text-neutral-700">{t('eventUpdates.recipientCount', { count: preview.recipient_count })}</p>
          <p className="text-sm text-neutral-600">{t('eventUpdates.estimate')}</p>
          <div className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-950">
            <p className="font-medium">{t('eventUpdates.from', { organizer: preview.organizer_name })}</p>
            <p className="mt-2 whitespace-pre-wrap break-words">{preview.body}</p>
          </div>
        </> : <div>
          <label htmlFor="event-update-body" className="block text-sm font-medium text-neutral-950">{t('eventUpdates.message')}</label>
          <p id="event-update-guidance" className="mb-2 text-sm text-neutral-600">{t('eventUpdates.guidance')}</p>
          <textarea id="event-update-body" aria-describedby="event-update-guidance" className="input" rows={5} maxLength={MAX_LENGTH} value={body} onChange={e => setBody(e.target.value)} disabled={busy} required />
        </div>}
        <div className="flex flex-wrap justify-end gap-2">
          <button type="button" disabled={busy} className="btn-secondary min-h-11" onClick={preview ? () => { setPreview(null); setError('') } : closeComposer}>{t(preview ? 'eventUpdates.edit' : 'eventUpdates.cancel')}</button>
          <button type="submit" disabled={busy || !body.trim()} className="btn-primary min-h-11 disabled:opacity-50">{t(busy ? 'eventUpdates.processing' : preview ? 'eventUpdates.send' : 'eventUpdates.preview')}</button>
        </div>
      </form>
    </Dialog>}
  </section>
}
