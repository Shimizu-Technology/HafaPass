import 'fake-indexeddb/auto'
import { openDB } from 'idb'
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'
import { signedManifest } from '../test/manifestFixture'
import { effectiveLocalTicketState, evaluateLocalReEntry } from './reEntryRules'
import {
  acknowledgeScanRejections, unacknowledgedScanRejections, applySyncResults, captureAdmissionAccessContext, captureOrganizationAdmissionContexts, canonicalJson, clearEventAdmissionData, clearAllAdmissionData, loadAuthorizedScanner, loadDevice, loadPendingDeviceIdentity, loadUsableManifest, localScanState, queueAdmission, queueReversal,
  queueExit, queuedActions, purgeExpiredAdmissionAccess, purgeRefusedAdmissionAccess, invalidateManifestAccess, saveDevice, saveVerifiedManifest, sha256Hex,
  verifyManifestCandidate,
} from './admissionStore'

const toBase64 = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes)))
const toBase64Url = bytes => toBase64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')

async function omitLegacyReverseTarget(actionUuid) {
  const db = await openDB('hafapass-admissions')
  const action = await db.get('queue', actionUuid)
  delete action.ticket_id
  await db.put('queue', action)
  db.close()
}

describe('admissionStore', () => {
  afterEach(() => { vi.restoreAllMocks(); window.localStorage.clear() })
  let signingKeys

  beforeAll(async () => {
    signingKeys = await crypto.subtle.generateKey(
      { name: 'RSA-PSS', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
      true,
      ['sign', 'verify'],
    )
  })

  it.each(['exit_scan', 'cooldown'])('drops optimistic occupancy for a rejected %s entry', async reEntryMode => {
    const eventId = 97801
    const device = { id: 91, identifier: 'rejected-occupancy', effective: true, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
    const eventMeta = { re_entry_mode: reEntryMode, timezone: 'Pacific/Guam' }
    const ticket = { ticket_id: 17, state: 'valid' }
    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket,
      credentialHash: 'a'.repeat(64), source: 'offline', reEntryMode, eventMeta })
    const pending = await localScanState(eventId, ticket.ticket_id)
    expect(pending).toMatchObject({ status: 'pending', occupancy_state: 'inside' })
    await applySyncResults(eventId, device, [{ ...action, ticket_id: null, result: 'rejected', reason_code: 'device_authorization_expired' }])

    const state = await localScanState(eventId, ticket.ticket_id)
    expect(state.status).toEqual('rejected')
    expect(state).not.toHaveProperty('occupancy_state')
    expect(state).not.toHaveProperty('last_entry_at')
    expect(state).not.toHaveProperty('re_entry_count')
    // Also handle rejected states saved by older scanner versions.
    const legacyRejected = { ...pending, status: 'rejected' }
    expect(effectiveLocalTicketState(ticket, legacyRejected, eventMeta)).toMatchObject({ occupancyState: 'outside', enteredToday: false })
    expect(evaluateLocalReEntry({ manifestTicket: ticket, localState: legacyRejected, eventMeta }))
      .toMatchObject({ allowed: true, isReEntry: false, reEntryNumber: 0 })
  })

  it('clears proof from a rejected admission while keeping a newer pending exit', async () => {
    const eventId = 97803
    const device = { id: 91, identifier: 'rejected-proof', effective: true,
      authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
    const ticket = { ticket_id: 17, state: 'valid' }
    const credentialHash = 'a'.repeat(64)
    const checkedScope = { credential_hash: credentialHash, min_age: 18, rule_version: 1, service_day: '2027-04-19' }
    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    const input = { eventId, deviceId: device.id, manifestVersion: 1, ticket, credentialHash, source: 'offline',
      scannedAt: Date.parse('2027-04-19T00:00:00Z') }
    const admission = await queueAdmission({ ...input, reEntryMode: 'exit_scan', confirmed: true,
      idEvidence: { id_check_outcome: 'ok', id_check: checkedScope } })
    const exit = await queueExit({ ...input, scannedAt: input.scannedAt + 30_000 })
    expect(await localScanState(eventId, ticket.ticket_id)).toMatchObject({
      status: 'exited_pending', action_uuid: exit.action_uuid, id_check_coverage: { action_uuid: admission.action_uuid },
    })

    await applySyncResults(eventId, device, [{ ...admission, result: 'rejected', reason_code: 'verification_required' }])
    expect(await localScanState(eventId, ticket.ticket_id)).toMatchObject({
      status: 'exited_pending', action_uuid: exit.action_uuid, id_check_coverage: null,
    })

    await applySyncResults(eventId, device, [{ ...exit, result: 'rejected', reason_code: 'not_inside' }])
    expect(await localScanState(eventId, ticket.ticket_id)).toMatchObject({ status: 'rejected', id_check_coverage: null })
  })

  it('rolls back acknowledgement if the scanner account changes during deletion', async () => {
    const eventId = 97802
    const owner = 'rejected-scan-owner'
    window.localStorage.setItem('hafapass_scanner_user_id', owner)
    const device = { id: 91, identifier: 'acknowledge-ownership', effective: true,
      authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
    await saveDevice(eventId, device)
    const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 10 },
      credentialHash: 'a'.repeat(64), source: 'offline' })
    await applySyncResults(eventId, device, [{ ...action, result: 'rejected', reason_code: 'device_authorization_expired' }])
    const records = await unacknowledgedScanRejections(eventId, owner)
    expect(records).toHaveLength(1)

    const originalDelete = IDBObjectStore.prototype.delete
    vi.spyOn(IDBObjectStore.prototype, 'delete').mockImplementation(function (...args) {
      const request = originalDelete.apply(this, args)
      if (this.name === 'rejected_scans') window.localStorage.setItem('hafapass_scanner_user_id', 'another-owner')
      return request
    })
    expect(await acknowledgeScanRejections(eventId, records, owner)).toBe(false)

    window.localStorage.setItem('hafapass_scanner_user_id', owner)
    expect(await unacknowledgedScanRejections(eventId, owner)).toEqual(records)
  })

  it('uses the same stable canonical representation regardless of key order', () => {
    expect(canonicalJson({ z: 2, a: { d: 4, b: 3 } })).toBe('{"a":{"b":3,"d":4},"z":2}')
  })

  describe('late acknowledgement access metadata', () => {
    const eventId = 95701
    it.each([true, false])('keeps same-ID terminal revocation monotonic through cache purge and later active receipts (context: %s)', async hasContext => {
      window.localStorage.setItem('hafapass_scanner_user_id', 'ack-owner')
      await clearEventAdmissionData(eventId)
      const device = { id: 91, identifier: 'terminal-device', status: 'active', effective: true, last_sequence: 0,
        authorization_expires_at: new Date(Date.now() + 60_000).toISOString(), user: { name: 'Private staff name' } }
      const tickets = [14, 15, 16].map(ticket_id => ({ ticket_id, state: 'valid', credential_hash: 'c'.repeat(64) }))
      await saveDevice(eventId, device)
      await saveVerifiedManifest(await signedManifest(eventId, tickets))
      const original = await queueAdmission({ eventId, deviceId: 91, manifestVersion: 1,
        ticket: tickets[0], credentialHash: tickets[0].credential_hash, source: 'online' })
      const context = await captureAdmissionAccessContext(eventId)
      const peer = { ...device, authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString() }
      await saveDevice(eventId, peer, { context })
      await saveVerifiedManifest(await signedManifest(eventId, tickets, { version: 2, expires_at: peer.authorization_expires_at }))
      const pending = []
      for (const ticket of tickets.slice(1)) pending.push(await queueAdmission({ eventId, deviceId: 91,
        manifestVersion: 2, ticket, credentialHash: ticket.credential_hash, source: 'offline' }))
      expect(await applySyncResults(eventId, { ...peer, status: 'revoked', effective: false, last_sequence: original.sequence },
        [{ action_uuid: original.action_uuid, ticket_id: 14, kind: 'admit', result: 'accepted' }], 'ack-owner',
        hasContext ? { context } : {})).toBe(1)
      expect((await localScanState(eventId, 14)).action_uuid).toBe(original.action_uuid)
      expect((await loadDevice(eventId)).status).toBe('revoked')
      expect(await loadAuthorizedScanner(eventId)).toBeNull()
      const tombstone = await loadDevice(eventId)
      expect(tombstone).toMatchObject({ id: 91, status: 'revoked', effective: false, next_sequence: pending[1].sequence })
      expect(tombstone.user).toBeUndefined()
      const afterRevocation = await captureAdmissionAccessContext(eventId)
      expect(await applySyncResults(eventId, { ...peer, last_sequence: pending[0].sequence },
        [{ action_uuid: pending[0].action_uuid, ticket_id: 15, kind: 'admit', result: 'accepted' }],
        'ack-owner', { context: afterRevocation })).toBe(1)
      expect(await loadDevice(eventId)).toMatchObject({ status: 'revoked', effective: false })
      expect((await localScanState(eventId, 15)).action_uuid).toBe(pending[0].action_uuid)
      await expect(saveDevice(eventId, peer, { context: await captureAdmissionAccessContext(eventId) })).rejects.toThrow(/revoked/)
      await expect(queueAdmission({ eventId, deviceId: 91, manifestVersion: 2, ticket: { ...tickets[0], ticket_id: 17 },
        credentialHash: 'd'.repeat(64), source: 'offline' })).rejects.toThrow(/authorization has expired/)
      expect((await queuedActions(eventId, 91)).map(action => action.action_uuid)).toEqual([pending[1].action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: 91 })
    })

    it.each(['account', 'device'])('does not apply an original device revocation to a newer %s', async boundary => {
      const isolatedEvent = boundary === 'account' ? 95702 : 95703
      window.localStorage.setItem('hafapass_scanner_user_id', 'ack-owner')
      await clearEventAdmissionData(isolatedEvent)
      const original = { id: 91, identifier: 'original-device', status: 'active', effective: true,
        authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
      await saveDevice(isolatedEvent, original)
      await saveVerifiedManifest(await signedManifest(isolatedEvent))
      const action = await queueAdmission({ eventId: isolatedEvent, deviceId: 91, manifestVersion: 1,
        ticket: { ticket_id: 14 }, credentialHash: 'c'.repeat(64), source: 'online' })
      const context = await captureAdmissionAccessContext(isolatedEvent)
      if (boundary === 'account') { await clearAllAdmissionData(); window.localStorage.setItem('hafapass_scanner_user_id', 'new-owner') }
      const replacement = { ...original, id: 92, identifier: 'replacement-device' }
      await saveDevice(isolatedEvent, replacement)
      await saveVerifiedManifest(await signedManifest(isolatedEvent, [], { version: 2 }))
      const pending = await queueAdmission({ eventId: isolatedEvent, deviceId: 92, manifestVersion: 2,
        ticket: { ticket_id: 15 }, credentialHash: 'd'.repeat(64), source: 'offline' })
      expect(await applySyncResults(isolatedEvent, { ...original, status: 'revoked', effective: false },
        [{ action_uuid: action.action_uuid, ticket_id: 14, kind: 'admit', result: 'accepted' }], 'ack-owner', { context })).toBe(0)
      expect((await loadAuthorizedScanner(isolatedEvent)).device).toMatchObject({ id: 92, effective: true, status: 'active' })
      expect((await queuedActions(isolatedEvent, 92)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      expect(await loadPendingDeviceIdentity(isolatedEvent)).toMatchObject({ device_id: 92 })
    })

    it.each([
      ['accepted', true, true, true], ['rejected', true, true, true],
      ['accepted', false, false, true], ['accepted', true, false, true],
      ['accepted', true, false, false],
    ])('acknowledges %s exactly without replacing peer metadata (peer: %s, effective: %s, context: %s)', async (verdict, peerRenewed, replyEffective, hasContext) => {
      window.localStorage.setItem('hafapass_scanner_user_id', 'ack-owner')
      await clearEventAdmissionData(eventId)
      const now = Date.now()
      const oldExpiry = new Date(now + 60_000).toISOString()
      const renewedExpiry = new Date(now + 3_600_000).toISOString()
      const device = { id: 91, identifier: 'ack-device', effective: true, status: 'active',
        last_sequence: 0, authorization_expires_at: oldExpiry }
      const tickets = [14, 15].map(ticket_id => ({ ticket_id, state: 'valid', credential_hash: 'c'.repeat(64) }))
      await saveDevice(eventId, device)
      await saveVerifiedManifest(await signedManifest(eventId, tickets, { expires_at: renewedExpiry }))
      const original = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1,
        ticket: tickets[0], credentialHash: tickets[0].credential_hash, source: 'online' })
      const context = await captureAdmissionAccessContext(eventId)
      if (peerRenewed) {
        await saveDevice(eventId, { ...device, authorization_expires_at: renewedExpiry }, { context })
        await saveVerifiedManifest(await signedManifest(eventId, tickets, { version: 2, expires_at: renewedExpiry }))
      }
      const unknown = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: peerRenewed ? 2 : 1,
        ticket: tickets[1], credentialHash: tickets[1].credential_hash, source: 'offline' })
      const reply = { ...device, last_sequence: original.sequence, effective: replyEffective }
      expect(await applySyncResults(eventId, reply, [{ action_uuid: original.action_uuid,
        ticket_id: original.ticket_id, kind: 'admit', result: verdict, reason_code: verdict === 'accepted' ? 'admitted' : 'refund_pending' }],
      'ack-owner', hasContext ? { context } : {})).toBe(1)
      expect(await localScanState(eventId, original.ticket_id)).toMatchObject({ status: verdict, action_uuid: original.action_uuid })
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([unknown.action_uuid])
      expect(await loadDevice(eventId)).toMatchObject({ effective: peerRenewed ? true : replyEffective,
        authorization_expires_at: peerRenewed ? renewedExpiry : oldExpiry,
        last_sequence: original.sequence, next_sequence: unknown.sequence })
      if (peerRenewed) {
        vi.spyOn(Date, 'now').mockReturnValue(now + 61_000)
        expect((await loadAuthorizedScanner(eventId)).manifest.payload.version).toBe(2)
      } else expect(await loadAuthorizedScanner(eventId)).toBeNull()
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([unknown.action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    })

    it('retains metadata when the originating setup changes during a device metadata write, while committing the exact receipt', async () => {
      window.localStorage.setItem('hafapass_scanner_user_id', 'ack-owner')
      await clearEventAdmissionData(eventId)
      const device = { id: 91, identifier: 'ack-device', effective: true, last_sequence: 0,
        authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
      await saveDevice(eventId, device)
      await saveVerifiedManifest(await signedManifest(eventId))
      const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1,
        ticket: { ticket_id: 14 }, credentialHash: 'c'.repeat(64), source: 'online' })
      let current = true
      const context = await captureAdmissionAccessContext(eventId, { isCurrent: () => current })
      const originalPut = IDBObjectStore.prototype.put
      vi.spyOn(IDBObjectStore.prototype, 'put').mockImplementation(function (...args) {
        const request = originalPut.apply(this, args)
        if (this.name === 'devices') request.addEventListener('success', () => { current = false })
        return request
      })
      expect(await applySyncResults(eventId, { ...device, effective: false }, [{ action_uuid: action.action_uuid,
        ticket_id: 14, kind: 'admit', result: 'accepted' }], 'ack-owner', { context })).toBe(1)
      expect((await loadDevice(eventId)).effective).toBe(true)
      expect((await localScanState(eventId, 14)).action_uuid).toBe(action.action_uuid)
      expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    })
  })

  describe('conditional access removal', () => {
    const eventId = 95601
    const device = { id: 71, identifier: 'purge-context', effective: true, last_sequence: 0,
      authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
    const ticket = { ticket_id: 14, state: 'valid', credential_hash: 'c'.repeat(64) }
    let admission, pending
    beforeEach(async () => {
      window.localStorage.setItem('hafapass_scanner_user_id', 'purge-owner')
      await clearEventAdmissionData(eventId)
      await saveDevice(eventId, device)
      await saveVerifiedManifest(await signedManifest(eventId, [ticket]))
      admission = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1,
        ticket, credentialHash: ticket.credential_hash, source: 'online' })
      await applySyncResults(eventId, device, [{ action_uuid: admission.action_uuid, ticket_id: 14, kind: 'admit', result: 'accepted' }])
      pending = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1,
        ticket: { ...ticket, ticket_id: 15 }, credentialHash: ticket.credential_hash, source: 'offline' })
    })

    it.each(['device', 'manifest', 'key'])('retains a replacement %s and settled protection against an old snapshot', async replacement => {
      const context = await captureAdmissionAccessContext(eventId)
      if (replacement === 'device') await saveDevice(eventId, { ...device, id: 72 })
      if (replacement === 'manifest') await saveVerifiedManifest(await signedManifest(eventId, [ticket], { version: 2 }))
      const db = await openDB('hafapass-admissions')
      if (replacement === 'key') await db.put('trusted_keys', { event_id: eventId, key_id: 'replacement-key', public_key_spki: 'replacement-spki' })
      const expected = await Promise.all(['devices', 'manifests', 'trusted_keys'].map(name => db.get(name, eventId)))
      expect(await purgeExpiredAdmissionAccess(eventId, { context })).toBe(false)
      expect(await Promise.all(['devices', 'manifests', 'trusted_keys'].map(name => db.get(name, eventId)))).toEqual(expected)
      expect((await localScanState(eventId, 14)).action_uuid).toBe(admission.action_uuid)
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      db.close()
    })

    it.each(['owner', 'setup'])('aborts all cache deletions when the %s changes after the first actual IDB deletion', async boundary => {
      let generation = 1
      const context = await captureAdmissionAccessContext(eventId, { isCurrent: () => generation === 1 })
      const originalDelete = IDBObjectStore.prototype.delete
      let changed = false
      vi.spyOn(IDBObjectStore.prototype, 'delete').mockImplementation(function (...args) {
        const request = originalDelete.apply(this, args)
        if (!changed && this.name === 'manifests') request.addEventListener('success', () => {
          changed = true
          if (boundary === 'owner') window.localStorage.setItem('hafapass_scanner_user_id', 'new-owner')
          else generation += 1
        })
        return request
      })
      expect(await purgeExpiredAdmissionAccess(eventId, { context })).toBe(false)
      expect(changed).toBe(true)
      window.localStorage.setItem('hafapass_scanner_user_id', 'purge-owner')
      expect((await loadUsableManifest(eventId)).payload.version).toBe(1)
      expect((await localScanState(eventId, 14)).action_uuid).toBe(admission.action_uuid)
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    })

    it.each(['manifest', 'device'])('retains peer renewal after the old %s is judged expired but before removal opens its transaction', async expired => {
      const now = Date.now()
      vi.spyOn(Date, 'now').mockReturnValue(now + 601_000)
      let openings = 0
      let renewed = false
      const originalOpen = IDBFactory.prototype.open
      vi.spyOn(IDBFactory.prototype, 'open').mockImplementation(function (...args) {
        const request = originalOpen.apply(this, args)
        // The first connection captures the original expired snapshot. Hold
        // only the second connection's completion, before removal can lock.
        if (++openings === 2) {
          const originalAdd = request.addEventListener.bind(request)
          request.addEventListener = (type, listener, ...rest) => originalAdd(type, type !== 'success' ? listener : async event => {
            await saveDevice(eventId, { ...device, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() })
            await saveVerifiedManifest(await signedManifest(eventId, [ticket], { version: 2 }))
            renewed = true
            listener.call(request, event)
          }, ...rest)
        }
        return request
      })
      expect(await (expired === 'manifest' ? loadUsableManifest(eventId) : loadAuthorizedScanner(eventId))).toBeNull()
      expect(renewed).toBe(true)
      expect((await loadAuthorizedScanner(eventId)).manifest.payload.version).toBe(2)
      expect((await localScanState(eventId, 14)).action_uuid).toBe(admission.action_uuid)
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    })

    it('never binds an old registration to the new actor when storage opening completes later', async () => {
      let opened = false
      let replacement
      const originalOpen = IDBFactory.prototype.open
      vi.spyOn(IDBFactory.prototype, 'open').mockImplementation(function (...args) {
        const request = originalOpen.apply(this, args)
        if (!opened) {
          opened = true
          const originalAdd = request.addEventListener.bind(request)
          request.addEventListener = (type, listener, ...rest) => originalAdd(type, type !== 'success' ? listener : async event => {
            await clearAllAdmissionData()
            window.localStorage.setItem('hafapass_scanner_user_id', 'new-owner')
            replacement = { ...device, id: 72 }
            await saveDevice(eventId, replacement)
            await saveVerifiedManifest(await signedManifest(eventId, [ticket], { version: 2 }))
            listener.call(request, event)
          }, ...rest)
        }
        return request
      })
      await expect(saveDevice(eventId, device)).rejects.toMatchObject({ manifestContextChanged: true })
      expect((await loadAuthorizedScanner(eventId)).device).toMatchObject({ id: 72, owner_user_id: 'new-owner' })
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: 72 })
      window.localStorage.setItem('hafapass_scanner_user_id', 'purge-owner')
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
      await clearEventAdmissionData(eventId)
      window.localStorage.setItem('hafapass_scanner_user_id', 'new-owner')
      await clearEventAdmissionData(eventId)
    })

    it.each(['device', 'lease', 'manifest', 'journal'])('refuses the original registration snapshot after a same-owner peer changes its %s', async boundary => {
      // Two tabs can start registration with no browser identifier or cache yet.
      // Only the original pre-network snapshot is authority to install its result.
      const firstRegistration = ['device', 'journal'].includes(boundary)
      if (firstRegistration) await clearEventAdmissionData(eventId)
      const context = await captureAdmissionAccessContext(eventId)
      const peerDevice = firstRegistration ? { ...device, id: 72, identifier: 'peer-first-registration' }
        : boundary === 'lease' ? { ...device, authorization_expires_at: new Date(Date.now() + 900_000).toISOString() }
          : device
      await saveDevice(eventId, peerDevice)
      if (boundary !== 'lease') await saveVerifiedManifest(await signedManifest(eventId, [ticket], { version: 2 }))
      const peerPending = firstRegistration ? await queueAdmission({ eventId, deviceId: peerDevice.id, manifestVersion: 2,
        ticket: { ...ticket, ticket_id: 15 }, credentialHash: 'd'.repeat(64), source: 'offline' }) : pending
      if (boundary === 'journal') await purgeExpiredAdmissionAccess(eventId)
      const expected = await loadAuthorizedScanner(eventId)
      const journal = await loadPendingDeviceIdentity(eventId)
      const beforeSequence = (await loadDevice(eventId))?.next_sequence

      await expect(saveDevice(eventId, device, { context })).rejects.toThrow(/cache|context|replaced|renewed/)

      expect(await loadAuthorizedScanner(eventId)).toEqual(expected)
      expect(await loadPendingDeviceIdentity(eventId)).toEqual(journal)
      expect((await queuedActions(eventId, peerDevice.id)).map(action => action.action_uuid)).toEqual([peerPending.action_uuid])
      expect((await loadDevice(eventId))?.next_sequence).toBe(beforeSequence)
      if (!firstRegistration) expect((await localScanState(eventId, 14)).action_uuid).toBe(admission.action_uuid)
    })

    it('saves the current same-device registration with its original context without losing sequence-only pending changes', async () => {
      const context = await captureAdmissionAccessContext(eventId)
      const queued = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1,
        ticket: { ...ticket, ticket_id: 16 }, credentialHash: 'e'.repeat(64), source: 'offline' })
      await saveDevice(eventId, { ...device, last_sequence: 0 }, { context })
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid, queued.action_uuid])
      expect((await loadDevice(eventId)).next_sequence).toBe(queued.sequence)
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    })

    it('preserves a same-owner peer device and its pending journal committed while the old save waits for storage to open', async () => {
      await clearEventAdmissionData(eventId)
      const context = await captureAdmissionAccessContext(eventId)
      const peer = { ...device, id: 72, identifier: 'peer-storage-open' }
      let held = false
      let peerAction
      const originalOpen = IDBFactory.prototype.open
      vi.spyOn(IDBFactory.prototype, 'open').mockImplementation(function (...args) {
        const request = originalOpen.apply(this, args)
        if (!held) {
          held = true
          const originalAdd = request.addEventListener.bind(request)
          request.addEventListener = (type, listener, ...rest) => originalAdd(type, type !== 'success' ? listener : async event => {
            await saveDevice(eventId, peer)
            await saveVerifiedManifest(await signedManifest(eventId, [ticket], { version: 2 }))
            peerAction = await queueAdmission({ eventId, deviceId: peer.id, manifestVersion: 2,
              ticket, credentialHash: ticket.credential_hash, source: 'offline' })
            listener.call(request, event)
          }, ...rest)
        }
        return request
      })
      await expect(saveDevice(eventId, device, { context })).rejects.toThrow(/cache was replaced/)
      expect((await loadAuthorizedScanner(eventId)).device).toMatchObject({ id: peer.id })
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: peer.id, identifier: peer.identifier })
      expect((await queuedActions(eventId, peer.id)).map(action => action.action_uuid)).toEqual([peerAction.action_uuid])
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(peerAction.action_uuid)
    })

    it('rolls a device save back when its setup becomes stale during an actual write', async () => {
      let current = true
      const originalPut = IDBObjectStore.prototype.put
      vi.spyOn(IDBObjectStore.prototype, 'put').mockImplementation(function (...args) {
        const request = originalPut.apply(this, args)
        if (this.name === 'devices') request.addEventListener('success', () => { current = false })
        return request
      })
      await expect(saveDevice(eventId, { ...device, id: 72 }, { isCurrent: () => current })).rejects.toThrow(/setup changed/)
      expect(await loadDevice(eventId)).toMatchObject({ id: device.id })
      expect((await localScanState(eventId, 14)).action_uuid).toBe(admission.action_uuid)
      expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
      expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    })
  })

  describe('signed cross-device reversal reconciliation', () => {
    let eventCounter = 91100
    let eventId, device, ticket, input
    beforeEach(async () => {
      eventId = ++eventCounter
      window.localStorage.setItem('hafapass_scanner_user_id', 'owner-a')
      device = { id: 43, effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }
      ticket = { ticket_id: 14, state: 'valid', credential_hash: 'c'.repeat(64), attendee_name: 'Guest' }
      input = { eventId, deviceId: device.id, manifestVersion: 1, ticket, credentialHash: ticket.credential_hash, source: 'online' }
      await saveDevice(eventId, device)
      await saveVerifiedManifest(await signedManifest(eventId, [ticket]))
    })

    const accept = async action => applySyncResults(eventId, device, [{ action_uuid: action.action_uuid,
      ticket_id: ticket.ticket_id, kind: 'admit', result: 'accepted' }])
    const prepareAccepted = async () => {
      const action = await queueAdmission(input)
      await accept(action)
      await saveVerifiedManifest(await signedManifest(eventId, [{ ...ticket, state: 'admitted' }], { version: 2 }))
      return action
    }
    const reversed = (action, version = 3, state = 'valid') => signedManifest(eventId,
      [{ ...ticket, state, reversed_admission_action_uuids: [action.action_uuid] }], { version })

    it('releases only the settled admission explicitly reversed by a manager and allows a fresh UUID', async () => {
      const action = await prepareAccepted()
      await saveVerifiedManifest(await reversed(action))
      expect(await localScanState(eventId, ticket.ticket_id)).toBeUndefined()
      expect(await queuedActions(eventId, device.id)).toHaveLength(0)
      const fresh = await queueAdmission({ ...input, manifestVersion: 3 })
      expect(fresh.action_uuid).not.toBe(action.action_uuid)
      expect(fresh.sequence).toBeGreaterThan(action.sequence)
    })

    it.each([undefined, [], ['unrelated-admission']])('retains a settled guard when a valid manifest has no exact reversal proof: %s', async proof => {
      await prepareAccepted()
      await saveVerifiedManifest(await signedManifest(eventId,
        [{ ...ticket, ...(proof === undefined ? {} : { reversed_admission_action_uuids: proof }) }], { version: 3 }))
      expect((await localScanState(eventId, ticket.ticket_id)).status).toBe('accepted')
      expect(await queueAdmission(input)).toBeNull()
    })

    it('retains an unknown queued admission until its original acknowledgement and a verified refresh', async () => {
      const action = await queueAdmission(input)
      const envelope = await reversed(action)
      await saveVerifiedManifest(envelope)
      expect((await queuedActions(eventId, device.id))[0].action_uuid).toBe(action.action_uuid)
      expect((await localScanState(eventId, ticket.ticket_id)).status).toBe('pending')
      await accept(action)
      await saveVerifiedManifest(envelope)
      expect(await queuedActions(eventId, device.id)).toHaveLength(0)
      expect(await localScanState(eventId, ticket.ticket_id)).toBeUndefined()
    })

    it('retains pending Undo and a later accepted admission against an earlier reversal proof', async () => {
      const action = await prepareAccepted()
      const undo = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 2,
        ticketId: ticket.ticket_id, reversesActionUuid: action.action_uuid })
      const envelope = await reversed(action)
      await saveVerifiedManifest(envelope)
      expect((await localScanState(eventId, ticket.ticket_id)).status).toBe('pending_reverse')
      expect((await queuedActions(eventId, device.id))[0].action_uuid).toBe(undo.action_uuid)
      await applySyncResults(eventId, device, [{ action_uuid: undo.action_uuid, ticket_id: ticket.ticket_id,
        kind: 'reverse', result: 'accepted' }])
      const later = await queueAdmission({ ...input, manifestVersion: 3 })
      await accept(later)
      await saveVerifiedManifest(envelope)
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(later.action_uuid)
      expect(await queueAdmission(input)).toBeNull()
    })

    it.each([
      ['conflict', 'already_reversed', 14, false],
      ['accepted', 'reversed', 14, false],
      ['rejected', 'admission_not_found', null, false],
      ['rejected', 'admission_not_found', null, true],
    ])('preserves newer B when an old A Undo receives %s/%s (ticket: %s, legacy: %s)', async (result, reason_code, ticket_id, legacy) => {
      const original = await prepareAccepted()
      const firstUndo = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 2,
        ticketId: ticket.ticket_id, reversesActionUuid: original.action_uuid })
      await applySyncResults(eventId, device, [{ action_uuid: firstUndo.action_uuid,
        ticket_id: ticket.ticket_id, kind: 'reverse', result: 'accepted' }])
      await saveVerifiedManifest(await reversed(original))
      const later = await queueAdmission({ ...input, manifestVersion: 3 })
      await accept(later)
      const staleUndo = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 3,
        ticketId: ticket.ticket_id, reversesActionUuid: original.action_uuid })
      if (legacy) await omitLegacyReverseTarget(staleUndo.action_uuid)
      await applySyncResults(eventId, device, [{ action_uuid: staleUndo.action_uuid, ticket_id,
        kind: 'reverse', result, reason_code }])
      expect(await queuedActions(eventId, device.id)).toHaveLength(0)
      expect(await localScanState(eventId, ticket.ticket_id)).toMatchObject({ status: 'accepted', action_uuid: later.action_uuid })
      expect(await queueAdmission(input)).toBeNull()
    })

    it('does not release protection while the current signed ticket is admitted', async () => {
      const action = await prepareAccepted()
      await saveVerifiedManifest(await reversed(action, 3, 'admitted'))
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
    })

    it('returns the retained newer envelope without releasing guards for a stale network response', async () => {
      const action = await prepareAccepted()
      const current = await loadUsableManifest(eventId)
      expect((await saveVerifiedManifest(await reversed(action, 1))).digest).toBe(current.digest)
      expect((await loadUsableManifest(eventId)).digest).toBe(current.digest)
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
    })

    it('rejects signed same-version equivocation without changing cache or local protection', async () => {
      const action = await prepareAccepted()
      const current = await loadUsableManifest(eventId)
      await expect(saveVerifiedManifest(await reversed(action, 2))).rejects.toThrow(/version/)
      expect((await loadUsableManifest(eventId)).digest).toBe(current.digest)
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
    })

    it('fences an account change while asynchronous signature verification is pending', async () => {
      const action = await prepareAccepted()
      const envelope = await reversed(action)
      let finishVerification, startedVerification
      const started = new Promise(resolve => { startedVerification = resolve })
      const original = crypto.subtle.verify.bind(crypto.subtle)
      vi.spyOn(crypto.subtle, 'verify').mockImplementationOnce(async (...args) => {
        const valid = await original(...args)
        startedVerification()
        await new Promise(resolve => { finishVerification = resolve })
        return valid
      })
      const saving = saveVerifiedManifest(envelope)
      const refused = expect(saving).rejects.toThrow(/account|owner/i)
      await started
      window.localStorage.setItem('hafapass_scanner_user_id', 'owner-b')
      finishVerification()
      await refused
      expect(await loadUsableManifest(eventId)).toBeNull()
      window.localStorage.setItem('hafapass_scanner_user_id', 'owner-a')
      expect((await loadUsableManifest(eventId)).payload.version).toBe(2)
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
    })

    it('retains settled protection when an unacknowledged Undo has no known ticket identity', async () => {
      const action = await prepareAccepted()
      const unknown = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 2,
        ticketId: 15, reversesActionUuid: 'unknown-admission' })
      await omitLegacyReverseTarget(unknown.action_uuid)
      await saveVerifiedManifest(await reversed(action))
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
      expect((await queuedActions(eventId, device.id))[0].action_uuid).toBe(unknown.action_uuid)
    })

    it('does not re-pin an older key after explicit trust reset during verification', async () => {
      const action = await prepareAccepted()
      const envelope = await reversed(action)
      let finishVerification, startedVerification
      const started = new Promise(resolve => { startedVerification = resolve })
      const original = crypto.subtle.verify.bind(crypto.subtle)
      vi.spyOn(crypto.subtle, 'verify').mockImplementationOnce(async (...args) => {
        const valid = await original(...args)
        startedVerification()
        await new Promise(resolve => { finishVerification = resolve })
        return valid
      })
      const saving = saveVerifiedManifest(envelope)
      const refused = expect(saving).rejects.toThrow(/signing key changed/)
      await started
      await clearEventAdmissionData(eventId)
      const payload = { ...envelope.payload, version: 4 }
      const digest = await sha256Hex(canonicalJson(payload))
      const signature = await crypto.subtle.sign({ name: 'RSA-PSS', saltLength: 32 }, signingKeys.privateKey, new TextEncoder().encode(digest))
      const publicKey = await crypto.subtle.exportKey('spki', signingKeys.publicKey)
      const replacement = { payload, digest, signature: toBase64Url(signature), algorithm: 'PS256',
        key_id: await sha256Hex(publicKey), public_key_spki: toBase64(publicKey) }
      await saveVerifiedManifest(replacement)
      finishVerification()
      await refused
      expect((await loadUsableManifest(eventId)).key_id).toBe(replacement.key_id)
    })

    it('uses the verified snapshot rather than a caller-mutated reversal proof', async () => {
      const action = await prepareAccepted()
      const envelope = await signedManifest(eventId, [ticket], { version: 3 })
      let finishVerification, startedVerification
      const started = new Promise(resolve => { startedVerification = resolve })
      const original = crypto.subtle.verify.bind(crypto.subtle)
      vi.spyOn(crypto.subtle, 'verify').mockImplementationOnce(async (...args) => {
        const valid = await original(...args)
        startedVerification()
        await new Promise(resolve => { finishVerification = resolve })
        return valid
      })
      const saving = saveVerifiedManifest(envelope)
      await started
      envelope.payload.tickets[0].reversed_admission_action_uuids = [action.action_uuid]
      finishVerification()
      await saving
      expect((await loadUsableManifest(eventId)).payload.tickets[0].reversed_admission_action_uuids).toBeUndefined()
      expect((await localScanState(eventId, ticket.ticket_id)).action_uuid).toBe(action.action_uuid)
    })
  })

  it('verifies the real Ruby signer envelope for ordinary punctuation and Unicode and rejects tampering', async () => {
    // Generated by Admissions::ManifestBuilder.canonical_json + ManifestSigner
    // under the test runtime; this is a synthetic public-key fixture, not a provider key.
    const envelope = {"payload":{"schema_version":1,"event":{"title":"Music & Food <show> 🎟️","id":91014},"version":1,"generated_at":"2026-10-10T00:00:00Z","expires_at":"2099-10-10T00:00:00Z","tickets":[{"ticket_id":14,"attendee_name":"José & Ana\t\"Guest\"\\Line\n ","ticket_type":"General <Admission>","state":"valid","credential_hash":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}]},"digest":"274b6914228b10e4119ce19e795ff5c7163f672b267714f2c7da83d665b22977","signature":"hjaLMHZ08E8jzZ5twyXvqEjTtM7HuHZ-BJy18nJuzXXZkWd1fW250txXyq9J786Skmdzu6lXk9gdR55_5cB7tIom7glSdEfV7iKdIBL7SY4qxnO8st-W4P9rzRLjGu0jmA889KwSLhI2RX1F8Wiy5JTh0ifA-MoplVHeBbmkOYdQ5VSFU_ETodOqyfHwawjxZzB6buLfw5B108jPG7gCS3jibpdSP8zRiWZg3A2pll8DGgIqALGbjX9mhOlSi_9dIloXWxhRVG0EV8f7qcQVsuurgjH38_-i5qZoRKwV4pEWbLJ8FnfW4g3HuFHZPG1zOUChIa_XpG6-EHYk0h6QBA","algorithm":"PS256","key_id":"8df87034fe4de592f0190b682a39efc99e0782daa4d1997bb0c9908693acd2c7","public_key_spki":"MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAusHb/xzX2zRv5SJuX//K5EL3WFEjkOvuQLQCPThnY9w18po92gzwDPAealXVBkn8wpnoL9JMulOQjeKcw4EKpHAd3LbIjHrQN+A89TKImWVX2vAcLFDXOutlBGVXKdWAdq+isXVnIBkbw4d9tuZYicw4gzyttPTL0mF2teE9hylEhDpzSC90/6WMWUqMx0RbArZyEP6De2RIpqaPyDpdtcsuy268RJF1HbVsY0AxgOioND/ylLjtyf+bno89pJxD4anPZErBRmAILhPO3bKYS7j4ykQtIcG+KjU8fozKzPPqgZnoF+k+6rDytIy7bE0HnEpWWYqIck3xEDQFP0jfEQIDAQAB"}
    await clearEventAdmissionData(envelope.payload.event.id)
    await saveVerifiedManifest(envelope)
    expect((await loadUsableManifest(envelope.payload.event.id)).payload.event.title).toBe('Music & Food <show> 🎟️')
    const tampered = structuredClone(envelope)
    tampered.payload.tickets[0].attendee_name = 'Different guest'
    await expect(saveVerifiedManifest(tampered)).rejects.toThrow('Scanner manifest digest is invalid')
    const badSignature = { ...envelope, signature: 'A'.repeat(envelope.signature.length) }
    await expect(saveVerifiedManifest(badSignature)).rejects.toThrow('Scanner manifest signature is invalid')
  })

  it('verifies and persists a signed, unexpired manifest', async () => {
    const eventId = 91001
    await clearEventAdmissionData(eventId)
    const payload = {
      schema_version: 1,
      event: { id: eventId, title: 'Guam Night Market' },
      version: 1,
      generated_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 60_000).toISOString(),
      tickets: [],
    }
    const digest = await sha256Hex(canonicalJson(payload))
    const signature = await crypto.subtle.sign(
      { name: 'RSA-PSS', saltLength: 32 },
      signingKeys.privateKey,
      new TextEncoder().encode(digest),
    )
    const publicKey = await crypto.subtle.exportKey('spki', signingKeys.publicKey)
    const envelope = {
      payload,
      digest,
      signature: toBase64Url(signature),
      algorithm: 'PS256',
      key_id: await sha256Hex(publicKey),
      public_key_spki: toBase64(publicKey),
    }

    await saveVerifiedManifest(envelope)

    expect(await loadUsableManifest(eventId)).toEqual(envelope)
  })

  it('verifies signed v2 door fields and rejects tampering with the mode or answer', async () => {
    const eventId = 91015
    await clearEventAdmissionData(eventId)
    const ticket = { ticket_id: 15, state: 'valid', attendee_name: 'María Cruz', ticket_type_name: 'Alumni',
      door_check_mode: 'verify', door_alert_label: 'ALUMNI — CHECK ID', door_instructions: null,
      door_fields: [{ label: 'Graduation Year', value: '1998' }] }
    const envelope = await signedManifest(eventId, [ticket], { schema_version: 2 })
    await saveVerifiedManifest(envelope)
    expect((await loadUsableManifest(eventId)).payload.tickets).toEqual([ticket])

    const tampered = structuredClone(envelope)
    tampered.payload.tickets[0].door_check_mode = 'instant'
    tampered.payload.tickets[0].door_fields[0].value = '2004'
    await expect(saveVerifiedManifest(tampered)).rejects.toThrow('Scanner manifest digest is invalid')
  })

  it('allocates durable device sequences and removes only server-acknowledged actions', async () => {
    const eventId = 91002
    const device = { id: 42, event_id: eventId, last_sequence: 7, effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    const ticket = { ticket_id: 12, attendee_name: 'Mina', ticket_type: 'General' }
    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)

    const first = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 3, ticket,
      credentialHash: 'a'.repeat(64), source: 'offline' })
    const second = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 3,
      ticket: { ...ticket, ticket_id: 13 }, credentialHash: 'b'.repeat(64), source: 'offline' })

    expect([first.sequence, second.sequence]).toEqual([8, 9])
    await applySyncResults(eventId, { ...device, last_sequence: 8 }, [{
      action_uuid: first.action_uuid,
      ticket_id: 12,
      kind: 'admit',
      result: 'accepted',
      reason_code: 'admitted',
      occurred_at: first.occurred_at,
    }])
    expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([second.action_uuid])
  })

  it.each([
    ['conflict', 'already_reversed', true],
    ['rejected', 'reversal_not_authorized', false],
  ])('acknowledges %s Undo without losing the correct original admission state', async (result, reason_code, canReadmit) => {
    const eventId = result === 'conflict' ? 91011 : 91012
    const device = { id: 43, effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const input = { eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 14 }, credentialHash: 'c'.repeat(64), source: 'online' }
    const admitted = await queueAdmission(input)
    await applySyncResults(eventId, device, [{ action_uuid: admitted.action_uuid, ticket_id: 14, kind: 'admit', result: 'accepted' }])
    const reversal = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 1, ticketId: 14, reversesActionUuid: admitted.action_uuid })
    await applySyncResults(eventId, device, [{ action_uuid: reversal.action_uuid, ticket_id: 14, kind: 'reverse', result, reason_code }])
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    expect(Boolean(await queueAdmission(input))).toBe(canReadmit)
    if (!canReadmit) expect((await localScanState(eventId, 14)).status).toBe('accepted')
  })

  it('retains the newer Undo state when an older Undo acknowledgement arrives', async () => {
    const eventId = 91013
    const device = { id: 43, effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const first = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 1, ticketId: 14, reversesActionUuid: 'original' })
    const second = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 1, ticketId: 14, reversesActionUuid: 'original' })
    await applySyncResults(eventId, device, [{ action_uuid: first.action_uuid, ticket_id: 14, kind: 'reverse', result: 'accepted' }])
    expect((await localScanState(eventId, 14)).reversal_action_uuid).toBe(second.action_uuid)
    expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([second.action_uuid])
    await applySyncResults(eventId, device, [{ action_uuid: second.action_uuid, ticket_id: 14, kind: 'reverse', result: 'conflict', reason_code: 'already_reversed' }])
    expect(await localScanState(eventId, 14)).toBeUndefined()
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('restores the original accepted state after two refused pending Undo actions', async () => {
    const eventId = 91015
    const device = { id: 43, effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const input = { eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 14 }, credentialHash: 'c'.repeat(64), source: 'online' }
    const admitted = await queueAdmission(input)
    await applySyncResults(eventId, device, [{ action_uuid: admitted.action_uuid, ticket_id: 14, kind: 'admit', result: 'accepted' }])
    const first = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 1, ticketId: 14, reversesActionUuid: admitted.action_uuid })
    const second = await queueReversal({ eventId, deviceId: device.id, manifestVersion: 1, ticketId: 14, reversesActionUuid: admitted.action_uuid })
    await applySyncResults(eventId, device, [first, second].map(action => ({ action_uuid: action.action_uuid, ticket_id: 14,
      kind: 'reverse', result: 'rejected', reason_code: 'reversal_not_authorized' })))
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    expect((await localScanState(eventId, 14)).status).toBe('accepted')
    expect(await queueAdmission(input)).toBeNull()
  })

  it('atomically admits one ticket when camera and manual entry overlap', async () => {
    const eventId = 91003
    const device = { id: 43, effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const payload = { eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 14 }, credentialHash: 'c'.repeat(64), source: 'offline' }
    const results = await Promise.all([queueAdmission(payload), queueAdmission(payload)])
    expect(results.filter(Boolean)).toHaveLength(1)
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
    expect((await loadDevice(eventId)).next_sequence).toBe(1)
  })

  it('purges signed-out access and attendee details while retaining a journal only the original account can recover', async () => {
    const eventId = 91004
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-a')
    const device = { id: 44, identifier: 'device-owned-by-a', effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId))
    await queueAdmission({ eventId, deviceId: 44, manifestVersion: 1, ticket: { ticket_id: 15, attendee_name: 'Private attendee' }, credentialHash: 'd'.repeat(64), source: 'offline' })
    await clearAllAdmissionData()
    expect(await loadAuthorizedScanner(eventId)).toBeNull()
    expect(await localScanState(eventId, 15)).toBeNull()
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-b')
    expect(await queuedActions(eventId, 44)).toHaveLength(0)
    expect(await loadPendingDeviceIdentity(eventId)).toBeUndefined()
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-a')
    expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: 44, identifier: 'device-owned-by-a' })
    const pending = await queuedActions(eventId, 44)
    expect(pending).toHaveLength(1)
    expect(JSON.stringify(pending)).not.toContain('Private attendee')
    await saveDevice(eventId, device)
    expect((await loadDevice(eventId)).next_sequence).toBe(1)
    await applySyncResults(eventId, { ...device, last_sequence: 1 }, [{ action_uuid: pending[0].action_uuid, ticket_id: 15, kind: 'admit', result: 'accepted' }])
    expect(await queuedActions(eventId, 44)).toHaveLength(0)
  })

  it('does not let stale account preparation purge a replacement scanner', async () => {
    const eventId = 96802
    window.localStorage.setItem('hafapass_scanner_user_id', 'replacement-owner')
    await saveDevice(eventId, { id: 46, identifier: 'replacement-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() })
    await saveVerifiedManifest(await signedManifest(eventId))
    const expected = await loadAuthorizedScanner(eventId)
    await expect(clearAllAdmissionData({ isCurrent: () => false })).rejects.toMatchObject({ manifestContextChanged: true })
    expect(await loadAuthorizedScanner(eventId)).toEqual(expected)
  })

  it('lets a refusal remove access even after a newer list was saved under the same grant', async () => {
    const eventId = 95801
    window.localStorage.setItem('hafapass_scanner_user_id', 'refusal-owner')
    const device = { id: 581, identifier: 'refusal-door', effective: true, authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString() }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, []))
    const refusedContext = await captureAdmissionAccessContext(eventId)
    // A background refresh saves version 2 while the refused request is in flight.
    await saveVerifiedManifest(await signedManifest(eventId, [], { version: 2 }))
    // Expiry stays strict: a changed cache may belong to a newer grant.
    expect(await purgeExpiredAdmissionAccess(eventId, { context: refusedContext })).toBe(false)
    expect(await loadAuthorizedScanner(eventId)).not.toBeNull()
    expect(await purgeRefusedAdmissionAccess(eventId, { context: refusedContext })).toBe(true)
    expect(await loadAuthorizedScanner(eventId)).toBeNull()
    expect(await loadDevice(eventId)).toBeNull()
    await clearEventAdmissionData(eventId)
  })

  it('never lets an old refusal remove a renewed grant', async () => {
    const eventId = 95802
    window.localStorage.setItem('hafapass_scanner_user_id', 'refusal-owner')
    const device = { id: 582, identifier: 'renewed-door', effective: true, authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString() }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, []))
    const refusedContext = await captureAdmissionAccessContext(eventId)
    await saveDevice(eventId, { ...device, authorization_expires_at: new Date(Date.now() + 7_200_000).toISOString() })
    await saveVerifiedManifest(await signedManifest(eventId, [], { version: 2 }))
    expect(await purgeRefusedAdmissionAccess(eventId, { context: refusedContext })).toBe(false)
    expect((await loadAuthorizedScanner(eventId)).manifest.payload.version).toBe(2)
    await clearEventAdmissionData(eventId)
  })

  it('verifies a background list in memory without saving it', async () => {
    const eventId = 95803
    window.localStorage.setItem('hafapass_scanner_user_id', 'refusal-owner')
    await saveDevice(eventId, { id: 583, identifier: 'memory-door', effective: true, authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString() })
    await saveVerifiedManifest(await signedManifest(eventId, []))
    const candidate = await signedManifest(eventId, [], { version: 2 })
    await expect(verifyManifestCandidate(candidate)).resolves.toBe(candidate)
    expect((await loadUsableManifest(eventId)).payload.version).toBe(1)
    await expect(verifyManifestCandidate({ ...candidate, digest: '0'.repeat(64) })).rejects.toThrow('Scanner manifest digest is invalid')
    await clearEventAdmissionData(eventId)
  })

  it('never commits a list save whose caller was superseded', async () => {
    const eventId = 95804
    window.localStorage.setItem('hafapass_scanner_user_id', 'refusal-owner')
    await saveDevice(eventId, { id: 584, identifier: 'superseded-door', effective: true, authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString() })
    await saveVerifiedManifest(await signedManifest(eventId, []))
    const newer = await signedManifest(eventId, [], { version: 2 })
    const error = await saveVerifiedManifest(newer, { isCurrent: () => false }).catch(failure => failure)
    expect(error.manifestContextChanged).toBe(true)
    expect((await loadUsableManifest(eventId)).payload.version).toBe(1)
    await expect(saveVerifiedManifest(newer, { isCurrent: () => true })).resolves.toMatchObject({ digest: newer.digest })
    await clearEventAdmissionData(eventId)
  })

  it('removes expired authorization and attendee data without losing unacknowledged scans', async () => {
    const eventId = 91005
    const now = Date.now()
    const device = { id: 45, identifier: 'expiring-device', effective: true, last_sequence: 0, authorization_expires_at: new Date(now + 1_000).toISOString() }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId))
    await queueAdmission({ eventId, deviceId: 45, manifestVersion: 1, ticket: { ticket_id: 16, attendee_name: 'Private attendee' }, credentialHash: 'e'.repeat(64), source: 'offline' })
    vi.spyOn(Date, 'now').mockReturnValue(now + 2_000)
    expect(await loadAuthorizedScanner(eventId)).toBeNull()
    expect(await loadUsableManifest(eventId)).toBeNull()
    expect(await localScanState(eventId, 16)).toBeNull()
    expect(await queuedActions(eventId, 45)).toHaveLength(1)
  })

  it('finds and hashes a credential in a 500-ticket cached manifest within 100ms at p95', async () => {
    const credential = 'admission-performance-credential'
    const targetHash = await sha256Hex(credential)
    const entries = Array.from({ length: 500 }, (_, index) => ({
      ticket_id: index + 1,
      credential_hash: index === 499 ? targetHash : index.toString(16).padStart(64, '0'),
    }))
    const index = new Map(entries.map(ticket => [ticket.credential_hash, ticket]))
    const samples = []
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const started = performance.now()
      const hash = await sha256Hex(credential)
      expect(index.get(hash)?.ticket_id).toBe(500)
      samples.push(performance.now() - started)
    }
    samples.sort((left, right) => left - right)
    expect(samples[Math.ceil(samples.length * 0.95) - 1]).toBeLessThan(100)
  })

  it('removes admission access and attendee state after invalid verification while retaining pinned trust and minimal pending journal', async () => {
    const eventId = 91006
    const device = { id: 46, identifier: 'invalid-manifest-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const envelope = await signedManifest(eventId)
    await saveVerifiedManifest(envelope)
    await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 17, attendee_name: 'Private attendee' }, credentialHash: 'f'.repeat(64), source: 'offline' })
    await invalidateManifestAccess(eventId)
    expect(await loadAuthorizedScanner(eventId)).toBeNull()
    expect(await localScanState(eventId, 17)).toBeUndefined()
    expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
    expect(JSON.stringify(await queuedActions(eventId, device.id))).not.toContain('Private attendee')
    await expect(clearEventAdmissionData(eventId, { requireEmptyQueue: true })).rejects.toThrow('Sync every queued action')
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
    expect(await loadPendingDeviceIdentity(eventId)).toMatchObject({ device_id: device.id })
    // The old trust pin still refuses a changed key until a deliberate reset.
    const replacementKey = new TextEncoder().encode('replacement-spki')
    await expect(saveVerifiedManifest({ ...envelope, public_key_spki: toBase64(replacementKey), key_id: await sha256Hex(replacementKey) })).rejects.toThrow('Scanner signing key changed')
  })
  it('acknowledges the original account journal after access expires without recreating attendee access', async () => {
    const eventId = 91007
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-a')
    const device = { id: 47, identifier: 'expired-manifest-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId))
    const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 18, attendee_name: 'Private attendee' }, credentialHash: 'a'.repeat(64), source: 'offline' })
    await purgeExpiredAdmissionAccess(eventId)
    expect(await applySyncResults(eventId, { ...device, last_sequence: 1 }, [{ action_uuid: action.action_uuid, ticket_id: 18, kind: 'admit', result: 'accepted' }], 'staff-a')).toBe(1)
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
    expect(await loadDevice(eventId)).toBeNull()
    expect(await loadUsableManifest(eventId)).toBeNull()
    expect(await localScanState(eventId, 18)).toBeNull()
  })

  it('serializes renewed device sequence snapshots with an admission from another tab', async () => {
    const eventId = 91008
    const device = { id: 48, user: { id: 7 }, identifier: 'renewed-device', effective: true, last_sequence: 0, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    let otherTabFinished
    let overlap = true
    const originalGetAll = IDBIndex.prototype.getAll
    vi.spyOn(IDBIndex.prototype, 'getAll').mockImplementation(function (...args) {
      const request = originalGetAll.apply(this, args)
      if (overlap && this.name === 'event_device') {
        overlap = false
        // A second connection requests admission writes exactly while renewal reads
        // its queue snapshot. IndexedDB must serialize the complete renewal with it.
        const transaction = this.objectStore.transaction.db.transaction(['devices', 'queue'], 'readwrite')
        otherTabFinished = new Promise((resolve, reject) => {
          transaction.oncomplete = resolve
          transaction.onerror = reject
        })
        const getDevice = transaction.objectStore('devices').get(eventId)
        getDevice.onsuccess = () => {
          const sequence = Number(getDevice.result.next_sequence || 0) + 1
          transaction.objectStore('devices').put({ ...getDevice.result, next_sequence: sequence })
          transaction.objectStore('queue').put({ action_uuid: 'other-tab-admission', event_id: eventId, device_id: device.id, owner_user_id: getDevice.result.owner_user_id, sequence, kind: 'admit', ticket_id: 1900 })
        }
      }
      return request
    })
    await saveDevice(eventId, device)
    await otherTabFinished
    const admission = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 2000 }, credentialHash: 'c'.repeat(64), source: 'offline' })
    expect((await queuedActions(eventId, device.id)).map(action => action.sequence)).toEqual([1, 2])
    expect(admission.sequence).toBe(2)
    expect((await loadDevice(eventId)).next_sequence).toBe(2)
  })

  it('does not apply a previous account response or another device acknowledgement to current access', async () => {
    const eventId = 91009
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-a')
    const device = { id: 49, identifier: 'account-a-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 20 }, credentialHash: 'd'.repeat(64), source: 'offline' })
    const result = { action_uuid: action.action_uuid, ticket_id: 20, kind: 'admit', result: 'accepted' }
    await clearAllAdmissionData()
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-b')
    const currentDevice = { ...device, id: 50, identifier: 'account-b-device' }
    await saveDevice(eventId, currentDevice)
    expect(await applySyncResults(eventId, device, [result], 'staff-a')).toBe(0)
    expect(await loadDevice(eventId)).toMatchObject({ id: 50, owner_user_id: 'staff-b' })
    window.localStorage.setItem('hafapass_scanner_user_id', 'staff-a')
    expect(await applySyncResults(eventId, currentDevice, [result], 'staff-a')).toBe(0)
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
  })

  it('retains a scan when acknowledgement is nonterminal or has a different action kind', async () => {
    const eventId = 91010
    const device = { id: 51, identifier: 'terminal-result-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)
    const action = await queueAdmission({ eventId, deviceId: device.id, manifestVersion: 1, ticket: { ticket_id: 21 }, credentialHash: 'e'.repeat(64), source: 'offline' })
    expect(await applySyncResults(eventId, device, [{ action_uuid: action.action_uuid, kind: 'admit', result: 'processing' }])).toBe(0)
    expect(await applySyncResults(eventId, device, [{ action_uuid: action.action_uuid, kind: 'reverse', result: 'accepted' }])).toBe(0)
    expect(await queuedActions(eventId, device.id)).toHaveLength(1)
    expect(await applySyncResults(eventId, device, [{ action_uuid: action.action_uuid, kind: 'admit', result: 'accepted' }])).toBe(1)
    expect(await queuedActions(eventId, device.id)).toHaveLength(0)
  })

  it('replaces optimistic timestamps with server authoritative prior_entry_at on already_admitted sync conflict and clears when absent', async () => {
    const eventId = 91011
    const device = { id: 52, identifier: 'conflict-time-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await saveDevice(eventId, device)

    const losingFirst = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1,
      ticket: { ticket_id: 31, attendee_name: 'Maria Cruz', ticket_type: 'Alumni' },
      credentialHash: 'a'.repeat(64), source: 'offline',
      scannedAt: Date.parse('2026-12-14T08:45:00.000Z'),
    })
    expect((await localScanState(eventId, 31)).last_entry_at).toBe('2026-12-14T08:45:00.000Z')

    await applySyncResults(eventId, { ...device, last_sequence: losingFirst.sequence }, [{
      action_uuid: losingFirst.action_uuid,
      ticket_id: 31,
      kind: 'admit',
      result: 'conflict',
      reason_code: 'already_admitted',
      occurred_at: '2026-12-14T08:45:00.000Z',
      details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
    }])
    const withAuthoritative = await localScanState(eventId, 31)
    expect(withAuthoritative.last_entry_at).toBe('2026-12-14T08:15:00.000000Z')
    expect(withAuthoritative.occurred_at).toBe('2026-12-14T08:15:00.000000Z')
    expect(withAuthoritative.prior_time_authoritative).toBe(true)

    const losingSecond = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1,
      ticket: { ticket_id: 32, attendee_name: 'Jose Cruz', ticket_type: 'Alumni' },
      credentialHash: 'b'.repeat(64), source: 'offline',
      scannedAt: Date.parse('2026-12-14T08:50:00.000Z'),
    })
    await applySyncResults(eventId, { ...device, last_sequence: losingSecond.sequence }, [{
      action_uuid: losingSecond.action_uuid,
      ticket_id: 32,
      kind: 'admit',
      result: 'conflict',
      reason_code: 'already_admitted',
      occurred_at: '2026-12-14T08:50:00.000Z',
    }])
    const withoutAuthoritative = await localScanState(eventId, 32)
    expect(withoutAuthoritative.last_entry_at).toBeNull()
    expect(withoutAuthoritative.occurred_at).toBeNull()
    expect(withoutAuthoritative.prior_time_authoritative).toBe(false)
  })

  it('repairs legacy unmarked already_admitted conflicts when saving a verified manifest', async () => {
    const eventId = 91016
    const device = { id: 53, identifier: 'upgrade-manifest-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)

    const db = await openDB('hafapass-admissions')
    await db.put('scan_states', {
      event_id: eventId, ticket_id: 41, status: 'conflict', reason_code: 'already_admitted',
      action_uuid: 'legacy-conflict-with-manifest-time',
      occurred_at: '2026-12-14T08:45:00.000Z', last_entry_at: '2026-12-14T08:45:00.000Z',
    })
    await db.put('scan_states', {
      event_id: eventId, ticket_id: 42, status: 'conflict', reason_code: 'already_admitted',
      action_uuid: 'legacy-conflict-without-manifest-time',
      occurred_at: '2026-12-14T08:45:00.000Z', last_entry_at: '2026-12-14T08:45:00.000Z',
    })
    // ee278297-shape conflict: server receipt evidence in details.prior_entry_at, no prior_time_authoritative flag.
    await db.put('scan_states', {
      event_id: eventId, ticket_id: 43, status: 'conflict', reason_code: 'already_admitted',
      action_uuid: 'ee278297-conflict-with-receipt-time',
      occurred_at: '2026-12-14T08:15:00.000000Z', last_entry_at: '2026-12-14T08:15:00.000000Z',
      details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
    })
    await db.put('scan_states', {
      event_id: eventId, ticket_id: 44, status: 'conflict', reason_code: 'already_admitted',
      action_uuid: 'ee278297-conflict-overridden-by-manifest-time',
      occurred_at: '2026-12-14T08:15:00.000000Z', last_entry_at: '2026-12-14T08:15:00.000000Z',
      details: { prior_entry_at: '2026-12-14T08:15:00.000000Z' },
    })
    db.close()

    await saveVerifiedManifest(await signedManifest(eventId, [
      {
        ticket_id: 41, state: 'admitted', attendee_name: 'Maria Cruz', ticket_type: 'Alumni',
        checked_in_at: '2026-12-14T08:15:00.000000Z', last_entry_at: '2026-12-14T08:15:00.000000Z',
        credential_hash: 'a'.repeat(64),
      },
      {
        ticket_id: 42, state: 'admitted', attendee_name: 'Jose Cruz', ticket_type: 'Alumni',
        credential_hash: 'b'.repeat(64),
      },
      {
        ticket_id: 43, state: 'admitted', attendee_name: 'Ana Santos', ticket_type: 'Alumni',
        credential_hash: 'c'.repeat(64),
      },
      {
        ticket_id: 44, state: 'admitted', attendee_name: 'Luis Reyes', ticket_type: 'Alumni',
        checked_in_at: '2026-12-14T08:10:00.000000Z', last_entry_at: '2026-12-14T08:10:00.000000Z',
        credential_hash: 'd'.repeat(64),
      },
    ], { version: 2, schema_version: 2 }))

    expect(await localScanState(eventId, 41)).toMatchObject({
      status: 'conflict',
      reason_code: 'already_admitted',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      prior_time_authoritative: true,
    })
    expect(await localScanState(eventId, 42)).toMatchObject({
      status: 'conflict',
      reason_code: 'already_admitted',
      last_entry_at: null,
      occurred_at: null,
      prior_time_authoritative: false,
    })
    expect(await localScanState(eventId, 43)).toMatchObject({
      status: 'conflict',
      reason_code: 'already_admitted',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      prior_time_authoritative: true,
    })
    expect(await localScanState(eventId, 44)).toMatchObject({
      status: 'conflict',
      reason_code: 'already_admitted',
      last_entry_at: '2026-12-14T08:10:00.000000Z',
      occurred_at: '2026-12-14T08:10:00.000000Z',
      prior_time_authoritative: true,
    })
  })

  it('reconciles losing offline cooldown_active conflict to winning entry time and gate while preserving winner_by_occurred_at', async () => {
    const eventId = 91017
    const device = { id: 54, name: 'Gate 2', identifier: 'cooldown-conflict-device', effective: true, authorization_expires_at: new Date(Date.now() + 60_000).toISOString() }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15 }
    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)

    // Losing offline scan at 6:20 PM ChST (08:20Z) after Gate 1 won at 6:15 PM ChST (08:15Z).
    const losingTicket = { ticket_id: 61, state: 'valid', attendee_name: 'Maria Cruz', ticket_type: 'General' }
    const losingAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: losingTicket,
      credentialHash: 'c'.repeat(64), source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:20:00.000Z'),
    })
    expect(await localScanState(eventId, 61)).toMatchObject({
      last_entry_at: '2026-12-14T08:20:00.000Z',
      last_entry_gate: 'Gate 2',
    })

    await applySyncResults(eventId, { ...device, last_sequence: losingAction.sequence }, [{
      action_uuid: losingAction.action_uuid,
      ticket_id: 61,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:20:00.000Z',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 5,
        remaining_minutes: 10,
        retry_after_at: '2026-12-14T08:30:00.000000Z',
        offline_conflict: true,
      },
    }])

    const losingState = await localScanState(eventId, 61)
    expect(losingState).toMatchObject({
      status: 'conflict',
      reason_code: 'cooldown_active',
      last_entry_at: '2026-12-14T08:15:00.000000Z',
      occurred_at: '2026-12-14T08:15:00.000000Z',
      last_entry_gate: 'Gate 1',
      prior_time_authoritative: true,
    })
    // Still blocked at 6:25 PM (08:25Z) using Gate 1's winning entry at 6:15 PM.
    expect(evaluateLocalReEntry({
      manifestTicket: losingTicket, localState: losingState, eventMeta, nowMs: Date.parse('2026-12-14T08:25:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000000Z',
        prior_gate_name: 'Gate 1',
        remaining_minutes: 5,
      },
    })
    // Allowed at 6:31 PM (08:31Z): cooldown was NOT extended to 6:35 PM by the losing 6:20 PM scan.
    expect(evaluateLocalReEntry({
      manifestTicket: losingTicket, localState: losingState, eventMeta, nowMs: Date.parse('2026-12-14T08:31:00.000Z'),
    })).toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })

    // Winner-by-occurred-at: this phone (Gate 2) scanned earlier at 6:15 PM, Gate 1 synced 6:20 PM first.
    const winningTicket = { ticket_id: 62, state: 'valid', attendee_name: 'Jose Cruz', ticket_type: 'General' }
    const winningAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: winningTicket,
      credentialHash: 'd'.repeat(64), source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })
    await applySyncResults(eventId, { ...device, last_sequence: winningAction.sequence }, [{
      action_uuid: winningAction.action_uuid,
      ticket_id: 62,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:15:00.000Z',
      details: {
        prior_entry_at: '2026-12-14T08:20:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 0,
        remaining_minutes: 20,
        retry_after_at: '2026-12-14T08:35:00.000000Z',
        offline_conflict: true,
        winner_by_occurred_at: true,
      },
    }])

    const winningState = await localScanState(eventId, 62)
    expect(winningState).toMatchObject({
      status: 'conflict',
      reason_code: 'cooldown_active',
      last_entry_at: '2026-12-14T08:15:00.000Z',
      occurred_at: '2026-12-14T08:15:00.000Z',
      last_entry_gate: 'Gate 2',
      prior_time_authoritative: true,
    })
    expect(evaluateLocalReEntry({
      manifestTicket: winningTicket, localState: winningState, eventMeta, nowMs: Date.parse('2026-12-14T08:25:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000Z',
        prior_gate_name: 'Gate 2',
        remaining_minutes: 5,
      },
    })
    expect(evaluateLocalReEntry({
      manifestTicket: winningTicket, localState: winningState, eventMeta, nowMs: Date.parse('2026-12-14T08:31:00.000Z'),
    })).toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
  })

  it('honors a winner_by_occurred_at receipt over a pre-sync signed manifest while respecting genuinely newer post-sync entries', async () => {
    const eventId = 91018
    const device = {
      id: 55, name: 'Gate 2', identifier: 'winner-refresh-before-sync', effective: true,
      authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString(),
    }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3 }
    const initialTicket = {
      ticket_id: 63, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Elena Taitano', ticket_type: 'General', credential_hash: 'e'.repeat(64),
    }

    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [initialTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:10:00.000000Z',
      event: { id: eventId, title: 'Cooldown Sync Race', ...eventMeta },
    }))

    // 1. Gate 2 scans offline at 6:15 PM ChST (08:15Z).
    const winningAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: initialTicket,
      credentialHash: initialTicket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })

    // 2. Gate 1 syncs 6:20 PM (08:20Z) first; Gate 2 refreshes manifest v2 BEFORE syncing its queued 6:15 PM scan.
    const preSyncTicket = {
      ...initialTicket,
      state: 'admitted',
      occupancy_state: 'inside',
      occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:20:00.000000Z',
      last_entry_gate: 'Gate 1',
      re_entry_count: 0,
    }
    const preSyncManifest = await saveVerifiedManifest(await signedManifest(eventId, [preSyncTicket], {
      version: 2,
      schema_version: 2,
      generated_at: '2026-12-14T08:22:00.000000Z',
      event: { id: eventId, title: 'Cooldown Sync Race', ...eventMeta },
    }))

    // 3. Gate 2 syncs its queued 6:15 PM scan and server declares Gate 2 winner_by_occurred_at.
    await applySyncResults(eventId, { ...device, last_sequence: winningAction.sequence, last_synced_at: '2026-12-14T08:23:00.000000Z' }, [{
      action_uuid: winningAction.action_uuid,
      ticket_id: 63,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:15:00.000Z',
      received_at: '2026-12-14T08:23:00.000000Z',
      details: {
        prior_entry_at: '2026-12-14T08:20:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 0,
        remaining_minutes: 20,
        retry_after_at: '2026-12-14T08:35:00.000000Z',
        offline_conflict: true,
        winner_by_occurred_at: true,
      },
    }])

    const winningState = await localScanState(eventId, 63)
    expect(winningState).toMatchObject({
      status: 'conflict',
      reason_code: 'cooldown_active',
      last_entry_at: '2026-12-14T08:15:00.000Z',
      occurred_at: '2026-12-14T08:15:00.000Z',
      last_entry_gate: 'Gate 2',
      prior_time_authoritative: true,
      winner_by_occurred_at: true,
      reconciled_at: '2026-12-14T08:23:00.000000Z',
      superseded_manifest_digest: preSyncManifest.digest,
      superseded_manifest_version: 2,
      superseded_manifest_generated_at: '2026-12-14T08:22:00.000000Z',
    })

    const preSyncMeta = {
      digest: preSyncManifest.digest,
      version: preSyncManifest.payload.version,
      generated_at: preSyncManifest.payload.generated_at,
    }
    // At 6:25 PM (08:25Z), cooldown uses Gate 2's winning 6:15 PM entry (5 min left), not stale Gate 1 6:20 PM (10 min left).
    expect(evaluateLocalReEntry({
      manifestTicket: preSyncTicket, localState: winningState, eventMeta, manifestMeta: preSyncMeta,
      nowMs: Date.parse('2026-12-14T08:25:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000Z',
        prior_gate_name: 'Gate 2',
        remaining_minutes: 5,
      },
    })
    // At 6:31 PM (08:31Z), 15-min cooldown from 6:15 PM ended at 6:30 PM -> offline re-entry ALLOWED!
    expect(evaluateLocalReEntry({
      manifestTicket: preSyncTicket, localState: winningState, eventMeta, manifestMeta: preSyncMeta,
      nowMs: Date.parse('2026-12-14T08:31:00.000Z'),
    })).toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })

    // 4. A genuinely newer post-sync manifest arrives with a real later 6:40 PM (08:40Z) entry -> respected!
    const postSyncTicket = {
      ...preSyncTicket,
      last_entry_at: '2026-12-14T08:40:00.000000Z',
      last_entry_gate: 'Gate 1',
      re_entry_count: 1,
    }
    const postSyncManifest = await saveVerifiedManifest(await signedManifest(eventId, [postSyncTicket], {
      version: 3,
      schema_version: 2,
      generated_at: '2026-12-14T08:41:00.000000Z',
      event: { id: eventId, title: 'Cooldown Sync Race', ...eventMeta },
    }))
    const postSyncMeta = {
      digest: postSyncManifest.digest,
      version: postSyncManifest.payload.version,
      generated_at: postSyncManifest.payload.generated_at,
    }
    expect(evaluateLocalReEntry({
      manifestTicket: postSyncTicket, localState: winningState, eventMeta, manifestMeta: postSyncMeta,
      nowMs: Date.parse('2026-12-14T08:45:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:40:00.000000Z',
        prior_gate_name: 'Gate 1',
        remaining_minutes: 10,
      },
    })

    // 5. Subsequent local scan clears the old winner_by_occurred_at provenance.
    await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 3, ticket: postSyncTicket,
      credentialHash: postSyncTicket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      isReEntry: true, reEntryNumber: 2, scannedAt: Date.parse('2026-12-14T08:56:00.000Z'),
    })
    expect(await localScanState(eventId, 63)).toMatchObject({
      status: 'pending',
      winner_by_occurred_at: false,
      reconciled_at: null,
      superseded_manifest_digest: null,
    })
  })

  it('does not let a delayed winner_by_occurred_at receipt supersede a newer manifest already saved in IndexedDB', async () => {
    const eventId = 91019
    const device = {
      id: 56, name: 'Gate 2', identifier: 'winner-delayed-receipt', effective: true,
      authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString(),
    }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3 }
    const initialTicket = {
      ticket_id: 64, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Carlos Sablan', ticket_type: 'General', credential_hash: 'f'.repeat(64),
    }

    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [initialTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:10:00.000000Z',
      event: { id: eventId, title: 'Delayed Receipt Race', ...eventMeta },
    }))

    // 1. Gate 2 scans offline at 6:15 PM ChST (08:15Z).
    const winningAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: initialTicket,
      credentialHash: initialTicket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })

    // 2. Server reconciled the 6:15 PM scan at 6:23 PM (response dropped). Later, a newer manifest
    //    generated at 6:41 PM (08:41Z) with a real 6:40 PM Gate 1 entry is saved BEFORE the delayed receipt arrives.
    const newerTicket = {
      ...initialTicket,
      state: 'admitted',
      occupancy_state: 'inside',
      occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:40:00.000000Z',
      last_entry_gate: 'Gate 1',
      re_entry_count: 1,
    }
    const newerManifest = await saveVerifiedManifest(await signedManifest(eventId, [newerTicket], {
      version: 3,
      schema_version: 2,
      generated_at: '2026-12-14T08:41:00.000000Z',
      event: { id: eventId, title: 'Delayed Receipt Race', ...eventMeta },
    }))

    // 3. Delayed 6:23 PM winning receipt arrives and is applied while the 6:41 PM manifest is in IndexedDB.
    await applySyncResults(eventId, { ...device, last_sequence: winningAction.sequence, last_synced_at: '2026-12-14T08:42:00.000000Z' }, [{
      action_uuid: winningAction.action_uuid,
      ticket_id: 64,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:15:00.000Z',
      received_at: '2026-12-14T08:23:00.000000Z',
      details: {
        prior_entry_at: '2026-12-14T08:20:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 0,
        remaining_minutes: 20,
        retry_after_at: '2026-12-14T08:35:00.000000Z',
        offline_conflict: true,
        winner_by_occurred_at: true,
      },
    }])

    const stored = await localScanState(eventId, 64)
    expect(stored).toMatchObject({
      winner_by_occurred_at: true,
      reconciled_at: '2026-12-14T08:23:00.000000Z',
      superseded_manifest_digest: null,
      superseded_manifest_version: null,
      superseded_manifest_generated_at: null,
    })

    const newerMeta = {
      digest: newerManifest.digest,
      version: newerManifest.payload.version,
      generated_at: newerManifest.payload.generated_at,
    }
    // 4. At 6:45 PM (08:45Z), the real 6:40 PM Gate 1 entry is respected (10 min cooldown left).
    expect(evaluateLocalReEntry({
      manifestTicket: newerTicket, localState: stored, eventMeta, manifestMeta: newerMeta,
      nowMs: Date.parse('2026-12-14T08:45:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:40:00.000000Z',
        prior_gate_name: 'Gate 1',
        remaining_minutes: 10,
      },
    })
  })

  it('preserves a newer pending admission when an older queued admission resolves as a conflict', async () => {
    const eventId = 91020
    const device = {
      id: 57, name: 'Gate 2', identifier: 'newer-pending-guard', effective: true,
      authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString(),
    }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3 }
    const ticket = {
      ticket_id: 65, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Rita Blas', ticket_type: 'General', credential_hash: '1'.repeat(64),
    }

    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)

    // Queue admission A at 08:20Z, then later admission B at 08:40Z (B now owns pending local scan state).
    const actionA = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket,
      credentialHash: ticket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:20:00.000Z'),
    })
    const actionB = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket,
      credentialHash: ticket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      isReEntry: true, reEntryNumber: 1, scannedAt: Date.parse('2026-12-14T08:40:00.000Z'),
    })

    // Apply conflict receipt for older action A only.
    const acked = await applySyncResults(eventId, { ...device, last_sequence: actionA.sequence }, [{
      action_uuid: actionA.action_uuid,
      ticket_id: 65,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:20:00.000Z',
      details: {
        prior_entry_at: '2026-12-14T08:15:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        elapsed_minutes: 5,
        remaining_minutes: 10,
      },
    }])

    expect(acked).toBe(1)
    expect((await queuedActions(eventId, device.id)).map(action => action.action_uuid)).toEqual([actionB.action_uuid])

    const state = await localScanState(eventId, 65)
    expect(state).toMatchObject({
      status: 'pending',
      action_uuid: actionB.action_uuid,
      occupancy_state: 'inside',
      last_entry_at: '2026-12-14T08:40:00.000Z',
      last_entry_gate: 'Gate 2',
      re_entry_count: 1,
    })

    // Offline scan at 08:41Z is STILL blocked by B's 08:40Z cooldown (14 min remaining).
    expect(evaluateLocalReEntry({
      manifestTicket: ticket, localState: state, eventMeta,
      nowMs: Date.parse('2026-12-14T08:41:00.000Z'),
    })).toMatchObject({
      allowed: false,
      reasonCode: 'cooldown_active',
      details: {
        prior_entry_at: '2026-12-14T08:40:00.000Z',
        prior_gate_name: 'Gate 2',
        remaining_minutes: 14,
      },
    })
  })

  it('preserves authoritative same-day re_entry_count from the manifest when winner_by_occurred_at supersedes the timestamp', async () => {
    const eventId = 91021
    const device = {
      id: 58, name: 'Gate 2', identifier: 'winner-reentry-cap', effective: true,
      authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString(),
    }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 1 }
    const initialTicket = {
      ticket_id: 66, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Maya Perez', ticket_type: 'General', credential_hash: '2'.repeat(64),
    }

    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [initialTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:10:00.000000Z',
      event: { id: eventId, title: 'Cap Enforcement Event', ...eventMeta },
    }))

    // 1. Gate 2 queues initial entry at 08:15Z (local re_entry_count = 0).
    const winningAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: initialTicket,
      credentialHash: initialTicket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })

    // 2. Manifest generated at 08:42Z already reflects same-day re_entry_count = 1 (entry at 08:40Z).
    const cappedManifestTicket = {
      ...initialTicket,
      state: 'admitted',
      occupancy_state: 'inside',
      occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:40:00.000000Z',
      last_entry_gate: 'Gate 1',
      re_entry_count: 1,
    }
    const manifestV2 = await saveVerifiedManifest(await signedManifest(eventId, [cappedManifestTicket], {
      version: 2,
      schema_version: 2,
      generated_at: '2026-12-14T08:42:00.000000Z',
      event: { id: eventId, title: 'Cap Enforcement Event', ...eventMeta },
    }))

    // 3. Gate 2's 08:15Z scan wins at 08:45Z (winner_by_occurred_at) with no ticket.re_entry_count in receipt.
    await applySyncResults(eventId, { ...device, last_sequence: winningAction.sequence, last_synced_at: '2026-12-14T08:45:00.000000Z' }, [{
      action_uuid: winningAction.action_uuid,
      ticket_id: 66,
      kind: 'admit',
      source: 'offline',
      result: 'conflict',
      reason_code: 'cooldown_active',
      occurred_at: '2026-12-14T08:15:00.000Z',
      received_at: '2026-12-14T08:45:00.000000Z',
      details: {
        prior_entry_at: '2026-12-14T08:20:00.000000Z',
        prior_gate_name: 'Gate 1',
        cooldown_minutes: 15,
        offline_conflict: true,
        winner_by_occurred_at: true,
      },
    }])

    const winningState = await localScanState(eventId, 66)
    const manifestMeta = {
      digest: manifestV2.digest,
      version: manifestV2.payload.version,
      generated_at: manifestV2.payload.generated_at,
    }

    // 4. At 08:56Z, cooldown has passed, but same-day re_entry_count = 1 already reached cap = 1 -> REFUSED!
    expect(evaluateLocalReEntry({
      manifestTicket: cappedManifestTicket, localState: winningState, eventMeta, manifestMeta,
      nowMs: Date.parse('2026-12-14T08:56:00.000Z'),
    })).toMatchObject({
      allowed: false,
      type: 'error',
      reasonCode: 're_entry_limit_reached',
      details: {
        re_entry_count: 1,
        re_entry_max_count: 1,
      },
    })
  })

  it('preserves a later accepted admission count of 0 after Undo instead of restoring an older manifest count', async () => {
    const eventId = 91022
    const device = {
      id: 59, name: 'Gate 2', identifier: 'undo-reset-count', effective: true,
      authorization_expires_at: new Date(Date.now() + 3_600_000).toISOString(),
    }
    const eventMeta = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 1 }
    const staleManifestTicket = {
      ticket_id: 67, state: 'admitted', occupancy_state: 'inside', occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:20:00.000000Z', last_entry_gate: 'Gate 1', re_entry_count: 1,
      attendee_name: 'Rosa Benavente', ticket_type: 'General', credential_hash: '3'.repeat(64),
    }

    await clearEventAdmissionData(eventId)
    await saveDevice(eventId, device)
    const staleManifest = await saveVerifiedManifest(await signedManifest(eventId, [staleManifestTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:21:00.000000Z',
      event: { id: eventId, title: 'Undo Reset Event', ...eventMeta },
    }))

    // After Undo on another device reset re_entry_count to 0, a fresh 6:30 PM online admission is queued & confirmed with count 0.
    const freshAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: { ...staleManifestTicket, state: 'valid', occupancy_state: 'outside', re_entry_count: 0 },
      credentialHash: staleManifestTicket.credential_hash, source: 'online', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:30:00.000Z'),
    })
    await applySyncResults(eventId, { ...device, last_sequence: freshAction.sequence, last_synced_at: '2026-12-14T08:30:01.000000Z' }, [{
      action_uuid: freshAction.action_uuid,
      ticket_id: 67,
      kind: 'admit',
      source: 'online',
      result: 'accepted',
      reason_code: 'admitted',
      occurred_at: '2026-12-14T08:30:00.000Z',
      received_at: '2026-12-14T08:30:01.000Z',
      ticket: { occupancy_state: 'inside', occupancy_day: '2026-12-14', re_entry_count: 0 },
    }])

    const acceptedState = await localScanState(eventId, 67)
    expect(acceptedState).toMatchObject({ status: 'accepted', re_entry_count: 0, occupancy_state: 'inside' })

    const manifestMeta = {
      digest: staleManifest.digest,
      version: staleManifest.payload.version,
      generated_at: staleManifest.payload.generated_at,
    }
    // At 6:46 PM (16 min after fresh 6:30 PM admission), offline re-entry #1 is ALLOWED despite stale 6:21 PM manifest count 1.
    expect(evaluateLocalReEntry({
      manifestTicket: staleManifestTicket, localState: acceptedState, eventMeta, manifestMeta,
      nowMs: Date.parse('2026-12-14T08:46:00.000Z'),
    })).toMatchObject({
      allowed: true,
      isReEntry: true,
      reEntryNumber: 1,
    })
  })

  it('captures owned organization and legacy grants only, retaining per-grant snapshot fences and journals', async () => {
    await clearAllAdmissionData()
    window.localStorage.setItem('hafapass_scanner_user_id', 'enumeration-owner')
    const expiry = new Date(Date.now() + 600000).toISOString()
    for (const [id, organization_id] of [[93101, '1'], [93102, '2'], [93103, null]]) {
      await saveDevice(id, { id, organization_id, effective: true, authorization_expires_at: expiry })
      await saveVerifiedManifest(await signedManifest(id, []))
    }
    const pending = await queueAdmission({ eventId: 93101, deviceId: 93101, manifestVersion: 1, ticket: { ticket_id: 501 }, credentialHash: 'enumeration-unknown', source: 'offline' })
    const contexts = await captureOrganizationAdmissionContexts('1')
    expect(contexts.map(context => context.eventId)).toEqual([93101, 93103])
    await saveDevice(93101, { id: 93101, organization_id: '1', effective: true, authorization_expires_at: new Date(Date.now() + 900000).toISOString() })
    expect(await purgeExpiredAdmissionAccess(93101, { context: contexts[0] })).toBe(false)
    expect(await loadAuthorizedScanner(93101)).not.toBeNull()
    expect((await queuedActions(93101, 93101)).map(action => action.action_uuid)).toEqual([pending.action_uuid])
    expect(await loadAuthorizedScanner(93102)).not.toBeNull()
    let current = true
    const captured = await captureOrganizationAdmissionContexts('1', { isCurrent: () => current })
    current = false
    expect(await purgeExpiredAdmissionAccess(93103, { context: captured.find(context => context.eventId === 93103) })).toBe(false)
    expect(await loadAuthorizedScanner(93103)).not.toBeNull()
    window.localStorage.setItem('hafapass_scanner_user_id', 'other-enumeration-owner')
    expect(await captureOrganizationAdmissionContexts('1')).toEqual([])
  })

})
