import { openDB } from 'idb'
import apiClient, { getApiAuthContext } from '../api/client'
import { captureScannerBindingContext, scannerBindingContextCurrent, currentScannerOwner } from './scannerAccountBinding'
import { serviceDayString } from './reEntryRules'
import { getServerNow } from './serverClock'

export { currentScannerOwner } from './scannerAccountBinding'

const DB_NAME = 'hafapass-admissions'
const DB_VERSION = 3

const CLEAR_WINNER_PROVENANCE = {
  winner_by_occurred_at: false,
  reconciled_at: null,
  superseded_manifest_digest: null,
  superseded_manifest_version: null,
  superseded_manifest_generated_at: null,
}

const manifestContextError = message => Object.assign(new Error(message), { manifestContextChanged: true })
let legacyOwnerProof = null

function currentLegacyOwner() {
  const proof = legacyOwnerProof
  if (proof && navigator.onLine && proof.owner === currentScannerOwner()
    && proof.auth === getApiAuthContext() && scannerBindingContextCurrent(proof.binding)) return proof.legacy
  legacyOwnerProof = null
  return null
}

// An unsigned numeric ID in browser storage is never identity evidence. This
// proof comes only from the authenticated /me response, fenced to its exact
// Clerk session and binding. It permits journal reads, never scanner access.
export async function verifyLegacyJournalOwner({ isCurrent = () => true, force = false } = {}) {
  if (!force && isCurrent() && currentLegacyOwner()) return true
  legacyOwnerProof = null
  const owner = currentScannerOwner()
  const auth = getApiAuthContext()
  const binding = captureScannerBindingContext()
  const current = () => isCurrent() && owner && owner === currentScannerOwner()
    && auth === getApiAuthContext() && scannerBindingContextCurrent(binding)
  if (!navigator.onLine || !auth?.ready || auth.userId !== owner || !current()) return false
  const identities = await (await database()).getAll('journal_devices')
  if (!current() || !identities.some(item => typeof item.owner_user_id === 'string' && item.owner_user_id.startsWith('legacy:'))) return false
  const response = await apiClient.get('/me', { authContext: auth, timeout: 8000 })
  if (!current() || response.data?.clerk_id !== owner || !Number.isSafeInteger(response.data?.id) || response.data.id <= 0) return false
  legacyOwnerProof = { owner, auth, binding, legacy: `legacy:${response.data.id}` }
  return true
}

const database = () => openDB(DB_NAME, DB_VERSION, {
  upgrade(db, oldVersion, _newVersion, transaction) {
    if (oldVersion < 3) db.createObjectStore('rejected_scans', { keyPath: ['owner_user_id', 'event_id', 'action_uuid'] })
    if (oldVersion < 2) db.createObjectStore('journal_devices', { keyPath: ['owner_user_id', 'event_id'] })
    if (oldVersion === 1) {
      // Legacy caches had no verified account binding. Renew online before exposing attendee data.
      transaction.objectStore('devices').getAll().then(async devices => {
        for (const device of devices) {
          if (device.user?.id && device.identifier) await transaction.objectStore('journal_devices').put({
            owner_user_id: `legacy:${device.user.id}`, event_id: device.event_id,
            device_id: device.id, identifier: device.identifier,
          })
        }
        await transaction.objectStore('devices').clear()
      })
      transaction.objectStore('manifests').clear()
      transaction.objectStore('scan_states').clear()
    }
    if (oldVersion >= 1) return
    db.createObjectStore('manifests', { keyPath: 'event_id' })
    db.createObjectStore('devices', { keyPath: 'event_id' })
    db.createObjectStore('trusted_keys', { keyPath: 'event_id' })
    const queue = db.createObjectStore('queue', { keyPath: 'action_uuid' })
    queue.createIndex('event_device', ['event_id', 'device_id'])
    db.createObjectStore('scan_states', { keyPath: ['event_id', 'ticket_id'] })
  },
})

const accessDeviceIdentity = device => device ? JSON.stringify([
  device.id, device.owner_user_id, device.identifier, device.effective,
  device.authorization_expires_at, device.status, device.organization_id,
]) : null
const accessManifestIdentity = record => record ? JSON.stringify([
  record.owner_user_id, record.envelope?.digest, record.envelope?.payload?.version, record.downloaded_at,
]) : null
const accessKeyIdentity = key => key ? JSON.stringify([key.key_id, key.public_key_spki]) : null
const accessJournalIdentity = journal => journal ? JSON.stringify([
  journal.owner_user_id, journal.event_id, journal.device_id, journal.identifier,
]) : null
const accessSnapshotMatches = (context, device, manifest, key, journal) => context
  && accessDeviceIdentity(device) === context.device && accessManifestIdentity(manifest) === context.manifest
  && accessKeyIdentity(key) === context.key && accessJournalIdentity(journal) === context.journal

// Capture access before starting network/crypto work. Sequence/queue changes are
// deliberately excluded: a legitimate refusal must still remove current access
// without discarding scans queued while that request was in flight.
async function readAdmissionAccessSnapshot(eventId, { isCurrent = () => true } = {}) {
  const owner = currentScannerOwner()
  const db = await database()
  const transaction = db.transaction(['devices', 'manifests', 'trusted_keys', 'journal_devices'], 'readonly')
  const [device, manifest, trustedKey, journal] = await Promise.all([
    transaction.objectStore('devices').get(Number(eventId)),
    transaction.objectStore('manifests').get(Number(eventId)),
    transaction.objectStore('trusted_keys').get(Number(eventId)),
    owner ? transaction.objectStore('journal_devices').get([owner, Number(eventId)]) : undefined,
  ])
  await transaction.done
  if (owner !== currentScannerOwner() || !isCurrent()) throw manifestContextError('Scanner access changed while capturing its context')
  const context = Object.freeze({ eventId: Number(eventId), owner, isCurrent,
    deviceId: device?.id, manifestDigest: manifest?.envelope?.digest,
    device: accessDeviceIdentity(device), manifest: accessManifestIdentity(manifest), key: accessKeyIdentity(trustedKey),
    journal: accessJournalIdentity(journal) })
  return { context, device, manifest, trustedKey }
}

export async function captureAdmissionAccessContext(eventId, options = {}) {
  const snapshot = await readAdmissionAccessSnapshot(eventId, options)
  if ((snapshot.device && snapshot.device.owner_user_id !== snapshot.context.owner)
    || (snapshot.manifest && snapshot.manifest.owner_user_id !== snapshot.context.owner)) {
    throw manifestContextError('Scanner cache belongs to another account')
  }
  if ((options.expectedDevice && accessDeviceIdentity(options.expectedDevice) !== snapshot.context.device)
    || (options.expectedManifest && (options.expectedManifest.digest !== snapshot.context.manifestDigest
      || options.expectedManifest.key_id !== snapshot.trustedKey?.key_id
      || options.expectedManifest.public_key_spki !== snapshot.trustedKey?.public_key_spki))) {
    throw manifestContextError('Scanner access was renewed before its old snapshot could be removed')
  }
  return snapshot.context
}

