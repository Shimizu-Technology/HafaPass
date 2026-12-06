import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import * as downloadUtils from '../../utils/download'
import AdminDisputesPage from './AdminDisputesPage'

vi.mock('../../api/client', async importOriginal => ({ ...await importOriginal(), default: { get: vi.fn() } }))
vi.mock('./AdminLayout', () => ({ default: ({ children }) => <div>{children}</div> }))

const dispute = {
  id: 5, provider_dispute_id: 'dp_123', amount_cents: 5350, currency: 'usd', status: 'open', reason: 'fraudulent',
  opened_at: '2026-10-01T00:00:00Z', closed_at: null,
  order: { id: 42, buyer_name: 'Ana Cruz', buyer_email: 'ana@example.com', total_cents: 5350 },
  event: { id: 4, title: 'Night Market' }, organization: { id: 1, name: 'GuamTime Events' },
}
const respond = disputes => apiClient.get.mockResolvedValue({ data: { disputes, meta: { page: 1, total_pages: 1, total_count: disputes.length }, status_counts: { open: disputes.length, won: 0, lost: 0 } } })

describe('AdminDisputesPage', () => {
  let clearAuth
  afterEach(() => { clearAuth?.(); clearAuth = undefined })
  beforeEach(() => {
    vi.clearAllMocks()
    vi.spyOn(downloadUtils, 'saveBlob').mockImplementation(() => {})
  })

  it('lists disputes with a link to the order and evidence export controls', async () => {
    respond([dispute])
    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    const link = await screen.findByRole('link', { name: 'Order #42' })
    expect(link).toHaveAttribute('href', '/admin/orders?search=%2342')
    expect(screen.getByText('Fraudulent')).toBeInTheDocument()
    expect(screen.getByText('$53.50')).toBeInTheDocument()
    expect(screen.getByText('GuamTime Events')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Open (1)' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Export JSON for dp_123' })).toBeInTheDocument()
  })

  it('filters by status and shows an empty state', async () => {
    const user = userEvent.setup()
    respond([])
    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    expect(await screen.findByText('No disputes recorded.')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /^Lost/ }))
    await waitFor(() => expect(apiClient.get).toHaveBeenLastCalledWith('/admin/disputes', expect.objectContaining({ params: { status: 'lost', page: 1 } })))
    expect(await screen.findByText('No disputes match these filters.')).toBeInTheDocument()
  })

  it('offers a retry when the list cannot load', async () => {
    apiClient.get.mockRejectedValue({ response: { status: 500 } })
    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    expect(await screen.findByRole('alert')).toHaveTextContent('could not be loaded')
    expect(screen.getByRole('button', { name: 'Try again' })).toBeInTheDocument()
  })

  it('downloads the PDF evidence packet as an authenticated blob with loading state', async () => {
    const user = userEvent.setup()
    let resolvePdf
    const pdfPromise = new Promise(resolve => { resolvePdf = resolve })
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute], meta: { page: 1, total_pages: 1, total_count: 1 }, status_counts: { open: 1, won: 0, lost: 0 } } })
      .mockReturnValueOnce(pdfPromise)

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    const pdfButton = await screen.findByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' })
    const jsonButton = screen.getByRole('button', { name: 'Export JSON for dp_123' })

    await user.click(pdfButton)
    expect(pdfButton).toBeDisabled()
    expect(jsonButton).toBeDisabled()
    expect(apiClient.get).toHaveBeenLastCalledWith('/admin/disputes/5/evidence_packet', expect.objectContaining({
      params: { format: 'pdf' },
      responseType: 'blob',
    }))

    const blob = new Blob(['%PDF-1.4'], { type: 'application/pdf' })
    resolvePdf({
      data: blob,
      headers: { 'content-disposition': 'attachment; filename="hafapass-dispute-evidence-dp_123.pdf"' },
    })

    await waitFor(() => expect(downloadUtils.saveBlob).toHaveBeenCalledWith(blob, 'hafapass-dispute-evidence-dp_123.pdf'))
    await waitFor(() => expect(pdfButton).toBeEnabled())
  })

  it('exports the JSON evidence packet as a blob', async () => {
    const user = userEvent.setup()
    const jsonBlob = new Blob(['{"schema_version":"1.0"}'], { type: 'application/json' })
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute], meta: { page: 1, total_pages: 1, total_count: 1 }, status_counts: { open: 1, won: 0, lost: 0 } } })
      .mockResolvedValueOnce({ data: jsonBlob, headers: {} })

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    await user.click(await screen.findByRole('button', { name: 'Export JSON for dp_123' }))

    await waitFor(() => expect(apiClient.get).toHaveBeenLastCalledWith('/admin/disputes/5/evidence_packet', expect.objectContaining({
      params: { format: 'json' },
      responseType: 'blob',
    })))
    await waitFor(() => expect(downloadUtils.saveBlob).toHaveBeenCalledWith(jsonBlob, 'hafapass-dispute-evidence-dp_123.json'))
  })

  it('shows and dismisses an error alert when evidence packet export fails', async () => {
    const user = userEvent.setup()
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute], meta: { page: 1, total_pages: 1, total_count: 1 }, status_counts: { open: 1, won: 0, lost: 0 } } })
      .mockRejectedValueOnce({ response: { status: 500, data: { error: 'Export failed on server' } } })

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    await user.click(await screen.findByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Export failed on server')
    expect(downloadUtils.saveBlob).not.toHaveBeenCalled()

    await user.click(screen.getByRole('button', { name: 'Dismiss' }))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('disables every dispute export while one export is pending and sends a single request', async () => {
    const user = userEvent.setup()
    const second = { ...dispute, id: 6, provider_dispute_id: 'dp_456', order: { ...dispute.order, id: 43 } }
    let resolvePdf
    const pdfPromise = new Promise(resolve => { resolvePdf = resolve })
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute, second], meta: { page: 1, total_pages: 1, total_count: 2 }, status_counts: { open: 2, won: 0, lost: 0 } } })
      .mockReturnValueOnce(pdfPromise)

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    const firstPdf = await screen.findByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' })
    const firstJson = screen.getByRole('button', { name: 'Export JSON for dp_123' })
    const secondPdf = screen.getByRole('button', { name: 'Download Evidence Packet (PDF) for dp_456' })
    const secondJson = screen.getByRole('button', { name: 'Export JSON for dp_456' })

    await user.click(firstPdf)
    for (const button of [firstPdf, firstJson, secondPdf, secondJson]) expect(button).toBeDisabled()

    await user.click(secondPdf)
    await user.click(firstJson)
    await user.click(secondJson)
    expect(apiClient.get).toHaveBeenCalledTimes(2)
    expect(apiClient.get).toHaveBeenLastCalledWith('/admin/disputes/5/evidence_packet', expect.objectContaining({ params: { format: 'pdf' } }))

    const blob = new Blob(['%PDF-1.4'], { type: 'application/pdf' })
    resolvePdf({ data: blob, headers: { 'content-disposition': 'attachment; filename="hafapass-dispute-evidence-dp_123.pdf"' } })

    await waitFor(() => expect(secondPdf).toBeEnabled())
    for (const button of [firstPdf, firstJson, secondJson]) expect(button).toBeEnabled()
    expect(apiClient.get).toHaveBeenCalledTimes(2)
    expect(downloadUtils.saveBlob).toHaveBeenCalledTimes(1)
    expect(downloadUtils.saveBlob).toHaveBeenCalledWith(blob, 'hafapass-dispute-evidence-dp_123.pdf')
  })

  it('closes private dispute rows and shows access recovery when a Blob export error reports revoked admin access', async () => {
    const user = userEvent.setup()
    clearAuth = setAuthTokenGetter(async () => 'synthetic-admin', { userId: 'admin-1', sessionId: 'session-1', ready: true })
    const forbidden = new Blob([JSON.stringify({ error: 'Admin access required' })], { type: 'application/json' })
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute], meta: { page: 1, total_pages: 1, total_count: 1 }, status_counts: { open: 1, won: 0, lost: 0 } } })
      .mockRejectedValueOnce({ response: { status: 403, data: forbidden } })

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    await user.click(await screen.findByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' }))

    expect(await screen.findByText(/Administrator access needs to be verified/)).toBeVisible()
    expect(screen.queryByText('Order #42')).not.toBeInTheDocument()
    expect(screen.queryByText('ana@example.com')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' })).not.toBeInTheDocument()
    expect(downloadUtils.saveBlob).not.toHaveBeenCalled()
  })

  it('shows the decoded server message for a non-authority Blob export error', async () => {
    const user = userEvent.setup()
    const failed = new Blob([JSON.stringify({ error: 'Packet unavailable' })], { type: 'application/json' })
    apiClient.get
      .mockResolvedValueOnce({ data: { disputes: [dispute], meta: { page: 1, total_pages: 1, total_count: 1 }, status_counts: { open: 1, won: 0, lost: 0 } } })
      .mockRejectedValueOnce({ response: { status: 422, data: failed } })

    render(<MemoryRouter initialEntries={['/admin/disputes']}><AdminDisputesPage /></MemoryRouter>)
    const pdfButton = await screen.findByRole('button', { name: 'Download Evidence Packet (PDF) for dp_123' })
    await user.click(pdfButton)

    expect(await screen.findByRole('alert')).toHaveTextContent('Packet unavailable')
    expect(screen.getByText('Order #42')).toBeVisible()
    await waitFor(() => expect(pdfButton).toBeEnabled())
  })
})
