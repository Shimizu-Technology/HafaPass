import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import SponsorsPage from './SponsorsPage'

vi.mock('../../api/client', async importOriginal => ({
  ...(await importOriginal()), default: { get: vi.fn(), request: vi.fn() },
}))

const directory = {
  linking_enabled: true,
  sponsors: [{ id: 3, name: 'Demo Sponsor' }],
  packages: [{ id: 5, sponsor_id: 3, name: 'Two-night package' }],
  events: [],
  series: [{ id: 6, name: 'Demo series' }],
}
const firstHold = { id: 7, name: 'Opening night block', event_name: 'Opening night', ticket_type_name: 'Admission' }
const path = '/organizer/sponsor_packages/5'
const line = {
  ...firstHold, event_id: 12, quantity: 4, guest_quantity: 2, released_quantity: 0, remaining_quantity: 2,
  issued_quantity: 0, net_issued_quantity: 0, returned_quantity: 0, can_manage_assignments: true,
  assignments: [{ id: 8, guest_name: 'Demo Guest', quantity: 2, redeemed: false }],
}

let detail
let clearAuth
beforeEach(() => {
  localStorage.setItem('hafapass_organization_id', '1')
  localStorage.setItem('hafapass_scanner_user_id', 'demo-operator')
  clearAuth = setAuthTokenGetter(() => Promise.resolve('synthetic-token'), {
    userId: 'demo-operator', sessionId: 'test-session', ready: true,
  })
  detail = {
    id: 5, name: 'Two-night package', sponsor_id: 3, event_series_id: 6, state: 'draft',
    claim_deadline_at: '2099-01-02T04:00:00Z', timezone: 'Pacific/Guam', eligible_holds: [firstHold],
    linking_enabled: true, accepts_assignments: false, cutoff: false, lines: [],
  }
  apiClient.get.mockReset().mockImplementation(async url => ({ data: url === path ? detail : directory }))
  apiClient.request.mockReset()
})
afterEach(() => {
  cleanup()
  clearAuth()
  localStorage.clear()
})

function mount(initialPath = '/dashboard/sponsors?package=5') {
  return render(<MemoryRouter initialEntries={[initialPath]}><SponsorsPage /></MemoryRouter>)
}

