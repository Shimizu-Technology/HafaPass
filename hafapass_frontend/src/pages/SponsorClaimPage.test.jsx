import { useLayoutEffect } from 'react'
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, useLocation, useNavigate } from 'react-router-dom'
import SponsorClaimPage from './SponsorClaimPage'

vi.mock('../api/client', () => ({
  default: { post: vi.fn() },
}))
vi.mock('react-i18next', () => ({
  useTranslation: () => ({
    t: (_key, fallbackOrOpts, opts) => {
      const fallback = typeof fallbackOrOpts === 'string' ? fallbackOrOpts : _key
      const params = typeof fallbackOrOpts === 'object' ? fallbackOrOpts : (opts || {})
      return fallback.replace(/\{\{(\w+)\}\}/g, (_, k) => params[k] ?? `{{${k}}}`)
    },
  }),
}))

let apiClient
beforeAll(async () => {
  apiClient = (await import('../api/client')).default
})

function mount() {
  return render(<MemoryRouter><SponsorClaimPage /></MemoryRouter>)
}

const lookupResponse = {
  package: { id: 1, name: 'Acme Pkg', sponsor_name: 'Acme Corp' },
  lines: [{ allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 5, per_type_cap: null }],
  deadline: '2027-01-01T00:00:00Z',
  caps: { per_claim: null },
  age_requirements: [],
  waiver_requirements: [],
}

const receiptResponse = {
  receipt: [{ ordinal: 1, order_count: 1, ticket_count: 2 }],
  replayed: false,
}

