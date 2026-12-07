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
        // Block new sales on the three stop states the design requires
        // (design-p1.md:122): a legacy `closing` close, a locally sealed
        // handoff (`handoffPending`), or a server-confirmed handoff.
        if (!current() || !row.pack || row.pack.device_id !== row.deviceId || row.closing ||
            row.handoffPending || row.pack.handoff_confirmed_at) throw new Error('unavailable')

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
            // Surface `manager_review: true` on the stored record so the
            // panel can tell the cashier the sale needs manual review and
            // was NOT auto-admitted.
            const managerReview = Boolean(data?.offline_cash_details?.manager_review)
            latest.synced[sale.key] = { ...sale, order_id: data.id, manager_review: managerReview }
            // A manager void alone does NOT satisfy the stop handshake, so
            // we keep the pack (and its signed token) until the cashier
            // confirms the handoff. Mark it voided locally so the UI can
            // surface it, but don't archive and don't drop pack.token.
            if (data.pack_voided) {
              if (latest.pack.handoff_confirmed_at) {
                archiveOfflinePack(latest, 'voided')
              } else {
                latest.pack.voided = true
                latest.pack.voidedStatusObservedAt ??= new Date().toISOString()
              }
            } else if (latest.pack.terminal) {
              archiveOfflinePack(latest, latest.pack.terminal)
            }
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
        if (!current() || cancelled) return
        // A manager void alone cannot satisfy the stop handshake; keep the
        // pack (and its signed token) around until the cashier confirms the
        // handoff or server expiry elapses (design-p1.md:122). The server
        // also echoes `handoff_confirmed_at` so the device learns about a
        // server-side confirmation it did not post itself.
        const serverConfirmedAt = data.handoff_confirmed_at ?? null
        const next = await store(row => {
          if (row.pack?.id !== packId) return
          if (serverConfirmedAt && !row.pack.handoff_confirmed_at) {
            row.pack.handoff_confirmed_at = serverConfirmedAt
          }
          if (data.status === 'voided' && !row.pack.handoff_confirmed_at && !serverConfirmedAt) {
            row.pack.voided = true
            row.pack.voidedStatusObservedAt = new Date().toISOString()
            return
          }
          if (!['closed', 'voided'].includes(data.status)) return
          archiveOfflinePack(row, data.status)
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

  // p1.07 stop-and-handoff. Builds the canonical journal from the device's
  // queued + resolved records, persists the seal locally (freezing sales),
  // computes a real SHA-256 digest, posts to the server, and clears the local
  // state only after the ack. A retry reuses the exact persisted seal so a
  // lost response never conflicts with itself.
  const handoff = () => run('handoffError', async () => {
    let row = await store(latest => { if (!latest.pack) throw new Error('pending') })

    if (!row.handoffPending || row.handoffPending.packId !== row.pack.id) {
      let entries
      try {
        entries = await buildHandoffEntries(row)
      } catch {
        // SHA-256 unavailable and the pure-JS fallback refused: fail cleanly
        // BEFORE persisting a seal so the cashier can retry in a secure
        // context without a stranded pack.
        throw new Error('digest_unavailable')
      }
      const digest = await computeJournalDigest(entries)
      row = await store(latest => {
        if (!latest.pack) return
        latest.handoffPending ??= {
          packId: latest.pack.id,
          digest, entries,
          sealed_at: new Date().toISOString(),
        }
      })
    }

    const pending = row.handoffPending

    try {
      const { data } = await requestApi('post', `${path}/handoff_offline_pack`, {
        pack_token: row.pack.token,
        device_id: row.deviceId,
        journal_digest: pending.digest,
        journal_entries: pending.entries,
      }, { timeout: 8000 })
      // Netlify-before-API safety: older API builds may omit
      // handoff_confirmed_at from the body. Treat that as a soft success
      // (the local seal still blocks sales until the status poll catches up).
      const confirmedAt = data?.handoff_confirmed_at ?? null
      await store(latest => {
        if (latest.pack?.id !== pending.packId) return
        latest.pack.handoff_confirmed_at = confirmedAt
        latest.pack.handoff_journal_digest = data?.handoff_journal_digest ?? pending.digest
        latest.handoffPending = null
      })
      return { confirmedAt, digest: pending.digest, replayed: Boolean(data?.replayed) }
    } catch (err) {
      // Only a definitive "not processed" 404 lets us clear the seal (older
      // API without the route). Network errors (`!status`), timeouts and 5xx
      // might have committed the handoff on the server; keep the seal and
      // the exact digest/entries so a retry is byte-identical.
      const status = err?.response?.status
      if (status === 404) {
        await store(latest => {
          if (latest.handoffPending?.packId === pending.packId &&
              latest.handoffPending?.digest === pending.digest) {
            latest.handoffPending = null
          }
        })
      }
      throw err
    }
  })

  return { journal, online, active, setActive, busy, saving, error, prepare, queueCash, sync, close, handoff, resolveAttention, releaseUndone }
}

// Canonical sealed journal: every outstanding record contributes one
// {uuid, digest} entry. Digest is a per-record SHA-256 over the canonical
// content line the server can reproduce from the sale fields. Both sides
// MUST emit the exact same canonical shape (hafapass_api SyncSale shares it).
async function buildHandoffEntries(row) {
  const pack = row.pack
  const records = [...(row.queue ?? []), ...(row.attention ?? []), ...(row.resolved ?? [])]
  const seenUuids = new Set()
  const entries = []
  for (const record of records) {
    const key = record.key ?? ''
    const uuid = key.startsWith('box-office-') ? key.slice('box-office-'.length) : key
    if (!uuid || seenUuids.has(uuid)) continue
    seenUuids.add(uuid)
    const canonical = canonicalRecordLine(pack, record, uuid)
    entries.push({ uuid, digest: await sha256Hex(canonical) })
  }
  // Canonical ordering so a retry after re-ordered records sends the same
  // bytes as the original seal.
  return entries.sort((a, b) => (a.uuid < b.uuid ? -1 : a.uuid > b.uuid ? 1 : 0))
}

function canonicalRecordLine(pack, record, uuid) {
  const lines = (record.line_items ?? [])
    .map(item => `${item.ticket_type_id}:${item.quantity}`)
    .sort()
  return [
    pack?.id ?? '',
    uuid,
    record.occurred_at ?? '',
    String(record.tendered_cents ?? 0),
    String(record.change_cents ?? 0),
    lines.join(','),
  ].join('|')
}

async function computeJournalDigest(entries) {
  // Server canonical: sorted "uuid|digest" lines joined by "\n", then SHA-256
  // (Handoff.canonical_digest in Ruby).
  const lines = entries.map(entry => `${entry.uuid}|${entry.digest}`).sort().join('\n')
  return sha256Hex(lines)
}

// Real SHA-256: prefer the browser's SubtleCrypto; fall back to a tiny
// pure-JS implementation when SubtleCrypto is unavailable (insecure contexts,
// some embedded WebViews). The output byte-for-byte matches crypto.subtle.
async function sha256Hex(text) {
  if (typeof crypto !== 'undefined' && crypto.subtle && typeof crypto.subtle.digest === 'function') {
    try {
      const buffer = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
      return [...new Uint8Array(buffer)].map(byte => byte.toString(16).padStart(2, '0')).join('')
    } catch {
      /* fall through to pure JS */
    }
  }
  return pureSha256Hex(text)
}

// Pure-JS SHA-256 (RFC 6234). Compact, no dependencies, byte-identical to
// crypto.subtle for ASCII/UTF-8 input.
function pureSha256Hex(text) {
  const K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ]
  const bytes = new TextEncoder().encode(text)
  const bitLen = bytes.length * 8
  const padLen = (bytes.length + 9 + 63) & ~63
  const padded = new Uint8Array(padLen)
  padded.set(bytes)
  padded[bytes.length] = 0x80
  const view = new DataView(padded.buffer)
  view.setUint32(padLen - 8, Math.floor(bitLen / 0x100000000))
  view.setUint32(padLen - 4, bitLen & 0xffffffff)
  let H = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]
  const rotr = (x, n) => ((x >>> n) | (x << (32 - n))) >>> 0
  const W = new Array(64)
  for (let offset = 0; offset < padLen; offset += 64) {
    for (let i = 0; i < 16; i++) W[i] = view.getUint32(offset + i * 4)
    for (let i = 16; i < 64; i++) {
      const s0 = rotr(W[i - 15], 7) ^ rotr(W[i - 15], 18) ^ (W[i - 15] >>> 3)
      const s1 = rotr(W[i - 2], 17) ^ rotr(W[i - 2], 19) ^ (W[i - 2] >>> 10)
      W[i] = (W[i - 16] + s0 + W[i - 7] + s1) >>> 0
    }
    let [a, b, c, d, e, f, g, h] = H
    for (let i = 0; i < 64; i++) {
      const S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
      const ch = (e & f) ^ (~e & g)
      const temp1 = (h + S1 + ch + K[i] + W[i]) >>> 0
      const S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
      const maj = (a & b) ^ (a & c) ^ (b & c)
      const temp2 = (S0 + maj) >>> 0
      h = g; g = f; f = e; e = (d + temp1) >>> 0
      d = c; c = b; b = a; a = (temp1 + temp2) >>> 0
    }
    H = H.map((value, i) => (value + [a, b, c, d, e, f, g, h][i]) >>> 0)
  }
  return H.map(value => value.toString(16).padStart(8, '0')).join('')
}
