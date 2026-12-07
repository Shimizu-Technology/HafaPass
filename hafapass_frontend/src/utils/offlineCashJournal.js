const DATABASE = 'hafapass-offline-cash'
const STORE = 'journals'

export const offlineCashScope = (owner, organizationId, eventId) =>
  `hafapass:pending-box-office:v2:${owner}:${organizationId ?? 'default'}:${eventId}`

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
  // A stop seal only applies to the pack it was captured on; never let it
  // outlive the pack and silently block a fresh one.
  row.handoffPending = null
}

export async function hasSavedOfflineCash(owner, organizationId, eventId) {
  if (!owner || typeof indexedDB === 'undefined') return false
  const { pack, deviceId, queue, attention, closing, handoffPending } = await offlineCashJournal(offlineCashScope(owner, organizationId, eventId))
  if (!pack || String(pack.event_id) !== String(eventId) || pack.device_id !== deviceId ||
    typeof pack.token !== 'string' || !pack.token || !Array.isArray(pack.items)) return false

  // A voided-but-unconfirmed pack still needs the cashier's handoff confirmation.
  const expiresAt = Date.parse(pack.expires_at)
  const active = (!pack.voided && !pack.terminal && Date.now() + (pack.clockOffset ?? 0) < expiresAt) ||
    Boolean(pack.voided && !pack.handoff_confirmed_at && Date.now() + (pack.clockOffset ?? 0) < expiresAt) ||
    Boolean(handoffPending && handoffPending.packId === pack.id)
  return Boolean(queue.length || attention.length || closing || active)
}

export function packSaleTime(pack) {
  const now = Date.now() + (pack.clockOffset ?? 0)
  // A handoff seal (local pending or server-confirmed) also stops sales.
  if (pack.handoff_confirmed_at) return null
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
