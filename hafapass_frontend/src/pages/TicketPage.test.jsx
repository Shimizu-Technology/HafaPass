import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { act, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import TicketPage from './TicketPage'
import api from '../api/client'

vi.mock('../api/client', async importOriginal => ({ ...(await importOriginal()), default: { get: vi.fn() } }))
const motionPreference = vi.hoisted(() => ({ reduced: false }))
vi.mock('../hooks/usePrefersReducedMotion', () => ({ default: () => motionPreference.reduced }))

vi.mock('../components/QRCode', () => ({ default: () => <div>Entry QR</div> }))
vi.mock('../components/SEO', () => ({ default: () => null }))

describe('ticket download recovery', () => {
  beforeEach(() => { vi.clearAllMocks(); motionPreference.reduced = false; window.sessionStorage.clear() })

  it('sends a transfer recipient to support for an event-change refund and suggests saving the PDF', async () => {
    api.get.mockResolvedValue({ data: {
      id: 4, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', wallet: {},
      event_change_refund_contact_support: true,
      event: { title: 'Moved Night', status: 'published', starts_at: '2026-11-21T07:00:00Z', timezone: 'Pacific/Guam' },
      ticket_type: { name: 'Admission' },
    } })
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)
    expect(await screen.findByText(/Because this ticket was transferred to you, HåfaPass support handles any refund/)).toBeVisible()
    expect(screen.getByRole('link', { name: 'Contact support' })).toBeInTheDocument()
    expect(screen.getByText('Venue signal can be weak. Download the PDF now so your QR opens without a connection.')).toBeVisible()
  })

  it('uses the public focal point for an approved ticket cover', async () => {
    api.get.mockResolvedValue({ data: {
      id: 3, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', wallet: {},
      event: { title: 'Rehearsal', status: 'published', starts_at: '2026-11-20T07:00:00Z', timezone: 'Pacific/Guam',
        cover_image_url: 'https://storage.invalid/uploads/cover.webp', image_asset_host: 'storage.invalid',
        page_customization: { focal_point: { x: 20, y: 80 } } },
      ticket_type: { name: 'Admission' },
    } })
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)
    expect(await screen.findByRole('img', { name: 'Rehearsal' })).toHaveStyle({ objectPosition: '20% 80%' })
  })

  it.each([404, 503])('orients a failed ticket load with a heading and alert (HTTP %s)', async status => {
    api.get.mockRejectedValue({ response: { status } })
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display?order=2']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)
    expect(await screen.findByRole('heading', { name: 'Ticket unavailable', level: 1 })).toBeVisible()
    expect(screen.getByRole('alert')).toHaveTextContent(status === 404 ? 'Ticket not found' : "We couldn't load this ticket.")
    expect(screen.queryByText('Entry QR')).not.toBeInTheDocument()
  })

  for (const reason of ['Ticket access is paused while its refund is pending', 'Payment dispute under review']) {
    it(`shows access paused rather than valid for an issued ticket: ${reason}`, async () => {
      api.get.mockResolvedValue({ data: {
        id: 3, status: 'issued', admission_allowed: false, admission_block_reason: reason, scan_credential: null,
        event: { title: 'Paused ticket', status: 'published', starts_at: '2026-11-20T07:00:00Z', timezone: 'Pacific/Guam' },
        ticket_type: { name: 'Admission' },
      } })
      render(<MemoryRouter initialEntries={['/tickets/synthetic-display?order=2']}><Routes>
        <Route path="/tickets/:credential" element={<TicketPage />} />
      </Routes></MemoryRouter>)
      expect(await screen.findByText('Access paused')).toBeInTheDocument()
      expect(screen.queryByText('Valid', { exact: true })).not.toBeInTheDocument()
      expect(screen.getAllByText(reason, { exact: false })[0]).toBeInTheDocument()
      expect(screen.queryByText('Entry QR')).not.toBeInTheDocument()
      expect(screen.queryByRole('button', { name: 'Download PDF' })).not.toBeInTheDocument()
    })
  }

  it('explains unsupported PDF text from the blob response and keeps the browser ticket usable', async () => {
    const ticket = {
      id: 3, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', wallet: {},
      event: { title: '日本語 rehearsal', status: 'published', starts_at: '2026-11-20T07:00:00Z', timezone: 'Pacific/Guam', venue_name: 'QA Venue' },
      ticket_type: { name: 'Admission' },
    }
    api.get.mockImplementation(url => url.endsWith('/download')
      ? Promise.reject({ response: { status: 422, data: { text: async () => JSON.stringify({ error_code: 'unsupported_pdf_text' }) } } })
      : Promise.resolve({ data: ticket }))
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display?order=2']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)
    const download = await screen.findByRole('button', { name: 'Download PDF' })
    // Door credentials must be visible immediately rather than waiting for an animation.
    const qr = screen.getByText('Entry QR')
    expect(qr).toBeVisible()
    for (let node = qr; node; node = node.parentElement) {
      expect(getComputedStyle(node).opacity || '1').toBe('1')
    }
    await userEvent.setup().click(download)
    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Use this browser ticket or contact the organizer')
    expect(alert).not.toHaveTextContent('Check your connection')
    expect(screen.getByText('Entry QR')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Download PDF' })).toBeEnabled()
  })

  it('keeps the usable ticket visible and allows retry after a lost PDF response', async () => {
    const ticket = {
      id: 3, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', wallet: {},
      event: { title: 'Rehearsal', status: 'published', starts_at: '2026-11-20T07:00:00Z', timezone: 'Pacific/Guam', venue_name: 'QA Venue' },
      ticket_type: { name: 'Admission' },
    }
    api.get.mockImplementation(url => url.endsWith('/download')
      ? Promise.reject(new Error('connection lost')) : Promise.resolve({ data: ticket }))
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display?order=2']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)
    const user = userEvent.setup()
    const download = await screen.findByRole('button', { name: 'Download PDF' })
    await user.click(download)
    expect(await screen.findByRole('alert')).toHaveTextContent('Your ticket is still available here')
    expect(screen.getByText('Entry QR')).toBeInTheDocument()
    expect(download).toBeEnabled()
    await user.click(download)
    expect(api.get.mock.calls.filter(([url]) => url.endsWith('/download'))).toHaveLength(2)
  })
})