describe('Sponsors workspace', () => {
  it('links a series sponsor hold and enables opening only after the refreshed report includes it', async () => {
    const user = userEvent.setup()
    apiClient.request.mockImplementation(async () => {
      detail = { ...detail, eligible_holds: [], lines: [line] }
      return {}
    })
    mount()
    expect(await screen.findByRole('button', { name: 'Open package' })).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Add sponsor' })).toBeEnabled()
    expect(screen.getByRole('button', { name: 'Create package' })).toBeEnabled()
    expect(screen.queryByRole('region', { name: 'Sponsor packages unavailable' })).not.toBeInTheDocument()
    await user.selectOptions(screen.getByLabelText('Sponsor hold'), '7')
    await user.click(screen.getByRole('button', { name: 'Link hold' }))
    expect(apiClient.request).toHaveBeenCalledWith(expect.objectContaining({
      url: `${path}/lines`, method: 'post', organizationId: '1', data: { allocation_id: '7' },
    }))
    expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
    expect(screen.getByRole('button', { name: 'Open package' })).toBeEnabled()
  })

  it('shows an unavailable state and hides creation actions when navigated directly with linking off', async () => {
    apiClient.get.mockImplementation(async () => ({
      data: { linking_enabled: false, sponsors: [], packages: [], events: [], series: [] },
    }))
    mount('/dashboard/sponsors')
    const notice = await screen.findByRole('region', { name: 'Sponsor packages unavailable' })
    expect(within(notice).getByRole('heading', { name: 'Sponsor packages are currently unavailable' })).toBeVisible()
    expect(within(notice).getByText(/not enabled right now/i)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Create package' })).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Sponsor package')).not.toBeInTheDocument()
    expect(apiClient.request).not.toHaveBeenCalled()
  })

  it('hides creation actions while keeping existing packages manageable when linking is switched off', async () => {
    apiClient.get.mockImplementation(async url => ({
      data: url === path ? { ...detail, linking_enabled: false, eligible_holds: [], lines: [line] } : { ...directory, linking_enabled: false },
    }))
    mount()
    const notice = await screen.findByRole('region', { name: 'Sponsor packages unavailable' })
    expect(within(notice).getByText(/Existing packages remain available to manage below/i)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Create package' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Edit sponsor' })).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Sponsor hold')).not.toBeInTheDocument()
    expect(screen.getByLabelText('Sponsor package')).toBeVisible()
    expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
  })

  it('allows a cutoff reduction and points staff to the existing named redemption flow', async () => {
    const user = userEvent.setup()
    detail = { ...detail, state: 'closed', cutoff: true, eligible_holds: [], linking_enabled: false, lines: [line] }
    apiClient.request.mockImplementation(async () => {
      detail = { ...detail, lines: [{ ...line, guest_quantity: 1, released_quantity: 1,
        assignments: [{ ...line.assignments[0], quantity: 1 }] }] }
      return {}
    })
    mount()
    expect(await screen.findByText(/Reducing or cancelling an assignment releases/)).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Add guest assignment' })).not.toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Redeem from event guest list' })).toHaveAttribute(
      'href', '/dashboard/events/12/guest-list',
    )
    await user.click(screen.getByRole('button', { name: 'Edit assignment' }))
    const editor = screen.getByRole('button', { name: 'Save assignment' }).closest('form')
    const quantity = within(editor).getByRole('spinbutton', { name: 'Tickets' })
    expect(quantity).toHaveAttribute('max', '2')
    await user.clear(quantity)
    await user.type(quantity, '1')
    await user.click(within(editor).getByRole('button', { name: 'Save assignment' }))
    await waitFor(() => expect(apiClient.request).toHaveBeenCalledWith(expect.objectContaining({
      url: `${path}/lines/7/assignments/8`, method: 'patch', data: expect.objectContaining({ quantity: '1' }),
    })))
    expect(await screen.findByText('Demo Guest · 1 ticket')).toBeVisible()
  })
  describe('named comps', () => {
    const openLine = { ...line, guest_quantity: 0, remaining_quantity: 4, assignments: [] }

    function openPackage(overrides = {}) {
      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [openLine], ...overrides }
    }

    async function fillGuest(user, index, name, email, quantity) {
      const guest = screen.getByRole('group', { name: `Guest ${index}` })
      await user.type(within(guest).getByLabelText('Guest name'), name)
      await user.type(within(guest).getByLabelText('Guest email'), email)
      const tickets = within(guest).getByLabelText('Tickets')
      await user.clear(tickets)
      await user.type(tickets, quantity)
    }

    it('stays hidden when the API does not report comp issuance, as before an API deploy', async () => {
      openPackage()
      mount()
      expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
      expect(screen.queryByRole('button', { name: 'Issue named comps' })).not.toBeInTheDocument()

      cleanup()
      openPackage({ comp_issuance_enabled: false })
      mount()
      expect(await screen.findByRole('heading', { name: 'Opening night block' })).toBeVisible()
      expect(screen.queryByRole('button', { name: 'Issue named comps' })).not.toBeInTheDocument()
    })

    it('issues one request for several named guests with an idempotency key and reports the result', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      apiClient.request.mockImplementation(async () => {
        detail = { ...detail, lines: [{ ...openLine, issued_quantity: 3, net_issued_quantity: 3, remaining_quantity: 1 }] }
        return { data: { replayed: false, issued_order_count: 2, orders: [
          { id: 1, recipient_name: 'Ana Cruz', ticket_count: 2 }, { id: 2, recipient_name: 'Ben Reyes', ticket_count: 1 },
        ] } }
      })
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '2')
      await user.click(screen.getByRole('button', { name: 'Add another guest' }))
      await fillGuest(user, 2, 'Ben Reyes', 'ben@example.test', '1')
      expect(screen.getByText('3 of 4 unassigned tickets')).toBeVisible()
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))

      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      const [config] = apiClient.request.mock.calls[0]
      expect(config).toMatchObject({
        url: `${path}/comps`, method: 'post', organizationId: '1',
        data: { recipients: [
          { name: 'Ana Cruz', email: 'ana@example.test', lines: [{ allocation_id: 7, quantity: 2 }] },
          { name: 'Ben Reyes', email: 'ben@example.test', lines: [{ allocation_id: 7, quantity: 1 }] },
        ] },
      })
      expect(config.headers['Idempotency-Key']).toMatch(/^[0-9a-f-]{36}$/)
      expect(await screen.findByText(/Issued 3 comp tickets to Ana Cruz, Ben Reyes/)).toBeVisible()
    })

    const httpError = (status, data = {}) => ({ response: { status, data: { error: `Refused ${status}`, ...data } } })
    const success = { data: { replayed: false, issued_order_count: 1, orders: [{ id: 1, recipient_name: 'Ana Cruz', ticket_count: 1 }] } }

    async function submitAttempts(user, outcomes, between) {
      outcomes.forEach(outcome => {
        if (outcome === success) apiClient.request.mockResolvedValueOnce(outcome)
        else apiClient.request.mockRejectedValueOnce(outcome)
      })
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      for (const [index, outcome] of outcomes.entries()) {
        await user.click(screen.getByRole('button', { name: 'Issue comps' }))
        await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(index + 1))
        // A success closes the form; every refusal leaves it open for a retry.
        if (outcome === success) break
        await waitFor(() => expect(screen.getByRole('button', { name: 'Issue comps' })).toBeEnabled())
        await between?.(index)
      }
      return apiClient.request.mock.calls.map(([config]) => config.headers['Idempotency-Key'])
    }

    it('keeps the key through uncertain outcomes so a retry replays instead of issuing twice', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      const keys = await submitAttempts(user, [
        new Error('Network Error'), httpError(502), httpError(504), httpError(503), httpError(408), httpError(429),
        httpError(409, { recovery_required: true }), success,
      ])

      expect(new Set(keys).size).toBe(1)
      expect(await screen.findByText('Issued 1 comp ticket to Ana Cruz. Each guest will get an email.')).toBeVisible()
    })

    it('starts a new key after a definitive refusal or a fenced 409', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      const keys = await submitAttempts(user, [
        httpError(422), httpError(400), httpError(403), httpError(404), httpError(409, { recovery_required: false }), success,
      ])

      expect(new Set(keys).size).toBe(6)
    })

    it('starts a new key when the guest rows change after an uncertain outcome', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      const keys = await submitAttempts(user, [httpError(502), success], async index => {
        if (index === 0) await user.type(screen.getByLabelText('Guest name'), ' Jr.')
      })

      expect(keys[1]).not.toBe(keys[0])
      expect(apiClient.request.mock.calls[1][0].data.recipients[0].name).toBe('Ana Cruz Jr.')
    })

    it('keeps the same key and guests when the form is closed and reopened after a timeout', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      apiClient.request.mockRejectedValueOnce(httpError(504)).mockResolvedValueOnce(success)
      mount()
      const toggle = await screen.findByRole('button', { name: 'Issue named comps' })
      await user.click(toggle)
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      expect(await screen.findByRole('note')).toHaveTextContent(/may not have finished/)

      await user.click(toggle)
      expect(screen.queryByRole('button', { name: 'Issue comps' })).not.toBeInTheDocument()
      await user.click(toggle)

      expect(screen.getByRole('note')).toHaveTextContent(/same request is sent/)
      const guest = screen.getByRole('group', { name: 'Guest 1' })
      expect(within(guest).getByLabelText('Guest name')).toHaveValue('Ana Cruz')
      expect(within(guest).getByLabelText('Guest email')).toHaveValue('ana@example.test')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))

      const [first, second] = apiClient.request.mock.calls.map(([config]) => config)
      expect(second.headers['Idempotency-Key']).toBe(first.headers['Idempotency-Key'])
      expect(second.data).toEqual(first.data)
      expect(await screen.findByText(/Issued 1 comp ticket to Ana Cruz/)).toBeVisible()
      // A resolved attempt leaves nothing to restore.
      await user.click(screen.getByRole('button', { name: 'Issue named comps' }))
      expect(screen.queryByRole('note')).not.toBeInTheDocument()
      expect(screen.getByLabelText('Guest name')).toHaveValue('')
    })

    it('forgets a closed attempt after a definitive refusal or an edit', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      apiClient.request.mockRejectedValueOnce(httpError(502)).mockRejectedValueOnce(httpError(422))
      mount()
      const toggle = await screen.findByRole('button', { name: 'Issue named comps' })
      await user.click(toggle)
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      expect(await screen.findByRole('note')).toBeVisible()
      await user.type(screen.getByLabelText('Guest name'), ' Jr.')
      expect(screen.queryByRole('note')).not.toBeInTheDocument()

      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))
      expect(await screen.findByText('Refused 422')).toBeVisible()
      const [first, second] = apiClient.request.mock.calls.map(([config]) => config.headers['Idempotency-Key'])
      expect(second).not.toBe(first)
      await user.click(toggle)
      await user.click(toggle)
      expect(screen.queryByRole('note')).not.toBeInTheDocument()
      expect(screen.getByLabelText('Guest name')).toHaveValue('')
    })

    it.each([
      ['', 0], ['   ', 0], ['1e1', 10], ['04', 4], ['1.5', 0], ['-1', 0], ['0', 0], ['abc', 0],
    ])('counts %j tickets as %i', async (entry, expected) => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      apiClient.request.mockResolvedValue(success)
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      const tickets = screen.getByLabelText('Tickets')
      await user.clear(tickets)
      if (entry.trim()) await user.type(tickets, entry)
      expect(screen.getByText(`${expected} of 4 unassigned tickets`)).toBeVisible()
    })

    it('needs at least one ticket and sends quantities as base-10 numbers', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      apiClient.request.mockResolvedValueOnce(success)
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '0')
      expect(screen.getByRole('button', { name: 'Issue comps' })).toBeDisabled()
      const tickets = screen.getByLabelText('Tickets')
      await user.clear(tickets)
      await user.type(tickets, '04')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      expect(apiClient.request.mock.calls[0][0].data.recipients[0].lines).toEqual([{ allocation_id: 7, quantity: 4 }])
    })

    it('disables guest fields while a request is in flight (fieldset disabled)', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      let resolveRequest
      apiClient.request.mockImplementation(() => new Promise(resolve => { resolveRequest = resolve }))
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))

      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      expect(screen.getByLabelText('Guest name')).toBeDisabled()
      expect(screen.getByLabelText('Guest email')).toBeDisabled()
      expect(screen.getByLabelText('Tickets')).toBeDisabled()

      resolveRequest(success)
      expect(await screen.findByText(/Issued 1 comp ticket/)).toBeVisible()
    })

    it('preserves the idempotency key when setRows is called while busy', async () => {
      const user = userEvent.setup()
      openPackage({ comp_issuance_enabled: true })
      let resolveRequest
      apiClient.request
        .mockImplementationOnce(() => new Promise((_, reject) => { resolveRequest = reject }))
        .mockResolvedValueOnce(success)
      mount()
      await user.click(await screen.findByRole('button', { name: 'Issue named comps' }))
      await fillGuest(user, 1, 'Ana Cruz', 'ana@example.test', '1')
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))

      resolveRequest(new Error('timeout'))
      await waitFor(() => expect(screen.getByRole('button', { name: 'Issue comps' })).toBeEnabled())
      expect(screen.getByRole('note')).toHaveTextContent(/may not have finished/)

      const firstKey = apiClient.request.mock.calls[0][0].headers['Idempotency-Key']
      await user.click(screen.getByRole('button', { name: 'Issue comps' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))
      const secondKey = apiClient.request.mock.calls[1][0].headers['Idempotency-Key']
      expect(secondKey).toBe(firstKey)
    })
  })

  describe('comp correction UI', () => {
    const compLine = {
      ...line, guest_quantity: 0, remaining_quantity: 0, assignments: [],
      issued_quantity: 4, net_issued_quantity: 4, corrected_quantity: 0,
      issued_comp_tickets: [
        { id: 100, attendee_name: 'Ana Cruz', order_reference: 'ORD-001', correctable: true },
        { id: 101, attendee_name: 'Ben Reyes', order_reference: 'ORD-002', correctable: true },
      ],
    }

    function openWithComps(overrides = {}) {
      detail = {
        ...detail, state: 'open', accepts_assignments: true, eligible_holds: [],
        comp_issuance_enabled: true, comp_correction_enabled: true, lines: [compLine],
        ...overrides,
      }
    }

    it('shows issued comp tickets and allows correction', async () => {
      const user = userEvent.setup()
      openWithComps()
      apiClient.request.mockResolvedValueOnce({
        data: { replayed: false, correction_id: 1, old_ticket_id: 100,
          replacement_order: { id: 10, recipient_name: 'New Guest', ticket_count: 1, face_value_cents: 4000 } }
      })
      mount()
      expect(await screen.findByText('Ana Cruz · ORD-001')).toBeVisible()
      expect(screen.getByText('Ben Reyes · ORD-002')).toBeVisible()

      const correctButtons = screen.getAllByRole('button', { name: 'Correct' })
      await user.click(correctButtons[0])
      expect(screen.getByText(/Replace this comp/)).toBeVisible()

      await user.type(screen.getByLabelText('Replacement name'), 'New Guest')
      await user.type(screen.getByLabelText('Replacement email'), 'new@example.test')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))

      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      const [config] = apiClient.request.mock.calls[0]
      expect(config).toMatchObject({
        url: `${path}/comps/100/correct`, method: 'post',
        data: expect.objectContaining({ name: 'New Guest', email: 'new@example.test' }),
      })
      expect(config.headers['Idempotency-Key']).toMatch(/^[0-9a-f-]{36}$/)
    })

    const correctionSuccess = {
      data: { replayed: false, correction_id: 1, old_ticket_id: 100,
        replacement_order: { id: 10, recipient_name: 'New Guest', ticket_count: 1, face_value_cents: 4000 } }
    }
    const httpError = (status, data = {}) => ({ response: { status, data: { error: `Refused ${status}`, ...data } } })

    it('preserves the idempotency key after an uncertain error and clears it on edit', async () => {
      const user = userEvent.setup()
      openWithComps()
      apiClient.request
        .mockRejectedValueOnce(new Error('timeout'))
        .mockResolvedValueOnce(correctionSuccess)
      mount()
      await user.click((await screen.findAllByRole('button', { name: 'Correct' }))[0])
      await user.type(screen.getByLabelText('Replacement name'), 'New Guest')
      await user.type(screen.getByLabelText('Replacement email'), 'new@example.test')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))

      const firstKey = apiClient.request.mock.calls[0][0].headers['Idempotency-Key']
      await waitFor(() => expect(screen.getByRole('button', { name: 'Correct comp' })).toBeEnabled())

      // Retry sends the same key
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))
      expect(apiClient.request.mock.calls[1][0].headers['Idempotency-Key']).toBe(firstKey)
    })

    it('starts a new key when the recipient fields are edited after an uncertain error', async () => {
      const user = userEvent.setup()
      openWithComps()
      apiClient.request
        .mockRejectedValueOnce(httpError(502))
        .mockResolvedValueOnce(correctionSuccess)
      mount()
      await user.click((await screen.findAllByRole('button', { name: 'Correct' }))[0])
      await user.type(screen.getByLabelText('Replacement name'), 'Old Name')
      await user.type(screen.getByLabelText('Replacement email'), 'old@example.test')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      const firstKey = apiClient.request.mock.calls[0][0].headers['Idempotency-Key']

      await waitFor(() => expect(screen.getByRole('button', { name: 'Correct comp' })).toBeEnabled())
      await user.clear(screen.getByLabelText('Replacement name'))
      await user.type(screen.getByLabelText('Replacement name'), 'New Name')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))
      expect(apiClient.request.mock.calls[1][0].headers['Idempotency-Key']).not.toBe(firstKey)
    })

    it('disables correction fields while a request is in flight', async () => {
      const user = userEvent.setup()
      openWithComps()
      let resolveRequest
      apiClient.request.mockImplementation(() => new Promise(resolve => { resolveRequest = resolve }))
      mount()
      await user.click((await screen.findAllByRole('button', { name: 'Correct' }))[0])
      await user.type(screen.getByLabelText('Replacement name'), 'New Guest')
      await user.type(screen.getByLabelText('Replacement email'), 'new@example.test')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))

      expect(screen.getByLabelText('Replacement name')).toBeDisabled()
      expect(screen.getByLabelText('Replacement email')).toBeDisabled()

      resolveRequest(correctionSuccess)
    })

    it('hides Correct for ineligible tickets while showing it for eligible tickets', async () => {
      openWithComps({
        lines: [{
          ...compLine,
          issued_comp_tickets: [
            { id: 100, attendee_name: 'Ana Cruz', order_reference: 'ORD-001', correctable: true },
            { id: 101, attendee_name: 'Ben Reyes', order_reference: 'ORD-002', correctable: false },
          ],
        }],
      })
      mount()
      expect(await screen.findByText('Ana Cruz · ORD-001')).toBeVisible()
      expect(screen.getByText('Ben Reyes · ORD-002')).toBeVisible()
      expect(screen.getAllByRole('button', { name: 'Correct' })).toHaveLength(1)
    })

    it('gates new corrections on comp_correction_enabled independently of cutoff / comp_issuance_enabled', async () => {
      // After cutoff: comp_issuance_enabled is false, linking_enabled is false, but comp_correction_enabled is true
      openWithComps({ state: 'closed', cutoff: true, linking_enabled: false, comp_issuance_enabled: false, comp_correction_enabled: true })
      mount()
      expect(await screen.findByText('Ana Cruz · ORD-001')).toBeVisible()
      expect(screen.getAllByRole('button', { name: 'Correct' })).toHaveLength(2)

      // When comp_correction_enabled is false: new-correction controls are hidden
      cleanup()
      openWithComps({ comp_correction_enabled: false })
      mount()
      expect(await screen.findByText('Ana Cruz · ORD-001')).toBeVisible()
      expect(screen.queryByRole('button', { name: 'Correct' })).not.toBeInTheDocument()
    })

    it('keeps an unresolved correction reachable after package refresh removes the cancelled ticket', async () => {
      const user = userEvent.setup()
      openWithComps()
      const secondPkg = {
        ...detail, id: 9, name: 'Other package', lines: [],
      }
      apiClient.get.mockImplementation(async url => {
        if (url === path) return { data: detail }
        if (url === '/organizer/sponsor_packages/9') return { data: secondPkg }
        return {
          data: {
            ...directory,
            packages: [...directory.packages, { id: 9, sponsor_id: 3, name: 'Other package' }],
          },
        }
      })
      // First call commits on server (removing ticket 100 from refreshed list) but loses its response
      apiClient.request
        .mockImplementationOnce(async () => {
          detail = {
            ...detail,
            lines: [{
              ...compLine,
              corrected_quantity: 1,
              issued_comp_tickets: [
                { id: 101, attendee_name: 'Ben Reyes', order_reference: 'ORD-002', correctable: true },
                { id: 102, attendee_name: 'New Guest', order_reference: 'ORD-003', correctable: true },
              ],
            }],
          }
          throw new Error('Network Error')
        })
        .mockResolvedValueOnce({
          data: {
            replayed: true, correction_id: 1, old_ticket_id: 100,
            replacement_order: { id: 10, recipient_name: 'New Guest', ticket_count: 1, face_value_cents: 4000 },
          },
        })

      mount()
      await user.click((await screen.findAllByRole('button', { name: 'Correct' }))[0])
      await user.type(screen.getByLabelText('Replacement name'), 'New Guest')
      await user.type(screen.getByLabelText('Replacement email'), 'new@example.test')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      const firstKey = apiClient.request.mock.calls[0][0].headers['Idempotency-Key']

      // Switch to another package and back to trigger a full refresh where ticket 100 is gone
      await user.selectOptions(screen.getByLabelText('Sponsor package'), '9')
      expect(await screen.findByRole('heading', { name: 'Other package' })).toBeVisible()
      await user.selectOptions(screen.getByLabelText('Sponsor package'), '5')

      // Ticket 100 is no longer in Issued comp tickets, but its unresolved correction is still reachable
      const pendingRegion = await screen.findByRole('region', { name: 'Pending comp corrections' })
      expect(within(pendingRegion).getByText('Ana Cruz · ORD-001')).toBeVisible()
      expect(within(pendingRegion).getByLabelText('Replacement name')).toHaveValue('New Guest')
      expect(within(pendingRegion).getByLabelText('Replacement email')).toHaveValue('new@example.test')

      await user.click(within(pendingRegion).getByRole('button', { name: 'Correct comp' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(2))

      const [retryConfig] = apiClient.request.mock.calls[1]
      expect(retryConfig).toMatchObject({
        url: `${path}/comps/100/correct`,
        method: 'post',
        data: { name: 'New Guest', email: 'new@example.test', phone: '' },
      })
      expect(retryConfig.headers['Idempotency-Key']).toBe(firstKey)
      await waitFor(() => expect(screen.queryByRole('region', { name: 'Pending comp corrections' })).not.toBeInTheDocument())
    })
  })

  describe('claim link lifecycle', () => {
    function openWithClaimLink(overrides = {}) {
      detail = {
        ...detail, state: 'open', lines: [line], eligible_holds: [],
        public_claims_enabled: true, claim_link_active: false, cutoff: false,
        accepts_assignments: false, linking_enabled: true,
        ...overrides,
      }
      apiClient.get.mockReset().mockImplementation(async url => ({ data: url === path ? detail : directory }))
    }

    it('shows create button when no active link and package is open', async () => {
      openWithClaimLink()
      mount()
      await waitFor(() => expect(screen.getByText('Public claim link')).toBeTruthy())
      expect(screen.getByRole('button', { name: 'Create claim link' })).toBeTruthy()
    })

    it('hides claim link panel when public_claims_enabled is false', async () => {
      openWithClaimLink({ public_claims_enabled: false })
      mount()
      expect(await screen.findByRole('heading', { name: 'Two-night package' })).toBeTruthy()
      expect(screen.queryByText('Public claim link')).toBeNull()
    })

    it('shows reveal and revoke when link is active', async () => {
      openWithClaimLink({ claim_link_active: true })
      mount()
      await waitFor(() => expect(screen.getByText('Public claim link')).toBeTruthy())
      expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy()
      expect(screen.getByRole('button', { name: 'Rotate link' })).toBeTruthy()
      expect(screen.getByRole('button', { name: 'Revoke link' })).toBeTruthy()
    })

    it('reveals the claim URL with an accessible label on click', async () => {
      openWithClaimLink({ claim_link_active: true })
      apiClient.request.mockResolvedValueOnce({ data: { claim_url: 'https://app.test/claim#token=abc123' } })
      const user = userEvent.setup()
      mount()
      await waitFor(() => expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy())
      await user.click(screen.getByRole('button', { name: 'Reveal link' }))
      await waitFor(() => expect(apiClient.request).toHaveBeenCalledTimes(1))
      expect(apiClient.request.mock.calls[0][0].method).toBe('get')
      expect(await screen.findByLabelText('Claim URL')).toHaveValue('https://app.test/claim#token=abc123')
    })

    it('shows expired state without reveal/copy when link is active but cutoff has passed', async () => {
      openWithClaimLink({ claim_link_active: true, cutoff: true })
      mount()
      await waitFor(() => expect(screen.getByText(/expired.*Extend the package deadline/i)).toBeTruthy())
      expect(screen.queryByRole('button', { name: 'Reveal link' })).toBeNull()
      expect(screen.queryByRole('button', { name: 'Rotate link' })).toBeNull()
      expect(screen.getByRole('button', { name: 'Revoke link' })).toBeTruthy()
    })

    it('switches an already-revealed URL to expired state and blocks copying once claim_deadline_at passes', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true })
      try {
        const baseNow = new Date('2027-06-01T12:00:00Z')
        vi.setSystemTime(baseNow)
        const writeText = vi.fn()
        Object.defineProperty(navigator, 'clipboard', {
          value: { writeText },
          configurable: true,
        })

        openWithClaimLink({
          claim_link_active: true,
          cutoff: false,
          claim_deadline_at: new Date(baseNow.getTime() + 60_000).toISOString(),
        })
        apiClient.request.mockResolvedValueOnce({ data: { claim_url: 'https://app.test/claim#token=live123' } })
        const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
        mount()

        await waitFor(() => expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy())
        await user.click(screen.getByRole('button', { name: 'Reveal link' }))
        expect(await screen.findByLabelText('Claim URL')).toHaveValue('https://app.test/claim#token=live123')
        expect(screen.getByRole('button', { name: 'Copy' })).toBeTruthy()

        // Advance time past claim_deadline_at while the panel stays open
        await vi.advanceTimersByTimeAsync(61_000)

        await waitFor(() => expect(screen.getByText(/expired.*Extend the package deadline/i)).toBeTruthy())
        expect(screen.queryByLabelText('Claim URL')).toBeNull()
        expect(screen.queryByRole('button', { name: 'Copy' })).toBeNull()
        expect(writeText).not.toHaveBeenCalled()
      } finally {
        vi.useRealTimers()
      }
    })

    it('refuses copy and clears revealed URL when wall clock passes claim_deadline_at before timer fires', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true })
      try {
        const baseNow = new Date('2027-06-01T12:00:00Z')
        vi.setSystemTime(baseNow)
        const writeText = vi.fn()
        Object.defineProperty(navigator, 'clipboard', {
          value: { writeText },
          configurable: true,
        })

        openWithClaimLink({
          claim_link_active: true,
          cutoff: false,
          claim_deadline_at: new Date(baseNow.getTime() + 60_000).toISOString(),
        })
        apiClient.request.mockResolvedValueOnce({ data: { claim_url: 'https://app.test/claim#token=guard123' } })
        mount()

        await waitFor(() => expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy())
        fireEvent.click(screen.getByRole('button', { name: 'Reveal link' }))
        expect(await screen.findByLabelText('Claim URL')).toHaveValue('https://app.test/claim#token=guard123')

        // Move wall clock past deadline WITHOUT firing the 60s timer
        vi.setSystemTime(new Date(baseNow.getTime() + 61_000))

        // Clicking Copy before timer runs must refuse copy and switch to expired state
        fireEvent.click(screen.getByRole('button', { name: 'Copy' }))
        expect(writeText).not.toHaveBeenCalled()
        await waitFor(() => expect(screen.getByText(/expired.*Extend the package deadline/i)).toBeTruthy())
        expect(screen.queryByLabelText('Claim URL')).toBeNull()
      } finally {
        vi.useRealTimers()
      }
    })

    it('cancels the deadline timer on deadline change and unmount without stale timer firing', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true })
      const clearTimeoutSpy = vi.spyOn(window, 'clearTimeout')
      try {
        const baseNow = new Date('2027-06-01T12:00:00Z')
        vi.setSystemTime(baseNow)

        openWithClaimLink({
          claim_link_active: true,
          cutoff: false,
          claim_deadline_at: new Date(baseNow.getTime() + 60_000).toISOString(),
        })
        const view = mount()
        await waitFor(() => expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy())

        // Extend deadline via API refresh -> old timer must be cleared
        const extendedDeadline = new Date(baseNow.getTime() + 300_000).toISOString()
        apiClient.request.mockResolvedValueOnce({ data: { id: 1 } })
        openWithClaimLink({
          claim_link_active: true,
          cutoff: false,
          claim_deadline_at: extendedDeadline,
        })
        const callsBeforeChange = clearTimeoutSpy.mock.calls.length
        fireEvent.submit(screen.getByRole('button', { name: 'Extend deadline' }).closest('form'))
        await waitFor(() => expect(clearTimeoutSpy.mock.calls.length).toBeGreaterThan(callsBeforeChange))

        // Advancing past original 60s deadline must NOT expire the panel
        await vi.advanceTimersByTimeAsync(65_000)
        expect(screen.getByRole('button', { name: 'Reveal link' })).toBeTruthy()

        // Unmounting must clear the active timer
        const callsBeforeUnmount = clearTimeoutSpy.mock.calls.length
        view.unmount()
        expect(clearTimeoutSpy.mock.calls.length).toBeGreaterThan(callsBeforeUnmount)
      } finally {
        clearTimeoutSpy.mockRestore()
        vi.useRealTimers()
      }
    })

    it('shows hint when package is not open', async () => {
      openWithClaimLink({ state: 'draft' })
      mount()
      await waitFor(() => expect(screen.getByText('Public claim link')).toBeTruthy())
      expect(screen.getByText(/Open the package/)).toBeTruthy()
      expect(screen.queryByRole('button', { name: 'Create claim link' })).toBeNull()
    })
  })

  describe('reconciliation report', () => {
    const reportData = {
      package: { id: 5, sponsor_id: 3, name: 'Two-night package', state: 'open' },
      sponsor: { id: 3, name: 'Demo Sponsor' },
      lines: [{
        allocation_id: 7, event_id: 12, event_name: 'Opening night', ticket_type_name: 'Admission',
        held: 10, assigned: 4, claimed: 2, gross_issued: 5, corrections: 1, returned: 0,
        net_issued: 4, unclaimed: 3, released: 0, face_value_cents: 20000, can_view_recipients: true,
        nights: [
          { event_id: 12, event_name: 'Opening night', scannable_count: 4, checked_in: 3, no_show: 1 },
        ],
        recipients: [
          { name: 'Ana Cruz', email: 'ana@test.com', ticket_id: 1, source: 'named_comp' },
          { name: 'Claimer', email: 'claim@test.com', ticket_id: 2, source: 'claim' },
        ],
      }],
      totals: {
        held: 10, assigned: 4, claimed: 2, gross_issued: 5, corrections: 1, returned: 0,
        net_issued: 4, unclaimed: 3, released: 0, face_value_cents: 20000,
        nights: [{ event_id: 12, event_name: 'Opening night', scannable_count: 4, checked_in: 3, no_show: 1 }],
      },
      can_view_recipients: true,
    }

    function expectCounter(container, label, value) {
      const dt = within(container).getAllByText(label).find(el => el.tagName === 'DT')
      expect(dt).toBeTruthy()
      const dd = dt.parentElement.querySelector('dd')
      expect(dd).toBeTruthy()
      expect(dd.textContent.trim()).toBe(String(value))
    }

    function expectNightRow(table, nightName, { scannable, checkedIn, noShow }) {
      const row = within(table).getAllByRole('row').find(r => within(r).queryByText(nightName))
      expect(row).toBeTruthy()
      const cells = within(row).getAllByRole('cell')
      expect(cells.map(c => c.textContent)).toEqual([
        nightName, String(scannable), String(checkedIn), String(noShow),
      ])
    }

    it('loads and displays reconciliation counters, per-night admissions, and face value', async () => {
      const user = userEvent.setup()
      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line] }
      apiClient.get.mockImplementation(async url => {
        if (url.endsWith('/report')) return { data: reportData }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })
      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      const heading = await screen.findByRole('heading', { name: 'Reconciliation report' })
      const reportSection = heading.closest('section')
      const totalsList = reportSection.querySelector('dl')
      const totalsTable = reportSection.querySelector('table')

      expectCounter(totalsList, 'Held', 10)
      expectCounter(totalsList, 'Assigned', 4)
      expectCounter(totalsList, 'Claimed', 2)
      expectCounter(totalsList, 'Gross issued', 5)
      expectCounter(totalsList, 'Corrections', 1)
      expectCounter(totalsList, 'Returned', 0)
      expectCounter(totalsList, 'Net issued', 4)
      expectCounter(totalsList, 'Unclaimed', 3)
      expectCounter(totalsList, 'Released', 0)
      expectCounter(totalsList, 'Checked in', 3)
      expectCounter(totalsList, 'No-show', 1)
      expectCounter(totalsList, 'Face value', '$200.00')
      expect(within(reportSection).getByText(/Face value is the ticket price/)).toBeVisible()
      expectNightRow(totalsTable, 'Opening night', { scannable: 4, checkedIn: 3, noShow: 1 })
    })

    it('shows report even when claims are off', async () => {
      const user = userEvent.setup()
      detail = {
        ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line],
        public_claims_enabled: false,
      }
      apiClient.get.mockImplementation(async url => {
        if (url.endsWith('/report')) return { data: { ...reportData, can_view_recipients: false, lines: [{ ...reportData.lines[0], can_view_recipients: false }] } }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })
      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      await waitFor(() => expect(screen.getByRole('heading', { name: 'Reconciliation report' })).toBeVisible())
    })

    it('hides recipients when line can_view_recipients is false', async () => {
      const user = userEvent.setup()
      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line] }
      const noRecipients = {
        ...reportData,
        can_view_recipients: false,
        lines: [{ ...reportData.lines[0], can_view_recipients: false, recipients: undefined }],
      }
      apiClient.get.mockImplementation(async url => {
        if (url.endsWith('/report')) return { data: noRecipients }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })
      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      await waitFor(() => expect(screen.getByRole('heading', { name: 'Reconciliation report' })).toBeVisible())
      expect(screen.queryByText('Recipients')).not.toBeInTheDocument()
    })

    it('clears package A report when switching to package B', async () => {
      const user = userEvent.setup()
      const pkgBDetail = {
        id: 9, name: 'Package B', sponsor_id: 3, event_id: 12, state: 'open',
        claim_deadline_at: '2099-01-02T04:00:00Z', timezone: 'Pacific/Guam', eligible_holds: [],
        linking_enabled: true, accepts_assignments: true, cutoff: false, lines: [line],
      }
      const pkgBReport = {
        ...reportData,
        package: { id: 9, name: 'Package B' },
        lines: [{ ...reportData.lines[0], held: 99, face_value_cents: 0 }],
        totals: { ...reportData.totals, held: 99, face_value_cents: 0 },
      }
      const dirWithTwo = { ...directory, packages: [
        { id: 5, sponsor_id: 3, name: 'Two-night package' },
        { id: 9, sponsor_id: 3, name: 'Package B' },
      ] }

      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line] }
      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsor_packages/5/report') return { data: reportData }
        if (url === '/organizer/sponsor_packages/9/report') return { data: pkgBReport }
        if (url === '/organizer/sponsor_packages/9') return { data: pkgBDetail }
        if (url === '/organizer/sponsor_packages/5') return { data: detail }
        return { data: dirWithTwo }
      })

      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      await waitFor(() => expect(screen.getByRole('heading', { name: 'Reconciliation report' })).toBeVisible())
      expect(screen.getAllByText('$200.00').length).toBeGreaterThanOrEqual(1)

      await user.selectOptions(screen.getByLabelText('Sponsor package'), '9')
      await waitFor(() => expect(screen.queryByRole('heading', { name: 'Reconciliation report' })).not.toBeInTheDocument())
      expect(screen.queryByText('$200.00')).not.toBeInTheDocument()
    })

    it('renders full sponsor-wide reconciliation totals, package/type breakdowns, and nightly admissions', async () => {
      const user = userEvent.setup()
      const sponsorReportData = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 2,
        included_packages_count: 2,
        omitted_packages_count: 0,
        partial: false,
        packages: [
          {
            package: { id: 5, name: 'VIP Opening Package', state: 'open' },
            lines: [
              {
                allocation_id: 7, event_id: 12, event_name: 'Night 1', ticket_type_name: 'VIP Pass',
                held: 10, assigned: 3, claimed: 2, gross_issued: 6, corrections: 1, returned: 1,
                net_issued: 4, unclaimed: 2, released: 1, face_value_cents: 40000,
                nights: [
                  { event_id: 12, event_name: 'Night 1', scannable_count: 4, checked_in: 3, no_show: 1 },
                  { event_id: 13, event_name: 'Night 2', scannable_count: 4, checked_in: 2, no_show: 2 },
                ],
              },
            ],
          },
          {
            package: { id: 9, name: 'Finals Package', state: 'open' },
            lines: [
              {
                allocation_id: 8, event_id: 13, event_name: 'Night 2', ticket_type_name: 'General Admission',
                held: 6, assigned: 1, claimed: 3, gross_issued: 3, corrections: 0, returned: 0,
                net_issued: 3, unclaimed: 2, released: 0, face_value_cents: 15000,
                nights: [
                  { event_id: 13, event_name: 'Night 2', scannable_count: 3, checked_in: 2, no_show: 1 },
                ],
              },
            ],
          },
        ],
        totals: {
          held: 16, assigned: 4, claimed: 5, gross_issued: 9, corrections: 1, returned: 1,
          net_issued: 7, unclaimed: 4, released: 1, face_value_cents: 55000,
          nights: [
            { event_id: 12, event_name: 'Night 1', scannable_count: 4, checked_in: 3, no_show: 1 },
            { event_id: 13, event_name: 'Night 2', scannable_count: 7, checked_in: 4, no_show: 3 },
          ],
        },
      }

      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsors/3/report') return { data: sponsorReportData }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount('/dashboard/sponsors')
      await user.click(await screen.findByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))

      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      const totalsList = summary.querySelector('dl')
      const totalsTable = summary.querySelector('table')

      expectCounter(totalsList, 'Held', 16)
      expectCounter(totalsList, 'Assigned', 4)
      expectCounter(totalsList, 'Claimed', 5)
      expectCounter(totalsList, 'Gross issued', 9)
      expectCounter(totalsList, 'Corrections', 1)
      expectCounter(totalsList, 'Returned', 1)
      expectCounter(totalsList, 'Net issued', 7)
      expectCounter(totalsList, 'Unclaimed', 4)
      expectCounter(totalsList, 'Released', 1)
      expectCounter(totalsList, 'Checked in', 7)
      expectCounter(totalsList, 'No-show', 4)
      expectCounter(totalsList, 'Face value', '$550.00')
      expect(within(summary).getByText(/Face value is the ticket price/)).toBeVisible()
      expectNightRow(totalsTable, 'Night 1', { scannable: 4, checkedIn: 3, noShow: 1 })
      expectNightRow(totalsTable, 'Night 2', { scannable: 7, checkedIn: 4, noShow: 3 })

      expect(within(summary).getByText('Breakdown by package and ticket type')).toBeVisible()
      expect(within(summary).getByText('VIP Opening Package')).toBeVisible()
      expect(within(summary).getByText('Finals Package')).toBeVisible()
      expect(within(summary).getByText('Night 1 · VIP Pass')).toBeVisible()
      expect(within(summary).getByText('Night 2 · General Admission')).toBeVisible()
    })

    it('renders unreconciled pre-link activity warning in package report and sponsor summary', async () => {
      const user = userEvent.setup()
      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line] }
      const unreconciledPkgReport = {
        ...reportData,
        has_unreconciled_lines: true,
        lines: [{ ...reportData.lines[0], unreconciled_pre_link_activity: true }],
      }
      const unreconciledSponsorReport = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 1,
        included_packages_count: 1,
        omitted_packages_count: 0,
        partial: false,
        has_unreconciled_lines: true,
        packages: [{
          package: { id: 5, name: 'Two-night package', state: 'open' },
          lines: [{ ...reportData.lines[0], unreconciled_pre_link_activity: true }],
        }],
        totals: reportData.totals,
      }

      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsor_packages/5/report') return { data: unreconciledPkgReport }
        if (url === '/organizer/sponsors/3/report') return { data: unreconciledSponsorReport }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      const heading = await screen.findByRole('heading', { name: 'Reconciliation report' })
      const reportSection = heading.closest('section')
      expect(within(reportSection).getByRole('note')).toHaveTextContent(
        /Unreconciled activity: one or more holds had tickets or guest entries created before linking/,
      )

      await user.click(screen.getByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))
      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      expect(within(summary).getByRole('note')).toHaveTextContent(
        /Unreconciled activity: one or more holds had tickets or guest entries created before linking/,
      )
    })

    it('shows a partial-scope notice when sponsor summary omits packages outside event permissions', async () => {
      const user = userEvent.setup()
      const partialReport = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 2,
        included_packages_count: 1,
        omitted_packages_count: 1,
        partial: true,
        packages: [],
        totals: {
          held: 4, assigned: 0, claimed: 0, gross_issued: 1, corrections: 0, returned: 0,
          net_issued: 1, unclaimed: 3, released: 0, face_value_cents: 5000, nights: [],
        },
      }
      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsors/3/report') return { data: partialReport }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount('/dashboard/sponsors')
      await user.click(await screen.findByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))

      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      expect(within(summary).getByRole('note')).toHaveTextContent(
        'Partial view: 1 package(s) excluded based on your event permissions.',
      )
    })

    it('recovers from sponsor summary error via Retry and refreshes without blanking existing data', async () => {
      const user = userEvent.setup()
      let attempts = 0
      let resolveRefresh
      const firstPayload = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 1, included_packages_count: 1, omitted_packages_count: 0, partial: false,
        packages: [],
        totals: {
          held: 10, assigned: 0, claimed: 0, gross_issued: 2, corrections: 0, returned: 0,
          net_issued: 2, unclaimed: 8, released: 0, face_value_cents: 10000, nights: [],
        },
      }
      const secondPayload = {
        ...firstPayload,
        totals: { ...firstPayload.totals, gross_issued: 3, net_issued: 3, unclaimed: 7, face_value_cents: 15000 },
      }

      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsors/3/report') {
          attempts += 1
          if (attempts === 1) throw { response: { data: { error: 'Temporary outage' } } }
          if (attempts === 2) return { data: firstPayload }
          return await new Promise(resolve => { resolveRefresh = () => resolve({ data: secondPayload }) })
        }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount('/dashboard/sponsors')
      await user.click(await screen.findByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))

      expect(await screen.findByText('Temporary outage')).toBeVisible()
      await user.click(screen.getByRole('button', { name: 'Retry' }))

      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      expect(within(summary).getByText('$100.00')).toBeVisible()

      // Click Refresh -> existing $100.00 stays visible alongside inline Refreshing indicator
      await user.click(within(summary).getByRole('button', { name: 'Refresh report' }))
      expect(within(summary).getByText('Refreshing report…')).toBeVisible()
      expect(within(summary).getByText('$100.00')).toBeVisible()

      resolveRefresh()
      await waitFor(() => expect(within(summary).getByText('$150.00')).toBeVisible())
      expect(within(summary).queryByText('Refreshing report…')).not.toBeInTheDocument()
    })

    it('auto-refreshes open package report and sponsor summary after a comp correction mutation', async () => {
      const user = userEvent.setup()
      const correctableLine = {
        ...line,
        issued_quantity: 1, net_issued_quantity: 1, corrected_quantity: 0,
        issued_comp_tickets: [{ id: 55, attendee_name: 'Original Guest', order_reference: 'ORD-55', correctable: true }],
      }
      detail = {
        ...detail, state: 'open', accepts_assignments: true, comp_correction_enabled: true,
        eligible_holds: [], lines: [correctableLine],
      }

      let corrected = false
      const pkgReportBefore = {
        ...reportData,
        totals: { ...reportData.totals, gross_issued: 1, corrections: 0, net_issued: 1, face_value_cents: 5000 },
        lines: [{ ...reportData.lines[0], gross_issued: 1, corrections: 0, net_issued: 1, face_value_cents: 5000 }],
      }
      const pkgReportAfter = {
        ...reportData,
        totals: { ...reportData.totals, gross_issued: 2, corrections: 1, net_issued: 1, face_value_cents: 5000 },
        lines: [{
          ...reportData.lines[0], gross_issued: 2, corrections: 1, net_issued: 1, face_value_cents: 5000,
          recipients: [{ name: 'Replaced Guest', email: 'rep@test.com', ticket_id: 56, source: 'named_comp' }],
        }],
      }
      const sponsorBefore = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 1, included_packages_count: 1, omitted_packages_count: 0, partial: false,
        packages: [],
        totals: { ...pkgReportBefore.totals, face_value_cents: 5000 },
      }
      const sponsorAfter = {
        ...sponsorBefore,
        totals: { ...pkgReportAfter.totals, face_value_cents: 7500 },
      }

      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsor_packages/5/report') return { data: corrected ? pkgReportAfter : pkgReportBefore }
        if (url === '/organizer/sponsors/3/report') return { data: corrected ? sponsorAfter : sponsorBefore }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })
      apiClient.request.mockImplementation(async () => {
        corrected = true
        return { data: { replayed: false, correction_id: 1, old_ticket_id: 55, replacement_order: { id: 99 } } }
      })

      mount()
      // Open BOTH Sponsor summary AND Package reconciliation report
      await user.click(await screen.findByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))
      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      expect(within(summary).getByText('$50.00')).toBeVisible()

      await user.click(screen.getByRole('button', { name: 'Reconciliation report' }))
      await waitFor(() => expect(screen.getByRole('heading', { name: 'Reconciliation report' })).toBeVisible())

      // Perform same-package comp correction -> bumps revision -> auto-refreshes BOTH open reports
      await user.click(screen.getByRole('button', { name: 'Correct' }))
      await user.type(screen.getByLabelText('Replacement name'), 'Replaced Guest')
      await user.type(screen.getByLabelText('Replacement email'), 'rep@test.com')
      await user.click(screen.getByRole('button', { name: 'Correct comp' }))

      await waitFor(() => expect(within(summary).getByText('$75.00')).toBeVisible())
      await waitFor(() => expect(screen.getByText('Replaced Guest')).toBeInTheDocument())
    })

    it('clears loaded package report recipient PII and totals on 403 refresh while keeping Retry', async () => {
      const user = userEvent.setup()
      detail = { ...detail, state: 'open', accepts_assignments: true, eligible_holds: [], lines: [line] }
      let reportCalls = 0
      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsor_packages/5/report') {
          reportCalls += 1
          if (reportCalls === 1) return { data: reportData }
          if (reportCalls === 2) throw { response: { status: 500, data: { error: 'Transient server error' } } }
          throw { response: { status: 403, data: { error: 'You do not have permission to perform this action' } } }
        }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount()
      await user.click(await screen.findByRole('button', { name: 'Reconciliation report' }))
      await waitFor(() => expect(screen.getByRole('heading', { name: 'Reconciliation report' })).toBeVisible())
      expect(screen.getByText('Ana Cruz')).toBeInTheDocument()
      expect(screen.getByText('(ana@test.com)')).toBeInTheDocument()
      expect(screen.getAllByText('$200.00').length).toBeGreaterThanOrEqual(1)

      // Transient 500 error keeps loaded report intact alongside inline error banner
      await user.click(screen.getByRole('button', { name: 'Refresh report' }))
      expect(await screen.findByText('Transient server error')).toBeVisible()
      expect(screen.getByText('Ana Cruz')).toBeInTheDocument()
      expect(screen.getAllByText('$200.00').length).toBeGreaterThanOrEqual(1)

      // Definitive 403 access denial clears stale recipient PII and totals, showing only error & Retry
      await user.click(screen.getByRole('button', { name: 'Refresh report' }))
      expect(await screen.findByText('You do not have permission to perform this action')).toBeVisible()
      expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible()
      expect(screen.queryByRole('heading', { name: 'Reconciliation report' })).not.toBeInTheDocument()
      expect(screen.queryByText('Ana Cruz')).not.toBeInTheDocument()
      expect(screen.queryByText('(ana@test.com)')).not.toBeInTheDocument()
      expect(screen.queryByText('Claimer')).not.toBeInTheDocument()
      expect(screen.queryByText('(claim@test.com)')).not.toBeInTheDocument()
      expect(screen.queryByText('$200.00')).not.toBeInTheDocument()
    })

    it('clears loaded sponsor summary totals on 403 refresh while keeping Retry', async () => {
      const user = userEvent.setup()
      let summaryCalls = 0
      const loadedSummary = {
        sponsor: { id: 3, name: 'Demo Sponsor' },
        total_packages_count: 1, included_packages_count: 1, omitted_packages_count: 0, partial: false,
        packages: [{
          package: { id: 5, name: 'VIP Opening Package', state: 'open' },
          lines: [{
            allocation_id: 7, event_id: 12, event_name: 'Night 1', ticket_type_name: 'VIP Pass',
            held: 10, assigned: 2, claimed: 1, gross_issued: 3, corrections: 0, returned: 0,
            net_issued: 3, unclaimed: 5, released: 0, face_value_cents: 12500, nights: [],
          }],
        }],
        totals: {
          held: 10, assigned: 2, claimed: 1, gross_issued: 3, corrections: 0, returned: 0,
          net_issued: 3, unclaimed: 5, released: 0, face_value_cents: 12500, nights: [],
        },
      }
      apiClient.get.mockImplementation(async url => {
        if (url === '/organizer/sponsors/3/report') {
          summaryCalls += 1
          if (summaryCalls === 1) return { data: loadedSummary }
          throw { response: { status: 403, data: { error: 'Forbidden sponsor summary' } } }
        }
        return { data: url.startsWith('/organizer/sponsor_packages') ? detail : directory }
      })

      mount('/dashboard/sponsors')
      await user.click(await screen.findByText('Sponsor directory'))
      await user.click(screen.getByRole('button', { name: 'Sponsor summary' }))

      const summary = await screen.findByRole('region', { name: 'Sponsor summary' })
      expect(within(summary).getAllByText('$125.00').length).toBeGreaterThanOrEqual(1)
      expect(within(summary).getByText('VIP Opening Package')).toBeVisible()

      await user.click(within(summary).getByRole('button', { name: 'Refresh report' }))
      expect(await screen.findByText('Forbidden sponsor summary')).toBeVisible()
      expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible()
      expect(screen.queryByRole('region', { name: 'Sponsor summary' })).not.toBeInTheDocument()
      expect(screen.queryByText('$125.00')).not.toBeInTheDocument()
      expect(screen.queryByText('VIP Opening Package')).not.toBeInTheDocument()
    })
  })
})
