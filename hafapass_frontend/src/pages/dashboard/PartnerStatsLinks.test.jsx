import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import { PartnerSalesReport } from './EventReportViews'
import SalesToolsPage from './SalesToolsPage'

vi.mock('react-i18next', () => ({
  useTranslation: () => ({ t: key => key, i18n: { resolvedLanguage: 'en', language: 'en' } }),
}))
vi.mock('qrcode.react', async original => {
  const actual = await original()
  const { forwardRef } = await vi.importActual('react')
  return { ...actual, QRCodeCanvas: forwardRef(function MockQr(props, ref) { return <canvas ref={ref} data-testid="qr" /> }) }
})

const caps = vi.hoisted(() => ({ advanced_sales_tools: false, assigned_seating: false }))
vi.mock('../../api/client', async original => ({
  ...(await original()),
  default: { get: vi.fn(), post: vi.fn(), put: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}))
vi.mock('../../hooks/useLaunchCapabilities', () => ({
  default: () => caps,
  useLaunchCapabilityState: () => ({ capabilities: caps, status: 'ready', retry: () => {} }),
}))
vi.mock('../../components/EventWorkspace', () => ({
  default: ({ children, event }) => <div><h1>{event?.title}</h1>{children}</div>,
}))

function mockEvent(permissions) {
  return {
    id: 42, organization_id: 1, title: 'Test Event', slug: 'test-event',
    permissions: { manage_marketing: true, manage_events: true, ...permissions },
    supported_locales: [], localized_content: {}, ticket_types: [],
  }
}

function setupApi(permissions) {
  apiClient.get.mockImplementation(path => {
    if (path === '/organizer/events/42') return Promise.resolve({ data: mockEvent(permissions) })
    if (path.endsWith('/promoters')) {
      return Promise.resolve({ data: { promoters: [{ id: 7, name: 'Test Partner', category: 'bar', code: 'TEST1', commission_bps: 500, attributed_orders: 2, net_commission_cents: 100 }] } })
    }
    if (path.endsWith('/partner_stats_links')) return Promise.resolve({ data: { links: [] } })
    if (path.endsWith('/promo_codes')) return Promise.resolve({ data: [] })
    const resource = path.split('/').at(-1)
    return Promise.resolve({ data: { [resource]: [] } })
  })
}

describe('Partner stats link controls on SalesToolsPage', () => {
  let clearAuth

  beforeEach(() => {
    vi.clearAllMocks()
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({
      scale: vi.fn(), fillRect: vi.fn(), clearRect: vi.fn(), fill: vi.fn(), fillStyle: '',
    })
    window.localStorage.clear()
    window.sessionStorage.clear()
    window.localStorage.setItem('hafapass_organization_id', '1')
    window.localStorage.setItem('hafapass_scanner_user_id', 'owner-1')
    clearAuth = setAuthTokenGetter(() => Promise.resolve('token'), { userId: 'owner-1', sessionId: 'sess-1', ready: true })
  })

  afterEach(() => {
    cleanup()
    clearAuth?.()
    vi.restoreAllMocks()
  })

  function renderPage() {
    return render(
      <MemoryRouter initialEntries={['/dashboard/events/42/sales-tools']}>
        <Routes>
          <Route path="/dashboard/events/:id/sales-tools" element={<SalesToolsPage />} />
        </Routes>
      </MemoryRouter>,
    )
  }

  it('shows "Share stats" button when user has view_finance permission', async () => {
    setupApi({ view_finance: true })
    renderPage()
    expect(await screen.findByText('partnerStats.shareStats')).toBeInTheDocument()
  })

  it('hides stats link controls when user lacks view_finance permission', async () => {
    setupApi({ view_finance: false })
    renderPage()
    await screen.findByText('Test Partner')
    expect(screen.queryByText('partnerStats.shareStats')).not.toBeInTheDocument()
    expect(screen.queryByText('partnerStats.copyStatsLink')).not.toBeInTheDocument()
  })

  it('shows controls for finance-only user (view_finance: true, manage_marketing: false)', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    vi.spyOn(window, 'prompt').mockReturnValue(null)

    // Batch GET for initial links (empty — no active link yet)
    apiClient.get.mockResolvedValueOnce({ data: { links: [] } })

    const data = {
      partners: [{ partner_id: 7, name: 'Finance Partner', code: 'FIN1', visits: 0, sales: 0,
        gross_charged_cents: 0, refunded_cents: 0, net_charged_cents: 0, net_units: 0, admitted: 0,
        commission: { booked_cents: 0 }, disputes: {} }],
      totals: null, calculated_at: null, commission_base: '',
      visits_by_date: [], sales_by_completion_date: [], refunds_by_refund_date: [],
    }
    const user = userEvent.setup()
    render(<PartnerSalesReport data={data} eventId={42} />)

    // Finance-only: StatsLinkSection loads, Share stats button visible
    expect(await screen.findByText('partnerStats.shareStats')).toBeInTheDocument()

    // POST create
    apiClient.post.mockResolvedValueOnce({
      data: { id: 1, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' },
    })
    await user.click(screen.getByText('partnerStats.shareStats'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links', { promoter_id: 7 },
    ))

    // POST reveal/copy
    apiClient.post.mockResolvedValueOnce({ data: { fragment_url: 'test-token-xyz' } })
    await user.click(await screen.findByText('partnerStats.copyStatsLink'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links/reveal', { promoter_id: 7 },
    ))

    // POST rotate (rotate button always visible alongside copy when active)
    apiClient.post.mockResolvedValueOnce({
      data: { id: 2, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' },
    })
    await user.click(await screen.findByText('partnerStats.rotateLink'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links/rotate', { promoter_id: 7 },
    ))

    // POST revoke
    apiClient.post.mockResolvedValueOnce({ data: { id: 2, active: false, revoked_at: '2026-12-08T00:00:00Z' } })
    await user.click(await screen.findByText('partnerStats.revokeLink'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links/revoke', { promoter_id: 7 },
    ))
  })

  it('hides controls for marketing-only user (view_finance: false, manage_marketing: true)', async () => {
    setupApi({ view_finance: false, manage_marketing: true })
    renderPage()
    await screen.findByText('Test Partner')
    expect(screen.queryByText('partnerStats.shareStats')).not.toBeInTheDocument()
  })

  it('creates a stats link on click', async () => {
    setupApi({ view_finance: true })
    apiClient.post.mockResolvedValueOnce({
      data: { id: 1, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' },
    })
    const user = userEvent.setup()
    renderPage()
    await user.click(await screen.findByText('partnerStats.shareStats'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links',
      { promoter_id: 7 },
    ))
  })

  it('shows copy/rotate/revoke when an active link exists', async () => {
    apiClient.get.mockImplementation(path => {
      if (path === '/organizer/events/42') return Promise.resolve({ data: mockEvent({ view_finance: true }) })
      if (path.endsWith('/promoters')) {
        return Promise.resolve({ data: { promoters: [{ id: 7, name: 'Test Partner', category: 'bar', code: 'TEST1', commission_bps: 500, attributed_orders: 2, net_commission_cents: 100 }] } })
      }
      if (path.endsWith('/partner_stats_links')) {
        return Promise.resolve({ data: { links: [{ id: 1, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' }] } })
      }
      if (path.endsWith('/promo_codes')) return Promise.resolve({ data: [] })
      const resource = path.split('/').at(-1)
      return Promise.resolve({ data: { [resource]: [] } })
    })
    renderPage()
    expect(await screen.findByText('partnerStats.copyStatsLink')).toBeInTheDocument()
    expect(screen.getByText('partnerStats.rotateLink')).toBeInTheDocument()
    expect(screen.getByText('partnerStats.revokeLink')).toBeInTheDocument()
  })

  it('revokes a stats link with confirmation', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    apiClient.get.mockImplementation(path => {
      if (path === '/organizer/events/42') return Promise.resolve({ data: mockEvent({ view_finance: true }) })
      if (path.endsWith('/promoters')) {
        return Promise.resolve({ data: { promoters: [{ id: 7, name: 'Test Partner', category: 'bar', code: 'TEST1', commission_bps: 500, attributed_orders: 2, net_commission_cents: 100 }] } })
      }
      if (path.endsWith('/partner_stats_links')) {
        return Promise.resolve({ data: { links: [{ id: 1, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' }] } })
      }
      if (path.endsWith('/promo_codes')) return Promise.resolve({ data: [] })
      const resource = path.split('/').at(-1)
      return Promise.resolve({ data: { [resource]: [] } })
    })
    apiClient.post.mockResolvedValueOnce({ data: { id: 1, active: false, revoked_at: '2026-12-08T00:00:00Z' } })
    const user = userEvent.setup()
    renderPage()
    await user.click(await screen.findByText('partnerStats.revokeLink'))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/42/partner_stats_links/revoke',
      { promoter_id: 7 },
    ))
  })

  it('shows accessible error and keeps active controls when revoke API rejects', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    apiClient.get.mockImplementation(path => {
      if (path === '/organizer/events/42') return Promise.resolve({ data: mockEvent({ view_finance: true }) })
      if (path.endsWith('/promoters')) {
        return Promise.resolve({ data: { promoters: [{ id: 7, name: 'Test Partner', category: 'bar', code: 'TEST1', commission_bps: 500, attributed_orders: 2, net_commission_cents: 100 }] } })
      }
      if (path.endsWith('/partner_stats_links')) {
        return Promise.resolve({ data: { links: [{ id: 1, promoter_id: 7, event_id: 42, active: true, expires_at: '2027-03-08T00:00:00Z', created_at: '2026-12-08T00:00:00Z' }] } })
      }
      if (path.endsWith('/promo_codes')) return Promise.resolve({ data: [] })
      const resource = path.split('/').at(-1)
      return Promise.resolve({ data: { [resource]: [] } })
    })
    apiClient.post.mockRejectedValueOnce(new Error('Network error'))
    const user = userEvent.setup()
    renderPage()
    await user.click(await screen.findByText('partnerStats.revokeLink'))
    // Error alert is accessible
    await waitFor(() => expect(screen.getByRole('alert')).toBeInTheDocument())
    // Active link controls are still present for retry
    expect(screen.getByText('partnerStats.copyStatsLink')).toBeInTheDocument()
    expect(screen.getByText('partnerStats.revokeLink')).toBeInTheDocument()
  })
})
