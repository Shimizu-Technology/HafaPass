import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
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
      waiver_requirements: [{ event_id: 1, waiver_id: 1, title: 'Safety Waiver' }],
    }
    apiClient.post.mockResolvedValueOnce({ data: lookupWithWaiver })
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
})