// Snapshot every owned grant in the refused discovery scope before the HTTP
// request. Legacy records lack organization metadata: quarantine those rather
// than guessing that an unscoped lease belongs to another organization.
export async function captureOrganizationAdmissionContexts(organizationId, { isCurrent = () => true } = {}) {
  const owner = currentScannerOwner()
  const db = await database()
  const devices = await db.getAll('devices')
  if (owner !== currentScannerOwner() || !isCurrent()) throw manifestContextError('Scanner discovery scope changed')
  const candidates = devices.filter(device => device.owner_user_id === owner
    && (organizationId == null || device.organization_id == null || String(device.organization_id) === String(organizationId)))
  return Promise.all(candidates.map(device => captureAdmissionAccessContext(device.event_id, { isCurrent })))
}

async function removeAdmissionAccess(eventId, { context, removeAuthorization, refusal = false }) {
  context ||= await captureAdmissionAccessContext(eventId)
  const current = () => context.eventId === Number(eventId) && context.owner === currentScannerOwner() && context.isCurrent()
  if (!current()) return false
  const db = await database()
  const transaction = db.transaction(['devices', 'manifests', 'trusted_keys', 'scan_states', 'journal_devices'], 'readwrite')
  try {
    const [device, manifest, key, journal] = await Promise.all([
      transaction.objectStore('devices').get(Number(eventId)),
      transaction.objectStore('manifests').get(Number(eventId)),
      transaction.objectStore('trusted_keys').get(Number(eventId)),
      context.owner ? transaction.objectStore('journal_devices').get([context.owner, Number(eventId)]) : undefined,
    ])
    const assertCurrent = () => {
      if (!current()) throw manifestContextError('Scanner access changed while removing its cache')
    }
    assertCurrent()
    // A newer ticket list saved under the same grant is not a renewal, so it
    // cannot rescue access from a refusal of that grant. Any other change
    // (a renewed device, key or journal) belongs to someone else.
    const refreshedListOnly = refusal && accessDeviceIdentity(device) === context.device
      && accessKeyIdentity(key) === context.key && accessJournalIdentity(journal) === context.journal
      && (!manifest || manifest.owner_user_id === context.owner)
    if (!accessSnapshotMatches(context, device, manifest, key, journal) && !refreshedListOnly) {
      throw manifestContextError('Scanner cache was replaced before its removal')
    }
    if (!removeAuthorization && device?.owner_user_id !== context.owner) {
      await transaction.done
      return false
    }
    await transaction.objectStore('manifests').delete(Number(eventId))
    assertCurrent()
    if (removeAuthorization) {
      if (device?.status === 'revoked') {
        // Retain only the terminal device identity. No later active ACK may
        // recreate authorization after attendee data and trust are removed.
        await transaction.objectStore('devices').put({ id: device.id, identifier: device.identifier,
          event_id: Number(eventId), owner_user_id: context.owner, status: 'revoked', effective: false,
          authorization_expires_at: device.authorization_expires_at,
          last_sequence: Number(device.last_sequence || 0), next_sequence: Number(device.next_sequence || 0) })
      } else await transaction.objectStore('devices').delete(Number(eventId))
      assertCurrent()
      await transaction.objectStore('trusted_keys').delete(Number(eventId))
      assertCurrent()
    }
    const keys = await transaction.objectStore('scan_states').getAllKeys()
    assertCurrent()
    for (const key of keys.filter(key => key[0] === Number(eventId))) {
      await transaction.objectStore('scan_states').delete(key)
      assertCurrent()
    }
    assertCurrent()
    await transaction.done
    return true
  } catch (error) {
    try { transaction.abort() } catch { /* Already failed/aborted. */ }
    await transaction.done.catch(() => {})
    if (error.manifestContextChanged) return false
    throw error
  }
}

