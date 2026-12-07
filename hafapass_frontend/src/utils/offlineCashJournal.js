const DATABASE = 'hafapass-offline-cash'
const STORE = 'journals'

export const offlineCashScope = (owner, organizationId, eventId) =>
  `hafapass:pending-box-office:v2:${owner}:${organizationId ?? 'default'}:${eventId}`

// Canonical digest of a stop-and-handoff journal. Each queued or resolved
// record contributes its key (UUID) plus occurred_at in hex-sorted order.
// Returns the 64-hex SHA-256 digest the server expects in handoff_journal_digest.
export async function offlineJournalDigest(queue = [], resolved = []) {
  const entries = [...(queue || []), ...(resolved || [])]
    .map(record => `${record?.key ?? ''}|${record?.occurred_at ?? ''}`)
    .filter(Boolean)
    .sort()
  const encoder = new TextEncoder()
  const data = encoder.encode(entries.join('\n'))
  const buffer = await crypto.subtle.digest('SHA-256', data)
  return [...new Uint8Array(buffer)].map(byte => byte.toString(16).padStart(2, '0')).join('')
}

let databasePromise

function database() {
  if (!databasePromise) {
    databasePromise = new Promise((resolve, reject) => {
      const request = indexedDB.open(DATABASE, 1)
      request.onupgradeneeded = () => request.result.createObjectStore(STORE)
      request.onsuccess = () => resolve(request.result)
      request.onerror = () => reject(request.error)
      request.onblocked = () => reject(new Error('Offline cash storage blocked'))
    }).catch(error => {
      databasePromise = null
      throw error
    })
  }
  return databasePromise
}

// One record per authenticated event context. A read/write transaction owns
// both the allotment and the queue, including across tabs.
export async function offlineCashJournal(scope, update) {
  const db = await database()
  return new Promise((resolve, reject) => {
    const transaction = db.transaction(STORE, update ? 'readwrite' : 'readonly', update ? { durability: 'strict' } : undefined)
    const store = transaction.objectStore(STORE)
    const request = store.get(scope)
    let result
    let failure
    request.onsuccess = () => {
      try {
        result = request.result ?? { pack: null, queue: [], acknowledged: {}, attention: [], closing: false }
        result.attention ??= []
        if (update) {
          update(result)
          store.put(result, scope)
        }
      } catch (error) {
        failure = error
        transaction.abort()
      }
    }
    transaction.oncomplete = () => resolve(result)
    transaction.onabort = () => reject(failure ?? transaction.error)
    transaction.onerror = () => reject(transaction.error)
  })
}

export function archiveOfflinePack(row, status) {
  if (!row.pack) return
  row.pack.terminal = status
  if (row.queue.length || row.attention?.length) return

  row.archives ??= []
  const { token: _token, ...pack } = row.pack
  row.archives.push({
    pack, archived_at: new Date().toISOString(),
    attention: row.resolved ?? [],
    synced: { ...row.acknowledged, ...row.synced },
  })
  row.pack = null
  row.closing = false
  row.acknowledged = {}
  row.resolved = []
  row.synced = {}
}

export async function hasSavedOfflineCash(owner, organizationId, eventId) {
  if (!owner || typeof indexedDB === 'undefined') return false
  const { pack, deviceId, queue, attention, closing } = await offlineCashJournal(offlineCashScope(owner, organizationId, eventId))
  return Boolean(pack && String(pack.event_id) === String(eventId) && pack.device_id === deviceId &&
    typeof pack.token === 'string' && pack.token && Array.isArray(pack.items) &&
    (queue.length || attention.length || closing || (!pack.voided && !pack.terminal && Date.now() + pack.clockOffset < Date.parse(pack.expires_at))))
}

export function packSaleTime(pack) {
  const now = Date.now() + pack.clockOffset
  return !pack.voided && !pack.terminal && now >= Date.parse(pack.opens_at) && now < Date.parse(pack.expires_at) ? now : null
}

export function buildOfflineSale(pack, quantities, tendered, key, recoverOnline = false) {
  const now = packSaleTime(pack)
  const items = Object.entries(quantities).filter(([, quantity]) => quantity > 0)
  const count = items.reduce((sum, [, quantity]) => sum + quantity, 0)
  if (now === null || !count || count > 100) throw new Error('unavailable')

  const lineItems = items.map(([id, quantity]) => {
    const type = pack.items.find(item => String(item.ticket_type_id) === id)
    if (!type || !Number.isSafeInteger(quantity) || quantity > type.remaining ||
        (type.max_per_order && quantity > type.max_per_order)) throw new Error('stock')
    return { ticket_type_id: type.ticket_type_id, quantity, unit_price_cents: type.unit_price_cents }
  })
  const total = lineItems.reduce((sum, item) => sum + item.unit_price_cents * item.quantity, 0)
  if (!Number.isSafeInteger(tendered) || tendered < total || tendered > 2_147_483_647) throw new Error('tender')

  return {
    key, pack_id: pack.id, seller_id: pack.seller_id, device_id: pack.device_id, sales_location: pack.sales_location,
    occurred_at: new Date(now).toISOString(), line_items: lineItems, total_cents: total,
    tendered_cents: tendered, change_cents: tendered - total, recover_online: recoverOnline,
  }
}