describe('SponsorClaimPage', () => {
  beforeEach(() => {
    window.location.hash = ''
    window.sessionStorage.clear()
    vi.clearAllMocks()
  })
  afterEach(cleanup)

  it('shows an error when no token is provided', () => {
    mount()
    expect(screen.getByText('This claim link is not valid.')).toBeTruthy()
  })

  it('shows loading state with a valid hash token', () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post.mockReturnValue(new Promise(() => {}))
    mount()
    expect(screen.getByText('Loading claim details...')).toBeTruthy()
  })

  it('renders the claim form after successful lookup', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post.mockResolvedValueOnce({ data: lookupResponse })
    mount()

    await waitFor(() => expect(screen.getByText('Claim Your Tickets')).toBeTruthy())
    expect(screen.getByText(/Sponsor: Acme Corp .* Acme Pkg/)).toBeTruthy()
    expect(screen.getByText('GA')).toBeTruthy()
    expect(screen.getByPlaceholderText('Full name')).toBeTruthy()
  })

  it('shows error when lookup fails', async () => {
    window.location.hash = '#token=bad-token'
    apiClient.post.mockRejectedValueOnce({ response: { data: { error: 'This claim link has expired.' } } })
    mount()

    await waitFor(() => expect(screen.getByText('This claim link has expired.')).toBeTruthy())
  })

  it('submits claim and shows receipt', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())

    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(screen.getByText('2 ticket(s)')).toBeTruthy()
  })

  it('shows replayed state on replay', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({ data: { ...receiptResponse, replayed: true } })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
  })

  it('shows age checkbox when age requirements are present and requires it', async () => {
    window.location.hash = '#token=test-token-123'
    const lookupWithAge = {
      ...lookupResponse,
      age_requirements: [{ event_id: 1, min_age: 21, rule_version: 1 }],
    }
    apiClient.post.mockResolvedValueOnce({ data: lookupWithAge })
    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByText('21+ · photo ID required')).toBeTruthy())

    const checkbox = screen.getByRole('checkbox')
    expect(checkbox).toBeTruthy()

    const submitButton = screen.getByText('Claim Tickets')
    expect(submitButton.disabled).toBe(true)

    await user.click(checkbox)
    expect(submitButton.disabled).toBe(false)
  })

  it('handles age_confirmation_refresh_required by preserving recipient input, resetting checkbox, and rotating key', async () => {
    window.location.hash = '#token=test-token-123'
    const lookupWithAge = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' }],
    }
    const refreshedLookup = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 18, rule_version: 2, disclosure_version: 'age-photo-id-v1' }],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: lookupWithAge })
      .mockRejectedValueOnce({ response: { status: 422, data: { error: 'Please refresh', code: 'age_confirmation_refresh_required' } } })
      .mockResolvedValueOnce({ data: refreshedLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.type(screen.getByPlaceholderText('Phone (optional)'), '671-555-0100')
    const qtyInput = screen.getByLabelText('GA quantity for Recipient 1')
    await user.clear(qtyInput)
    await user.type(qtyInput, '3')
    await user.click(screen.getByRole('checkbox'))

    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Please refresh to confirm age')).toBeTruthy())
    expect(screen.getByRole('checkbox').checked).toBe(false)
    expect(screen.getByPlaceholderText('Full name').value).toBe('Ana Cruz')
    expect(screen.getByPlaceholderText('Email address').value).toBe('ana@test.com')
    expect(screen.getByPlaceholderText('Phone (optional)').value).toBe('671-555-0100')
    expect(screen.getByLabelText('GA quantity for Recipient 1').value).toBe('3')
    expect(apiClient.post).toHaveBeenCalledTimes(3)
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')

    const firstKey = apiClient.post.mock.calls[1][1].idempotency_key
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(apiClient.post).toHaveBeenCalledTimes(4)
    expect(apiClient.post.mock.calls[3][0]).toBe('/sponsor_claims')
    expect(apiClient.post.mock.calls[3][1].idempotency_key).not.toBe(firstKey)
  })

  it('rotates idempotency_key on next submission after production age_confirmation_refresh_required with attempt_not_issued: true', async () => {
    window.location.hash = '#token=test-token-age-prod'
    const lookupWithAge = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' }],
    }
    const refreshedLookup = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 2, disclosure_version: 'age-photo-id-v1' }],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: lookupWithAge })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: { error: 'Please refresh to confirm age', code: 'age_confirmation_refresh_required', attempt_not_issued: true },
        },
      })
      .mockResolvedValueOnce({ data: refreshedLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('21+ · photo ID required')).toBeTruthy())
    expect(screen.getByRole('checkbox').checked).toBe(false)
    expect(window.sessionStorage.length).toBe(0)

    const firstKey = apiClient.post.mock.calls[1][1].idempotency_key
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(apiClient.post.mock.calls[3][1].idempotency_key).not.toBe(firstKey)
    expect(apiClient.post.mock.calls[3][1].age_acknowledgement).toEqual({
      confirmed: true,
      scope: [
        {
          selling_ticket_type_id: 1,
          admission_event_id: 1,
          min_age: 21,
          rule_version: 2,
          disclosure_version: 'age-photo-id-v1',
        },
      ],
    })
  })

  it('handles 409 conflict by showing conflict message', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({ response: { status: 409, data: { error: 'Key conflict', code: 'claim_conflict' } } })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText(/already used/)).toBeTruthy())
  })

  it('handles 409 in-progress by showing retry message', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({ response: { status: 409, data: { error: 'In progress', code: 'claim_in_progress' } } })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText(/being processed/)).toBeTruthy())
  })

  it('shows waiver requirements notice', async () => {
    window.location.hash = '#token=test-token-123'
    const lookupWithWaiver = {
      ...lookupResponse,
      waiver_requirements: [{ event_id: 1, waiver_id: 1, title: 'Safety Waiver', ticket_type_ids: [] }],
    }
    apiClient.post.mockResolvedValueOnce({ data: lookupWithWaiver })
    mount()

    await waitFor(() => expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy())
  })

  it('filters waiver notice by selected ticket types and ignores sold-out or unselected scoped types', async () => {
    window.location.hash = '#token=waiver-scope-token'
    const scopedWaiverLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 5, per_type_cap: null },
        { allocation_id: 11, ticket_type_id: 2, ticket_type_name: 'VIP', event_id: 1, quantity_available: 5, per_type_cap: null },
      ],
      waiver_requirements: [
        { event_id: 1, waiver_id: 10, title: 'VIP Safety Waiver', ticket_type_ids: [2] },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: scopedWaiverLookup })

    mount()
    const user = userEvent.setup()

    // Both GA and VIP default to quantity 1 -> VIP-scoped waiver notice is visible
    await waitFor(() => expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy())

    // Zero out VIP so only GA is selected -> VIP-scoped waiver notice disappears
    const vipQty = screen.getByLabelText('VIP quantity for Recipient 1')
    await user.clear(vipQty)
    await user.type(vipQty, '0')
    expect(screen.queryByText('Required waivers will be sent to each recipient by email.')).toBeNull()

    // Re-select VIP -> waiver notice returns
    await user.clear(vipQty)
    await user.type(vipQty, '1')
    expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy()
  })

  it('hides VIP-scoped waiver when VIP line is sold out (omitted from lookup lines) while showing event-wide waiver', async () => {
    window.location.hash = '#token=waiver-soldout-token'
    const gaOnlyWithVipWaiver = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 5, per_type_cap: null },
      ],
      waiver_requirements: [
        { event_id: 1, waiver_id: 10, title: 'VIP Only Waiver', ticket_type_ids: [2] },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: gaOnlyWithVipWaiver })

    const first = mount()
    await waitFor(() => expect(screen.getByText('GA')).toBeTruthy())
    expect(screen.queryByText('Required waivers will be sent to each recipient by email.')).toBeNull()
    first.unmount()

    // Event-wide waiver (ticket_type_ids: []) still displays for GA
    const gaWithEventWideWaiver = {
      ...gaOnlyWithVipWaiver,
      waiver_requirements: [
        { event_id: 1, waiver_id: 11, title: 'General Waiver', ticket_type_ids: [] },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: gaWithEventWideWaiver })
    mount()
    await waitFor(() => expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy())
  })

  it('disables form fields while submitting', async () => {
    window.location.hash = '#token=test-token-123'
    let resolveSubmit
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockReturnValueOnce(new Promise(resolve => { resolveSubmit = resolve }))

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Claiming...')).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)

    resolveSubmit({ data: receiptResponse })
  })

  it('supports multiple recipients', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({
        data: {
          receipt: [
            { ordinal: 1, order_count: 1, ticket_count: 2 },
            { ordinal: 2, order_count: 1, ticket_count: 1 },
          ],
          replayed: false,
        },
      })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())

    await user.click(screen.getByText(/Add another recipient/))
    const names = screen.getAllByPlaceholderText('Full name')
    const emails = screen.getAllByPlaceholderText('Email address')
    expect(names).toHaveLength(2)

    await user.type(names[0], 'Ana')
    await user.type(emails[0], 'ana@test.com')
    await user.type(names[1], 'Ben')
    await user.type(emails[1], 'ben@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(screen.getByText('2 ticket(s)')).toBeTruthy()
    expect(screen.getByText('1 ticket(s)')).toBeTruthy()
  })

  it('retains idempotency key across retries without editing', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({ response: { status: 500, data: { error: 'Server error' } } })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')

    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Server error')).toBeTruthy())

    const firstCallKey = apiClient.post.mock.calls[1][1].idempotency_key

    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())

    const secondCallKey = apiClient.post.mock.calls[2][1].idempotency_key
    expect(secondCallKey).toBe(firstCallKey)
  })

  it('locks form edits and retains payload/key after an ambiguous timeout until recovered', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Error'))
      .mockResolvedValueOnce({ data: { ...receiptResponse, replayed: true } })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    expect(screen.getByPlaceholderText('Phone (optional)').closest('fieldset').disabled).toBe(true)

    const firstPayload = apiClient.post.mock.calls[1][1]
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())

    const secondPayload = apiClient.post.mock.calls[2][1]
    expect(secondPayload).toEqual(firstPayload)
  })

  it('filters submitted age_acknowledgement.scope to only selected ticket types', async () => {
    window.location.hash = '#token=test-token-123'
    const multiTypeLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA 21+', event_id: 1, quantity_available: 5, per_type_cap: null },
        { allocation_id: 11, ticket_type_id: 2, ticket_type_name: 'VIP 18+', event_id: 2, quantity_available: 5, per_type_cap: null },
      ],
      age_requirements: [
        { selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
        { selling_ticket_type_id: 2, admission_event_id: 2, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
      ],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: multiTypeLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByLabelText('GA 21+ quantity for Recipient 1')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')

    // Zero out VIP 18+ so only GA 21+ is selected
    const vipQty = screen.getByLabelText('VIP 18+ quantity for Recipient 1')
    await user.clear(vipQty)
    await user.type(vipQty, '0')
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    const submitted = apiClient.post.mock.calls[1][1]
    expect(submitted.age_acknowledgement.scope).toEqual([
      { selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
    ])
  })

  it('keeps edits locked across 422 without attempt_not_issued after timeout and replays the exact same key once restored', async () => {
    window.location.hash = '#token=test-token-123'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Public claims are not available for this organization.' } },
      })
      .mockResolvedValueOnce({ data: { ...receiptResponse, replayed: true } })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    // After timeout, edits are locked
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    expect(screen.getByPlaceholderText('Phone (optional)').closest('fieldset').disabled).toBe(true)
    const firstPayload = apiClient.post.mock.calls[1][1]

    // Replay refused with 422 (policy off, NO attempt_not_issued: true) -> edits MUST remain locked!
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Public claims are not available for this organization.')).toBeTruthy())
    expect(screen.getByPlaceholderText('Phone (optional)').closest('fieldset').disabled).toBe(true)
    expect(apiClient.post.mock.calls[2][1]).toEqual(firstPayload)

    // Policy restored -> clicking retry replays exact same key and payload and succeeds
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
    expect(apiClient.post.mock.calls[3][1]).toEqual(firstPayload)
  })

  it('stores only a non-PII hashed marker with idempotency key in sessionStorage and resolves committed claim on reload without starting a new claim', async () => {
    const rawToken = 'secret-raw-claim-token-xyz'
    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'completed', receipt: receiptResponse.receipt },
        },
      })

    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Secret')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana-secret@test.com')
    await user.type(screen.getByPlaceholderText('Phone (optional)'), '671-555-9999')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())

    const submittedKey = apiClient.post.mock.calls[1][1].idempotency_key

    // Verify sessionStorage has non-PII token and package markers with ZERO PII and ZERO raw token
    expect(window.sessionStorage.length).toBe(2)
    const storedKeys = [window.sessionStorage.key(0), window.sessionStorage.key(1)].sort()
    const tokenStorageKey = storedKeys.find(k => k.startsWith('sponsor_claim_pending_'))
    const pkgStorageKey = storedKeys.find(k => k.startsWith('sponsor_claim_pkg_'))
    expect(tokenStorageKey).toMatch(/^sponsor_claim_pending_[0-9a-f]{64}$/)
    expect(pkgStorageKey).toMatch(/^sponsor_claim_pkg_[0-9a-f]{64}$/)
    for (const k of [tokenStorageKey, pkgStorageKey]) {
      const storedVal = window.sessionStorage.getItem(k)
      expect(k).not.toContain(rawToken)
      expect(storedVal).not.toContain(rawToken)
      expect(storedVal).not.toContain('Ana Secret')
      expect(storedVal).not.toContain('ana-secret@test.com')
      expect(storedVal).not.toContain('671-555-9999')
    }
    expect(JSON.parse(window.sessionStorage.getItem(tokenStorageKey))).toEqual({ pending: true, key: submittedKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: submittedKey,
      tokenStorageKey,
    })

    // Simulate reload: unmount and remount with the same token
    // Lookup sends the non-PII idempotency_key and resolves the blind receipt directly!
    firstMount.unmount()
    mount()

    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[2][1]).toEqual({ token: rawToken, idempotency_key: submittedKey })
    expect(window.sessionStorage.length).toBe(0)
  })

  it('keeps form blocked with Check previous claim status when reload lookup reports processing and unlocks only on not_issued', async () => {
    const rawToken = 'secret-raw-claim-token-proc'
    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'processing' },
        },
      })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })

    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    const submittedKey = apiClient.post.mock.calls[1][1].idempotency_key

    // Simulate reload while attempt is still processing
    firstMount.unmount()
    mount()

    await waitFor(() => expect(screen.getByRole('alert')).toBeTruthy())
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)
    expect(screen.queryByRole('button', { name: /I checked my email/i })).toBeNull()

    // Click "Check previous claim status" -> re-queries lookup with same key -> server confirms not_issued
    await user.click(screen.getByRole('button', { name: 'Check previous claim status' }))
    await waitFor(() => expect(screen.queryByRole('alert')).toBeNull())
    expect(apiClient.post.mock.calls[3][1]).toEqual({ token: rawToken, idempotency_key: submittedKey })
    expect(window.sessionStorage.length).toBe(0)
    expect(screen.getByText('Claim Tickets').disabled).toBe(false)
  })

  it('invalidates age confirmation immediately when replacing a restricted recipient name or email in place', async () => {
    window.location.hash = '#token=test-token-123'
    const restrictedLookup = {
      ...lookupResponse,
      age_requirements: [
        { selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: restrictedLookup })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    const nameInput = screen.getByPlaceholderText('Full name')
    const emailInput = screen.getByPlaceholderText('Email address')
    await user.type(nameInput, 'Alice')
    await user.type(emailInput, 'alice@example.invalid')

    const checkbox = screen.getByRole('checkbox')
    await user.click(checkbox)
    expect(checkbox.checked).toBe(true)
    expect(screen.getByText('Claim Tickets').disabled).toBe(false)

    // Replace name in place -> checkbox must immediately uncheck and disable submit
    await user.clear(nameInput)
    await user.type(nameInput, 'Bob')
    expect(checkbox.checked).toBe(false)
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)

    // Re-check for Bob with old email, then replace email in place -> must uncheck again
    await user.click(checkbox)
    expect(checkbox.checked).toBe(true)
    await user.clear(emailInput)
    await user.type(emailInput, 'bob@example.invalid')
    expect(checkbox.checked).toBe(false)
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)

    // Re-checking re-enables submit
    await user.click(checkbox)
    expect(checkbox.checked).toBe(true)
    expect(screen.getByText('Claim Tickets').disabled).toBe(false)
  })

  it('unchecks age confirmation immediately when adding a stricter ticket type or a new recipient with restricted tickets', async () => {
    window.location.hash = '#token=test-token-123'
    const multiAgeLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'Club 21+', event_id: 1, quantity_available: 5, per_type_cap: null },
        { allocation_id: 11, ticket_type_id: 2, ticket_type_name: 'Floor 18+', event_id: 2, quantity_available: 5, per_type_cap: null },
      ],
      age_requirements: [
        { selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
        { selling_ticket_type_id: 2, admission_event_id: 2, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: multiAgeLookup })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByLabelText('Club 21+ quantity for Recipient 1')).toBeTruthy())

    // Zero out 21+ so only 18+ is selected
    const clubQty = screen.getByLabelText('Club 21+ quantity for Recipient 1')
    await user.clear(clubQty)
    await user.type(clubQty, '0')

    // Confirm for 18+
    const checkbox = screen.getByRole('checkbox')
    await user.click(checkbox)
    expect(checkbox.checked).toBe(true)
    expect(screen.getByText('Claim Tickets').disabled).toBe(false)

    // Set 21+ quantity back to 1 -> checkbox MUST immediately uncheck and disable submit
    await user.clear(clubQty)
    await user.type(clubQty, '1')
    expect(checkbox.checked).toBe(false)
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)

    // Re-check for both 18+ and 21+
    await user.click(checkbox)
    expect(checkbox.checked).toBe(true)
    expect(screen.getByText('Claim Tickets').disabled).toBe(false)

    // Add a second recipient (starts with restricted tickets) -> checkbox MUST immediately uncheck
    await user.click(screen.getByText(/Add another recipient/))
    expect(checkbox.checked).toBe(false)
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)
  })

  it('reconciles recipient lines to empty when all stock disappears on age refresh', async () => {
    window.location.hash = '#token=test-token-123'
    const lookupWithAge = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' }],
    }
    const emptyLinesLookup = {
      ...lookupResponse,
      lines: [],
      age_requirements: [],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: lookupWithAge })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Please refresh', code: 'age_confirmation_refresh_required', attempt_not_issued: true } },
      })
      .mockResolvedValueOnce({ data: emptyLinesLookup })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Recipient 1 needs between 1 and 20 ticket lines.', attempt_not_issued: true } },
      })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Please refresh to confirm age')).toBeTruthy())
    expect(screen.queryByLabelText('GA quantity for Recipient 1')).toBeNull()

    // Submit after empty refresh must send empty lines (no stale positive quantities)
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(4))
    expect(apiClient.post.mock.calls[3][1].recipients[0].lines).toEqual([])
  })

  it('recovers cleanly from a failed age refresh via Retry refresh while preserving recipient identity', async () => {
    window.location.hash = '#token=test-token-123'
    const lookupWithAge = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 18, rule_version: 1, disclosure_version: 'age-photo-id-v1' }],
    }
    const refreshedLookup = {
      ...lookupResponse,
      age_requirements: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 21, rule_version: 2, disclosure_version: 'age-photo-id-v1' }],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: lookupWithAge })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Please refresh', code: 'age_confirmation_refresh_required', attempt_not_issued: true } },
      })
      .mockRejectedValueOnce({ response: { status: 503, data: { error: 'Temporary lookup outage' } } })
      .mockResolvedValueOnce({ data: refreshedLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.type(screen.getByPlaceholderText('Phone (optional)'), '671-555-0100')
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))

    // Lookup error is preserved (not overwritten), submit is disabled, Retry refresh is shown
    await waitFor(() => expect(screen.getByText('Temporary lookup outage')).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').value).toBe('Ana Cruz')
    expect(screen.getByPlaceholderText('Email address').value).toBe('ana@test.com')
    expect(screen.getByPlaceholderText('Phone (optional)').value).toBe('671-555-0100')
    expect(screen.getByText('Claim Tickets').disabled).toBe(true)

    // Click Retry refresh -> succeeds with updated 21+ requirement
    await user.click(screen.getByRole('button', { name: 'Retry refresh' }))
    await waitFor(() => expect(screen.getByText('21+ · photo ID required')).toBeTruthy())
    expect(screen.getByRole('checkbox').checked).toBe(false)

    // Re-confirm and submit succeeds
    await user.click(screen.getByRole('checkbox'))
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
  })

  it('disambiguates accessible quantity labels with event_title when two events share a ticket type name', async () => {
    window.location.hash = '#token=test-token-123'
    const twoEventLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, event_title: 'Night 1', quantity_available: 5, per_type_cap: null },
        { allocation_id: 11, ticket_type_id: 2, ticket_type_name: 'GA', event_id: 2, event_title: 'Night 2', quantity_available: 5, per_type_cap: null },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: twoEventLookup })

    mount()
    await waitFor(() => expect(screen.getByLabelText('GA (Night 1) quantity for Recipient 1')).toBeTruthy())
    expect(screen.getByLabelText('GA (Night 2) quantity for Recipient 1')).toBeTruthy()
    expect(screen.getByText('GA (Night 1)')).toBeTruthy()
    expect(screen.getByText('GA (Night 2)')).toBeTruthy()
  })

  it('disambiguates visible labels and aria-labels by local date/time when two events share the same title', async () => {
    window.location.hash = '#token=same-title-events-token'
    const sameTitleLookup = {
      ...lookupResponse,
      lines: [
        {
          allocation_id: 10,
          ticket_type_id: 1,
          ticket_type_name: 'GA',
          event_id: 1,
          event_title: 'Summer Show',
          event_starts_at: '2026-07-10T09:00:00Z',
          event_timezone: 'Pacific/Guam',
          quantity_available: 5,
          per_type_cap: null,
        },
        {
          allocation_id: 11,
          ticket_type_id: 2,
          ticket_type_name: 'GA',
          event_id: 2,
          event_title: 'Summer Show',
          event_starts_at: '2026-07-11T09:00:00Z',
          event_timezone: 'Pacific/Guam',
          quantity_available: 5,
          per_type_cap: null,
        },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: sameTitleLookup })

    mount()
    await waitFor(() => expect(screen.getAllByText(/GA \(Summer Show · /)).toHaveLength(2))

    const labels = screen.getAllByText(/GA \(Summer Show · /).map(el => el.textContent)
    expect(labels[0]).not.toBe(labels[1])
    expect(labels[0]).toContain('Jul 10, 2026')
    expect(labels[1]).toContain('Jul 11, 2026')

    const inputs = screen.getAllByRole('spinbutton')
    expect(inputs).toHaveLength(2)
    const ariaLabels = inputs.map(input => input.getAttribute('aria-label'))
    expect(ariaLabels[0]).not.toBe(ariaLabels[1])
    expect(ariaLabels[0]).toContain('Summer Show')
    expect(ariaLabels[0]).toContain('Jul 10, 2026')
    expect(ariaLabels[1]).toContain('Summer Show')
    expect(ariaLabels[1]).toContain('Jul 11, 2026')
  })

  it('blocks claim submission and shows localized error when sessionStorage.setItem fails', async () => {
    window.location.hash = '#token=storage-blocked-token'
    apiClient.post.mockResolvedValueOnce({ data: lookupResponse })

    const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new DOMException('QuotaExceededError', 'QuotaExceededError')
    })

    try {
      mount()
      const user = userEvent.setup()

      await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
      await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
      await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
      await user.click(screen.getByText('Claim Tickets'))

      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      // Only the initial lookup call occurred; /sponsor_claims was NEVER called
      expect(apiClient.post).toHaveBeenCalledTimes(1)
      expect(apiClient.post.mock.calls[0][0]).toBe('/sponsor_claims/lookup')
    } finally {
      setItemSpy.mockRestore()
    }
  })

  it('falls back to pure-JS SHA-256 when crypto.subtle is unavailable or rejects, producing the exact same storage key', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'fallback-sha256-token-123'
    const expectedKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`
    const expectedPkgKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))

    const originalCrypto = globalThis.crypto
    Object.defineProperty(globalThis, 'crypto', {
      value: { subtle: { digest: vi.fn().mockRejectedValue(new Error('SubtleCrypto blocked')) } },
      configurable: true,
    })

    try {
      mount()
      const user = userEvent.setup()

      await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
      await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
      await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
      await user.click(screen.getByText('Claim Tickets'))

      await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
      expect(window.sessionStorage.length).toBe(2)
      const submittedKey = apiClient.post.mock.calls[1][1].idempotency_key
      expect(JSON.parse(window.sessionStorage.getItem(expectedKey))).toEqual({ pending: true, key: submittedKey })
      expect(JSON.parse(window.sessionStorage.getItem(expectedPkgKey))).toEqual({
        pending: true,
        key: submittedKey,
        tokenStorageKey: expectedKey,
      })
    } finally {
      Object.defineProperty(globalThis, 'crypto', { value: originalCrypto, configurable: true })
    }
  })

  it('rotates idempotency_key on same-page retry after confirmed attempt_not_issued: true without requiring field edits', async () => {
    window.location.hash = '#token=rotate-on-not-issued'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'This claim was rejected; review the details and try again.', attempt_not_issued: true } },
      })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText(/This claim was rejected/)).toBeTruthy())
    const firstKey = apiClient.post.mock.calls[1][1].idempotency_key
    expect(window.sessionStorage.length).toBe(0)

    // Retry immediately without editing any field -> MUST send a fresh idempotency_key
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    const secondKey = apiClient.post.mock.calls[2][1].idempotency_key
    expect(secondKey).not.toBe(firstKey)
  })

  it('refreshes availability while preserving recipient inputs and rotates key on removed hold attempt_not_issued: true', async () => {
    window.location.hash = '#token=removed-hold-refresh'
    const twoHoldLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 5, per_type_cap: null },
        { allocation_id: 11, ticket_type_id: 2, ticket_type_name: 'VIP', event_id: 1, quantity_available: 3, per_type_cap: null },
      ],
    }
    const oneHoldLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 5, per_type_cap: null },
      ],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: twoHoldLookup })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: { error: 'This hold is not linked to the package.', code: 'availability_changed', attempt_not_issued: true },
        },
      })
      .mockResolvedValueOnce({ data: oneHoldLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByLabelText('VIP quantity for Recipient 1')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.type(screen.getByPlaceholderText('Phone (optional)'), '671-555-0100')
    await user.click(screen.getByText('Claim Tickets'))

    // Error shown, availability refreshed (VIP hold stripped), recipient fields preserved
    await waitFor(() => expect(screen.getByText('This hold is not linked to the package.')).toBeTruthy())
    expect(screen.queryByLabelText('VIP quantity for Recipient 1')).toBeNull()
    expect(screen.getByLabelText('GA quantity for Recipient 1').value).toBe('1')
    expect(screen.getByPlaceholderText('Full name').value).toBe('Ana Cruz')
    expect(screen.getByPlaceholderText('Email address').value).toBe('ana@test.com')
    expect(screen.getByPlaceholderText('Phone (optional)').value).toBe('671-555-0100')
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')

    const firstKey = apiClient.post.mock.calls[1][1].idempotency_key

    // Submitting again sends only remaining GA hold and a fresh idempotency_key
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    const secondPayload = apiClient.post.mock.calls[3][1]
    expect(secondPayload.idempotency_key).not.toBe(firstKey)
    expect(secondPayload.recipients[0].lines).toEqual([{ allocation_id: 10, quantity: 1 }])
  })

  it('holds page in storage-blocked state when mount sessionStorage.getItem throws and recovers the original pending marker once readable', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'unreadable-mount-recovery-token'
    const storageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`
    const originalKey = 'claim-original-pending-key-999'

    window.sessionStorage.setItem(storageKey, JSON.stringify({ pending: true, key: originalKey }))
    window.location.hash = `#token=${rawToken}`

    apiClient.post.mockResolvedValueOnce({
      data: {
        ...lookupResponse,
        pending_attempt: { status: 'completed', receipt: receiptResponse.receipt },
      },
    })

    let blockReads = true
    const originalGetItem = Storage.prototype.getItem
    const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function mockGetItem(key) {
      if (blockReads) {
        throw new DOMException('SecurityError', 'SecurityError')
      }
      return originalGetItem.call(this, key)
    })

    try {
      mount()
      const user = userEvent.setup()

      // Mount must NOT open the editable form or call lookup while storage is unreadable
      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      expect(screen.queryByPlaceholderText('Full name')).toBeNull()
      expect(apiClient.post).not.toHaveBeenCalled()

      // Storage becomes readable again -> clicking Try again reads original marker & routes to recovery
      blockReads = false
      await user.click(screen.getByRole('button', { name: 'Try again' }))

      await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
      expect(apiClient.post).toHaveBeenCalledTimes(1)
      expect(apiClient.post.mock.calls[0][0]).toBe('/sponsor_claims/lookup')
      expect(apiClient.post.mock.calls[0][1]).toEqual({ token: rawToken, idempotency_key: originalKey })
      expect(window.sessionStorage.length).toBe(0)
    } finally {
      getItemSpy.mockRestore()
    }
  })

  it('pre-submit guard routes an existing pending marker to recovery and blocks unreadable storage without calling POST /sponsor_claims', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'presubmit-guard-token'
    const storageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`
    const existingKey = 'claim-already-pending-key-777'

    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'completed', receipt: receiptResponse.receipt },
        },
      })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')

    // Case 1: storage becomes unreadable right before submit -> blocks with storageRequired, never posts /sponsor_claims
    const originalGetItem = Storage.prototype.getItem
    let failGet = true
    const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function mockGetItem(key) {
      if (failGet) {
        throw new DOMException('SecurityError', 'SecurityError')
      }
      return originalGetItem.call(this, key)
    })

    try {
      await user.click(screen.getByText('Claim Tickets'))
      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      expect(apiClient.post).toHaveBeenCalledTimes(1)
      expect(apiClient.post.mock.calls[0][0]).toBe('/sponsor_claims/lookup')

      // Case 2: storage becomes readable and reveals a pre-existing pending marker (e.g. written prior to recovery)
      // Clicking Claim Tickets must NOT overwrite the marker or POST /sponsor_claims; it must recover original key!
      failGet = false
      window.sessionStorage.setItem(storageKey, JSON.stringify({ pending: true, key: existingKey }))

      await user.click(screen.getByText('Claim Tickets'))
      await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
      expect(apiClient.post).toHaveBeenCalledTimes(2)
      expect(apiClient.post.mock.calls[1][0]).toBe('/sponsor_claims/lookup')
      expect(apiClient.post.mock.calls[1][1]).toEqual({ token: rawToken, idempotency_key: existingKey })
    } finally {
      getItemSpy.mockRestore()
    }
  })

  it('treats corrupt non-empty sessionStorage marker conservatively with organizer guidance and no Try again or Check status button', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'corrupt-marker-token'
    const storageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`

    window.sessionStorage.setItem(storageKey, '{corrupt-json')
    window.location.hash = `#token=${rawToken}`

    mount()
    await waitFor(() => expect(
      screen.getByText(/cannot verify the status of a previous claim attempt in this tab/i)
    ).toBeTruthy())
    expect(screen.queryByPlaceholderText('Full name')).toBeNull()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(window.sessionStorage.getItem(storageKey)).toBe('{corrupt-json')
  })

  it('treats keyless {"pending":true} marker as corrupt with organizer guidance, preserving marker and showing no retry/check buttons', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'keyless-marker-token'
    const storageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`

    window.sessionStorage.setItem(storageKey, JSON.stringify({ pending: true }))
    window.location.hash = `#token=${rawToken}`

    mount()
    await waitFor(() => expect(
      screen.getByText(/cannot verify the status of a previous claim attempt in this tab/i)
    ).toBeTruthy())
    expect(screen.queryByPlaceholderText('Full name')).toBeNull()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(apiClient.post).not.toHaveBeenCalled()
    expect(window.sessionStorage.getItem(storageKey)).toBe(JSON.stringify({ pending: true }))
  })

  it('preserves unresolved pending-attempt guard across link rotation for the same package while allowing a different package to open normally', async () => {
    const { createHash } = await import('node:crypto')
    const linkAToken = 'rotated-link-a-token'
    const linkBToken = 'rotated-link-b-token'
    const linkCToken = 'different-package-c-token'
    const linkAStorageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${linkAToken}`).digest('hex')}`
    const pkgOneStorageKey = `sponsor_claim_pkg_${createHash('sha256').update('pkg:1').digest('hex')}`

    const pkgTwoLookup = {
      ...lookupResponse,
      package: { id: 2, name: 'Other Pkg', sponsor_name: 'Other Corp' },
      lines: [{ allocation_id: 20, ticket_type_id: 2, ticket_type_name: 'VIP', event_id: 2, quantity_available: 4, per_type_cap: null }],
    }

    apiClient.post
      // 1. Link A initial lookup + lost submit
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      // 2. Link B (same package 1) initial lookup + automatic recovery lookup returning unknown
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'unknown' },
        },
      })
      // 3. Link C (different package 2) initial lookup + normal submit
      .mockResolvedValueOnce({ data: pkgTwoLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    // Step 1: Submit on link A and lose response -> package 1 marker persisted
    window.location.hash = `#token=${linkAToken}`
    const mountA = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())

    const keyFromLinkA = apiClient.post.mock.calls[1][1].idempotency_key
    expect(JSON.parse(window.sessionStorage.getItem(pkgOneStorageKey))).toEqual({
      pending: true,
      key: keyFromLinkA,
      tokenStorageKey: linkAStorageKey,
    })

    // Step 2: Organizer rotates link A -> link B for the SAME package.id = 1
    mountA.unmount()
    window.location.hash = `#token=${linkBToken}`
    const mountB = mount()

    await waitFor(() => expect(
      screen.getByText(/could not be verified with this link/i)
    ).toBeTruthy())

    // Recovery lookup ran automatically with link B + link A's key
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[2][1]).toEqual({ token: linkBToken })
    expect(apiClient.post.mock.calls[3][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[3][1]).toEqual({ token: linkBToken, idempotency_key: keyFromLinkA })

    // Form stays locked, no Check status button (receipts stay bound to original link), package marker preserved
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(true)
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(JSON.parse(window.sessionStorage.getItem(pkgOneStorageKey))).toEqual({
      pending: true,
      key: keyFromLinkA,
      tokenStorageKey: linkAStorageKey,
    })

    // Programmatic submit on link B cannot fire POST /sponsor_claims
    fireEvent.submit(screen.getByRole('button', { name: 'Claim Tickets' }).closest('form'))
    await new Promise(resolve => setTimeout(resolve, 20))
    expect(apiClient.post).toHaveBeenCalledTimes(4)

    // Step 3: Link C for a DIFFERENT package (id: 2) opens normally and can submit cleanly
    mountB.unmount()
    window.location.hash = `#token=${linkCToken}`
    mount()

    await waitFor(() => expect(screen.getByText(/Other Corp .* Other Pkg/)).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false)
    expect(screen.queryByRole('alert')).toBeNull()
    await user.type(screen.getByPlaceholderText('Full name'), 'Ben Reyes')
    await user.type(screen.getByPlaceholderText('Email address'), 'ben@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(apiClient.post.mock.calls[5][0]).toBe('/sponsor_claims')
    expect(apiClient.post.mock.calls[5][1].token).toBe(linkCToken)
    // Package 1 marker is still preserved untouched
    expect(JSON.parse(window.sessionStorage.getItem(pkgOneStorageKey))).toEqual({
      pending: true,
      key: keyFromLinkA,
      tokenStorageKey: linkAStorageKey,
    })
  })

  it('trims fragment token so trailing %20 and canonical links share the same recovery marker', async () => {
    const canonicalToken = 'canonical-token-abc'
    window.location.hash = `#token=${canonicalToken}%20`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'completed', receipt: receiptResponse.receipt },
        },
      })

    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    expect(apiClient.post.mock.calls[0][1]).toEqual({ token: canonicalToken })

    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())

    const submittedKey = apiClient.post.mock.calls[1][1].idempotency_key
    expect(apiClient.post.mock.calls[1][1].token).toBe(canonicalToken)

    // Reopen with canonical link (no trailing space) -> must find exact same recovery marker!
    firstMount.unmount()
    window.location.hash = `#token=${canonicalToken}`
    mount()

    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[2][1]).toEqual({ token: canonicalToken, idempotency_key: submittedKey })
    expect(window.sessionStorage.length).toBe(0)
  })

  it('switches claim state, resets form, and invalidates stale requests when the URL fragment token changes', async () => {
    const pkgOneLookup = {
      ...lookupResponse,
      package: { id: 1, name: 'Package One', sponsor_name: 'Sponsor One' },
    }
    const pkgTwoLookup = {
      ...lookupResponse,
      package: { id: 2, name: 'Package Two', sponsor_name: 'Sponsor Two' },
      lines: [{ allocation_id: 20, ticket_type_id: 2, ticket_type_name: 'VIP', event_id: 2, quantity_available: 4, per_type_cap: null }],
    }

    let rejectTokenOneSubmit
    apiClient.post
      .mockResolvedValueOnce({ data: pkgOneLookup })
      .mockReturnValueOnce(new Promise((_, reject) => { rejectTokenOneSubmit = reject }))
      .mockResolvedValueOnce({ data: pkgTwoLookup })
      .mockResolvedValueOnce({ data: receiptResponse })

    let nav
    function NavHelper() {
      nav = useNavigate()
      return null
    }

    render(
      <MemoryRouter initialEntries={['/claim#token=token-one']}>
        <NavHelper />
        <SponsorClaimPage />
      </MemoryRouter>
    )
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByText(/Sponsor One .* Package One/)).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Old Claimant')
    await user.type(screen.getByPlaceholderText('Email address'), 'old@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Claiming...')).toBeTruthy())

    const tokenOneKey = apiClient.post.mock.calls[1][1].idempotency_key

    // Navigate to a second claim token in the same tab while mounted
    nav('/claim#token=token-two')

    await waitFor(() => expect(screen.getByText(/Sponsor Two .* Package Two/)).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').value).toBe('')
    expect(screen.getByText('VIP')).toBeTruthy()
    expect(apiClient.post.mock.calls[2][1]).toEqual({ token: 'token-two' })

    // Delayed error from token-one must NOT overwrite token-two's state
    rejectTokenOneSubmit({ response: { status: 422, data: { error: 'Token one failed', attempt_not_issued: true } } })
    await new Promise(resolve => setTimeout(resolve, 20))
    expect(screen.queryByText('Token one failed')).toBeNull()

    // Submitting on token-two sends token-two with a fresh idempotency_key
    await user.type(screen.getByPlaceholderText('Full name'), 'New Claimant')
    await user.type(screen.getByPlaceholderText('Email address'), 'new@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(apiClient.post.mock.calls[3][1].token).toBe('token-two')
    expect(apiClient.post.mock.calls[3][1].idempotency_key).not.toBe(tokenOneKey)
  })

  it('does not let a delayed Attempt A refusal clear Attempt B recovery marker or mutate page state', async () => {
    const rawToken = 'delayed-attempt-a-token'
    window.location.hash = `#token=${rawToken}`

    let rejectAttemptA
    let resolveAttemptB
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockReturnValueOnce(new Promise((_, reject) => { rejectAttemptA = reject }))
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })
      .mockReturnValueOnce(new Promise(resolve => { resolveAttemptB = resolve }))

    // Mount 1: submit Attempt A (in-flight, marker written with key A)
    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Claiming...')).toBeTruthy())

    const attemptAKey = apiClient.post.mock.calls[1][1].idempotency_key
    const keysA = [window.sessionStorage.key(0), window.sessionStorage.key(1)]
    const storageKey = keysA.find(k => k.startsWith('sponsor_claim_pending_'))
    const pkgStorageKey = keysA.find(k => k.startsWith('sponsor_claim_pkg_'))
    expect(JSON.parse(window.sessionStorage.getItem(storageKey))).toEqual({ pending: true, key: attemptAKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: attemptAKey,
      tokenStorageKey: storageKey,
    })

    // Claimant navigates away and returns -> recovery sees not_issued for A, clears A, claimant submits Attempt B
    firstMount.unmount()
    mount()
    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Claiming...')).toBeTruthy())

    const attemptBKey = apiClient.post.mock.calls[3][1].idempotency_key
    expect(attemptBKey).not.toBe(attemptAKey)
    expect(JSON.parse(window.sessionStorage.getItem(storageKey))).toEqual({ pending: true, key: attemptBKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: attemptBKey,
      tokenStorageKey: storageKey,
    })

    // Now Attempt A's delayed attempt_not_issued refusal arrives -> MUST NOT clear Attempt B's markers or show A's error!
    rejectAttemptA({
      response: {
        status: 422,
        data: { error: 'Not enough tickets for Attempt A', code: 'availability_changed', attempt_not_issued: true },
      },
    })
    await new Promise(resolve => setTimeout(resolve, 20))

    expect(JSON.parse(window.sessionStorage.getItem(storageKey))).toEqual({ pending: true, key: attemptBKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: attemptBKey,
      tokenStorageKey: storageKey,
    })
    expect(screen.queryByText('Not enough tickets for Attempt A')).toBeNull()
    expect(screen.getByText('Claiming...')).toBeTruthy()

    // Attempt B settles cleanly and clears its own marker
    resolveAttemptB({ data: receiptResponse })
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(window.sessionStorage.length).toBe(0)
  })

  it('blocks whitespace-only recipient name client-side without locking the form or writing a pending marker', async () => {
    window.location.hash = '#token=whitespace-name-token'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    const nameInput = screen.getByPlaceholderText('Full name')
    const emailInput = screen.getByPlaceholderText('Email address')
    await user.type(nameInput, '   ')
    await user.type(emailInput, 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Recipient 1 needs a name.')).toBeTruthy())
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(window.sessionStorage.length).toBe(0)
    expect(nameInput.closest('fieldset').disabled).toBe(false)

    // Correct name and submit succeeds immediately without reload
    await user.clear(nameInput)
    await user.type(nameInput, 'Ana Cruz')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(apiClient.post.mock.calls[1][1].recipients[0].name).toBe('Ana Cruz')
  })

  it('allows same-page recovery after server 422 without attempt_not_issued and preserves form inputs with a rotated key', async () => {
    window.location.hash = '#token=preflight-422-recovery'
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Recipient 1 needs a valid email address.' } },
      })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })
      .mockResolvedValueOnce({ data: receiptResponse })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'placeholder@example.invalid')
    await user.type(screen.getByPlaceholderText('Phone (optional)'), '671-555-0199')
    const qtyInput = screen.getByLabelText('GA quantity for Recipient 1')
    await user.clear(qtyInput)
    await user.type(qtyInput, '3')
    await user.click(screen.getByText('Claim Tickets'))

    // Refused without attempt_not_issued -> locked with same-page status check button
    await waitFor(() => expect(screen.getByText('Recipient 1 needs a valid email address.')).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    const firstKey = apiClient.post.mock.calls[1][1].idempotency_key

    // Click "Check previous claim status" -> server returns not_issued -> unlocks AND preserves form inputs!
    await user.click(screen.getByRole('button', { name: 'Check previous claim status' }))
    await waitFor(() => expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false))
    expect(apiClient.post.mock.calls[2][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[2][1]).toEqual({ token: 'preflight-422-recovery', idempotency_key: firstKey })
    expect(window.sessionStorage.length).toBe(0)

    // Typed recipient fields and quantity are preserved
    expect(screen.getByPlaceholderText('Full name').value).toBe('Ana Cruz')
    expect(screen.getByPlaceholderText('Email address').value).toBe('placeholder@example.invalid')
    expect(screen.getByPlaceholderText('Phone (optional)').value).toBe('671-555-0199')
    expect(screen.getByLabelText('GA quantity for Recipient 1').value).toBe('3')

    // Fix the email and resubmit -> succeeds with a rotated fresh idempotency_key
    const emailInput = screen.getByPlaceholderText('Email address')
    await user.clear(emailInput)
    await user.type(emailInput, 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByText('Tickets claimed successfully!')).toBeTruthy())
    const secondPayload = apiClient.post.mock.calls[3][1]
    expect(secondPayload.idempotency_key).not.toBe(firstKey)
    expect(secondPayload.recipients[0].email).toBe('ana@test.com')
    expect(secondPayload.recipients[0].lines).toEqual([{ allocation_id: 10, quantity: 3 }])
  })

  it('keeps the durable reload marker on 409 claim_conflict during an unresolved retry and recovers original key on reload', async () => {
    const rawToken = 'unresolved-conflict-reload-token'
    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockRejectedValueOnce({
        response: { status: 409, data: { error: 'This claim key was used with different details.', code: 'claim_conflict' } },
      })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'completed', receipt: receiptResponse.receipt },
        },
      })

    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    // Lost response -> form locked with durable markers in sessionStorage
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    const originalKey = apiClient.post.mock.calls[1][1].idempotency_key
    expect(window.sessionStorage.length).toBe(2)
    const conflictKeys = [window.sessionStorage.key(0), window.sessionStorage.key(1)]
    const storageKey = conflictKeys.find(k => k.startsWith('sponsor_claim_pending_'))
    const pkgStorageKey = conflictKeys.find(k => k.startsWith('sponsor_claim_pkg_'))
    expect(JSON.parse(window.sessionStorage.getItem(storageKey))).toEqual({ pending: true, key: originalKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: originalKey,
      tokenStorageKey: storageKey,
    })

    // Same-key retry gets 409 claim_conflict -> markers MUST remain in sessionStorage and form stays locked
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByText('This claim key was used with different details.')).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    expect(screen.getByRole('button', { name: 'Check previous claim status' })).toBeTruthy()
    expect(window.sessionStorage.length).toBe(2)
    expect(JSON.parse(window.sessionStorage.getItem(storageKey))).toEqual({ pending: true, key: originalKey })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: originalKey,
      tokenStorageKey: storageKey,
    })

    // Simulate reload (unmount & remount) -> MUST send originalKey to /sponsor_claims/lookup instead of opening an ordinary form
    firstMount.unmount()
    mount()

    await waitFor(() => expect(screen.getByText('Tickets already claimed')).toBeTruthy())
    expect(apiClient.post.mock.calls[3][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[3][1]).toEqual({ token: rawToken, idempotency_key: originalKey })
    expect(window.sessionStorage.length).toBe(0)
  })

  it('serializes status lookup and submit while ignoring late transient retry responses after terminal not_issued recovery', async () => {
    const rawToken = 'serialize-status-and-retry-token'
    window.location.hash = `#token=${rawToken}`

    let resolveStatusLookup
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockReturnValueOnce(new Promise(resolve => { resolveStatusLookup = resolve }))

    const firstMount = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    const submitButton = screen.getByRole('button', { name: 'Claim Tickets' })
    const statusButton = screen.getByRole('button', { name: 'Check previous claim status' })

    // Part 1: While status check is in flight, submit button is disabled and programmatic form submit cannot fire
    await user.click(statusButton)
    await waitFor(() => expect(submitButton.disabled).toBe(true))
    expect(statusButton.disabled).toBe(true)
    expect(apiClient.post).toHaveBeenCalledTimes(3)

    fireEvent.submit(submitButton.closest('form'))
    await new Promise(resolve => setTimeout(resolve, 20))
    expect(apiClient.post).toHaveBeenCalledTimes(3)

    // Terminal not_issued recovery unlocks the form cleanly
    resolveStatusLookup({
      data: {
        ...lookupResponse,
        pending_attempt: { status: 'not_issued' },
      },
    })
    await waitFor(() => expect(screen.queryByRole('note')).toBeNull())
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false)
    expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(false)
    expect(window.sessionStorage.length).toBe(0)

    // Part 2: An in-flight retry settling transiently AFTER terminal not_issued recovery must be ignored
    let rejectLateRetry
    apiClient.post
      .mockRejectedValueOnce(new Error('Network Timeout'))
      .mockReturnValueOnce(new Promise((_, reject) => { rejectLateRetry = reject }))
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })

    await user.click(screen.getByRole('button', { name: 'Claim Tickets' }))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    const retryKey = apiClient.post.mock.calls[3][1].idempotency_key

    // Start same-key retry (stays in flight) -> status check button must be disabled
    await user.click(screen.getByRole('button', { name: 'Claim Tickets' }))
    await waitFor(() => expect(screen.getByText('Claiming...')).toBeTruthy())
    expect(screen.getByRole('button', { name: 'Check previous claim status' }).disabled).toBe(true)

    // Terminal not_issued recovery occurs on remount and unlocks the form
    firstMount.unmount()
    mount()
    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    expect(apiClient.post.mock.calls[5][0]).toBe('/sponsor_claims/lookup')
    expect(apiClient.post.mock.calls[5][1]).toEqual({ token: rawToken, idempotency_key: retryKey })
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false)
    expect(screen.queryByRole('note')).toBeNull()
    expect(window.sessionStorage.length).toBe(0)

    // Late transient failure from the previous in-flight retry arrives -> MUST be ignored
    rejectLateRetry(new Error('Late Transient Timeout'))
    await new Promise(resolve => setTimeout(resolve, 20))

    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false)
    expect(screen.queryByRole('note')).toBeNull()
    expect(screen.queryByRole('alert')).toBeNull()
    expect(screen.queryByText('Late Transient Timeout')).toBeNull()
    expect(window.sessionStorage.length).toBe(0)
  })

  it('never commits the previous token recipient form to the DOM on the very first commit after fragment change', async () => {
    const pkgALookup = {
      ...lookupResponse,
      package: { id: 1, name: 'Package A', sponsor_name: 'Sponsor A' },
    }
    const pkgBLookup = {
      ...lookupResponse,
      package: { id: 2, name: 'Package B', sponsor_name: 'Sponsor B' },
    }

    let resolveTokenBLookup
    apiClient.post
      .mockResolvedValueOnce({ data: pkgALookup })
      .mockReturnValueOnce(new Promise(resolve => { resolveTokenBLookup = resolve }))

    let nav
    const observedCommits = []
    function NavHelper() {
      nav = useNavigate()
      return null
    }
    function CommitObserver() {
      const location = useLocation()
      useLayoutEffect(() => {
        const nameInput = document.querySelector('input[placeholder="Full name"]')
        observedCommits.push({
          hash: location.hash,
          inputValue: nameInput ? nameInput.value : null,
          bodyText: document.body.textContent,
        })
      })
      return null
    }

    render(
      <MemoryRouter initialEntries={['/claim#token=token-a']}>
        <NavHelper />
        <SponsorClaimPage />
        <CommitObserver />
      </MemoryRouter>
    )
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByText(/Sponsor A .* Package A/)).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Alice Secret')
    expect(screen.getByPlaceholderText('Full name').value).toBe('Alice Secret')

    // Switch fragment from #token=token-a to #token=token-b while token-b lookup is still pending
    nav('/claim#token=token-b')
    await waitFor(() => expect(screen.getByText('Loading claim details...')).toBeTruthy())

    const tokenBCommits = observedCommits.filter(c => c.hash === '#token=token-b')
    expect(tokenBCommits.length).toBeGreaterThan(0)
    tokenBCommits.forEach((commit) => {
      expect(commit.inputValue).not.toBe('Alice Secret')
      expect(commit.bodyText).not.toContain('Alice Secret')
      expect(commit.bodyText).not.toContain('Sponsor A')
    })

    // Resolve token-b lookup and confirm fresh empty form renders cleanly
    resolveTokenBLookup({ data: pkgBLookup })
    await waitFor(() => expect(screen.getByText(/Sponsor B .* Package B/)).toBeTruthy())
    expect(screen.getByPlaceholderText('Full name').value).toBe('')
  })

  it('shows included-night waiver notice for a selected series pass when night B direct allocation is sold out, and hides it when only event C is selected', async () => {
    window.location.hash = '#token=pass-included-night-waiver'
    const seriesPassLookup = {
      ...lookupResponse,
      lines: [
        { allocation_id: 101, ticket_type_id: 10, ticket_type_name: 'Series Pass', event_id: 1, quantity_available: 4, per_type_cap: null },
        { allocation_id: 103, ticket_type_id: 30, ticket_type_name: 'Event C GA', event_id: 3, quantity_available: 4, per_type_cap: null },
      ],
      waiver_requirements: [
        {
          event_id: 2,
          waiver_id: 200,
          title: 'Night B General Waiver',
          ticket_type_ids: [],
          applicable_ticket_type_ids: [10, 20],
        },
      ],
    }
    apiClient.post.mockResolvedValueOnce({ data: seriesPassLookup })

    mount()
    const user = userEvent.setup()

    // Both Series Pass and Event C default to qty 1 -> pass covers Night B so waiver notice is visible
    await waitFor(() => expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy())

    // Selecting pass-only (zero out Event C) -> Night B waiver notice remains visible
    const eventCQty = screen.getByLabelText('Event C GA quantity for Recipient 1')
    await user.clear(eventCQty)
    await user.type(eventCQty, '0')
    expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy()

    // Deselect Series Pass and select only Event C -> Night B waiver notice disappears
    const passQty = screen.getByLabelText('Series Pass quantity for Recipient 1')
    await user.clear(passQty)
    await user.type(passQty, '0')
    await user.clear(eventCQty)
    await user.type(eventCQty, '1')
    expect(screen.queryByText('Required waivers will be sent to each recipient by email.')).toBeNull()

    // Re-select Series Pass -> Night B waiver notice reappears
    await user.clear(passQty)
    await user.type(passQty, '1')
    expect(screen.getByText('Required waivers will be sent to each recipient by email.')).toBeTruthy()
  })

  it('clears both package marker and originating link A token marker on rotated link B not_issued recovery without removing foreign keys', async () => {
    const { createHash } = await import('node:crypto')
    const linkAToken = 'rotated-clear-link-a'
    const linkBToken = 'rotated-clear-link-b'
    const linkAStorageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${linkAToken}`).digest('hex')}`
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    apiClient.post
      // 1. Link A lookup + lost submit
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))
      // 2. Link B lookup + recovery returning not_issued
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })

    window.location.hash = `#token=${linkAToken}`
    const mountA = mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())

    const keyFromLinkA = apiClient.post.mock.calls[1][1].idempotency_key
    expect(window.sessionStorage.length).toBe(2)
    expect(JSON.parse(window.sessionStorage.getItem(linkAStorageKey))).toEqual({ pending: true, key: keyFromLinkA })
    expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
      pending: true,
      key: keyFromLinkA,
      tokenStorageKey: linkAStorageKey,
    })

    // Rotate to link B for the same package and resolve not_issued -> BOTH markers must be removed
    mountA.unmount()
    window.location.hash = `#token=${linkBToken}`
    const mountB = mount()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false))
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBeNull()
    expect(window.sessionStorage.getItem(linkAStorageKey)).toBeNull()
    expect(window.sessionStorage.length).toBe(0)

    // Foreign-key guard: if link A's token marker already holds a newer key, rotated not_issued for old key MUST NOT remove it
    mountB.unmount()
    const oldKey = 'claim-old-key-111'
    const newerKey = 'claim-newer-key-222'
    window.sessionStorage.setItem(linkAStorageKey, JSON.stringify({ pending: true, key: newerKey }))
    window.sessionStorage.setItem(pkgStorageKey, JSON.stringify({
      pending: true,
      key: oldKey,
      tokenStorageKey: linkAStorageKey,
    }))

    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockResolvedValueOnce({
        data: {
          ...lookupResponse,
          pending_attempt: { status: 'not_issued' },
        },
      })

    window.location.hash = `#token=${linkBToken}`
    mount()
    await waitFor(() => expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false))
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBeNull()
    expect(JSON.parse(window.sessionStorage.getItem(linkAStorageKey))).toEqual({ pending: true, key: newerKey })
  })

  it('rolls back newly written token marker when package marker setItem throws before write', async () => {
    window.location.hash = '#token=pkg-setitem-fail-token'
    apiClient.post.mockResolvedValueOnce({ data: lookupResponse })

    mount()
    const user = userEvent.setup()
    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')

    const originalSetItem = Storage.prototype.setItem
    const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function mockSetItem(key, value) {
      if (key.startsWith('sponsor_claim_pkg_')) {
        throw new DOMException('QuotaExceededError', 'QuotaExceededError')
      }
      return originalSetItem.call(this, key, value)
    })

    try {
      await user.click(screen.getByText('Claim Tickets'))
      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      expect(window.sessionStorage.length).toBe(0)
      expect(apiClient.post).toHaveBeenCalledTimes(1)
      expect(apiClient.post.mock.calls[0][0]).toBe('/sponsor_claims/lookup')
    } finally {
      setItemSpy.mockRestore()
    }
  })

  it('rolls back BOTH token and package markers when package read-back verification getItem throws', async () => {
    window.location.hash = '#token=pkg-readback-fail-token'
    apiClient.post.mockResolvedValueOnce({ data: lookupResponse })

    mount()
    const user = userEvent.setup()
    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')

    const originalSetItem = Storage.prototype.setItem
    const originalGetItem = Storage.prototype.getItem
    let pkgWritten = false
    const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function mockSetItem(key, value) {
      originalSetItem.call(this, key, value)
      if (key.startsWith('sponsor_claim_pkg_')) {
        pkgWritten = true
      }
    })
    const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function mockGetItem(key) {
      if (pkgWritten && key.startsWith('sponsor_claim_pkg_')) {
        throw new DOMException('SecurityError', 'SecurityError')
      }
      return originalGetItem.call(this, key)
    })

    try {
      await user.click(screen.getByText('Claim Tickets'))
      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      expect(pkgWritten).toBe(true)
      expect(window.sessionStorage.length).toBe(0)
      expect(apiClient.post).toHaveBeenCalledTimes(1)
      expect(apiClient.post.mock.calls[0][0]).toBe('/sponsor_claims/lookup')
    } finally {
      getItemSpy.mockRestore()
      setItemSpy.mockRestore()
    }
  })

  it('preserves pre-existing same-key markers on same-key retry when write or verification fails', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'same-key-retry-preserve-token'
    const tokenStorageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${rawToken}`).digest('hex')}`
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))
    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())

    const attemptKey = apiClient.post.mock.calls[1][1].idempotency_key
    expect(window.sessionStorage.length).toBe(2)

    const originalSetItem = Storage.prototype.setItem
    const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function mockSetItem(key, value) {
      if (key.startsWith('sponsor_claim_pkg_')) {
        throw new DOMException('QuotaExceededError', 'QuotaExceededError')
      }
      return originalSetItem.call(this, key, value)
    })

    try {
      await user.click(screen.getByRole('button', { name: 'Claim Tickets' }))
      await waitFor(() => expect(
        screen.getByText(/Browser session storage is required to safely claim tickets/)
      ).toBeTruthy())
      expect(JSON.parse(window.sessionStorage.getItem(tokenStorageKey))).toEqual({ pending: true, key: attemptKey })
      expect(JSON.parse(window.sessionStorage.getItem(pkgStorageKey))).toEqual({
        pending: true,
        key: attemptKey,
        tokenStorageKey,
      })
      expect(apiClient.post).toHaveBeenCalledTimes(2)
    } finally {
      setItemSpy.mockRestore()
    }
  })

  it('lets corrupt marker state take absolute precedence during an in-page retry and hides all recovery buttons while preserving corrupt bytes', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'corrupt-in-page-retry-token'
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Timeout'))

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByRole('note')).toBeTruthy())
    expect(screen.getByRole('button', { name: 'Check previous claim status' })).toBeTruthy()

    // Package marker becomes corrupt before user retries submit
    window.sessionStorage.setItem(pkgStorageKey, '{corrupt-json')
    await user.click(screen.getByRole('button', { name: 'Claim Tickets' }))

    await waitFor(() => expect(
      screen.getByText(/cannot verify the status of a previous claim attempt in this tab/i)
    ).toBeTruthy())
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Retry refresh' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
    expect(screen.queryByRole('note')).toBeNull()
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(true)
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBe('{corrupt-json')
    expect(apiClient.post).toHaveBeenCalledTimes(2)
  })

  it('hides Retry refresh and preserves corrupt bytes when availability refresh detects a corrupt package marker', async () => {
    const { createHash } = await import('node:crypto')
    const rawToken = 'corrupt-during-refresh-token'
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    window.location.hash = `#token=${rawToken}`
    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: {
            error: 'There are not enough tickets available.',
            code: 'availability_changed',
            attempt_not_issued: true,
          },
        },
      })
      .mockImplementationOnce(async () => {
        window.sessionStorage.setItem(pkgStorageKey, '{corrupt-refresh')
        return { data: lookupResponse }
      })

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(
      screen.getByText(/cannot verify the status of a previous claim attempt in this tab/i)
    ).toBeTruthy())
    expect(screen.queryByRole('button', { name: 'Retry refresh' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(true)
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBe('{corrupt-refresh')
  })

  it('clears storageBlocked and re-enables form after storage recovers and user clicks Retry refresh', async () => {
    window.location.hash = '#token=storage-recover-retry-refresh'
    const refreshedLookup = {
      ...lookupResponse,
      package: { id: 1, name: 'Acme Pkg Refreshed', sponsor_name: 'Acme Corp' },
      lines: [
        { allocation_id: 10, ticket_type_id: 1, ticket_type_name: 'GA', event_id: 1, quantity_available: 2, per_type_cap: null },
      ],
    }

    const originalGetItem = Storage.prototype.getItem
    let blockPkgRead = false
    const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function mockGetItem(key) {
      if (blockPkgRead && key.startsWith('sponsor_claim_pkg_')) {
        throw new DOMException('SecurityError', 'SecurityError')
      }
      return originalGetItem.call(this, key)
    })

    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: {
            error: 'There are not enough tickets available.',
            code: 'availability_changed',
            attempt_not_issued: true,
          },
        },
      })
      .mockImplementationOnce(async () => {
        blockPkgRead = true
        return { data: refreshedLookup }
      })
      .mockResolvedValueOnce({ data: refreshedLookup })

    try {
      mount()
      const user = userEvent.setup()

      await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
      await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
      await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
      await user.click(screen.getByText('Claim Tickets'))

      await waitFor(() => expect(screen.getByRole('button', { name: 'Retry refresh' })).toBeTruthy())
      expect(screen.getByText(/Browser session storage is required to safely claim tickets/)).toBeTruthy()
      expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
      expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(true)

      // Storage recovers -> clicking Retry refresh clears storageBlocked, renders refreshed package, and re-enables form
      blockPkgRead = false
      await user.click(screen.getByRole('button', { name: 'Retry refresh' }))

      await waitFor(() => expect(screen.getByText(/Acme Corp .* Acme Pkg Refreshed/)).toBeTruthy())
      expect(screen.queryByRole('button', { name: 'Retry refresh' })).toBeNull()
      expect(screen.queryByText(/Browser session storage is required to safely claim tickets/)).toBeNull()
      expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(false)
      expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(false)
    } finally {
      getItemSpy.mockRestore()
    }
  })

  it('keeps form locked and preserves both markers when same-link reload finds corrupt package JSON despite not_issued lookup', async () => {
    const { createHash } = await import('node:crypto')
    const token = 'reload-corrupt-pkg-token'
    window.location.hash = `#token=${token}`
    const tokenStorageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${token}`).digest('hex')}`
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`
    const originalTokenEntry = JSON.stringify({ pending: true, key: 'claim-reload-corrupt-1' })
    const corruptPkgEntry = '{corrupt-pkg-on-reload'
    window.sessionStorage.setItem(tokenStorageKey, originalTokenEntry)
    window.sessionStorage.setItem(pkgStorageKey, corruptPkgEntry)

    apiClient.post.mockResolvedValueOnce({
      data: {
        ...lookupResponse,
        pending_attempt: { status: 'not_issued' },
      },
    })

    mount()

    await waitFor(() => {
      expect(screen.getByText(/cannot verify the status of a previous claim attempt/i)).toBeTruthy()
    })
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Retry refresh' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Claim Tickets' })).toBeNull()
    expect(window.sessionStorage.getItem(tokenStorageKey)).toBe(originalTokenEntry)
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBe(corruptPkgEntry)
  })

  it('keeps form locked and preserves both markers when package marker corrupts while mounted status check is in flight', async () => {
    const { createHash } = await import('node:crypto')
    const token = 'inflight-status-corrupt-pkg'
    window.location.hash = `#token=${token}`
    const tokenStorageKey = `sponsor_claim_pending_${createHash('sha256').update(`sponsor-claim-pending:${token}`).digest('hex')}`
    const pkgStorageKey = `sponsor_claim_pkg_${createHash('sha256').update(`pkg:${lookupResponse.package.id}`).digest('hex')}`

    let resolveStatusCheck
    const statusPromise = new Promise(resolve => {
      resolveStatusCheck = resolve
    })

    apiClient.post
      .mockResolvedValueOnce({ data: lookupResponse })
      .mockRejectedValueOnce(new Error('Network Error'))
      .mockReturnValueOnce(statusPromise)

    mount()
    const user = userEvent.setup()

    await waitFor(() => expect(screen.getByPlaceholderText('Full name')).toBeTruthy())
    await user.type(screen.getByPlaceholderText('Full name'), 'Ana Cruz')
    await user.type(screen.getByPlaceholderText('Email address'), 'ana@test.com')
    await user.click(screen.getByText('Claim Tickets'))

    await waitFor(() => expect(screen.getByRole('button', { name: 'Check previous claim status' })).toBeTruthy())
    const originalTokenEntry = window.sessionStorage.getItem(tokenStorageKey)
    expect(originalTokenEntry).toBeTruthy()

    await user.click(screen.getByRole('button', { name: 'Check previous claim status' }))

    // Corrupt package marker while the status lookup is in flight
    window.sessionStorage.setItem(pkgStorageKey, '{corrupt-inflight')
    resolveStatusCheck({
      data: {
        ...lookupResponse,
        pending_attempt: { status: 'not_issued' },
      },
    })

    await waitFor(() => {
      expect(screen.getByText(/cannot verify the status of a previous claim attempt/i)).toBeTruthy()
    })
    expect(screen.queryByRole('button', { name: 'Check previous claim status' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Retry refresh' })).toBeNull()
    expect(screen.getByPlaceholderText('Full name').closest('fieldset').disabled).toBe(true)
    expect(screen.getByRole('button', { name: 'Claim Tickets' }).disabled).toBe(true)
    expect(window.sessionStorage.getItem(tokenStorageKey)).toBe(originalTokenEntry)
    expect(window.sessionStorage.getItem(pkgStorageKey)).toBe('{corrupt-inflight')
  })
})
