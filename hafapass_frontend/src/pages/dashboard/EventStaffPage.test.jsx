import { act, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import EventStaffPage from './EventStaffPage'

vi.mock('../../api/client', async original => ({ ...(await original()), default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() } }))
vi.mock('../../components/EventWorkspace', () => ({ default: ({ children }) => <div>{children}</div> }))

const event = { id: 11, organization_id: 1, title: 'Night Market', permissions: { manage_staff: true } }
let staff
const show = () => render(<MemoryRouter initialEntries={['/dashboard/events/11/team']}>
  <Routes><Route path="/dashboard/events/:id/team" element={<EventStaffPage />} /></Routes>
</MemoryRouter>)

describe('EventStaffPage one-step invitations', () => {
  beforeEach(() => {
    vi.clearAllMocks(); window.localStorage.clear(); window.sessionStorage.clear()
    window.localStorage.setItem('hafapass_organization_id', '1')
    staff = { assignments: [], candidates: [], pending_invitations: [] }
    apiClient.get.mockImplementation(url => Promise.resolve({ data: url.endsWith('/staff_assignments') ? staff : event }))
  })

  afterEach(() => vi.useRealTimers())

  it('invites door staff by email with a described role and shows them as waiting', async () => {
    apiClient.post.mockResolvedValue({ data: { invitation: {
      membership_id: 5, email: 'door@example.com', role: 'scanner', invitation_status: 'pending',
      email_delivery: { status: 'queued', provider: 'resend' }, invitation_token: 'door-token',
    } } })
    show()
    await screen.findByRole('heading', { name: 'Invite door staff by email' })
    expect(screen.getByRole('radio', { name: /Door scanner.*Scans tickets at assigned events only/ })).toBeChecked()
    expect(screen.getByRole('radio', { name: /Box office.*Door sales and fixes/ })).toBeInTheDocument()
    expect(screen.queryByRole('radio', { name: /Manager/ })).not.toBeInTheDocument()

    await userEvent.type(screen.getByLabelText('Email'), 'door@example.com')
    await userEvent.click(screen.getByRole('button', { name: 'Send invitation' }))

    expect(apiClient.post).toHaveBeenCalledWith('/organizer/events/11/staff_assignments', { email: 'door@example.com', role: 'scanner' }, expect.anything())
    await screen.findByText(/They can work this event as Door scanner as soon as they accept/)
    const waiting = within(screen.getByRole('region', { name: 'Waiting to accept' }))
    expect(waiting.getByText('door@example.com')).toBeInTheDocument()
    expect(screen.getByLabelText('Invitation link').value).toContain('door-token')
  })

  it('assigns someone already on the team straight away', async () => {
    apiClient.post.mockResolvedValue({ data: { assignment: { id: 9, email: 'staff@example.com', role: 'box_office', status: 'active' } } })
    show()
    await screen.findByRole('heading', { name: 'Invite door staff by email' })
    await userEvent.type(screen.getByLabelText('Email'), 'staff@example.com')
    await userEvent.click(screen.getByRole('radio', { name: /Box office/ }))
    await userEvent.click(screen.getByRole('button', { name: 'Send invitation' }))
    await screen.findByText(/already on your team and can now work this event as Box office/)
    expect(screen.queryByLabelText('Invitation link')).not.toBeInTheDocument()
  })

  it('withdraws a pending invitation for this event', async () => {
    staff.pending_invitations = [{ membership_id: 5, email: 'door@example.com', role: 'scanner', invitation_status: 'expired' }]
    apiClient.delete.mockResolvedValue({})
    show()
    expect(await screen.findByText('Invite expired')).toBeInTheDocument()
    await userEvent.click(screen.getByRole('button', { name: 'Withdraw invitation for door@example.com' }))
    expect(apiClient.delete).toHaveBeenCalledWith('/organizer/events/11/staff_invitations/5', expect.anything())
    await screen.findByText(/removed from this event’s invitations/)
  })

  it('shows a calm access state to people who cannot manage staff', async () => {
    apiClient.get.mockResolvedValue({ data: { ...event, permissions: { scan: true } } })
    show()
    expect(await screen.findByText(/Ask your organization owner if you need it/)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Send invitation' })).not.toBeInTheDocument()
  })
  it('updates access as each expiry passes without reloading the staff list', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    const now = Date.now()
    staff.assignments = [1, 2].map(id => ({ id, email: `staff${id}@example.com`, role: 'scanner', status: 'active', expires_at: new Date(now + id * 60_000).toISOString() }))
    const view = show()
    await screen.findByText('staff1@example.com')
    expect(screen.getAllByText('Door scanner · Active')).toHaveLength(2)
    const requests = apiClient.get.mock.calls.length
    await act(async () => vi.advanceTimersByTime(60_001))
    expect(screen.getAllByText('Door scanner · Access ended')).toHaveLength(1)
    await act(async () => vi.advanceTimersByTime(60_000))
    expect(screen.getAllByText('Door scanner · Access ended')).toHaveLength(2)
    expect(screen.queryByText(/^Access until/)).not.toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledTimes(requests)
    view.unmount()
    expect(vi.getTimerCount()).toBe(0)
  })

  it('shows ended assignment access and the offline revocation window', async () => {
    staff.assignments = [{ id: 1, email: 'expired@example.com', role: 'scanner', status: 'active', expires_at: '2025-01-01T00:00:00Z' }]
    show()
    expect(await screen.findByText('Access ended Jan 1, 10:00 AM Guam time')).toBeInTheDocument()
    expect(screen.getByText('Door scanner · Access ended')).toBeInTheDocument()
    expect(screen.getByText(/Scanner phones that are offline keep working/)).toBeInTheDocument()
  })

  it('lets a scanner lead manage volunteer scanner links without exposing full event team controls', async () => {
    apiClient.get.mockImplementation(url => {
      if (url.endsWith('/scanner_invite_links')) {
        return Promise.resolve({
          data: {
            links: [],
            default_expires_at: '2027-01-30T10:00:00Z',
            max_expires_at: '2027-02-02T10:00:00Z',
          },
        })
      }
      return Promise.resolve({ data: { ...event, permissions: { scan: true, manage_scanner_invites: true } } })
    })
    show()
    expect(await screen.findByRole('heading', { name: 'Volunteer scanner link' })).toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: 'Invite door staff by email' })).not.toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: 'Current assignments' })).not.toBeInTheDocument()
  })

  it('disables refresh while creating a volunteer scanner link and ignores a late list refresh that resolves after link creation', async () => {
    let resolveCreate
    let resolveStaleRefreshLinks
    let linksGetCount = 0

    apiClient.get.mockImplementation(url => {
      if (url.endsWith('/scanner_invite_links')) {
        linksGetCount += 1
        if (linksGetCount === 1) {
          return Promise.resolve({
            data: { links: [], default_expires_at: '2027-01-30T10:00:00Z', max_expires_at: '2027-02-02T10:00:00Z' },
          })
        }
        return new Promise(resolve => { resolveStaleRefreshLinks = resolve })
      }
      if (url.endsWith('/staff_assignments')) return Promise.resolve({ data: staff })
      return Promise.resolve({ data: { ...event, permissions: { manage_staff: true, manage_scanner_invites: true } } })
    })

    apiClient.post.mockImplementation(() => new Promise(resolve => { resolveCreate = resolve }))

    show()
    await screen.findByRole('heading', { name: 'Volunteer scanner link' })

    const refreshButton = screen.getByRole('button', { name: 'Refresh saved staff' })
    expect(refreshButton).toBeEnabled()

    // Start creating a link; refresh button must become disabled while the write is in flight
    await userEvent.type(screen.getByLabelText('Label (optional)'), 'North Gate Link')
    await userEvent.click(screen.getByRole('button', { name: 'Create scanner link' }))
    expect(refreshButton).toBeDisabled()

    // Resolve creation; created link appears and refresh button re-enables
    await act(async () => {
      resolveCreate({
        data: {
          id: 99,
          label: 'North Gate Link',
          status: 'active',
          state: 'active',
          effective: true,
          max_uses: null,
          uses_count: 0,
          expires_at: '2027-01-30T10:00:00Z',
          join_url: 'https://hafapass.app/scanner-invites/join#token=fresh-link',
          volunteers: [],
        },
      })
    })

    expect((await screen.findAllByText('North Gate Link')).length).toBeGreaterThanOrEqual(1)
    expect(refreshButton).toBeEnabled()

    // Now simulate a refresh whose list response arrives AFTER a subsequent scanner-link creation
    await userEvent.click(refreshButton)
    expect(refreshButton).toBeDisabled()
    await act(async () => { await Promise.resolve() })
    expect(resolveStaleRefreshLinks).toBeTypeOf('function')

    // Even if a stale empty refresh resolves later, it must not overwrite a link created after it started
    let resolveSecondCreate
    apiClient.post.mockImplementationOnce(() => new Promise(resolve => { resolveSecondCreate = resolve }))
    await act(async () => {
      resolveStaleRefreshLinks({
        data: { links: [{ id: 99, label: 'North Gate Link', status: 'active', state: 'active', effective: true, max_uses: null, uses_count: 0, expires_at: '2027-01-30T10:00:00Z', volunteers: [] }] },
      })
    })
    expect(refreshButton).toBeEnabled()

    // Start a second link creation and verify refresh stays blocked until it settles
    await userEvent.type(screen.getByLabelText('Label (optional)'), 'South Gate Link')
    await userEvent.click(screen.getByRole('button', { name: 'Create scanner link' }))
    expect(refreshButton).toBeDisabled()
    await act(async () => {
      resolveSecondCreate({
        data: {
          id: 100,
          label: 'South Gate Link',
          status: 'active',
          state: 'active',
          effective: true,
          max_uses: null,
          uses_count: 0,
          expires_at: '2027-01-30T10:00:00Z',
          join_url: 'https://hafapass.app/scanner-invites/join#token=south-link',
          volunteers: [],
        },
      })
    })
    expect((await screen.findAllByText('South Gate Link')).length).toBeGreaterThanOrEqual(1)
    expect(screen.getAllByText('North Gate Link').length).toBeGreaterThanOrEqual(1)
    expect(refreshButton).toBeEnabled()
  })

})