it('keeps admission and expandable device instructions immediately usable with reduced motion', async () => {
  motionPreference.reduced = true
  const userAgent = vi.spyOn(navigator, 'userAgent', 'get').mockReturnValue('Synthetic Android device')
  api.get.mockResolvedValue({ data: { id: 3, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', wallet: {}, event: { title: 'Reduced-motion rehearsal', status: 'published', starts_at: '2099-10-20T07:00:00Z', timezone: 'Pacific/Guam' }, ticket_type: { name: 'Admission' } } })
  try {
    render(<MemoryRouter initialEntries={['/tickets/synthetic-display?order=2']}><Routes><Route path="/tickets/:credential" element={<TicketPage />} /></Routes></MemoryRouter>)
    expect(await screen.findByText('Entry QR')).toBeVisible()
    expect(screen.getByRole('button', { name: 'Download PDF' })).toBeEnabled()
    const instructions = screen.getByRole('button', { name: 'Add to Home Screen' })
    await userEvent.click(instructions)
    expect(screen.getByText('Android instructions:')).toBeVisible()
    expect(instructions).toHaveAttribute('aria-expanded', 'true')
    expect(document.querySelector('.animate-pulse')).toBeNull()
    await userEvent.click(instructions)
    expect(instructions).toHaveAttribute('aria-expanded', 'false')
    expect(screen.getByText('Entry QR')).toBeVisible()
  } finally { userAgent.mockRestore(); motionPreference.reduced = false }
})

const usableTicket = { id: 3, status: 'issued', admission_allowed: true, scan_credential: 'synthetic-scan', event: { title: 'QA ticket', status: 'published', starts_at: '2030-01-01T08:00:00Z' }, ticket_type: { name: 'Admission' } }
const showTicket = () => render(<MemoryRouter initialEntries={['/tickets/display?order=2']}><Routes><Route path="/tickets/:credential" element={<TicketPage />} /></Routes></MemoryRouter>)
it('retries loading the same ticket and offers email order recovery', async () => {
  api.get.mockReset().mockRejectedValueOnce(new Error('offline')).mockResolvedValue({ data: usableTicket })
  showTicket()
  expect(await screen.findByRole('alert')).toHaveTextContent("We couldn't load this ticket.")
  expect(screen.getByRole('link', { name: 'Find my order' })).toHaveAttribute('href', '/orders/recover')
  await userEvent.click(screen.getByRole('button', { name: 'Try again' }))
  expect(await screen.findByText('Entry QR')).toBeInTheDocument()
  // The ticket loads twice; the order behind ?order= loads once alongside it, for the group switcher.
  await waitFor(() => expect(api.get.mock.calls.map(([url]) => url)).toEqual(['/tickets/display', '/orders/2', '/tickets/display']))
})
it.each([
  ['checked_in', 'This ticket has already been used.'],
  ['cancelled', 'This ticket is cancelled and cannot be used for entry.'],
  ['transferred', 'This ticket has been transferred and cannot be used by the previous holder.'],
])('shows actual %s entry state instead of account access instructions', async (status, message) => {
  api.get.mockReset().mockResolvedValue({ data: { ...usableTicket, status, admission_allowed: false, scan_credential: null } })
  showTicket()
  expect(await screen.findByText(message)).toBeInTheDocument()
  expect(screen.queryByText(/Open this ticket from your secure order confirmation/)).not.toBeInTheDocument()
})
it('retains authorization instructions only for an allowed ticket without a credential', async () => {
  api.get.mockReset().mockResolvedValue({ data: { ...usableTicket, scan_credential: null } })
  showTicket()
  expect(await screen.findByText(/Open this ticket from your secure order confirmation/)).toBeInTheDocument()
})
it('shares a ticket link with an explicit non-transfer note', async () => {
  api.get.mockReset().mockResolvedValue({ data: usableTicket })
  const share = vi.fn().mockResolvedValue(undefined)
  Object.defineProperty(navigator, 'share', { configurable: true, value: share })
  showTicket()
  await userEvent.click(await screen.findByRole('button', { name: 'Share ticket link' }))
  expect(share).toHaveBeenCalledWith(expect.objectContaining({ text: 'Ticket link for QA ticket. Sharing this link does not transfer the ticket.', url: window.location.href }))
  expect(screen.getByText('Sharing this link does not transfer the ticket.')).toBeInTheDocument()
  delete navigator.share
})

describe('screen wake lock for admission', () => {
  const original = Object.getOwnPropertyDescriptor(navigator, 'wakeLock')
  function mockWakeLock(request) {
    Object.defineProperty(navigator, 'wakeLock', { configurable: true, value: { request } })
  }
  afterEach(() => {
    if (original) Object.defineProperty(navigator, 'wakeLock', original)
    else delete navigator.wakeLock
    vi.restoreAllMocks()
  })

  it('holds the screen while the QR is shown, releases on hide, and reacquires on return', async () => {
    let visibility = 'visible'
    vi.spyOn(document, 'visibilityState', 'get').mockImplementation(() => visibility)
    const first = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const second = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const request = vi.fn().mockResolvedValueOnce(first).mockResolvedValueOnce(second)
    mockWakeLock(request)
    api.get.mockReset().mockResolvedValue({ data: usableTicket })
    const view = showTicket()
    await screen.findByText('Entry QR')
    await waitFor(() => expect(request).toHaveBeenCalledWith('screen'))
    visibility = 'hidden'
    act(() => document.dispatchEvent(new Event('visibilitychange')))
    expect(first.release).toHaveBeenCalledTimes(1)
    visibility = 'visible'
    act(() => document.dispatchEvent(new Event('visibilitychange')))
    await waitFor(() => expect(request).toHaveBeenCalledTimes(2))
    view.unmount()
    expect(second.release).toHaveBeenCalledTimes(1)
    act(() => document.dispatchEvent(new Event('visibilitychange')))
    expect(request).toHaveBeenCalledTimes(2)
  })

  it('retries an unexpected visible release once without a visibility change', async () => {
    vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible')
    const first = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const second = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const request = vi.fn().mockResolvedValueOnce(first).mockResolvedValueOnce(second)
    mockWakeLock(request)
    api.get.mockReset().mockResolvedValue({ data: usableTicket })
    const view = showTicket()
    await screen.findByText('Entry QR')
    await waitFor(() => expect(first.addEventListener).toHaveBeenCalled())
    vi.useFakeTimers()
    try {
      act(() => first.addEventListener.mock.calls[0][1]())
      await act(async () => vi.advanceTimersByTimeAsync(1000))
      expect(request).toHaveBeenCalledTimes(2)
      act(() => second.addEventListener.mock.calls[0][1]())
      await act(async () => vi.advanceTimersByTimeAsync(5000))
      expect(request).toHaveBeenCalledTimes(2)
      view.unmount()
    } finally { vi.useRealTimers() }
  })

  it('cancels an unexpected-release retry when the QR unmounts', async () => {
    vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible')
    const lock = { release: vi.fn().mockResolvedValue(), addEventListener: vi.fn() }
    const request = vi.fn().mockResolvedValue(lock)
    mockWakeLock(request)
    api.get.mockReset().mockResolvedValue({ data: usableTicket })
    const view = showTicket()
    await screen.findByText('Entry QR')
    await waitFor(() => expect(lock.addEventListener).toHaveBeenCalled())
    vi.useFakeTimers()
    try {
      act(() => lock.addEventListener.mock.calls[0][1]())
      view.unmount()
      await act(async () => vi.advanceTimersByTimeAsync(2000))
      expect(request).toHaveBeenCalledTimes(1)
    } finally { vi.useRealTimers() }
  })

  it('releases a pending lock that arrives after the QR unmounts', async () => {
    let resolve
    const request = vi.fn(() => new Promise(done => { resolve = done }))
    mockWakeLock(request)
    api.get.mockReset().mockResolvedValue({ data: usableTicket })
    const view = showTicket()
    await screen.findByText('Entry QR')
    view.unmount()
    const lock = { release: vi.fn().mockResolvedValue() }
    await act(async () => resolve(lock))
    expect(lock.release).toHaveBeenCalledTimes(1)
  })

  it('does not request a lock when the entry credential is hidden', async () => {
    const request = vi.fn()
    mockWakeLock(request)
    api.get.mockReset().mockResolvedValue({ data: { ...usableTicket, admission_allowed: false, scan_credential: null } })
    showTicket()
    await screen.findByText('Entry code unavailable')
    expect(request).not.toHaveBeenCalled()
  })

  it('silently tolerates a denied lock and leaves the QR usable', async () => {
    mockWakeLock(vi.fn().mockRejectedValue(new Error('Battery saver')))
    api.get.mockReset().mockResolvedValue({ data: usableTicket })
    showTicket()
    expect(await screen.findByText('Entry QR')).toBeVisible()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })
})

describe('multi-night pass tickets on TicketPage', () => {
  beforeEach(() => { vi.clearAllMocks(); window.sessionStorage.clear() })

  it('renders PassTicketCard with summary banner and never renders a scannable QR for a pass_parent ticket', async () => {
    api.get.mockResolvedValue({
      data: {
        id: 700,
        status: 'issued',
        admission_allowed: false,
        scan_credential: null,
        is_pass: true,
        pass_parent: true,
        pass_child: false,
        pass_nights_count: 2,
        event: { id: 1, title: 'FD Season Pass', slug: 'fd-season-pass', status: 'published', starts_at: '2099-11-21T08:00:00Z', timezone: 'Pacific/Guam' },
        ticket_type: { id: 9, name: 'All-Access Pass' },
        child_tickets: [
          {
            id: 701,
            parent_ticket_id: 700,
            status: 'issued',
            admission_allowed: true,
            display_credential: 'night-1-cred',
            ticket_url: '/tickets/night-1-cred',
            event: { id: 11, title: 'Opening Night', slug: 'opening-night', starts_at: '2099-11-21T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
          },
        ],
      },
    })

    render(<MemoryRouter initialEntries={['/tickets/parent-cred?order=88']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)

    expect(await screen.findByText("This is your Multi-Night Pass summary. Open an individual night's ticket below to scan at the door.")).toBeInTheDocument()
    expect(screen.getByRole('link', { name: /Open Door QR \/ Ticket/ })).toHaveAttribute('href', '/tickets/night-1-cred?order=88')
    expect(screen.queryByText('Entry QR')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Download PDF' })).not.toBeInTheDocument()
  })

  it('shows a Part of Pass pill above the scannable QR on a pass_child ticket', async () => {
    api.get.mockResolvedValue({
      data: {
        ...usableTicket,
        is_pass: true,
        pass_parent: false,
        pass_child: true,
        parent_ticket_id: 700,
        parent_pass: {
          ticket_type_name: 'All-Access Pass',
          event_title: 'FD Season Pass',
          event_slug: 'fd-season-pass',
          nights_count: 16,
        },
      },
    })

    showTicket()
    expect(await screen.findByText('Part of All-Access Pass')).toBeInTheDocument()
    expect(screen.getByText('Entry QR')).toBeVisible()
    expect(screen.getByRole('button', { name: 'Download PDF' })).toBeEnabled()
  })

  it('renders presenter-approved no-refund copy on standalone tickets and omits it when not covered', async () => {
    const noRefundText = 'Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.'
    api.get.mockResolvedValueOnce({
      data: {
        ...usableTicket,
        age_disclosure: {
          min_age: 21,
          badge: '21+ · photo ID required',
          no_refund_disclosed: true,
          no_refund_notice: noRefundText,
        },
      },
    })

    const { unmount } = showTicket()
    expect(await screen.findByTestId('age-disclosure-badge')).toHaveTextContent('21+ · photo ID required')
    expect(screen.getByTestId('ticket-age-no-refund-notice')).toHaveTextContent(noRefundText)
    unmount()

    api.get.mockResolvedValueOnce({
      data: {
        ...usableTicket,
        age_disclosure: {
          min_age: 21,
          badge: '21+ · photo ID required',
          no_refund_disclosed: false,
          no_refund_notice: null,
        },
      },
    })
    showTicket()
    expect(await screen.findByTestId('age-disclosure-badge')).toHaveTextContent('21+ · photo ID required')
    expect(screen.queryByTestId('ticket-age-no-refund-notice')).not.toBeInTheDocument()
  })

  it('renders per-night no-refund terms on a standalone pass parent when only some nights qualify', async () => {
    const noRefundText = 'Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.'
    api.get.mockResolvedValue({
      data: {
        id: 700,
        status: 'issued',
        admission_allowed: false,
        scan_credential: null,
        is_pass: true,
        pass_parent: true,
        pass_child: false,
        pass_nights_count: 2,
        event: { id: 1, title: 'FD Season Pass', slug: 'fd-season-pass', status: 'published', starts_at: '2099-11-21T08:00:00Z', timezone: 'Pacific/Guam' },
        ticket_type: { id: 9, name: 'All-Access Pass' },
        age_disclosure: {
          is_pass: true,
          total_nights_count: 2,
          restricted_nights_count: 2,
          all_nights_restricted: true,
          summary_badge: '21+ · photo ID required',
          no_refund_disclosed: false,
          no_refund_notice: null,
          entries: [
            {
              selling_ticket_type_id: 9,
              admission_event_id: 11,
              admission_event_title: 'Night 1: Tightened',
              min_age: 21,
              badge: '21+ · photo ID required',
              no_refund_disclosed: false,
              no_refund_notice: null,
            },
            {
              selling_ticket_type_id: 9,
              admission_event_id: 12,
              admission_event_title: 'Night 2: Original Covered',
              min_age: 21,
              badge: '21+ · photo ID required',
              no_refund_disclosed: true,
              no_refund_notice: noRefundText,
            },
          ],
        },
        child_tickets: [
          {
            id: 701,
            parent_ticket_id: 700,
            status: 'issued',
            admission_allowed: true,
            display_credential: 'night-1-cred',
            ticket_url: '/tickets/night-1-cred',
            age_disclosure: { min_age: 21, badge: '21+ · photo ID required', no_refund_disclosed: false, no_refund_notice: null },
            event: { id: 11, title: 'Night 1: Tightened', slug: 'night-1', starts_at: '2099-11-21T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
          },
          {
            id: 702,
            parent_ticket_id: 700,
            status: 'issued',
            admission_allowed: true,
            display_credential: 'night-2-cred',
            ticket_url: '/tickets/night-2-cred',
            age_disclosure: { min_age: 21, badge: '21+ · photo ID required', no_refund_disclosed: true, no_refund_notice: noRefundText },
            event: { id: 12, title: 'Night 2: Original Covered', slug: 'night-2', starts_at: '2099-11-22T08:00:00Z', timezone: 'Pacific/Guam', status: 'published' },
          },
        ],
      },
    })

    render(<MemoryRouter initialEntries={['/tickets/parent-cred?order=88']}><Routes>
      <Route path="/tickets/:credential" element={<TicketPage />} />
    </Routes></MemoryRouter>)

    await screen.findByTestId('pass-age-disclosure')
    expect(screen.queryByTestId('pass-age-no-refund-notice')).not.toBeInTheDocument()
    expect(screen.queryByTestId('pass-age-entry-no-refund-9-11')).not.toBeInTheDocument()
    expect(screen.getByTestId('pass-age-entry-no-refund-9-12')).toHaveTextContent(noRefundText)
  })
})
