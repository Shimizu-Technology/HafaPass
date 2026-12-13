import 'fake-indexeddb/auto'
import { render as testingRender, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import apiClient from '../../api/client'
import { applySyncResults, clearAllAdmissionData, clearEventAdmissionData, queueAdmission, saveDevice, saveVerifiedManifest, sha256Hex } from '../../utils/admissionStore'
import { cutoffTimestampMs, evaluateLocalReEntry, formatReEntryFeedback, isCutoffPassed, serviceDayString } from '../../utils/reEntryRules'
import { signedManifest } from '../../test/manifestFixture'
import ScannerPage from './ScannerPage'
import ReEntrySettings from '../../components/admissions/ReEntrySettings'
import { AttendanceReport } from './EventReportViews'

const render = element => testingRender(<MemoryRouter>{element}</MemoryRouter>)
vi.mock('../../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() }, getApiAuthContext: () => null, subscribeApiAuthContext: () => () => {} }))

const eventId = 93501
const device = { id: 55, name: 'Gate 1', identifier: 're-entry-dev', effective: true, authorization_expires_at: new Date(Date.now() + 600_000).toISOString() }

function installAudio() {
  const tones = []
  class FakeAudioContext {
    constructor() { this.state = 'running'; this.currentTime = 0; this.destination = {} }
    resume() { return Promise.resolve() }
    close() { this.state = 'closed'; return Promise.resolve() }
    createGain() { return { gain: { setValueAtTime: vi.fn(), exponentialRampToValueAtTime: vi.fn() }, connect: vi.fn() } }
    createOscillator() {
      const tone = { type: null, frequency: null }
      tones.push(tone)
      return {
        set type(value) { tone.type = value },
        frequency: { setValueAtTime: value => { tone.frequency = value } },
        connect: vi.fn(), start: vi.fn(), stop: vi.fn(),
      }
    }
  }
  vi.stubGlobal('AudioContext', FakeAudioContext)
  return tones
}

async function prepareOfflineReEntry({ eventOverrides = {}, tickets = [] }) {
  await saveDevice(eventId, device)
  const envelope = await signedManifest(eventId, tickets, {
    schema_version: 2,
    event: {
      id: eventId,
      title: 'Copa Re-Entry Arena',
      timezone: 'Pacific/Guam',
      re_entry_mode: 'exit_scan',
      ...eventOverrides,
    },
  })
  await saveVerifiedManifest(envelope)
  window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
  render(<ScannerPage offlineOnly />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())
}

async function enterCode(user, code, buttonName = /Check in ticket|Scan exit/) {
  const input = screen.getByLabelText('Ticket QR code')
  await user.clear(input)
  await user.type(input, code)
  await user.click(screen.getByRole('button', { name: buttonName }))
}

describe('reEntryRules pure evaluation', () => {
  it('enforces anti-passback, exit scan, cooldown, cap, cutoff, and multi-day rollover', () => {
    const day1Ms = Date.parse('2027-01-30T14:00:00+10:00')
    const day2Ms = Date.parse('2027-01-31T09:00:00+10:00')
    const exitEvent = {
      timezone: 'Pacific/Guam',
      re_entry_mode: 'exit_scan',
      re_entry_max_count: 1,
      re_entry_cutoff_time: '18:00',
    }

    // Already inside on Day 1 -> blocked with anti-passback
    const insideDay1 = {
      state: 'admitted', occupancy_state: 'inside', occupancy_day: '2027-01-30',
      last_entry_at: '2027-01-30T13:00:00+10:00', last_entry_gate: 'Gate 1', re_entry_count: 0,
    }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: insideDay1, localState: null, eventMeta: exitEvent, nowMs: day1Ms }))
      .toMatchObject({ allowed: false, reasonCode: 'already_inside', details: { prior_gate_name: 'Gate 1' } })

    // Same ticket on Day 2 -> Day 1 inside does NOT block Day 2 entry!
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: insideDay1, localState: null, eventMeta: exitEvent, nowMs: day2Ms }))
      .toMatchObject({ allowed: true, isReEntry: false, reEntryNumber: 0 })

    // Outside after 1 re-entry (cap = 1) -> blocked by cap
    const capHitTicket = { ...insideDay1, occupancy_state: 'outside', re_entry_count: 1 }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: capHitTicket, localState: null, eventMeta: exitEvent, nowMs: day1Ms }))
      .toMatchObject({ allowed: false, reasonCode: 're_entry_limit_reached' })

    // Outside after daily cutoff on Day 1 -> blocked by cutoff
    const afterCutoffDay1Ms = Date.parse('2027-01-30T19:00:00+10:00')
    const outsideBeforeCap = { ...insideDay1, occupancy_state: 'outside', re_entry_count: 0 }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outsideBeforeCap, localState: null, eventMeta: exitEvent, nowMs: afterCutoffDay1Ms }))
      .toMatchObject({ allowed: false, reasonCode: 're_entry_cutoff_passed', details: { cutoff_time: '18:00' } })

    // Outside on Day 2 BEFORE 18:00 -> allowed (cutoff applies per service day, not a one-time datetime!)
    const day2Outside = { ...insideDay1, occupancy_state: 'outside', occupancy_day: '2027-01-31', re_entry_count: 0 }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: day2Outside, localState: null, eventMeta: exitEvent, nowMs: Date.parse('2027-01-31T17:30:00+10:00') }))
      .toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
    // Outside on Day 2 AFTER 18:00 -> blocked
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: day2Outside, localState: null, eventMeta: exitEvent, nowMs: Date.parse('2027-01-31T18:15:00+10:00') }))
      .toMatchObject({ allowed: false, reasonCode: 're_entry_cutoff_passed' })

    // Cooldown mode: 2 min later blocked, 16 min later allowed
    const cooldownEvent = { timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15 }
    const scannedAt = Date.parse('2027-01-30T13:00:00+10:00')
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: insideDay1, localState: null, eventMeta: cooldownEvent, nowMs: scannedAt + 2 * 60_000 }))
      .toMatchObject({ allowed: false, reasonCode: 'cooldown_active', details: { elapsed_minutes: 2, remaining_minutes: 13 } })
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: insideDay1, localState: null, eventMeta: cooldownEvent, nowMs: scannedAt + 16 * 60_000 }))
      .toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
  })

  it('keeps overnight events (20:00–02:00) on the same service day past midnight without resetting passback, exit, cooldown, or 01:00 cutoff', () => {
    const overnightEvent = {
      timezone: 'Pacific/Guam',
      starts_at: '2027-01-30T20:00:00+10:00',
      ends_at: '2027-01-31T02:00:00+10:00',
      re_entry_mode: 'exit_scan',
      re_entry_cutoff_time: '01:00',
    }
    const at2355 = Date.parse('2027-01-30T23:55:00+10:00')
    const at0005 = Date.parse('2027-01-31T00:05:00+10:00')
    const at0115 = Date.parse('2027-01-31T01:15:00+10:00')

    expect(serviceDayString(at2355, overnightEvent)).toBe('2027-01-30')
    expect(serviceDayString(at0005, overnightEvent)).toBe('2027-01-30')

    const inside = {
      state: 'admitted', occupancy_state: 'inside', occupancy_day: '2027-01-30',
      last_entry_at: '2027-01-30T23:55:00+10:00', last_entry_gate: 'Main Gate', re_entry_count: 0,
    }
    // 00:05 is still the same service day -> anti-passback holds and exit scan succeeds!
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: inside, localState: null, eventMeta: overnightEvent, nowMs: at0005 }))
      .toMatchObject({ allowed: false, reasonCode: 'already_inside' })
    expect(evaluateLocalReEntry({ kind: 'exit', manifestTicket: inside, localState: null, eventMeta: overnightEvent, nowMs: at0005 }))
      .toMatchObject({ allowed: true })

    // Re-entering at 00:10 is before 01:00 cutoff; at 01:15 is after 01:00 cutoff
    const outside = { ...inside, occupancy_state: 'outside' }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outside, localState: null, eventMeta: overnightEvent, nowMs: Date.parse('2027-01-31T00:10:00+10:00') }))
      .toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outside, localState: null, eventMeta: overnightEvent, nowMs: at0115 }))
      .toMatchObject({ allowed: false, reasonCode: 're_entry_cutoff_passed' })

    // Cooldown across midnight: 23:55 entry + 15 min cooldown still blocks at 00:05
    const overnightCooldown = { ...overnightEvent, re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_cutoff_time: null }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: inside, localState: null, eventMeta: overnightCooldown, nowMs: at0005 }))
      .toMatchObject({ allowed: false, reasonCode: 'cooldown_active' })
  })

  it('matches server rules for events running past 05:00, missing ends_at, and after-event cutoff comparisons', () => {
    // 22:00–07:00 with cutoff 06:00 -> cutoff lands at Jan 31 06:00 (not Jan 30 06:00)
    const pastFiveEvent = {
      timezone: 'Pacific/Guam',
      starts_at: '2027-01-30T22:00:00+10:00',
      ends_at: '2027-01-31T07:00:00+10:00',
      re_entry_mode: 'exit_scan',
      re_entry_cutoff_time: '06:00',
    }
    const outsideSameNight = {
      state: 'admitted', occupancy_state: 'outside', occupancy_day: '2027-01-30',
      last_entry_at: '2027-01-30T22:15:00+10:00', last_entry_gate: 'Main Gate', re_entry_count: 0,
    }
    expect(cutoffTimestampMs('2027-01-30', pastFiveEvent)).toBe(Date.parse('2027-01-31T06:00:00+10:00'))
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outsideSameNight, localState: null, eventMeta: pastFiveEvent, nowMs: Date.parse('2027-01-30T23:30:00+10:00') }))
      .toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outsideSameNight, localState: null, eventMeta: pastFiveEvent, nowMs: Date.parse('2027-01-31T05:50:00+10:00') }))
      .toMatchObject({ allowed: true, isReEntry: true, reEntryNumber: 1 })
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: outsideSameNight, localState: null, eventMeta: pastFiveEvent, nowMs: Date.parse('2027-01-31T06:15:00+10:00') }))
      .toMatchObject({ allowed: false, reasonCode: 're_entry_cutoff_passed' })

    // 23:30–06:00 with cutoff 05:30
    const raveEvent = { ...pastFiveEvent, starts_at: '2027-01-30T23:30:00+10:00', ends_at: '2027-01-31T06:00:00+10:00', re_entry_cutoff_time: '05:30' }
    expect(cutoffTimestampMs('2027-01-30', raveEvent)).toBe(Date.parse('2027-01-31T05:30:00+10:00'))

    // 23:00 start with NO ends_at -> treated as start + 24h; at 05:30 still same service day & inside
    const noEndEvent = {
      timezone: 'Pacific/Guam',
      starts_at: '2027-01-30T23:00:00+10:00',
      ends_at: null,
      re_entry_mode: 'exit_scan',
    }
    const at0530 = Date.parse('2027-01-31T05:30:00+10:00')
    expect(serviceDayString(at0530, noEndEvent)).toBe('2027-01-30')
    const insideNoEnd = { ...outsideSameNight, occupancy_state: 'inside', last_entry_at: '2027-01-30T23:15:00+10:00' }
    expect(evaluateLocalReEntry({ kind: 'admit', manifestTicket: insideNoEnd, localState: null, eventMeta: noEndEvent, nowMs: at0530 }))
      .toMatchObject({ allowed: false, reasonCode: 'already_inside' })
    expect(evaluateLocalReEntry({ kind: 'exit', manifestTicket: insideNoEnd, localState: null, eventMeta: noEndEvent, nowMs: at0530 }))
      .toMatchObject({ allowed: true })

    // 04:00 start with NO ends_at stays on Jan 30 at 05:30
    const earlyNoEnd = { timezone: 'Pacific/Guam', starts_at: '2027-01-30T04:00:00+10:00', ends_at: null, re_entry_mode: 'exit_scan' }
    expect(serviceDayString(Date.parse('2027-01-30T05:30:00+10:00'), earlyNoEnd)).toBe('2027-01-30')

    // After-event cutoff parity: 18:00–23:00 cutoff 21:00 -> at 04:30 (in grace window) is past Jan 30 21:00; at Jan 31 14:00 (new service day) is before Jan 31 21:00
    const eveningEvent = { timezone: 'Pacific/Guam', starts_at: '2027-01-30T18:00:00+10:00', ends_at: '2027-01-30T23:00:00+10:00', re_entry_mode: 'exit_scan', re_entry_cutoff_time: '21:00' }
    expect(isCutoffPassed(Date.parse('2027-01-31T04:30:00+10:00'), eveningEvent)).toBe(true)
    expect(isCutoffPassed(Date.parse('2027-01-31T14:00:00+10:00'), eveningEvent)).toBe(false)
  })

  it('formats Already inside with gate time and gate name in Guam time', () => {
    const fb = formatReEntryFeedback('already_inside', {
      prior_entry_at: '2027-01-30T18:42:00+10:00',
      prior_gate_name: 'Gate 1',
    }, 'Pacific/Guam')
    expect(fb.message).toContain('Already inside')
    expect(fb.message).toContain('6:42 PM')
    expect(fb.message).toContain('Gate 1')
    expect(fb.soundKind).toBe('already_inside')
  })
})

