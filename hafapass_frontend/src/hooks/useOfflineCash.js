import { useCallback, useEffect, useRef, useState } from 'react'
import { archiveOfflinePack, buildOfflineSale, offlineCashJournal } from '../utils/offlineCashJournal'
import { retryCheckoutBusy } from '../utils/retryCheckoutBusy'

export default function useOfflineCash({ scope, eventId, current, requestApi, onChange, offlineOnly = false }) {
  const [journal, setJournal] = useState(null)
  const [online, setOnline] = useState(() => !offlineOnly && navigator.onLine)
  const [active, setActive] = useState(() => offlineOnly || !navigator.onLine)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [connection, setConnection] = useState(0)
  const busyRef = useRef(false)
  const savingRef = useRef(false)
  const [saving, setSaving] = useState(false)
  const path = `/organizer/events/${eventId}/box_office`

  const store = useCallback(async update => {
    const next = await offlineCashJournal(scope, update)
    if (current()) setJournal(next)
    return next
  }, [current, scope])

  useEffect(() => {
    const load = () => store().catch(() => { if (current()) setError('storage') })
    const connected = () => { setOnline(!offlineOnly); setConnection(value => value + 1); void load() }
    const disconnected = () => { setOnline(false); setActive(true) }
    if (typeof indexedDB !== 'undefined') void load()
    window.addEventListener('online', connected)
    window.addEventListener('offline', disconnected)
    window.addEventListener('focus', load)
    return () => {
      window.removeEventListener('online', connected)
      window.removeEventListener('offline', disconnected)
      window.removeEventListener('focus', load)
    }
  }, [current, offlineOnly, store])

  const run = useCallback(async (failure, operation) => {
    if (busyRef.current || !current()) return
    busyRef.current = true
    setBusy(true)
    setError('')
    try {
      return await operation()
    } catch {
      if (current()) setError(failure)
    } finally {
      busyRef.current = false
      if (current()) setBusy(false)
    }
  }, [current])

  const prepare = (location, lineItems) => run('prepareError', async () => {
    const draft = await store(row => { row.deviceId ??= crypto.randomUUID() })
    if (!current() || draft.pack) return
    const { data } = await requestApi('post', `${path}/issue_offline_pack`, {
      device_id: draft.deviceId, sales_location: location, line_items: lineItems,
    })
    await store(row => {
      // Another tab may have saved and already sold from this same pack.
      row.pack ??= { ...data, clockOffset: Date.parse(data.server_now) - Date.now() }
    })
    if (current()) {
      setActive(true)
      onChange()
    }
  })

  const queueCash = async (quantities, tendered, priorSale) => {
    if (savingRef.current || !current()) return
    savingRef.current = true
    setSaving(true)
    setError('')
    try {
      const key = priorSale?.key ?? `box-office-${crypto.randomUUID()}`
      let saved
      await store(row => {
        if (!current() || !row.pack || row.pack.device_id !== row.deviceId || row.closing) throw new Error('unavailable')

        saved = row.queue.find(sale => sale.key === key) ?? row.attention?.find(sale => sale.key === key) ??
          row.resolved?.find(sale => sale.key === key) ?? row.synced?.[key] ?? row.acknowledged[key] ??
          row.archives?.map(archive => archive.synced[key] ?? archive.attention.find(sale => sale.key === key)).find(Boolean)
        if (saved) return

        saved = buildOfflineSale(row.pack, quantities, tendered, key, Boolean(priorSale))
        if (priorSale && saved.total_cents !== priorSale.total_cents) throw new Error('price')
        for (const item of saved.line_items) {
          const type = row.pack.items.find(candidate => candidate.ticket_type_id === item.ticket_type_id)
          type.remaining -= item.quantity
        }
        row.queue.push(saved)
      })
      return saved
    } catch {
      if (current()) {
        setError('saveError')
        await store().catch(() => {})
      }
    } finally {
      savingRef.current = false
      if (current()) setSaving(false)
    }
  }

  const sync = useCallback(() => run('syncError', async () => {
    let row = await store()
    let lastOrder
    try {
      while (current() && row.pack && row.queue.length) {
        const sale = row.queue[0]
        let data
        let refusal
        try {
          const response = await retryCheckoutBusy(() => requestApi('post', `${path}/sync_offline_cash`, {
            pack_token: row.pack.token,
            device_id: row.deviceId,
            occurred_at: sale.occurred_at,
            tendered_cents: sale.tendered_cents,
            change_cents: sale.change_cents,
            recover_online: sale.recover_online,
            line_items: sale.line_items.map(({ ticket_type_id, quantity }) => ({ ticket_type_id, quantity })),
          }, { headers: { 'Idempotency-Key': sale.key }, timeout: 8000 }), { current, onRetry: () => {}, budgetMs: 6000 })
          data = response.data
          if (!data?.id) throw new Error('missing acknowledgement')
        } catch (failure) {
          const status = failure.response?.status
          if (!(status >= 400 && status < 500) || [401, 408, 425, 429].includes(status)) throw failure

          const { code, reason, error: serverError } = failure.response.data ?? {}
          refusal = { status, code, reason: typeof reason === 'string' ? reason : null,
            message: typeof serverError === 'string' ? serverError.slice(0, 500) : null }
        }
        row = await store(latest => {
          if (latest.pack?.id !== sale.pack_id || !latest.queue.some(record => record.key === sale.key)) return
          latest.queue = latest.queue.filter(record => record.key !== sale.key)
          if (refusal) {
            latest.attention ??= []
            latest.attention.push({ ...sale, refusal })
          } else {
            latest.synced ??= {}
            latest.synced[sale.key] = { ...sale, order_id: data.id }
            if (data.pack_voided) archiveOfflinePack(latest, 'voided')
            else if (latest.pack.terminal) archiveOfflinePack(latest, latest.pack.terminal)
          }
        })
        if (data) lastOrder = data.id
      }
      if (current() && !row.pack) setActive(false)
      return true
    } finally {
      if (current() && lastOrder) onChange(lastOrder)
    }
  }), [current, onChange, path, requestApi, run, store])

  const hasQueue = Boolean(journal?.queue.length)
  useEffect(() => {
    if (!online || !hasQueue) return
    let cancelled = false
    let timer
    let delay = 2000
    const retry = async () => {
      const completed = !document.hidden && await sync()
      if (cancelled || completed) return
      timer = window.setTimeout(retry, delay)
      delay = Math.min(delay * 2, 60_000)
    }
    void retry()
    return () => { cancelled = true; window.clearTimeout(timer) }
  }, [hasQueue, online, sync])

  const packId = journal?.pack?.id
  const terminal = journal?.pack?.terminal
  useEffect(() => {
    if (!online || !packId || hasQueue || terminal) return
    let cancelled = false
    const check = async () => {
      try {
        const { pack, deviceId } = await offlineCashJournal(scope)
        if (!current() || cancelled || pack?.id !== packId) return
        const { data } = await requestApi('post', `${path}/offline_pack_status`, {
          pack_token: pack.token, device_id: deviceId,
        }, { timeout: 8000 })
        if (!current() || cancelled || !['closed', 'voided'].includes(data.status)) return
        const next = await store(row => {
          if (row.pack?.id === packId) archiveOfflinePack(row, data.status)
        })
        if (current() && !next.pack) setActive(false)
      } catch { /* Keep the journal when the server status cannot be established. */ }
    }
    void check()
    return () => { cancelled = true }
  }, [connection, current, hasQueue, online, packId, path, requestApi, scope, store, terminal])

  const resolveAttention = key => run('resolveError', async () => {
    const next = await store(row => {
      if (!current() || !row.pack) return
      const sale = row.attention?.find(entry => entry.key === key)
      if (!sale) return

      row.attention = row.attention.filter(entry => entry.key !== key)
      row.resolved ??= []
      row.resolved.push({ ...sale, resolved_at: new Date().toISOString(), recorded_by_hand: true })
      if (row.pack.terminal) archiveOfflinePack(row, row.pack.terminal)
    })
    if (current() && !next.pack) setActive(false)
  })

  // The server refused this upload because the sale was undone online before
  // it arrived; its ticket was never used. Put the quantities back on this
  // device's allotment once, and archive the sale as undone, not hand-recorded.
  const releaseUndone = key => run('resolveError', async () => {
    const next = await store(row => {
      if (!current() || !row.pack) return
      const sale = row.attention?.find(entry => entry.key === key)
      if (!sale || sale.refusal?.reason !== 'sale_undone' || row.resolved?.some(entry => entry.key === key)) return

      row.attention = row.attention.filter(entry => entry.key !== key)
      for (const item of sale.line_items) {
        const type = row.pack.items.find(candidate => candidate.ticket_type_id === item.ticket_type_id)
        if (type) type.remaining += item.quantity
      }
      row.resolved ??= []
      row.resolved.push({ ...sale, resolved_at: new Date().toISOString(), resolution: 'undone' })
      if (row.pack.terminal) archiveOfflinePack(row, row.pack.terminal)
    })
    if (current() && !next.pack) setActive(false)
  })

  const close = () => run('closeError', async () => {
    const row = await store(latest => {
      if (latest.queue.length || latest.attention?.length || !latest.pack) throw new Error('pending')
      latest.closing = true
    })
    await requestApi('post', `${path}/close_offline_pack`, { pack_token: row.pack.token }, { timeout: 8000 })
    await store(latest => {
      if (latest.pack?.id !== row.pack.id) return
      archiveOfflinePack(latest, latest.pack.terminal ?? 'closed')
    })
    if (current()) {
      setActive(false)
      onChange()
    }
  })

  // p1.07 stop-and-handoff. Submits the sealed journal digest (an empty
  // journal uses the agreed empty-digest) and marks the pack handed off.
  // A replay with the same digest returns the prior ack from the server;
  // the device stays idempotent either way.
  const handoff = (journalDigest, journalEntries = []) => run('handoffError', async () => {
    const row = await store(latest => { if (!latest.pack) throw new Error('pending') })
    const { data } = await requestApi('post', `${path}/handoff_offline_pack`, {
      pack_token: row.pack.token,
      device_id: row.deviceId,
      journal_digest: journalDigest,
      journal_entries: journalEntries,
    }, { timeout: 8000 })
    // Netlify-before-API safety: older API builds omit handoff_confirmed_at
    // entirely. Treat an echoed body without that field as a soft success.
    const confirmedAt = data?.handoff_confirmed_at ?? null
    await store(latest => {
      if (latest.pack?.id !== row.pack.id) return
      latest.pack.handoff_confirmed_at = confirmedAt
      latest.pack.handoff_journal_digest = data?.handoff_journal_digest ?? journalDigest
    })
    return { confirmedAt, replayed: Boolean(data?.replayed) }
  })

  return { journal, online, active, setActive, busy, saving, error, prepare, queueCash, sync, close, handoff, resolveAttention, releaseUndone }
}