export function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`
  if (value !== null && typeof value === 'object') {
    return `{${Object.keys(value).sort().map(key => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(',')}}`
  }
  return JSON.stringify(value)
}

export async function sha256Hex(value) {
  const bytes = typeof value === 'string' ? new TextEncoder().encode(value) : value
  const digest = await crypto.subtle.digest('SHA-256', bytes)
  return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('')
}

function base64Bytes(value, urlSafe = false) {
  let normalized = urlSafe ? value.replace(/-/g, '+').replace(/_/g, '/') : value
  normalized += '='.repeat((4 - (normalized.length % 4)) % 4)
  return Uint8Array.from(atob(normalized), character => character.charCodeAt(0))
}

export async function verifyManifestEnvelope(envelope, trustedKey = null) {
  if (envelope?.algorithm !== 'PS256' || !envelope.payload || !envelope.public_key_spki) {
    throw new Error('Scanner manifest envelope is incomplete')
  }
  const expiry = new Date(envelope.payload.expires_at).getTime()
  if (!Number.isFinite(expiry) || expiry <= Date.now()) throw new Error('Scanner manifest has expired')

  const publicKeyBytes = base64Bytes(envelope.public_key_spki)
  const computedKeyId = await sha256Hex(publicKeyBytes)
  if (computedKeyId !== envelope.key_id) throw new Error('Scanner signing key identity is invalid')
  if (trustedKey && (trustedKey.key_id !== envelope.key_id || trustedKey.public_key_spki !== envelope.public_key_spki)) {
    throw new Error('Scanner signing key changed; reset this device while online before continuing')
  }

  const computedDigest = await sha256Hex(canonicalJson(envelope.payload))
  if (computedDigest !== envelope.digest) throw new Error('Scanner manifest digest is invalid')
  const key = await crypto.subtle.importKey(
    'spki',
    publicKeyBytes,
    { name: 'RSA-PSS', hash: 'SHA-256' },
    false,
    ['verify'],
  )
  const valid = await crypto.subtle.verify(
    { name: 'RSA-PSS', saltLength: 32 },
    key,
    base64Bytes(envelope.signature, true),
    new TextEncoder().encode(envelope.digest),
  )
  if (!valid) throw new Error('Scanner manifest signature is invalid')
  return true
}

// Checks a downloaded list against this phone's pinned key without saving it.
// Background refreshes verify first and save only once no guest is mid-scan.
export async function verifyManifestCandidate(envelope) {
  const eventId = Number(envelope?.payload?.event?.id)
  if (!eventId) throw new Error('Scanner manifest event is invalid')
  const version = envelope.payload.version
  if (!Number.isInteger(version) || version < 1) throw new Error('Scanner manifest version is invalid')
  const trustedKey = await (await database()).get('trusted_keys', eventId)
  await verifyManifestEnvelope(envelope, trustedKey)
  return envelope
}

// isCurrent lets a deferred caller stand down: it is checked inside the write
// transaction, so a superseded save never commits under a newer setup.
export async function saveVerifiedManifest(envelope, { isCurrent = () => true } = {}) {
  const owner = currentScannerOwner()
  if (!owner) throw new Error('Sign in before preparing a scanner manifest')
  // Use the exact payload that was verified, even across asynchronous crypto work.
  const verifiedEnvelope = structuredClone(envelope)
  const eventId = Number(verifiedEnvelope?.payload?.event?.id)
  if (!eventId) throw new Error('Scanner manifest event is invalid')
  const version = verifiedEnvelope.payload.version
  if (!Number.isInteger(version) || version < 1) throw new Error('Scanner manifest version is invalid')
  const db = await database()
  const trustedKey = await db.get('trusted_keys', eventId)
  const preparedDevice = await db.get('devices', eventId)
  const preparedManifest = await db.get('manifests', eventId)
  let verificationFailure
  try {
    await verifyManifestEnvelope(verifiedEnvelope, trustedKey)
  } catch (error) {
    verificationFailure = error
  }
  const transaction = db.transaction(['manifests', 'trusted_keys', 'devices', 'queue', 'scan_states'], 'readwrite')
  let retained = false
  try {
    const currentKey = await transaction.objectStore('trusted_keys').get(eventId)
    const device = await transaction.objectStore('devices').get(eventId)
    const saved = await transaction.objectStore('manifests').get(eventId)
    const sameKey = (left, right) => left?.key_id === right?.key_id && left?.public_key_spki === right?.public_key_spki
    if (owner !== currentScannerOwner() || (saved && saved.owner_user_id !== owner)
      || (device && device.owner_user_id !== owner)) throw manifestContextError('Scanner account changed while verifying the manifest')
    if (!isCurrent()) throw manifestContextError('Scanner setup changed while verifying the manifest')
    if (!sameKey(trustedKey, currentKey)) {
      throw manifestContextError('Scanner signing key changed while verifying the manifest')
    }
    if (preparedDevice?.id !== device?.id || preparedDevice?.owner_user_id !== device?.owner_user_id) {
      throw manifestContextError('Scanner access changed while verifying the manifest')
    }
    // Even a failed old verification must not invalidate a replacement account/key.
    // A failure in the unchanged context remains a normal fail-closed verdict.
    if (verificationFailure) {
      if (saved?.envelope?.digest !== preparedManifest?.envelope?.digest) {
        throw manifestContextError('Scanner manifest changed while verifying the manifest')
      }
      throw verificationFailure
    }
    if (currentKey && !sameKey(currentKey, verifiedEnvelope)) {
      throw manifestContextError('Scanner signing key changed while verifying the manifest')
    }
    const savedVersion = saved?.envelope?.payload?.version
    if (savedVersion === version && saved.envelope.digest !== verifiedEnvelope.digest) {
      throw new Error('Scanner manifest version has conflicting signed contents')
    }
    retained = savedVersion > version
    if (!retained) {
      if (device?.effective && new Date(device.authorization_expires_at).getTime() > Date.now()) {
        const range = IDBKeyRange.bound([eventId, 0], [eventId, Infinity])
        const pending = (await transaction.objectStore('queue').index('event_device').getAll(range))
          .filter(action => !action.owner_user_id || action.owner_user_id === owner)
        const unknownPending = pending.some(action => !action.ticket_id)
        const unsettledTickets = new Set(pending.map(action => Number(action.ticket_id)))
        const tickets = new Map((verifiedEnvelope.payload.tickets || []).map(ticket => [Number(ticket.ticket_id), ticket]))
        const states = await transaction.objectStore('scan_states').getAll(range)
        for (const state of states) {
          const ticket = tickets.get(Number(state.ticket_id))
          // A newer "valid" snapshot alone cannot release an accepted admission.
          // Exact signed reversal proof and a settled local journal are both required.
          if (state.status === 'accepted' && ticket?.state === 'valid'
            && Array.isArray(ticket.reversed_admission_action_uuids)
            && ticket.reversed_admission_action_uuids.includes(state.action_uuid)
            && !unknownPending && !unsettledTickets.has(Number(state.ticket_id))) {
            const key = [eventId, Number(state.ticket_id)]
            if (state.last_id_denial || state.pending_id_denial) {
              await transaction.objectStore('scan_states').put({ event_id: key[0], ticket_id: key[1],
                last_id_denial: state.last_id_denial, pending_id_denial: state.pending_id_denial })
            } else await transaction.objectStore('scan_states').delete(key)
          } else {
            let nextState = state
            if (ticket?.reversed_admission_action_uuids?.includes(nextState.id_check_coverage?.action_uuid)) {
              nextState = { ...nextState, id_check_coverage: null }
            }
            const alreadyAdmittedState = ['conflict', 'rejected'].includes(nextState.status)
              && nextState.reason_code === 'already_admitted'
              && !unsettledTickets.has(Number(state.ticket_id))
            if (alreadyAdmittedState) {
              const manifestPriorAt = ticket?.checked_in_at || ticket?.last_entry_at || null
              const manifestGeneratedAt = verifiedEnvelope.payload?.generated_at || null
              const manifestGeneratedMs = Date.parse(manifestGeneratedAt || '')
              const reconciledMs = Date.parse(nextState.reconciled_at || '')
              const manifestSupersedesReceipt = !Number.isFinite(reconciledMs)
                || (Number.isFinite(manifestGeneratedMs) && manifestGeneratedMs > reconciledMs)
              if (nextState.prior_time_authoritative !== true) {
                const receiptPriorAt = nextState.details?.prior_entry_at || null
                const receiptPriorMs = Date.parse(receiptPriorAt || '')
                const manifestPredatesReceipt = Boolean(receiptPriorAt)
                  && Number.isFinite(manifestGeneratedMs) && Number.isFinite(receiptPriorMs)
                  && manifestGeneratedMs < receiptPriorMs
                const verifiedPriorAt = (manifestPriorAt && !manifestPredatesReceipt)
                  ? manifestPriorAt
                  : (receiptPriorAt || manifestPriorAt || null)
                nextState = {
                  ...nextState,
                  last_entry_at: verifiedPriorAt,
                  occurred_at: verifiedPriorAt,
                  prior_time_authoritative: Boolean(verifiedPriorAt),
                  ...(verifiedPriorAt && verifiedPriorAt === manifestPriorAt && manifestGeneratedAt
                    ? { reconciled_at: manifestGeneratedAt }
                    : {}),
                }
              } else if (manifestPriorAt && manifestSupersedesReceipt) {
                nextState = {
                  ...nextState,
                  last_entry_at: manifestPriorAt,
                  occurred_at: manifestPriorAt,
                  prior_time_authoritative: true,
                  reconciled_at: manifestGeneratedAt || nextState.reconciled_at || null,
                }
              }
            }
            if (nextState !== state) {
              await transaction.objectStore('scan_states').put(nextState)
            }
          }
        }
      }
      await transaction.objectStore('trusted_keys').put({ event_id: eventId,
        key_id: verifiedEnvelope.key_id, public_key_spki: verifiedEnvelope.public_key_spki })
      await transaction.objectStore('manifests').put({ event_id: eventId, envelope: verifiedEnvelope,
        downloaded_at: new Date().toISOString(), owner_user_id: owner })
    }
    if (owner !== currentScannerOwner()) throw manifestContextError('Scanner account changed while saving the manifest')
    if (!isCurrent()) throw manifestContextError('Scanner setup changed while saving the manifest')
    await transaction.done
  } catch (error) {
    try { transaction.abort() } catch { /* The transaction may already have failed. */ }
    await transaction.done.catch(() => {})
    throw error
  }
  // A delayed older download cannot overwrite the cache or become the UI's ticket list.
  const result = retained ? await loadUsableManifest(eventId) : verifiedEnvelope
  if (owner !== currentScannerOwner()) throw manifestContextError('Scanner account changed while saving the manifest')
  if (!result) throw new Error('The retained scanner manifest is no longer available')
  return result
}

export async function loadUsableManifest(eventId) {
  const { context, manifest: record, trustedKey } = await readAdmissionAccessSnapshot(eventId)
  if (!record || record.owner_user_id !== context.owner) return null
  const expiry = new Date(record.envelope?.payload?.expires_at).getTime()
  if (!Number.isFinite(expiry) || expiry <= Date.now()) {
    await purgeExpiredAdmissionAccess(eventId, { context })
    return null
  }
  await verifyManifestEnvelope(record.envelope, trustedKey)
  if (context.owner !== currentScannerOwner()) return null
  const latest = await readAdmissionAccessSnapshot(eventId)
  if (latest.context.owner !== context.owner || latest.context.manifest !== context.manifest
    || latest.context.key !== context.key || latest.context.device !== context.device) return null
  return record.envelope
}

// When this phone last confirmed the saved list with the server. An unchanged
// list keeps its signed generation time, so the download time is what tells
// door staff how current their list is.
export async function manifestDownloadedAt(eventId, digest) {
  const record = await (await database()).get('manifests', Number(eventId))
  if (!record || record.owner_user_id !== currentScannerOwner() || record.envelope?.digest !== digest) return null
  const downloadedAt = Date.parse(record.downloaded_at)
  return Number.isFinite(downloadedAt) ? downloadedAt : null
}

export async function saveDevice(eventId, device, { isCurrent = () => true, context } = {}) {
  // Capture the initiating actor before even opening storage. An old response
  // must never acquire the new actor merely because the open completes later.
  const owner = currentScannerOwner()
  if (!owner) throw new Error('Sign in before authorizing this scanner.')
  const assertCurrent = () => {
    if (owner !== currentScannerOwner() || !isCurrent() || (context && (context.owner !== owner
      || context.eventId !== Number(eventId) || !context.isCurrent()))) {
      throw manifestContextError('Scanner account or setup changed while saving its device')
    }
  }
  assertCurrent()
  // Registration callers supply the snapshot captured before the network
  // request. A newer peer tab must not become an older response's save target.
  context ||= await captureAdmissionAccessContext(eventId, { isCurrent })
  assertCurrent()
  const db = await database()
  assertCurrent()
  // Renewal and admission allocation share the same lock across every browser tab.
  const transaction = db.transaction(['devices', 'queue', 'journal_devices', 'manifests', 'trusted_keys'], 'readwrite')
  const devices = transaction.objectStore('devices')
  const journal = transaction.objectStore('journal_devices')
  try {
    const previous = await devices.get(Number(eventId))
    assertCurrent()
    if (previous?.owner_user_id === owner && previous.id === device.id && previous.status === 'revoked') {
      throw manifestContextError('This scanner device was revoked and cannot be renewed')
    }
    const [manifest, key, identity] = await Promise.all([
      transaction.objectStore('manifests').get(Number(eventId)),
      transaction.objectStore('trusted_keys').get(Number(eventId)),
      journal.get([owner, Number(eventId)]),
    ])
    assertCurrent()
    if (!accessSnapshotMatches(context, previous, manifest, key, identity)) {
      throw manifestContextError('Scanner cache was replaced before its registration could be saved')
    }
    const prior = previous?.owner_user_id === owner ? previous : null
    const pending = await transaction.objectStore('queue').index('event_device').getAll([Number(eventId), Number(device.id)])
    assertCurrent()
    const legacy = currentLegacyOwner() === `legacy:${device.user?.id}` ? await journal.get([currentLegacyOwner(), Number(eventId)]) : null
    assertCurrent()
    const ownedPending = pending.filter(action => action.owner_user_id === owner || (!action.owner_user_id && legacy?.device_id === device.id))
    for (const action of ownedPending.filter(action => !action.owner_user_id)) {
      await transaction.objectStore('queue').put({ ...action, owner_user_id: owner })
      assertCurrent()
    }
    const serverSequence = Number(device.last_sequence || 0)
    await devices.put({
      ...prior,
      ...device,
      event_id: Number(eventId),
      owner_user_id: owner,
      next_sequence: Math.max(Number(prior?.next_sequence || 0), serverSequence, ...ownedPending.map(action => action.sequence)),
    })
    assertCurrent()
    await journal.put({ owner_user_id: owner, event_id: Number(eventId), device_id: device.id, identifier: device.identifier })
    assertCurrent()
    await transaction.done
  } catch (error) {
    try { transaction.abort() } catch { /* Already failed/aborted. */ }
    await transaction.done.catch(() => {})
    throw error
  }
}

// Minimal recovery inventory survives lost event membership and cleared access.
// Never enumerate another signed-in account's retained journals.
export async function pendingDeviceIdentities() {
  const owner = currentScannerOwner()
  if (!owner) return []
  const identities = await (await database()).getAll('journal_devices')
  if (owner !== currentScannerOwner()) return []
  const owned = identities.filter(item => item.owner_user_id === owner)
  const legacy = identities.filter(item => item.owner_user_id === currentLegacyOwner()
    && !owned.some(saved => saved.event_id === item.event_id && saved.device_id === item.device_id))
  return [...owned, ...legacy.map(item => ({ ...item, legacy_owner_user_id: item.owner_user_id, owner_user_id: owner }))]
}

export async function loadPendingDeviceIdentity(eventId) {
  const owner = currentScannerOwner()
  if (!owner) return null
  const db = await database()
  const identity = await db.get('journal_devices', [owner, Number(eventId)])
  if (owner !== currentScannerOwner()) return null
  const legacyOwner = currentLegacyOwner()
  if (identity || !legacyOwner) return identity
  const legacy = await db.get('journal_devices', [legacyOwner, Number(eventId)])
  return owner === currentScannerOwner() && currentLegacyOwner() === legacyOwner && legacy ? { ...legacy, owner_user_id: owner } : null
}

export async function loadDevice(eventId) {
  const device = await (await database()).get('devices', Number(eventId))
  return device?.owner_user_id === currentScannerOwner() ? device : null
}

export async function loadAuthorizedScanner(eventId) {
  if (!eventId) return null
  const { context, device } = await readAdmissionAccessSnapshot(eventId)
  if (device?.owner_user_id !== context.owner) return null
  const expiry = new Date(device?.authorization_expires_at).getTime()
  if (!device?.effective || !Number.isFinite(expiry) || expiry <= Date.now()) {
    if (device) await purgeExpiredAdmissionAccess(eventId, { context })
    return null
  }
  const manifest = await loadUsableManifest(eventId)
  if (context.owner !== currentScannerOwner() || accessDeviceIdentity(await loadDevice(eventId)) !== context.device) return null
  return manifest ? { device, manifest } : null
}

// A failed verification removes cached admission access and attendee details, while keeping
// the pinned key and minimal journal so existing scans can sync before an explicit trust reset.
export async function invalidateManifestAccess(eventId, { context } = {}) {
  return removeAdmissionAccess(eventId, { context, removeAuthorization: false })
}

// Expiry removes access and attendee data; unacknowledged actions are retained for renewal and sync.
export async function purgeExpiredAdmissionAccess(eventId, { context } = {}) {
  return removeAdmissionAccess(eventId, { context, removeAuthorization: true })
}

// The server refused this grant (401/403/404/410). Unlike expiry, a ticket
// list refreshed after the request started does not keep that grant alive.
export async function purgeRefusedAdmissionAccess(eventId, { context } = {}) {
  return removeAdmissionAccess(eventId, { context, removeAuthorization: true, refusal: true })
}

// A shared door device must forget attendee data and authorization on account changes.
export async function clearAllAdmissionData({ isCurrent = () => true } = {}) {
  const db = await database()
  const transaction = db.transaction(['manifests', 'devices', 'trusted_keys', 'scan_states'], 'readwrite')
  try {
    if (!isCurrent()) throw manifestContextError('Account preparation changed before clearing scanner access')
    await Promise.all(Array.from(transaction.objectStoreNames).map(name => transaction.objectStore(name).clear()))
    if (!isCurrent()) throw manifestContextError('Account preparation changed while clearing scanner access')
    await transaction.done
  } catch (error) {
    try { transaction.abort() } catch { /* Already failed/aborted. */ }
    await transaction.done.catch(() => {})
    throw error
  }
  if (!isCurrent()) return
  window.localStorage.removeItem('hafapass_scanner_browser_id')
  window.localStorage.removeItem('hafapass_scanner_event_id')
}

export async function queueAdmission({
  eventId, deviceId, manifestVersion, ticket, credentialHash, source,
  clientStatus = 'locally_accepted', confirmed = false,
  idDenied = false, idEvidence = {}, scannedAt = null,
  reEntryMode = 'off', eventTimezone = 'Pacific/Guam', eventMeta = null, isReEntry = false, reEntryNumber = 0,
}) {
  if (!idDenied && ticket.door_check_mode === 'verify' && !isReEntry && confirmed !== true) throw new Error('Confirm this ticket at the door before admitting.')
  const db = await database()
  const transaction = db.transaction(['devices', 'queue', 'scan_states'], 'readwrite')
  const devices = transaction.objectStore('devices')
  const storedDevice = await devices.get(Number(eventId))
  if (!storedDevice || storedDevice.id !== deviceId || storedDevice.owner_user_id !== currentScannerOwner()) throw new Error('Scanner device is not registered')
  const authorizationExpiry = new Date(storedDevice.authorization_expires_at).getTime()
  if (!storedDevice.effective || !Number.isFinite(authorizationExpiry) || authorizationExpiry <= Date.now()) throw new Error('Scanner authorization has expired. Reconnect before scanning.')
  const scanStates = transaction.objectStore('scan_states')
  const prior = await scanStates.get([Number(eventId), Number(ticket.ticket_id)])
  const pending = await transaction.objectStore('queue').index('event_device').getAll([Number(eventId), Number(deviceId)])
  if (!idDenied && reEntryMode === 'off') {
    if (['pending', 'accepted', 'conflict', 'pending_reverse'].includes(prior?.status) || pending.some(action => Number(action.ticket_id) === Number(ticket.ticket_id) && action.kind === 'admit')) {
      await transaction.done
      return null
    }
  } else if (!idDenied && prior?.status === 'pending_reverse') {
    await transaction.done
    return null
  }
  const sequence = Number(storedDevice.next_sequence || storedDevice.last_sequence || 0) + 1
  const occurredAt = new Date(scannedAt ?? getServerNow()).toISOString()
  const occupancyDay = serviceDayString(occurredAt, eventMeta || { timezone: eventTimezone })
  const action = {
    action_uuid: crypto.randomUUID(),
    event_id: Number(eventId),
    device_id: deviceId,
    owner_user_id: storedDevice.owner_user_id,
    kind: idDenied ? 'id_denied' : 'admit',
    source,
    sequence,
    manifest_version: manifestVersion,
    occurred_at: occurredAt,
    ticket_id: ticket.ticket_id,
    credential_hash: credentialHash,
    client_status: clientStatus,
    ...idEvidence,
    ...(confirmed === true ? { confirmed: true } : {}),
  }
  storedDevice.next_sequence = sequence
  await devices.put(storedDevice)
  await transaction.objectStore('queue').put(action)
  if (idDenied) {
    const staff = [storedDevice.user?.first_name, storedDevice.user?.last_name].filter(Boolean).join(' ') || storedDevice.user?.name
    await scanStates.put({ ...prior, event_id: Number(eventId), ticket_id: Number(ticket.ticket_id),
      pending_id_denial: { occurred_at: occurredAt, staff, action_uuid: action.action_uuid, credential_hash: credentialHash } })
    await transaction.done
    return action
  }
  await scanStates.put({
    ...prior,
    ...CLEAR_WINNER_PROVENANCE,
    event_id: Number(eventId),
    ticket_id: Number(ticket.ticket_id),
    status: 'pending',
    reason_code: null,
    details: null,
    prior_time_authoritative: true,
    ...(source === 'offline' && action.id_check_outcome === 'ok' ? {
      id_check_coverage: { ...action.id_check, outcome: 'ok', action_uuid: action.action_uuid },
    } : {}),
    action_uuid: action.action_uuid,
    attendee_name: ticket.attendee_name,
    ticket_type: ticket.ticket_type,
    occurred_at: occurredAt,
    occupancy_state: 'inside',
    occupancy_day: occupancyDay,
    last_entry_at: occurredAt,
    last_entry_gate: storedDevice.name || null,
    re_entry_count: isReEntry ? reEntryNumber : 0,
  })
  await transaction.done
  return action
}

export async function queueExit({
  eventId, deviceId, manifestVersion, ticket, credentialHash, source,
  clientStatus = 'locally_exited', eventTimezone = 'Pacific/Guam', eventMeta = null, reEntryCount = 0, scannedAt = null,
}) {
  const db = await database()
  const transaction = db.transaction(['devices', 'queue', 'scan_states'], 'readwrite')
  const devices = transaction.objectStore('devices')
  const storedDevice = await devices.get(Number(eventId))
  if (!storedDevice || storedDevice.id !== deviceId || storedDevice.owner_user_id !== currentScannerOwner()) throw new Error('Scanner device is not registered')
  const authorizationExpiry = new Date(storedDevice.authorization_expires_at).getTime()
  if (!storedDevice.effective || !Number.isFinite(authorizationExpiry) || authorizationExpiry <= Date.now()) throw new Error('Scanner authorization has expired. Reconnect before scanning.')
  const scanStates = transaction.objectStore('scan_states')
  const prior = await scanStates.get([Number(eventId), Number(ticket.ticket_id)])
  const sequence = Number(storedDevice.next_sequence || storedDevice.last_sequence || 0) + 1
  const occurredAt = new Date(scannedAt ?? getServerNow()).toISOString()
  const occupancyDay = serviceDayString(occurredAt, eventMeta || { timezone: eventTimezone })
  const action = {
    action_uuid: crypto.randomUUID(),
    event_id: Number(eventId),
    device_id: deviceId,
    owner_user_id: storedDevice.owner_user_id,
    kind: 'exit',
    source,
    sequence,
    manifest_version: manifestVersion,
    occurred_at: occurredAt,
    ticket_id: ticket.ticket_id,
    credential_hash: credentialHash,
    client_status: clientStatus,
  }
  storedDevice.next_sequence = sequence
  await devices.put(storedDevice)
  await transaction.objectStore('queue').put(action)
  await scanStates.put({
    ...prior,
    ...CLEAR_WINNER_PROVENANCE,
    event_id: Number(eventId),
    ticket_id: Number(ticket.ticket_id),
    status: 'exited_pending',
    action_uuid: action.action_uuid,
    attendee_name: ticket.attendee_name,
    ticket_type: ticket.ticket_type,
    occurred_at: occurredAt,
    occupancy_state: 'outside',
    occupancy_day: occupancyDay,
    last_exit_at: occurredAt,
    re_entry_count: Number(prior?.re_entry_count ?? reEntryCount ?? 0),
  })
  await transaction.done
  return action
}

export async function queueReversal({ eventId, deviceId, manifestVersion, ticketId, reversesActionUuid, source = 'online' }) {
  const db = await database()
  const transaction = db.transaction(['devices', 'queue', 'scan_states'], 'readwrite')
  const devices = transaction.objectStore('devices')
  const storedDevice = await devices.get(Number(eventId))
  if (!storedDevice || storedDevice.id !== deviceId || storedDevice.owner_user_id !== currentScannerOwner()) throw new Error('Scanner device is not registered')
  const authorizationExpiry = new Date(storedDevice.authorization_expires_at).getTime()
  if (!storedDevice.effective || !Number.isFinite(authorizationExpiry) || authorizationExpiry <= Date.now()) throw new Error('Scanner authorization has expired. Reconnect before scanning.')
  const sequence = Number(storedDevice.next_sequence || storedDevice.last_sequence || 0) + 1
  const action = {
    action_uuid: crypto.randomUUID(),
    event_id: Number(eventId),
    device_id: deviceId,
    owner_user_id: storedDevice.owner_user_id,
    kind: 'reverse',
    source,
    sequence,
    manifest_version: manifestVersion,
    occurred_at: new Date().toISOString(),
    reverses_action_uuid: reversesActionUuid,
    ticket_id: Number(ticketId),
  }
  storedDevice.next_sequence = sequence
  await devices.put(storedDevice)
  await transaction.objectStore('queue').put(action)
  const state = await transaction.objectStore('scan_states').get([Number(eventId), Number(ticketId)])
  await transaction.objectStore('scan_states').put({
    ...state,
    event_id: Number(eventId),
    ticket_id: Number(ticketId),
    status: 'pending_reverse',
    admission_status_before_reverse: state?.status === 'pending_reverse'
      ? state.admission_status_before_reverse || 'accepted'
      : state?.status || 'accepted',
    reversal_action_uuid: action.action_uuid,
  })
  await transaction.done
  return action
}

export async function queuedActions(eventId, deviceId) {
  const owner = currentScannerOwner()
  if (!owner) return []
  const db = await database()
  const actions = await db.getAllFromIndex('queue', 'event_device', [Number(eventId), Number(deviceId)])
  const legacyOwner = currentLegacyOwner()
  const legacy = legacyOwner ? await db.get('journal_devices', [legacyOwner, Number(eventId)]) : null
  if (owner !== currentScannerOwner()) return []
  return actions.filter(action => action.owner_user_id === owner || (!action.owner_user_id
    && currentLegacyOwner() === legacyOwner && legacy?.device_id === Number(deviceId))).sort((left, right) => left.sequence - right.sequence)
}

export async function localScanState(eventId, ticketId) {
  if (!(await loadDevice(eventId))) return null
  return (await database()).get('scan_states', [Number(eventId), Number(ticketId)])
}

// Receipt keys are separate from numeric occupancy keys. The existing access
// cleanup clears both without an IndexedDB version upgrade across open tabs.
const denialReceiptKey = uuid => ['id_denied', uuid]

export async function localDenialReceipt(eventId, deviceId, ticketId, uuid, owner) {
  if (!owner || owner !== currentScannerOwner()) return null
  const db = await database()
  const transaction = db.transaction(['devices', 'scan_states'])
  const [device, receipt] = await Promise.all([
    transaction.objectStore('devices').get(Number(eventId)),
    transaction.objectStore('scan_states').get([Number(eventId), denialReceiptKey(uuid)]),
  ])
  await transaction.done
  if (owner !== currentScannerOwner() || device?.owner_user_id !== owner || device.id !== deviceId
    || receipt?.owner_user_id !== owner || receipt.device_id !== deviceId || receipt.denied_ticket_id !== Number(ticketId)) return null
  return receipt
}

export async function unacknowledgedScanRejections(eventId, owner = currentScannerOwner()) {
  if (!owner || owner !== currentScannerOwner()) return []
  const records = await (await database()).getAll('rejected_scans',
    IDBKeyRange.bound([owner, Number(eventId)], [owner, Number(eventId), []], false, true))
  return owner === currentScannerOwner() ? records.sort((a, b) => a.occurred_at.localeCompare(b.occurred_at)) : []
}

export async function acknowledgeScanRejections(eventId, records, owner = currentScannerOwner()) {
  const db = await database()
  if (!owner || owner !== currentScannerOwner()) return false

  const transaction = db.transaction('rejected_scans', 'readwrite')
  for (const { action_uuid } of records) {
    await transaction.store.delete([owner, Number(eventId), action_uuid])
    if (owner !== currentScannerOwner()) {
      transaction.abort()
      await transaction.done.catch(() => {})
      return false
    }
  }
  await transaction.done
  return true
}

export async function applySyncResults(eventId, device, results, owner = currentScannerOwner(), { context, syncedAt } = {}) {
  if (!owner || owner !== currentScannerOwner()) return 0
  const db = await database()
  const transaction = db.transaction(['devices', 'queue', 'scan_states', 'journal_devices', 'manifests', 'trusted_keys', 'rejected_scans'], 'readwrite')
  const devices = transaction.objectStore('devices')
  const storedDevice = await devices.get(Number(eventId))
  const identity = await transaction.objectStore('journal_devices').get([owner, Number(eventId)])
  const [manifest, key] = await Promise.all([
    transaction.objectStore('manifests').get(Number(eventId)),
    transaction.objectStore('trusted_keys').get(Number(eventId)),
  ])
  const hasAccess = storedDevice?.owner_user_id === owner && storedDevice.id === device.id
  const metadataCurrent = () => context?.owner === owner && context.eventId === Number(eventId)
    && context.isCurrent() && accessSnapshotMatches(context, storedDevice, manifest, key, identity)
  // Expiry/sign-out can remove attendee access during a request. The original owner's
  // minimal journal still permits acknowledgement, without recreating admission access.
  if ((!hasAccess && identity?.device_id !== device.id) || owner !== currentScannerOwner()) {
    await transaction.done
    return 0
  }
  let acknowledged = 0
  for (const result of results) {
    if (!['accepted', 'conflict', 'rejected'].includes(result.result)) continue
    const queued = await transaction.objectStore('queue').get(result.action_uuid)
    if (!queued || queued.kind !== result.kind || queued.owner_user_id !== owner || queued.event_id !== Number(eventId) || queued.device_id !== device.id) continue
    if (result.kind === 'id_denied' && result.ticket_id != null && Number(result.ticket_id) !== Number(queued.ticket_id)) continue
    if (owner !== currentScannerOwner()) {
      transaction.abort()
      await transaction.done.catch(() => {})
      return 0
    }
    if (queued.source === 'offline' && result.result === 'rejected') {
      // Keep only the ticket reference, reason and time. No name or credential
      // survives sign-out in this account-bound receipt.
      await transaction.objectStore('rejected_scans').put({
        owner_user_id: owner, event_id: Number(eventId), action_uuid: result.action_uuid,
        kind: result.kind, reason_code: result.reason_code,
        occurred_at: result.occurred_at || queued.occurred_at,
        ticket_id: result.ticket_id || queued.ticket_id,
      })
    }
    await transaction.objectStore('queue').delete(result.action_uuid)
    acknowledged += 1
    if (!hasAccess) continue
    let ticketId = ['reverse', 'id_denied'].includes(result.kind)
      ? queued.ticket_id || result.ticket_id : result.ticket_id || (result.result === 'rejected' ? queued.ticket_id : null)
    if (!ticketId && result.kind === 'reverse') {
      // Older journals did not store the reverse target. A null-ticket rejection
      // can restore only the uniquely matching local command, never another receipt.
      const states = await transaction.objectStore('scan_states').getAll(IDBKeyRange.bound([Number(eventId), 0], [Number(eventId), Infinity]))
      const matches = states.filter(state => state.reversal_action_uuid === result.action_uuid)
      if (matches.length === 1) ticketId = matches[0].ticket_id
    }
    if (!ticketId) continue
    const key = [Number(eventId), Number(ticketId)]
    const state = await transaction.objectStore('scan_states').get(key)
    if (result.kind === 'id_denied') {
      await transaction.objectStore('scan_states').put({
        event_id: key[0], ticket_id: denialReceiptKey(result.action_uuid), denied_ticket_id: key[1],
        owner_user_id: owner, device_id: device.id, kind: result.kind,
        action_uuid: result.action_uuid, result: result.result, reason_code: result.reason_code,
      })
      const pending = state?.pending_id_denial
      const existingDenial = state?.last_id_denial
      const denied = result.result === 'accepted' && (result.last_id_denial || (pending?.action_uuid === result.action_uuid && pending))
      const latest = denied && Date.parse(denied.occurred_at) >= (Date.parse(existingDenial?.occurred_at) || 0)
      await transaction.objectStore('scan_states').put({ ...state, event_id: key[0], ticket_id: key[1],
        pending_id_denial: pending?.action_uuid === result.action_uuid ? null : pending,
        last_id_denial: latest ? { ...denied, action_uuid: result.action_uuid, credential_hash: queued.credential_hash } : existingDenial })
      continue
    }
    // An older Undo acknowledgement cannot release a newer pending Undo or
    // erase the protection from a later admission on the same ticket.
    if (result.kind === 'reverse' && state?.reversal_action_uuid !== result.action_uuid) continue
    const reversesTrackedReceipt = !state?.action_uuid || state.action_uuid === queued.reverses_action_uuid
    const matchesTicket = !result.ticket_id || Number(result.ticket_id) === Number(ticketId)
    if (result.kind === 'reverse' && reversesTrackedReceipt && matchesTicket
      && (result.result === 'accepted' || ['already_reversed', 'ticket_not_admitted'].includes(result.reason_code))) {
      if (state?.last_id_denial || state?.pending_id_denial) {
        await transaction.objectStore('scan_states').put({ event_id: key[0], ticket_id: key[1],
          last_id_denial: state.last_id_denial, pending_id_denial: state.pending_id_denial })
      } else await transaction.objectStore('scan_states').delete(key)
    } else if (result.kind === 'reverse') {
      // A refused Undo does not cancel the original admission. Keep that local
      // protection until a verified manifest establishes the current status.
      await transaction.objectStore('scan_states').put({
        ...state,
        event_id: key[0],
        ticket_id: key[1],
        status: state?.admission_status_before_reverse || 'accepted',
        reason_code: result.reason_code,
      })
    } else if (result.result === 'rejected') {
      // A refusal supplies no occupancy authority. Retire this command's
      // optimistic state without replacing a newer pending scan.
      const clearsIdCoverage = state?.id_check_coverage?.action_uuid === result.action_uuid
      if (state?.action_uuid !== result.action_uuid && ['pending', 'exited_pending'].includes(state?.status)) {
        if (clearsIdCoverage) await transaction.objectStore('scan_states').put({ ...state, id_check_coverage: null })
        continue
      }
      const alreadyAdmitted = result.reason_code === 'already_admitted'
      const authoritativePriorAt = alreadyAdmitted ? (result.details?.prior_entry_at || result.checked_in_at || null) : null
      const reconciledAt = alreadyAdmitted && authoritativePriorAt
        ? (result.received_at || result.synced_at || result.reconciled_at || syncedAt || device?.last_synced_at || new Date(Date.now()).toISOString())
        : null
      await transaction.objectStore('scan_states').put({
        event_id: key[0],
        ticket_id: key[1],
        status: 'rejected',
        last_id_denial: state?.last_id_denial,
        pending_id_denial: state?.pending_id_denial,
        id_check_coverage: clearsIdCoverage ? null : state?.id_check_coverage,
        reason_code: result.reason_code,
        action_uuid: result.action_uuid,
        occurred_at: alreadyAdmitted ? authoritativePriorAt : result.occurred_at,
        ...(alreadyAdmitted ? {
          last_entry_at: authoritativePriorAt,
          prior_time_authoritative: Boolean(authoritativePriorAt),
          reconciled_at: reconciledAt,
          details: result.details,
        } : {}),
      })
    } else if (result.kind === 'exit') {
      if (result.result === 'conflict' && state?.action_uuid && state.action_uuid !== result.action_uuid
        && ['pending', 'exited_pending'].includes(state?.status)) {
        continue
      }
      await transaction.objectStore('scan_states').put({
        ...state,
        ...CLEAR_WINNER_PROVENANCE,
        event_id: key[0],
        ticket_id: key[1],
        status: result.result === 'accepted' ? 'exited' : result.result,
        reason_code: result.reason_code,
        action_uuid: result.action_uuid,
        occurred_at: result.occurred_at,
        ...(result.result === 'accepted'
          ? { occupancy_state: 'outside', last_exit_at: result.occurred_at }
          : {}),
        ...(result.ticket?.occupancy_state ? { occupancy_state: result.ticket.occupancy_state } : {}),
        ...(result.ticket?.occupancy_day ? { occupancy_day: result.ticket.occupancy_day } : {}),
        ...(result.ticket?.re_entry_count != null ? { re_entry_count: result.ticket.re_entry_count } : {}),
      })
    } else {
      if (result.result === 'conflict') {
        const clearsIdCoverage = state?.id_check_coverage?.action_uuid === result.action_uuid
        if (state?.action_uuid && state.action_uuid !== result.action_uuid && ['pending', 'exited_pending'].includes(state?.status)) {
          if (clearsIdCoverage) await transaction.objectStore('scan_states').put({ ...state, id_check_coverage: null })
          continue
        }
      }
      const alreadyAdmittedConflict = result.result !== 'accepted' && result.reason_code === 'already_admitted'
      const reEntryConflict = result.result !== 'accepted'
        && ['cooldown_active', 'already_inside'].includes(result.reason_code)
      const losingReEntryConflict = reEntryConflict && result.details?.winner_by_occurred_at !== true
      const winningReEntryConflict = reEntryConflict && result.details?.winner_by_occurred_at === true
      const authoritativePriorAt = result.details?.prior_entry_at || result.checked_in_at || null
      const authoritativePriorGate = result.details?.prior_gate_name ?? result.details?.prior_entry_gate ?? null
      const reconciledAt = (winningReEntryConflict || (alreadyAdmittedConflict && authoritativePriorAt))
        ? (result.received_at || result.synced_at || result.reconciled_at || syncedAt || device?.last_synced_at || new Date(Date.now()).toISOString())
        : null
      const manifestGeneratedAt = manifest?.envelope?.payload?.generated_at || null
      const reconciledMs = Date.parse(reconciledAt || '')
      const manifestGeneratedMs = Date.parse(manifestGeneratedAt || '')
      const canSupersedeCurrentManifest = Boolean(manifest)
        && (!Number.isFinite(manifestGeneratedMs) || !Number.isFinite(reconciledMs) || manifestGeneratedMs <= reconciledMs)
      const winningEntryAt = result.occurred_at || state?.last_entry_at || state?.occurred_at || null
      const winningEntryGate = state?.last_entry_gate || device?.name || storedDevice?.name || null
      await transaction.objectStore('scan_states').put({
        ...state,
        ...CLEAR_WINNER_PROVENANCE,
        event_id: key[0],
        ticket_id: key[1],
        status: result.result,
        reason_code: result.reason_code,
        action_uuid: result.action_uuid,
        occurred_at: (alreadyAdmittedConflict || losingReEntryConflict)
          ? authoritativePriorAt
          : (result.occurred_at || state?.occurred_at),
        details: result.details,
        id_check_coverage: result.id_check_coverage ? { ...result.id_check_coverage, action_uuid: result.action_uuid }
          : state?.id_check_coverage?.action_uuid === result.action_uuid ? null : state?.id_check_coverage,
        ...(result.result === 'accepted'
          ? {
              occupancy_state: 'inside',
              last_entry_at: result.occurred_at || state?.last_entry_at || state?.occurred_at,
              prior_time_authoritative: true,
            }
          : alreadyAdmittedConflict
            ? {
                last_entry_at: authoritativePriorAt,
                prior_time_authoritative: Boolean(authoritativePriorAt),
                reconciled_at: reconciledAt,
              }
            : losingReEntryConflict
              ? {
                  last_entry_at: authoritativePriorAt,
                  last_entry_gate: authoritativePriorGate,
                  prior_time_authoritative: Boolean(authoritativePriorAt),
                }
              : winningReEntryConflict
                ? {
                    occupancy_state: state?.occupancy_state || 'inside',
                    last_entry_at: winningEntryAt,
                    last_entry_gate: winningEntryGate,
                    prior_time_authoritative: true,
                    winner_by_occurred_at: true,
                    reconciled_at: reconciledAt,
                    superseded_manifest_digest: canSupersedeCurrentManifest ? (manifest?.envelope?.digest || null) : null,
                    superseded_manifest_version: canSupersedeCurrentManifest ? (manifest?.envelope?.payload?.version ?? null) : null,
                    superseded_manifest_generated_at: canSupersedeCurrentManifest ? manifestGeneratedAt : null,
                  }
                : {}),
        ...(result.ticket?.occupancy_state ? { occupancy_state: result.ticket.occupancy_state } : {}),
        ...(result.ticket?.occupancy_day ? { occupancy_day: result.ticket.occupancy_day } : {}),
        ...(result.ticket?.re_entry_count != null ? { re_entry_count: result.ticket.re_entry_count } : {}),
      })
    }
  }
  if (owner !== currentScannerOwner()) {
    transaction.abort()
    await transaction.done.catch(() => {})
    return 0
  }
  if (hasAccess) {
    // A valid receipt is authority for its journal action, not for replacing a
    // newer peer's lease. Sequence progress remains monotonic in either case.
    // Server revocation is terminal for this exact device ID. A peer lease can
    // supersede expiry, but the registrar cannot renew a revoked device.
    const revoked = storedDevice.status === 'revoked' || device.status === 'revoked'
    const progress = { ...storedDevice, event_id: Number(eventId), owner_user_id: owner,
      ...(revoked ? { status: 'revoked', effective: false } : {}),
      last_sequence: Math.max(Number(storedDevice.last_sequence || 0), Number(device.last_sequence || 0)),
      next_sequence: Math.max(Number(storedDevice.next_sequence || 0), Number(device.last_sequence || 0)) }
    const updateMetadata = !revoked && metadataCurrent()
    await devices.put(updateMetadata ? { ...storedDevice, ...device,
      event_id: progress.event_id, owner_user_id: owner,
      last_sequence: progress.last_sequence, next_sequence: progress.next_sequence } : progress)
    if (updateMetadata && !metadataCurrent()) await devices.put(progress)
    if (owner !== currentScannerOwner()) {
      transaction.abort()
      await transaction.done.catch(() => {})
      return 0
    }
  }
  await transaction.done
  return acknowledged
}

export async function clearEventAdmissionData(eventId, { requireEmptyQueue = false } = {}) {
  const db = await database()
  const transaction = db.transaction(['manifests', 'devices', 'trusted_keys', 'queue', 'scan_states', 'journal_devices'], 'readwrite')
  const queued = await transaction.objectStore('queue').index('event_device').getAll(
    IDBKeyRange.bound([Number(eventId), 0], [Number(eventId), Number.MAX_SAFE_INTEGER]),
  )
  const ownedActions = queued.filter(action => action.owner_user_id === currentScannerOwner())
  if (requireEmptyQueue && ownedActions.length) {
    transaction.abort()
    await transaction.done.catch(() => {})
    throw new Error('Sync every queued action before resetting this scanner.')
  }
  await transaction.objectStore('manifests').delete(Number(eventId))
  await transaction.objectStore('devices').delete(Number(eventId))
  await transaction.objectStore('trusted_keys').delete(Number(eventId))
  for (const action of ownedActions) await transaction.objectStore('queue').delete(action.action_uuid)
  if (currentScannerOwner()) await transaction.objectStore('journal_devices').delete([currentScannerOwner(), Number(eventId)])
  const states = await transaction.objectStore('scan_states').getAllKeys()
  for (const key of states.filter(key => key[0] === Number(eventId))) {
    await transaction.objectStore('scan_states').delete(key)
  }
  await transaction.done
}
