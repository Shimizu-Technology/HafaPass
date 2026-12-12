import { cleanup, render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import PartnerStatsPage from './PartnerStatsPage'

vi.mock('react-i18next', () => ({
  useTranslation: () => ({ t: key => key, i18n: { resolvedLanguage: 'en', language: 'en' } }),
}))

describe('PartnerStatsPage', () => {
  let fetchSpy

  beforeEach(() => {
    fetchSpy = vi.spyOn(globalThis, 'fetch')
  })

  afterEach(() => {
    cleanup()
    vi.restoreAllMocks()
  })

  function renderPage(hash = '') {
    return render(
      <MemoryRouter initialEntries={[`/partner-stats${hash}`]}>
        <Routes>
          <Route path="/partner-stats" element={<PartnerStatsPage />} />
        </Routes>
      </MemoryRouter>,
    )
  }

  it('shows an error when no hash fragment is provided', async () => {
    // PartnerStatsPage reads window.location.hash directly
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '' },
      writable: true,
    })
    renderPage()
    expect(await screen.findByText('partnerStats.noCredential')).toBeInTheDocument()
  })

  it('shows aggregate stats when the credential is valid', async () => {
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '#valid-token-abc' },
      writable: true,
    })

    fetchSpy.mockResolvedValueOnce({
      ok: true,
      json: async () => ({
        partner: { name: 'Maria Cruz', code: 'MARIA10', category: 'bar' },
        event: { id: 1, timezone: 'Pacific/Guam', currency: 'usd' },
        calculated_at: '2026-12-08T10:00:00+10:00',
        commission_base: 'Test commission base',
        totals: {
          visits: 50, sales: 10, gross_charged_cents: 10000, refunds: 2, refunded_cents: 2000,
          net_charged_cents: 8000, units_sold: 15, units_returned: 2, net_units: 13,
          admission_credentials: 12, admitted: 10,
          commission: { booked_cents: 700, earned_cents: 1000, refund_reversed_cents: 300 },
        },
        visits_by_date: [{ date: '2026-12-01', visits: 25 }],
        sales_by_completion_date: [{ date: '2026-12-02', sales: 5, gross_charged_cents: 5000 }],
        refunds_by_refund_date: [{ date: '2026-12-03', refunds: 1, refunded_cents: 1000 }],
        expires_at: '2027-03-08T00:00:00Z',
      }),
    })

    renderPage('#valid-token-abc')

    expect(await screen.findByText('Maria Cruz')).toBeInTheDocument()
    expect(screen.getByText('$7.00')).toBeInTheDocument()
    expect(screen.getByText('50')).toBeInTheDocument()
    expect(screen.getByText('$100.00')).toBeInTheDocument()

    // Table column headers and footer use i18n keys (t mock returns key as-is)
    expect(screen.getAllByText('partnerStats.date').length).toBeGreaterThanOrEqual(1)
    expect(screen.getByText(/partnerStats\.event/)).toBeInTheDocument()
    expect(screen.getByText(/partnerStats\.calculated/)).toBeInTheDocument()
  })

  it('POSTs with JSON content-type, credential in body, no credential in URL', async () => {
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '#rp-token' },
      writable: true,
    })

    fetchSpy.mockResolvedValueOnce({
      ok: true,
      json: async () => ({
        partner: { name: 'RP', code: 'RP', category: null },
        event: { id: 1, timezone: 'UTC', currency: 'usd' },
        calculated_at: '2026-12-08T00:00:00Z',
        commission_base: '',
        totals: { visits: 0, sales: 0, gross_charged_cents: 0, refunds: 0, refunded_cents: 0, net_charged_cents: 0, units_sold: 0, units_returned: 0, net_units: 0, admission_credentials: 0, admitted: 0, commission: { booked_cents: 0 } },
        visits_by_date: [], sales_by_completion_date: [], refunds_by_refund_date: [],
        expires_at: '2027-03-08T00:00:00Z',
      }),
    })

    renderPage('#rp-token')
    await screen.findByRole('heading', { name: 'RP' })
    const url = fetchSpy.mock.calls[0][0]
    expect(url).not.toContain('#')
    expect(url).not.toContain('?')
    expect(url).not.toContain('rp-token')
    expect(fetchSpy).toHaveBeenCalledWith(
      expect.not.stringContaining('#'),
      expect.objectContaining({
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ credential: 'rp-token' }),
        referrerPolicy: 'no-referrer',
      }),
    )
  })

  it('shows errorLoading when server returns 503', async () => {
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '#some-token' },
      writable: true,
    })
    fetchSpy.mockResolvedValueOnce({
      ok: false,
      status: 503,
      json: async () => ({ error: 'service_unavailable' }),
    })
    renderPage('#some-token')
    expect(await screen.findByText('partnerStats.errorLoading')).toBeInTheDocument()
  })

  it('shows errorLoading when server returns 429', async () => {
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '#some-token' },
      writable: true,
    })
    fetchSpy.mockResolvedValueOnce({
      ok: false,
      status: 429,
      json: async () => ({ error: 'rate_limited' }),
    })
    renderPage('#some-token')
    expect(await screen.findByText('partnerStats.errorLoading')).toBeInTheDocument()
  })

  it('shows uniform invalid error for any rejected credential', async () => {
    Object.defineProperty(window, 'location', {
      value: { ...window.location, hash: '#bad-token' },
      writable: true,
    })

    fetchSpy.mockResolvedValueOnce({
      ok: false,
      json: async () => ({ error: 'invalid_credential' }),
    })

    renderPage('#bad-token')
    expect(await screen.findByText('partnerStats.invalidLink')).toBeInTheDocument()
  })
})
