import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
import AdminPrivacyPage from './AdminPrivacyPage'

vi.mock('../../api/client', async importOriginal => ({ ...await importOriginal(), default: { get: vi.fn(), post: vi.fn() } }))
vi.mock('../../hooks/usePlatformContext', () => {
  const beginRequest = () => ({ config: {}, current: () => true,
    handleError: () => false, release: () => {} })
  return { usePlatformRequests: () => ({ beginRequest }) }
})
vi.mock('./AdminLayout', () => ({ default: ({ children }) => <div>{children}</div> }))
vi.mock('./AdminSessionGate', () => ({ default: ({ Session, resourcePath }) => <Session identity={{}} resourcePath={resourcePath} /> }))

const request = { id: 7, kind: 'access', status: 'verified', user_id: 2, verified_at: 'now', result: {} }
const detail = { request, preview: { blockers: [], dry_run: true, deletion_disabled: true, retained: [], deleted: [] } }

beforeEach(() => {
  vi.clearAllMocks()
  apiClient.get.mockImplementation(path => Promise.resolve({ data: path.endsWith('/legal_holds') ? { holds: [] }
    : path.endsWith('/privacy_requests') ? { requests: [request] } : detail }))
  apiClient.post.mockResolvedValue({ data: { request } })
})

describe('admin privacy execution', () => {
  it('shows the server kill switch and prevents execution during dry-run', async () => {
    const user = userEvent.setup()
    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /access #7/ }))
    expect(screen.getByText('Deletion is disabled on this server')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Execute request' })).toBeDisabled()
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('executes a verified request when destructive retention is enabled', async () => {
    const user = userEvent.setup()
    apiClient.get.mockImplementation(path => Promise.resolve({ data: path.endsWith('/legal_holds') ? { holds: [] }
      : path.endsWith('/privacy_requests') ? { requests: [request] }
        : { ...detail, preview: { ...detail.preview, dry_run: false, deletion_disabled: false } } }))
    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /access #7/ }))
    await user.click(screen.getByRole('button', { name: 'Execute request' }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/admin/privacy_requests/7/execute',
      {}, expect.anything()))
  })

  it('does not offer admin verification for a guest without the email challenge', async () => {
    apiClient.get.mockImplementation(path => Promise.resolve({ data: path.endsWith('/legal_holds') ? { holds: [] }
      : path.endsWith('/privacy_requests') ? { requests: [{ ...request, user_id: null, verified_at: null }] }
        : { ...detail, request: { ...request, user_id: null, verified_at: null } } }))
    render(<AdminPrivacyPage />)
    await userEvent.click(await screen.findByRole('button', { name: /access #7/ }))
    expect(await screen.findByText(/guest must enter the code/)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Verify identity' })).not.toBeInTheDocument()
  })

  it('shows coarse external cleanup status, overdue review alert, and triggers one-click retry when eligible', async () => {
    const user = userEvent.setup()
    const deletionReq = {
      id: 19,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-19@privacy.invalid',
      user_id: 2,
      verified_at: '2026-12-01T00:00:00Z',
      executed_at: '2026-12-01T00:01:00Z',
      result: { manual_steps: ['S3 upload deletion', 'Confirmation email'] },
      external_cleanup: {
        state: 'action_required',
        retry_eligible: true,
        in_progress: false,
        review_at: '2026-12-08T00:01:00Z',
        review_overdue: true,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 2, pending: 0, failed: 1, uncertain: 0, held: 0, settled: 1 },
        providers: {
          clerk: { status: 'settled', total: 1, settled: 1, pending: 0, failed: 0, uncertain: 0, held: 0, attempts: 1 },
          s3: { status: 'failed', total: 1, settled: 0, pending: 0, failed: 1, uncertain: 0, held: 0, attempts: 2 },
        },
      },
    }
    apiClient.get.mockImplementation(path => Promise.resolve({
      data: path.endsWith('/legal_holds') ? { holds: [] }
        : path.endsWith('/privacy_requests') ? { requests: [deletionReq] }
          : { request: deletionReq, preview: { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] } },
    }))

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #19/ }))

    expect(screen.getAllByText('Review overdue').length).toBeGreaterThan(0)
    expect(screen.getByText(/Review overdue — operator follow-up required/)).toBeInTheDocument()
    expect(screen.getByText(/Operator review date \(UTC\):.*UTC/)).toBeInTheDocument()
    expect(screen.getByRole('region', { name: 'External cleanup' })).toBeInTheDocument()
    expect(screen.getByText(/Clerk account:/)).toBeInTheDocument()
    expect(screen.getByText(/Settled \(1\/1 settled · 1 attempt\)/)).toBeInTheDocument()
    expect(screen.getByText(/S3 uploads:/)).toBeInTheDocument()
    expect(screen.getByText(/Failed \(0\/1 settled · 2 attempts\)/)).toBeInTheDocument()
    expect(screen.getByText(/Manual completion: S3 upload deletion, Confirmation email/)).toBeInTheDocument()

    const retryButton = screen.getByRole('button', { name: 'Retry external cleanup' })
    expect(retryButton).toBeEnabled()
    await user.click(retryButton)

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/admin/privacy_requests/19/retry_external_cleanup',
      {},
      expect.anything(),
    ))
  })

  it('disables external cleanup retry when deletion is disabled on the server', async () => {
    const user = userEvent.setup()
    const deletionReq = {
      id: 21,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-21@privacy.invalid',
      user_id: 2,
      verified_at: '2026-12-01T00:00:00Z',
      executed_at: '2026-12-01T00:01:00Z',
      result: { manual_steps: ['Clerk user deletion'] },
      external_cleanup: {
        state: 'action_required',
        retry_eligible: true,
        in_progress: false,
        review_at: '2026-12-08T00:01:00Z',
        review_overdue: false,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 1, pending: 0, failed: 0, uncertain: 1, held: 0, settled: 0 },
        providers: {
          clerk: { status: 'uncertain', total: 1, settled: 0, pending: 0, failed: 0, uncertain: 1, held: 0, attempts: 1 },
          s3: null,
        },
      },
    }
    apiClient.get.mockImplementation(path => Promise.resolve({
      data: path.endsWith('/legal_holds') ? { holds: [] }
        : path.endsWith('/privacy_requests') ? { requests: [deletionReq] }
          : { request: deletionReq, preview: { blockers: [], dry_run: true, deletion_disabled: true, retained: [], deleted: [] } },
    }))

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #21/ }))
    expect(screen.getByText(/Uncertain \(needs verification\)/)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Retry external cleanup' })).toBeDisabled()
  })

  it('identifies legacy cases without stored references without showing a retry button and keeps unrelated manual steps visible', async () => {
    const user = userEvent.setup()
    const legacyReq = {
      id: 25,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-25@privacy.invalid',
      user_id: 2,
      verified_at: '2026-11-01T00:00:00Z',
      executed_at: '2026-11-01T00:01:00Z',
      result: { manual_steps: ['Clerk user deletion', 'Confirmation email'] },
      external_cleanup: {
        state: 'legacy_reference_missing',
        retry_eligible: false,
        in_progress: false,
        review_at: null,
        review_overdue: false,
        legacy_reference_missing: true,
        legacy_missing_steps: ['Clerk user deletion'],
        counts: { total: 0, pending: 0, failed: 0, uncertain: 0, held: 0, settled: 0 },
        providers: {
          clerk: { status: 'legacy_reference_missing', total: 0, settled: 0, pending: 0, failed: 0, uncertain: 0, held: 0, attempts: 0, legacy_reference_missing: true },
          s3: null,
        },
      },
    }
    apiClient.get.mockImplementation(path => Promise.resolve({
      data: path.endsWith('/legal_holds') ? { holds: [] }
        : path.endsWith('/privacy_requests') ? { requests: [legacyReq] }
          : { request: legacyReq, preview: { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] } },
    }))

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #25/ }))

    expect(screen.getByText(/Older case without stored encrypted references/)).toBeInTheDocument()
    expect(screen.getByText(/Manual completion: Clerk user deletion, Confirmation email/)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Retry external cleanup' })).not.toBeInTheDocument()
  })

  it('keeps Retry external cleanup available for stored held targets so the server checks current holds', async () => {
    const user = userEvent.setup()
    const heldReq = {
      id: 27,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-27@privacy.invalid',
      user_id: 2,
      verified_at: '2026-12-01T00:00:00Z',
      executed_at: '2026-12-01T00:01:00Z',
      result: { manual_steps: ['Protected S3 upload'] },
      external_cleanup: {
        state: 'held',
        retry_eligible: true,
        in_progress: false,
        review_at: '2026-12-08T00:01:00Z',
        review_overdue: false,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 1, pending: 0, failed: 0, uncertain: 0, held: 1, settled: 0 },
        providers: {
          clerk: null,
          s3: { status: 'held', total: 1, settled: 0, pending: 0, failed: 0, uncertain: 0, held: 1, attempts: 1 },
        },
      },
    }
    apiClient.get.mockImplementation(path => Promise.resolve({
      data: path.endsWith('/legal_holds') ? { holds: [] }
        : path.endsWith('/privacy_requests') ? { requests: [heldReq] }
          : { request: heldReq, preview: { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] } },
    }))

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #27/ }))
    expect(screen.getByText(/paused by a legal hold/i)).toBeInTheDocument()
    // Releasing a hold leaves the stored status at "held" until the next attempt rewrites it.
    const retryButton = screen.getByRole('button', { name: 'Retry external cleanup' })
    expect(retryButton).toBeEnabled()
    await user.click(retryButton)
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/admin/privacy_requests/27/retry_external_cleanup',
      {},
      expect.anything(),
    ))
  })

  it('reloads queue and case state when retry returns HTTP 409 conflict', async () => {
    const user = userEvent.setup()
    const initialReq = {
      id: 29,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-29@privacy.invalid',
      user_id: 2,
      verified_at: '2026-12-01T00:00:00Z',
      executed_at: '2026-12-01T00:01:00Z',
      result: { manual_steps: ['Clerk user deletion', 'S3 upload deletion'] },
      external_cleanup: {
        state: 'action_required',
        retry_eligible: true,
        in_progress: false,
        review_at: '2026-12-08T00:01:00Z',
        review_overdue: false,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 2, pending: 0, failed: 2, uncertain: 0, held: 0, settled: 0 },
        providers: {
          clerk: { status: 'failed', total: 1, settled: 0, pending: 0, failed: 1, uncertain: 0, held: 0, attempts: 1 },
          s3: { status: 'failed', total: 1, settled: 0, pending: 0, failed: 1, uncertain: 0, held: 0, attempts: 1 },
        },
      },
    }
    const updatedReq = {
      ...initialReq,
      result: { manual_steps: ['Clerk user deletion'] },
      external_cleanup: {
        ...initialReq.external_cleanup,
        counts: { total: 2, pending: 0, failed: 0, uncertain: 1, held: 0, settled: 1 },
        providers: {
          clerk: { status: 'uncertain', total: 1, settled: 0, pending: 0, failed: 0, uncertain: 1, held: 0, attempts: 2 },
          s3: { status: 'settled', total: 1, settled: 1, pending: 0, failed: 0, uncertain: 0, held: 0, attempts: 2 },
        },
      },
    }
    let detailReads = 0
    apiClient.get.mockImplementation(path => {
      if (path.endsWith('/legal_holds')) return Promise.resolve({ data: { holds: [] } })
      if (path.endsWith('/privacy_requests')) {
        return Promise.resolve({ data: { requests: [detailReads > 0 ? updatedReq : initialReq] } })
      }
      detailReads += 1
      return Promise.resolve({
        data: {
          request: detailReads > 1 ? updatedReq : initialReq,
          preview: { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] },
        },
      })
    })
    apiClient.post.mockRejectedValueOnce({
      response: { status: 409, data: { error: 'A legal hold now blocks external cleanup settlement' } },
    })

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #29/ }))
    await user.click(screen.getByRole('button', { name: 'Retry external cleanup' }))

    expect(await screen.findByText(/A legal hold now blocks external cleanup settlement/)).toBeInTheDocument()
    await waitFor(() => expect(detailReads).toBe(2))
    expect(screen.getByText(/Manual completion: Clerk user deletion$/)).toBeInTheDocument()
    expect(screen.getByText(/Settled \(1\/1 settled · 2 attempts\)/)).toBeInTheDocument()
  })

  it('keeps a newly selected case when an earlier case action returns HTTP 409 later', async () => {
    const user = userEvent.setup()
    const caseA = {
      id: 31,
      kind: 'deletion',
      status: 'partially_completed',
      requester_email: 'deleted+request-31@privacy.invalid',
      user_id: 2,
      verified_at: '2026-12-01T00:00:00Z',
      executed_at: '2026-12-01T00:01:00Z',
      result: { manual_steps: ['Clerk user deletion'] },
      external_cleanup: {
        state: 'action_required',
        retry_eligible: true,
        in_progress: false,
        review_at: '2026-12-08T00:01:00Z',
        review_overdue: false,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 1, pending: 0, failed: 1, uncertain: 0, held: 0, settled: 0 },
        providers: {
          clerk: { status: 'failed', total: 1, settled: 0, pending: 0, failed: 1, uncertain: 0, held: 0, attempts: 1 },
          s3: null,
        },
      },
    }
    const caseB = { id: 32, kind: 'access', status: 'verified', requester_email: 'b@example.test', user_id: 3, verified_at: 'now', result: {} }
    const preview = { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] }
    const detailReads = []
    apiClient.get.mockImplementation(path => {
      if (path.endsWith('/legal_holds')) return Promise.resolve({ data: { holds: [] } })
      if (path.endsWith('/privacy_requests')) return Promise.resolve({ data: { requests: [caseA, caseB] } })
      const id = Number(path.split('/').pop())
      detailReads.push(id)
      return Promise.resolve({ data: { request: id === caseA.id ? caseA : caseB, preview } })
    })
    let rejectRetry
    apiClient.post.mockImplementation(() => new Promise((_resolve, reject) => { rejectRetry = reject }))

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /deletion #31/ }))
    await user.click(screen.getByRole('button', { name: 'Retry external cleanup' }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalled())

    await user.click(screen.getByRole('button', { name: /access #32/ }))
    const previewRegion = screen.getByRole('region', { name: 'Request preview' })
    await waitFor(() => expect(within(previewRegion).getByText(/access #32/)).toBeInTheDocument())
    const readsBeforeConflict = detailReads.length

    rejectRetry({ response: { status: 409, data: { error: 'External cleanup is already in progress for this request' } } })

    expect(await screen.findByText(/already in progress for this request/)).toBeInTheDocument()
    await waitFor(() => expect(screen.getByRole('button', { name: 'Place hold' })).toBeEnabled())
    expect(detailReads.slice(readsBeforeConflict)).not.toContain(caseA.id)
    expect(within(previewRegion).getByText(/access #32/)).toBeInTheDocument()
    expect(within(previewRegion).queryByText(/deletion #31/)).not.toBeInTheDocument()
  })

  it('does not show a preview error for an earlier case after a newer case was selected', async () => {
    const user = userEvent.setup()
    const caseA = { id: 41, kind: 'access', status: 'verified', requester_email: 'a@example.test', user_id: 2, verified_at: 'now', result: {} }
    const caseB = { id: 42, kind: 'access', status: 'verified', requester_email: 'b@example.test', user_id: 3, verified_at: 'now', result: {} }
    const preview = { blockers: [], dry_run: false, deletion_disabled: false, retained: [], deleted: [] }
    let rejectCaseA
    apiClient.get.mockImplementation(path => {
      if (path.endsWith('/legal_holds')) return Promise.resolve({ data: { holds: [] } })
      if (path.endsWith('/privacy_requests')) return Promise.resolve({ data: { requests: [caseA, caseB] } })
      if (path.endsWith(`/${caseA.id}`)) return new Promise((_resolve, reject) => { rejectCaseA = reject })
      return Promise.resolve({ data: { request: caseB, preview } })
    })

    render(<AdminPrivacyPage />)
    await user.click(await screen.findByRole('button', { name: /access #41/ }))
    await waitFor(() => expect(rejectCaseA).toBeDefined())
    await user.click(screen.getByRole('button', { name: /access #42/ }))
    const previewRegion = screen.getByRole('region', { name: 'Request preview' })
    await waitFor(() => expect(within(previewRegion).getByText(/access #42/)).toBeInTheDocument())

    rejectCaseA({ response: { status: 500 } })
    await new Promise(resolve => setTimeout(resolve, 0))

    expect(screen.queryByText('Preview could not be loaded.')).not.toBeInTheDocument()
    expect(within(previewRegion).getByText(/access #42/)).toBeInTheDocument()
  })
})