describe('ScannerPage re-entry UX', () => {
  let vibrate
  beforeEach(async () => {
    vi.clearAllMocks()
    window.localStorage.clear()
    await clearAllAdmissionData()
    await clearEventAdmissionData(eventId)
    vibrate = vi.fn()
    vi.stubGlobal('navigator', new Proxy(navigator, { get: (target, name) => name === 'vibrate' ? vibrate : Reflect.get(target, name) }))
  })
  afterEach(() => { vi.restoreAllMocks(); vi.unstubAllGlobals(); window.localStorage.clear() })

  it('hides the Entry/Exit toggle and Tickets inside tile when mode is Off (no extra taps or headcount noise)', async () => {
    await prepareOfflineReEntry({
      eventOverrides: { re_entry_mode: 'off' },
      tickets: [{ ticket_id: 1, state: 'valid', attendee_name: 'Avery Lindqvist', ticket_type: 'General', credential_hash: await sha256Hex('off-1') }],
    })
    expect(screen.queryByTestId('re-entry-mode-toggle')).not.toBeInTheDocument()
    expect(screen.queryByTestId('scanner-live-headcount')).not.toBeInTheDocument()
    expect(screen.getByTestId('scanner-pending-count')).not.toHaveClass('tabular-nums')
  })

  it('shows big Entry/Exit switch in exit_scan mode, distinct Already inside sound/vibrate, Exit scan, and Re-entry', async () => {
    const tones = installAudio()
    const today = serviceDayString(Date.now(), { timezone: 'Pacific/Guam' })
    await prepareOfflineReEntry({
      eventOverrides: { re_entry_mode: 'exit_scan', re_entry_max_count: 2 },
      tickets: [
        {
          ticket_id: 101, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
          attendee_name: 'Avery Lindqvist', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-101'),
        },
        {
          ticket_id: 102, state: 'admitted', occupancy_state: 'inside', occupancy_day: today,
          last_entry_at: new Date(Date.now() - 5 * 60_000).toISOString(), last_entry_gate: 'Gate 1', re_entry_count: 0,
          attendee_name: 'Bram Okafor', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-102'),
        },
      ],
    })

    const toggle = screen.getByTestId('re-entry-mode-toggle')
    const entryBtn = within(toggle).getByRole('button', { name: 'ENTRY' })
    const exitBtn = within(toggle).getByRole('button', { name: 'EXIT' })
    expect(entryBtn).toHaveAttribute('aria-pressed', 'true')
    expect(exitBtn).toHaveAttribute('aria-pressed', 'false')

    const user = userEvent.setup()
    // 1. Scan already-inside ticket at ENTRY -> anti-passback warning + distinct 3-pulse sound & vibration
    await enterCode(user, 'qr-102', 'Check in ticket')
    const warningOverlay = await screen.findByTestId('scan-result-overlay')
    expect(warningOverlay).toHaveAttribute('data-result', 'warning')
    expect(warningOverlay).toHaveTextContent('Already inside')
    expect(warningOverlay).toHaveTextContent('Gate 1')
    expect(vibrate).toHaveBeenCalledWith([120, 50, 120, 50, 180])
    expect(tones.filter(t => t.type === 'triangle').length).toBe(3)

    // Dismiss overlay
    await waitFor(() => expect(warningOverlay).toHaveAttribute('data-armed', 'true'))
    await user.click(screen.getByRole('button', { name: /Dismiss scan result/ }))

    // 2. Switch to EXIT mode -> EXIT MODE badge + Scan exit button
    await user.click(exitBtn)
    expect(exitBtn).toHaveAttribute('aria-pressed', 'true')
    const exitBadge = screen.getByText('EXIT MODE')
    expect(exitBadge).toBeInTheDocument()
    // When the camera is stopped, keep the EXIT MODE badge in flow on phones (sm:absolute only) so it never overlaps the prompt.
    expect(exitBadge.className.split(/\s+/)).not.toContain('absolute')
    expect(exitBadge.className.split(/\s+/)).toContain('sm:absolute')

    // Scan ticket 101 (not inside) at EXIT -> Not inside warning
    await enterCode(user, 'qr-101', 'Scan exit')
    const notInsideOverlay = await screen.findByTestId('scan-result-overlay')
    expect(notInsideOverlay).toHaveTextContent('Not inside')
    await waitFor(() => expect(notInsideOverlay).toHaveAttribute('data-armed', 'true'))
    await user.click(screen.getByRole('button', { name: /Dismiss scan result/ }))

    // Scan ticket 102 (inside) at EXIT -> sky-blue Exited overlay + exit vibration
    await enterCode(user, 'qr-102', 'Scan exit')
    const exitOverlay = await screen.findByTestId('scan-result-overlay')
    expect(exitOverlay).toHaveAttribute('data-result', 'exit_success')
    expect(exitOverlay).toHaveTextContent('Exited')
    expect(vibrate).toHaveBeenCalledWith([50, 40, 50])
  })

  it('shows live headcount formatted cleanly (including 9,999), per-day pills, and lead override for scanner leads', async () => {
    const today = serviceDayString(Date.now(), { timezone: 'Pacific/Guam' })
    const manifest = await signedManifest(eventId, [{
      ticket_id: 201, state: 'admitted', occupancy_state: 'inside',
      attendee_name: 'Aleksandra Wiśniewska-Kowalczyk', ticket_type: '2-Day Pass',
      credential_hash: await sha256Hex('qr-201'),
    }], {
      schema_version: 2,
      event: { id: eventId, title: 'Copa 2027', timezone: 'Pacific/Guam', re_entry_mode: 'exit_scan' },
    })

    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Copa 2027', re_entry_mode: 'exit_scan' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: manifest })
      return Promise.resolve({
        data: {
          event: { id: eventId, title: 'Copa 2027', re_entry_mode: 'exit_scan' },
          counts: {
            admitted: 9999, remaining: 1, conflicts: 1, rejected: 0, live_headcount: 9999,
            headcount_by_day: [
              { day: '2026-01-30', label: 'Jan 30, 2026', entries: 4200, headcount: 4200 },
              { day: today, label: 'Today', entries: 9999, headcount: 9999 },
            ],
          },
          flagged_conflicts: [{
            id: 201, code: 'HP-T201', attendee_name: 'Aleksandra Wiśniewska-Kowalczyk',
            last_entry_gate: 'Gate 1', last_entry_at: '2027-01-30T18:42:00+10:00',
          }],
          permissions: { can_override: true, can_reverse: false },
          recent_actions: [],
        },
      })
    })
    apiClient.post.mockImplementation(url => {
      if (url.endsWith('/override')) {
        return Promise.resolve({
          data: {
            action: { action_uuid: 'ov-1', kind: 'override', reason_code: 'lead_override_cleared' },
            ticket: { id: 201, code: 'HP-T201', attendee_name: 'Aleksandra Wiśniewska-Kowalczyk', occupancy_state: 'outside' },
            summary: { admitted: 9999, remaining: 1, conflicts: 1, rejected: 0, live_headcount: 9998 },
          },
        })
      }
      return Promise.resolve({ data: device })
    })

    render(<ScannerPage />)
    expect(await screen.findByTestId('scanner-live-headcount')).toHaveTextContent('9,999')
    expect(screen.getByText(/Jan 30, 2026: 4,200 entered/)).toBeInTheDocument()
    expect(screen.getByText(/Today: 9,999 tickets inside/)).toBeInTheDocument()
    expect(screen.getByText(/Flagged offline conflicts \(1\)/)).toBeInTheDocument()

    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Lead override' }))
    await user.type(screen.getByLabelText(/Reason for override/), 'Verified wristband at North Gate')
    await user.click(screen.getByRole('button', { name: 'Confirm override & Clear' }))

    await waitFor(() => expect(screen.getByTestId('scanner-live-headcount')).toHaveTextContent('9,998'))
    expect(apiClient.post).toHaveBeenCalledWith(
      `/organizer/events/${eventId}/admissions/override`,
      expect.objectContaining({ ticket_id: 201, override_action: 'clear', reason: 'Verified wristband at North Gate' }),
    )
  })

  it.each([
    ['requires a new photo ID check after a 422', false],
    ['uses the latest rule when the lead cancels and scans the same ticket again', true],
  ])('%s', async (_description, rescan) => {
    const today = serviceDayString(Date.now(), { timezone: 'Pacific/Guam' })
    const credentialHash = await sha256Hex('qr-301')
    const initial = { min_age: 18, rule_version: 1, credential_hash: credentialHash, service_day: today }
    const refreshed = { ...initial, min_age: 21, rule_version: 2 }
    const overrideAttempts = []
    let scanScope = initial
    const manifest = await signedManifest(eventId, [{
      ticket_id: 301, state: 'admitted', occupancy_state: 'inside', occupancy_day: today,
      last_entry_at: new Date(Date.now() - 2 * 60_000).toISOString(), last_entry_gate: 'Gate 1', re_entry_count: 0,
      attendee_name: 'Nadia Benavente', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-301'),
    }], {
      schema_version: 2,
      event: { id: eventId, title: 'Copa Cooldown', timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15 },
    })
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/events') return Promise.resolve({ data: { events: [{ id: eventId, status: 'published', title: 'Copa Cooldown', re_entry_mode: 'cooldown' }] } })
      if (url.endsWith('/manifest')) return Promise.resolve({ data: manifest })
      return Promise.resolve({
        data: {
          event: { id: eventId, title: 'Copa Cooldown', timezone: 'Pacific/Guam', re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15 },
          counts: { admitted: 42, remaining: 58, conflicts: 0, rejected: 0, live_headcount: 42, headcount_by_day: [{ day: today, label: 'Today', headcount: 42 }] },
          flagged_conflicts: [],
          permissions: { can_override: true, can_reverse: false },
          recent_actions: [],
        },
      })
    })
    apiClient.post.mockImplementation((url, payload) => {
      if (url.endsWith('/scan')) {
        return Promise.resolve({
          data: {
            status: 'rejected',
            reason_code: 'already_inside',
            details: { prior_entry_at: new Date(Date.now() - 2 * 60_000).toISOString(), prior_gate_name: 'Gate 1' },
            ticket: { ticket_id: 301, code: 'HP-T301', attendee_name: 'Nadia Benavente', ticket_type: 'Spectator', id_check_scope: scanScope },
          },
        })
      }
      if (url.endsWith('/admissions/override')) {
        overrideAttempts.push(payload)
        if (overrideAttempts.length === 1) {
          return Promise.reject({ response: { status: 422, data: {
            reason_code: 'verification_required', error: 'Check photo ID before admitting.', id_check_scope: refreshed,
          } } })
        }
        return Promise.resolve({ data: { ticket: { id: 301 }, summary: { live_headcount: 42 } } })
      }
      return Promise.resolve({ data: device })
    })

    render(<ScannerPage />)
    const tile = await screen.findByTestId('scanner-live-headcount')
    expect(tile).toHaveTextContent('42')
    expect(tile.parentElement).toHaveTextContent('Entered')
    expect(tile.parentElement).not.toHaveTextContent('Tickets inside')

    const user = userEvent.setup()
    await enterCode(user, 'qr-301', 'Check in ticket')
    const overlay = await screen.findByTestId('scan-result-overlay')
    await waitFor(() => expect(overlay).toHaveAttribute('data-armed', 'true'))
    await user.click(within(overlay).getByRole('button', { name: /Dismiss scan result/ }))
    await user.click(screen.getByRole('button', { name: /Lead override/i }))
    expect(screen.getByRole('radio', { name: /Admit \(re-entry\)/ })).toBeChecked()
    await user.type(screen.getByLabelText(/Reason for override/), 'Guest ID checked at the gate')
    const submit = screen.getByRole('button', { name: 'Confirm override & Admit' })
    await user.click(submit)
    expect(overrideAttempts).toHaveLength(0)
    const originalCheck = screen.getByRole('checkbox', { name: /Photo ID checked · 18\+/ })
    await user.click(originalCheck)
    expect(originalCheck).toBeChecked()
    await user.click(screen.getByRole('button', { name: 'Confirm override & Admit' }))
    expect(overrideAttempts).toHaveLength(1)
    const newCheck = await screen.findByRole('checkbox', { name: /Photo ID checked · 21\+/ })
    expect(newCheck).not.toBeChecked()
    expect(screen.getByLabelText(/Reason for override/)).toHaveValue('Guest ID checked at the gate')
    await user.click(submit)
    expect(overrideAttempts).toHaveLength(1)
    expect(overrideAttempts[0]).toMatchObject({ id_check_capable: true, id_check_outcome: 'ok', id_check: initial })
    if (rescan) {
      await user.click(screen.getByRole('button', { name: 'Cancel' }))
      scanScope = null
      await enterCode(user, 'qr-301', 'Check in ticket')
      const nextOverlay = await screen.findByTestId('scan-result-overlay')
      await waitFor(() => expect(nextOverlay).toHaveAttribute('data-armed', 'true'))
      await user.click(within(nextOverlay).getByRole('button', { name: /Dismiss scan result/ }))
      await user.click(screen.getByRole('button', { name: /Lead override/i }))
      expect(screen.queryByRole('checkbox', { name: /Photo ID checked/ })).not.toBeInTheDocument()
      await user.type(screen.getByLabelText(/Reason for override/), 'Event updated to all ages')
      await user.click(screen.getByRole('button', { name: 'Confirm override & Admit' }))
      expect(await screen.findByText('Lead override: admitted')).toBeInTheDocument()
      expect(overrideAttempts[1]).not.toHaveProperty('id_check')
      return
    }
    await user.click(newCheck)
    await user.click(submit)
    expect(await screen.findByText('Lead override: admitted')).toBeInTheDocument()
    expect(overrideAttempts[1]).toMatchObject({ id_check_capable: true, id_check_outcome: 'ok', id_check: refreshed })
    expect(overrideAttempts[1].action_uuid).not.toEqual(overrideAttempts[0].action_uuid)
  })

  it('allows offline re-entry after the winning cooldown expires instead of extending cooldown from a losing offline scan', async () => {
    const realNow = Date.now.bind(Date)
    const baseReal = realNow()
    const scanAt631 = Date.parse('2026-12-14T08:31:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => scanAt631 + (realNow() - baseReal))

    const losingDevice = {
      id: 56, name: 'Gate 2', identifier: 'cooldown-losing-dev', effective: true,
      authorization_expires_at: '2026-12-15T08:31:00.000Z',
    }
    const eventMeta = {
      id: eventId, title: 'Copa Cooldown', timezone: 'Pacific/Guam',
      re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3,
    }
    const ticket = {
      ticket_id: 309, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Maria Cruz', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-309'),
    }

    await saveDevice(eventId, losingDevice)
    await saveVerifiedManifest(await signedManifest(eventId, [ticket], {
      schema_version: 2,
      expires_at: '2026-12-15T08:31:00.000Z',
      event: eventMeta,
    }))

    // Losing offline scan on Gate 2 at 6:20 PM ChST (08:20Z); Gate 1 won at 6:15 PM ChST (08:15Z) with retry_after_at 6:30 PM (08:30Z).
    const losingAction = await queueAdmission({
      eventId, deviceId: losingDevice.id, manifestVersion: 1, ticket,
      credentialHash: ticket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:20:00.000Z'),
    })
    await applySyncResults(eventId, { ...losingDevice, last_sequence: losingAction.sequence }, [{
      action_uuid: losingAction.action_uuid,
      ticket_id: ticket.ticket_id,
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

    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    const user = userEvent.setup()
    await enterCode(user, 'qr-309', 'Check in ticket')
    const successOverlay = await screen.findByTestId('scan-result-overlay')
    expect(successOverlay).toHaveAttribute('data-result', 'success')
    expect(screen.getByText('Re-entered offline')).toBeInTheDocument()
  })

  it('honors winner_by_occurred_at over a pre-sync manifest at 6:31 PM and respects a genuinely newer post-sync manifest entry', async () => {
    const realNow = Date.now.bind(Date)
    const baseReal = realNow()
    let virtualBaseMs = Date.parse('2026-12-14T08:31:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => virtualBaseMs + (realNow() - baseReal))

    const winningDevice = {
      id: 57, name: 'Gate 2', identifier: 'cooldown-winning-dev', effective: true,
      authorization_expires_at: '2026-12-15T08:31:00.000Z',
    }
    const eventMeta = {
      id: eventId, title: 'Copa Cooldown Winner', timezone: 'Pacific/Guam',
      re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3,
    }
    const baseTicketA = {
      ticket_id: 310, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Elena Taitano', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-310'),
    }
    const baseTicketB = {
      ticket_id: 311, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Carlos Sablan', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-311'),
    }

    await saveDevice(eventId, winningDevice)
    await saveVerifiedManifest(await signedManifest(eventId, [baseTicketA, baseTicketB], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:10:00.000000Z',
      expires_at: '2026-12-15T08:31:00.000Z',
      event: eventMeta,
    }))

    // 1. Gate 2 scans both tickets offline at 6:15 PM ChST (08:15Z).
    const actionA = await queueAdmission({
      eventId, deviceId: winningDevice.id, manifestVersion: 1, ticket: baseTicketA,
      credentialHash: baseTicketA.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })
    const actionB = await queueAdmission({
      eventId, deviceId: winningDevice.id, manifestVersion: 1, ticket: baseTicketB,
      credentialHash: baseTicketB.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })

    // 2. Gate 1 syncs 6:20 PM (08:20Z) first; Gate 2 downloads manifest v2 BEFORE syncing its queued 6:15 PM scans.
    const preSyncTicketA = {
      ...baseTicketA, state: 'admitted', occupancy_state: 'inside', occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:20:00.000000Z', last_entry_gate: 'Gate 1', re_entry_count: 0,
    }
    const preSyncTicketB = {
      ...baseTicketB, state: 'admitted', occupancy_state: 'inside', occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:20:00.000000Z', last_entry_gate: 'Gate 1', re_entry_count: 0,
    }
    await saveVerifiedManifest(await signedManifest(eventId, [preSyncTicketA, preSyncTicketB], {
      version: 2,
      schema_version: 2,
      generated_at: '2026-12-14T08:22:00.000000Z',
      expires_at: '2026-12-15T08:31:00.000Z',
      event: eventMeta,
    }))

    // 3. Gate 2 syncs and receives winner_by_occurred_at (6:15 PM at Gate 2 beats Gate 1's 6:20 PM).
    await applySyncResults(eventId, { ...winningDevice, last_sequence: actionB.sequence, last_synced_at: '2026-12-14T08:23:00.000000Z' }, [
      {
        action_uuid: actionA.action_uuid, ticket_id: baseTicketA.ticket_id, kind: 'admit', source: 'offline',
        result: 'conflict', reason_code: 'cooldown_active',
        occurred_at: '2026-12-14T08:15:00.000Z', received_at: '2026-12-14T08:23:00.000000Z',
        details: {
          prior_entry_at: '2026-12-14T08:20:00.000000Z', prior_gate_name: 'Gate 1',
          cooldown_minutes: 15, elapsed_minutes: 0, remaining_minutes: 20,
          retry_after_at: '2026-12-14T08:35:00.000000Z', offline_conflict: true, winner_by_occurred_at: true,
        },
      },
      {
        action_uuid: actionB.action_uuid, ticket_id: baseTicketB.ticket_id, kind: 'admit', source: 'offline',
        result: 'conflict', reason_code: 'cooldown_active',
        occurred_at: '2026-12-14T08:15:00.000Z', received_at: '2026-12-14T08:23:00.000000Z',
        details: {
          prior_entry_at: '2026-12-14T08:20:00.000000Z', prior_gate_name: 'Gate 1',
          cooldown_minutes: 15, elapsed_minutes: 0, remaining_minutes: 20,
          retry_after_at: '2026-12-14T08:35:00.000000Z', offline_conflict: true, winner_by_occurred_at: true,
        },
      },
    ])

    // 4. At 6:31 PM (15-min cooldown from 6:15 PM ended at 6:30 PM), offline re-entry on manifest v2 is ALLOWED.
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    const user = userEvent.setup()
    const firstRender = render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(user, 'qr-310', 'Check in ticket')
    const successOverlay = await screen.findByTestId('scan-result-overlay')
    expect(successOverlay).toHaveAttribute('data-result', 'success')
    expect(screen.getByText('Re-entered offline')).toBeInTheDocument()
    firstRender.unmount()

    // 5. A genuinely newer post-sync manifest v3 arrives carrying a real later 6:40 PM (08:40Z) entry for ticket B.
    const postSyncTicketB = {
      ...preSyncTicketB,
      last_entry_at: '2026-12-14T08:40:00.000000Z',
      last_entry_gate: 'Gate 1',
      re_entry_count: 1,
    }
    await saveVerifiedManifest(await signedManifest(eventId, [preSyncTicketA, postSyncTicketB], {
      version: 3,
      schema_version: 2,
      generated_at: '2026-12-14T08:41:00.000000Z',
      expires_at: '2026-12-15T08:31:00.000Z',
      event: eventMeta,
    }))

    // At 6:45 PM (08:45Z), the newer post-sync 6:40 PM entry IS respected (blocked with 10 min wait).
    virtualBaseMs = Date.parse('2026-12-14T08:45:00.000Z')
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(user, 'qr-311', 'Check in ticket')
    const waitOverlay = await screen.findByTestId('scan-result-overlay')
    expect(waitOverlay).toHaveAttribute('data-result', 'warning')
    expect(waitOverlay).toHaveTextContent('Wait to re-enter')
    expect(within(waitOverlay).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Scanned 5 min ago — wait 10 min')
    expect(within(waitOverlay).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:40 PM')
  })

  it('respects a real 6:40 PM entry when a delayed 6:23 PM winner_by_occurred_at receipt is applied after saving the 6:41 PM manifest', async () => {
    const realNow = Date.now.bind(Date)
    const baseReal = realNow()
    const virtualBaseMs = Date.parse('2026-12-14T08:45:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => virtualBaseMs + (realNow() - baseReal))

    const winningDevice = {
      id: 58, name: 'Gate 2', identifier: 'cooldown-delayed-receipt-dev', effective: true,
      authorization_expires_at: '2026-12-15T08:45:00.000Z',
    }
    const eventMeta = {
      id: eventId, title: 'Copa Delayed Receipt', timezone: 'Pacific/Guam',
      re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 3,
    }
    const baseTicket = {
      ticket_id: 312, state: 'valid', occupancy_state: 'outside', occupancy_day: null, re_entry_count: 0,
      attendee_name: 'Carlos Sablan', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-312'),
    }

    await saveDevice(eventId, winningDevice)
    await saveVerifiedManifest(await signedManifest(eventId, [baseTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:10:00.000000Z',
      expires_at: '2026-12-15T08:45:00.000Z',
      event: eventMeta,
    }))

    // 1. Gate 2 scans offline at 6:15 PM ChST (08:15Z).
    const action = await queueAdmission({
      eventId, deviceId: winningDevice.id, manifestVersion: 1, ticket: baseTicket,
      credentialHash: baseTicket.credential_hash, source: 'offline', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:15:00.000Z'),
    })

    // 2. Newer signed manifest generated at 6:41 PM (08:41Z) with real 6:40 PM Gate 1 entry is saved FIRST.
    const newerTicket = {
      ...baseTicket, state: 'admitted', occupancy_state: 'inside', occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:40:00.000000Z', last_entry_gate: 'Gate 1', re_entry_count: 1,
    }
    await saveVerifiedManifest(await signedManifest(eventId, [newerTicket], {
      version: 3,
      schema_version: 2,
      generated_at: '2026-12-14T08:41:00.000000Z',
      expires_at: '2026-12-15T08:45:00.000Z',
      event: eventMeta,
    }))

    // 3. Delayed 6:23 PM winning receipt arrives and is applied AFTER the 6:41 PM manifest was saved.
    await applySyncResults(eventId, { ...winningDevice, last_sequence: action.sequence, last_synced_at: '2026-12-14T08:42:00.000000Z' }, [
      {
        action_uuid: action.action_uuid, ticket_id: baseTicket.ticket_id, kind: 'admit', source: 'offline',
        result: 'conflict', reason_code: 'cooldown_active',
        occurred_at: '2026-12-14T08:15:00.000Z', received_at: '2026-12-14T08:23:00.000000Z',
        details: {
          prior_entry_at: '2026-12-14T08:20:00.000000Z', prior_gate_name: 'Gate 1',
          cooldown_minutes: 15, elapsed_minutes: 0, remaining_minutes: 20,
          retry_after_at: '2026-12-14T08:35:00.000000Z', offline_conflict: true, winner_by_occurred_at: true,
        },
      },
    ])

    // 4. At 6:45 PM (08:45Z), the scanner MUST still block for 10 min based on the real 6:40 PM entry.
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    const user = userEvent.setup()
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(user, 'qr-312', 'Check in ticket')
    const waitOverlay = await screen.findByTestId('scan-result-overlay')
    expect(waitOverlay).toHaveAttribute('data-result', 'warning')
    expect(waitOverlay).toHaveTextContent('Wait to re-enter')
    expect(within(waitOverlay).getByTestId('scan-result-overlay-reason')).toHaveTextContent('Scanned 5 min ago — wait 10 min')
    expect(within(waitOverlay).getByTestId('scan-result-overlay-prior-time')).toHaveTextContent('Prior scan · 6:40 PM')
  })

  it('allows eligible offline re-entry after Undo and a fresh online admission confirmed re_entry_count 0 despite a stale manifest count', async () => {
    const realNow = Date.now.bind(Date)
    const baseReal = realNow()
    const virtualBaseMs = Date.parse('2026-12-14T08:46:00.000Z')
    vi.spyOn(Date, 'now').mockImplementation(() => virtualBaseMs + (realNow() - baseReal))

    const device = {
      id: 59, name: 'Gate 2', identifier: 'undo-reset-scanner-dev', effective: true,
      authorization_expires_at: '2026-12-15T08:46:00.000Z',
    }
    const eventMeta = {
      id: eventId, title: 'Copa Undo Reset', timezone: 'Pacific/Guam',
      re_entry_mode: 'cooldown', re_entry_cooldown_minutes: 15, re_entry_max_count: 1,
    }
    const staleManifestTicket = {
      ticket_id: 313, state: 'admitted', occupancy_state: 'inside', occupancy_day: '2026-12-14',
      last_entry_at: '2026-12-14T08:20:00.000000Z', last_entry_gate: 'Gate 1', re_entry_count: 1,
      attendee_name: 'Rosa Benavente', ticket_type: 'Spectator', credential_hash: await sha256Hex('qr-313'),
    }

    await saveDevice(eventId, device)
    await saveVerifiedManifest(await signedManifest(eventId, [staleManifestTicket], {
      version: 1,
      schema_version: 2,
      generated_at: '2026-12-14T08:21:00.000000Z',
      expires_at: '2026-12-15T08:46:00.000Z',
      event: eventMeta,
    }))

    // 1. After Undo on another device reset count to 0, a fresh 6:30 PM online admission is confirmed with re_entry_count: 0.
    const freshAction = await queueAdmission({
      eventId, deviceId: device.id, manifestVersion: 1, ticket: { ...staleManifestTicket, state: 'valid', occupancy_state: 'outside', re_entry_count: 0 },
      credentialHash: staleManifestTicket.credential_hash, source: 'online', reEntryMode: 'cooldown', eventMeta,
      scannedAt: Date.parse('2026-12-14T08:30:00.000Z'),
    })
    await applySyncResults(eventId, { ...device, last_sequence: freshAction.sequence, last_synced_at: '2026-12-14T08:30:01.000000Z' }, [
      {
        action_uuid: freshAction.action_uuid, ticket_id: staleManifestTicket.ticket_id, kind: 'admit', source: 'online',
        result: 'accepted', reason_code: 'admitted',
        occurred_at: '2026-12-14T08:30:00.000Z', received_at: '2026-12-14T08:30:01.000Z',
        ticket: { occupancy_state: 'inside', occupancy_day: '2026-12-14', re_entry_count: 0 },
      },
    ])

    // 2. At 6:46 PM (cooldown elapsed), offline re-entry #1 MUST be allowed and queued.
    window.localStorage.setItem('hafapass_scanner_event_id', String(eventId))
    const user = userEvent.setup()
    render(<ScannerPage offlineOnly />)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Start camera' })).toBeEnabled())

    await enterCode(user, 'qr-313', 'Check in ticket')
    const successOverlay = await screen.findByTestId('scan-result-overlay')
    expect(successOverlay).toHaveAttribute('data-result', 'success')
    expect(screen.getByText('Re-entered offline')).toBeInTheDocument()
  })
})

describe('ReEntrySettings & AttendanceReport re-entry views', () => {
  it('renders plain-language re-entry options, event timezone cutoff help, and live mid-event Off warning', async () => {
    const user = userEvent.setup()
    let form = { re_entry_mode: 'off', re_entry_max_count: '', re_entry_cutoff_time: '', re_entry_cooldown_minutes: '' }
    const updateField = vi.fn((k, v) => { form = { ...form, [k]: v } })
    const { rerender } = render(
      <ReEntrySettings form={form} updateField={updateField} timezone="America/New_York" savedMode="exit_scan" isLiveEvent />,
    )
    expect(screen.queryByLabelText(/Max re-entries/)).not.toBeInTheDocument()
    expect(screen.getByRole('alert')).toHaveTextContent(/switching re-entry to Off while this event is live/i)

    await user.click(screen.getByLabelText(/Cool-down/))
    expect(updateField).toHaveBeenCalledWith('re_entry_mode', 'cooldown')
    expect(updateField).toHaveBeenCalledWith('re_entry_cooldown_minutes', '15')

    rerender(
      <ReEntrySettings
        form={{ ...form, re_entry_mode: 'cooldown', re_entry_cooldown_minutes: '15' }}
        updateField={updateField}
        timezone="America/New_York"
        savedMode="exit_scan"
        isLiveEvent
      />,
    )
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.getByLabelText(/Cool-down minutes/)).toHaveValue(15)
    expect(screen.getByLabelText(/Max re-entries per ticket/)).toBeInTheDocument()
    expect(screen.getByLabelText(/Daily re-entry cutoff time/)).toHaveAttribute('type', 'time')
    expect(screen.getByText(/Event time zone \(America\/New_York\)/)).toBeInTheDocument()

    // Single-session 14:00-22:00 with cutoff 12:00 (no doors time) -> warns that cutoff falls after event ends
    rerender(
      <ReEntrySettings
        form={{ ...form, re_entry_mode: 'exit_scan', re_entry_cutoff_time: '12:00' }}
        updateField={updateField}
        timezone="Pacific/Guam"
        startsAt="2027-01-30T14:00"
        endsAt="2027-01-30T22:00"
      />,
    )
    expect(screen.getByRole('alert')).toHaveTextContent(/will not block re-entry/i)

    // Overnight 22:00-07:00 with cutoff 06:00 -> valid overnight cutoff, no warning
    rerender(
      <ReEntrySettings
        form={{ ...form, re_entry_mode: 'exit_scan', re_entry_cutoff_time: '06:00' }}
        updateField={updateField}
        timezone="Pacific/Guam"
        startsAt="2027-01-30T22:00"
        endsAt="2027-01-31T07:00"
      />,
    )
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('renders entries, exits, re-entries, peak headcount with time, and per-day table using event service day in AttendanceReport', () => {
    render(
      <AttendanceReport
        event={{
          timezone: 'Pacific/Guam',
          starts_at: '2027-01-30T22:00:00+10:00',
          ends_at: '2027-01-31T07:00:00+10:00',
        }}
        data={{
          total_active_tickets: 500,
          checked_in_count: 320,
          remaining_count: 180,
          check_in_rate: 64.0,
          timezone: 'Pacific/Guam',
          by_ticket_type: [],
          pace: [],
          re_entry: {
            mode: 'exit_scan',
            current_service_day: '2027-01-30',
            entries: 320,
            exits: 85,
            re_entries: 62,
            overrides: 2,
            current_headcount: 297,
            peak_headcount: 312,
            peak_headcount_label: '2:15 PM',
            by_day: [
              { day: '2027-01-30', label: 'Jan 30, 2027', entries: 320, exits: 85, re_entries: 62, overrides: 2, current_headcount: 297, peak_headcount: 312, peak_headcount_label: '2:15 PM' },
            ],
          },
        }}
      />,
    )
    expect(screen.getByRole('heading', { name: 'Re-entry & Tickets Inside' })).toBeInTheDocument()
    expect(screen.getByText(/Counts admitted tickets currently inside, not verified unique people/i)).toBeInTheDocument()
    expect(screen.getAllByText('312 · 2:15 PM').length).toBeGreaterThanOrEqual(1)
    expect(screen.getByRole('region', { name: 'Daily tickets inside and re-entry breakdown' })).toBeInTheDocument()
    expect(screen.getAllByText('297').length).toBeGreaterThanOrEqual(2)
  })
})
