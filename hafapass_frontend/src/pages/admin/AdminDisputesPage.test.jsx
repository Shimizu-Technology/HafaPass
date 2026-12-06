import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../../api/client'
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
})
