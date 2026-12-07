import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import SalesToolsPage from './SalesToolsPage'
import { eventLinkUrl } from '../../utils/eventLink'

const qrValue = vi.hoisted(() => vi.fn())
vi.mock('qrcode.react', async original => {
  const actual = await original()
  const { forwardRef } = await vi.importActual('react')
  const QRCodeCanvas = forwardRef(function ObservedQr(props, ref) {
    qrValue(props.value)
    return <actual.QRCodeCanvas {...props} ref={ref} />
  })
  return { ...actual, QRCodeCanvas }
})

const caps = vi.hoisted(() => ({ advanced_sales_tools: true, assigned_seating: false }))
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

describe('Partner links builder and PNG QR on SalesToolsPage', () => {
  let clearAuth

  beforeEach(() => {
    vi.clearAllMocks()
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({
      scale: vi.fn(),
      fillRect: vi.fn(),
      clearRect: vi.fn(),
      fill: vi.fn(),
      fillStyle: '',
    })
    caps.advanced_sales_tools = true
    window.localStorage.clear()
    window.sessionStorage.clear()
    window.localStorage.setItem('hafapass_organization_id', '1')
    window.localStorage.setItem('hafapass_scanner_user_id', 'owner-1')
    clearAuth = setAuthTokenGetter(() => Promise.resolve('token'), { userId: 'owner-1', sessionId: 'sess-1', ready: true })

    apiClient.get.mockImplementation(path => {
      if (path === '/organizer/events/11') {
        return Promise.resolve({
          data: {
            id: 11,
            organization_id: 1,
            title: 'Alumni Gala',
            slug: 'alumni-gala',
            permissions: { manage_marketing: true, manage_inventory: true, manage_events: true, edit_event_content: true, view_attendees: true },
            supported_locales: [],
            localized_content: {},
            ticket_types: [],
          },
        })
      }
      if (path.endsWith('/promoters')) {
        return Promise.resolve({
          data: {
            promoters: [
              { id: 5, name: 'Maria Cruz', category: 'bar', code: 'MARIA10', commission_bps: 0, attributed_orders: 3, net_commission_cents: 0 },
            ],
          },
        })
      }
      if (path.endsWith('/promo_codes')) {
        return Promise.resolve({
          data: [
            { id: 9, code: 'ALUMNI20', kind: 'promo', active: true, usable: true, batch_id: null },
            { id: 10, code: 'VIPDOOR', kind: 'access', active: true, usable: true, batch_id: null },
            { id: 11, code: 'EXPIRED', kind: 'promo', active: true, usable: false, batch_id: null },
            { id: 12, code: 'BULK0001', kind: 'promo', active: true, usable: true, batch_id: 'batch-123' },
          ],
        })
      }
      if (path.endsWith('/crm/segments')) return Promise.resolve({ data: { segments: {} } })
      const resource = path.split('/').at(-1)
      return Promise.resolve({ data: { [resource]: [] } })
    })
  })

  afterEach(() => {
    cleanup()
    clearAuth?.()
    vi.restoreAllMocks()
  })

  function renderSalesTools() {
    return render(
      <MemoryRouter initialEntries={['/dashboard/events/11/sales-tools']}>
        <Routes>
          <Route path="/dashboard/events/:id/sales-tools" element={<SalesToolsPage />} />
        </Routes>
      </MemoryRouter>,
    )
  }

  it('builds a ?ref= link and optional &code= link, copies it, and downloads a client-generated PNG QR', async () => {
    const user = userEvent.setup()
    const writeText = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue(undefined)
    const toDataURL = vi.spyOn(HTMLCanvasElement.prototype, 'toDataURL').mockReturnValue('data:image/png;base64,QUFB')
    const anchorClick = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {})
    const originalCreateElement = document.createElement.bind(document)
    let downloadedAnchor = null
    vi.spyOn(document, 'createElement').mockImplementation((tagName, options) => {
      const element = originalCreateElement(tagName, options)
      if (tagName === 'a') downloadedAnchor = element
      return element
    })

    renderSalesTools()

    const baseLink = `${eventLinkUrl('alumni-gala')}?ref=MARIA10`
    expect(await screen.findByText(baseLink)).toBeInTheDocument()
    expect(screen.getByRole('heading', { name: 'Partner links' })).toBeInTheDocument()
    expect(screen.getByLabelText('QR code for Maria Cruz')).toBeInTheDocument()
    expect(screen.getByLabelText('Commission (%)')).toHaveValue(0)

    // Unusable (expired/used-up/future) and bulk single-use codes are omitted from the picker.
    const picker = screen.getByLabelText('Promo or access code for Maria Cruz')
    expect(picker).toHaveDisplayValue('Partner link only')
    expect(screen.queryByRole('option', { name: /EXPIRED/ })).not.toBeInTheDocument()
    expect(screen.queryByRole('option', { name: /BULK0001/ })).not.toBeInTheDocument()
    expect(screen.getByRole('option', { name: /ALUMNI20/ })).toBeInTheDocument()
    expect(screen.getByRole('option', { name: /VIPDOOR/ })).toBeInTheDocument()

    // Copy base ?ref= link
    await user.click(screen.getByRole('button', { name: 'Copy link for Maria Cruz' }))
    expect(writeText).toHaveBeenCalledWith(baseLink)
    expect(await screen.findByRole('button', { name: 'Copy link for Maria Cruz' })).toHaveTextContent('Copied')

    // Download PNG QR for base link
    await user.click(screen.getByRole('button', { name: 'Download PNG QR for Maria Cruz' }))
    expect(toDataURL).toHaveBeenCalledWith('image/png')
    expect(anchorClick).toHaveBeenCalledTimes(1)
    expect(qrValue).toHaveBeenLastCalledWith(baseLink)
    expect(downloadedAnchor.download).toBe('alumni-gala-partner-maria10-qr.png')
    expect(downloadedAnchor.href).toBe('data:image/png;base64,QUFB')

    // Select an optional access/promo code, copy combined link, and download updated PNG QR
    await user.selectOptions(picker, 'VIPDOOR')
    const combinedLink = `${eventLinkUrl('alumni-gala')}?ref=MARIA10&code=VIPDOOR`
    expect(screen.getByText(combinedLink)).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: 'Copy link for Maria Cruz' }))
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(combinedLink))

    await user.click(screen.getByRole('button', { name: 'Download PNG QR for Maria Cruz' }))
    expect(qrValue).toHaveBeenLastCalledWith(combinedLink)
    expect(downloadedAnchor.download).toBe('alumni-gala-partner-maria10-vipdoor-qr.png')
  })

  it('creates a partner link with category and default 0% commission in general admission', async () => {
    caps.advanced_sales_tools = false
    apiClient.post.mockResolvedValueOnce({ data: { id: 6, name: 'Tumon Gym', category: 'gym', code: 'TUMONGYM', commission_bps: 0 } })
    const user = userEvent.setup()
    renderSalesTools()

    expect(await screen.findByRole('heading', { name: 'Partner links' })).toBeInTheDocument()
    expect(screen.getByLabelText('Commission (%)')).toHaveValue(0)
    await user.type(screen.getByLabelText('Partner name'), 'Tumon Gym')
    await user.selectOptions(screen.getByLabelText('Category (optional)'), 'gym')
    await user.type(screen.getByLabelText('Referral code'), 'tumongym')
    await user.click(screen.getByRole('button', { name: 'Add partner link' }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/11/promoters',
      { name: 'Tumon Gym', email: '', code: 'TUMONGYM', category: 'gym', commission_bps: 0 },
      expect.anything(),
    ))
  })

  it('shows a selectable fallback input when clipboard writing fails', async () => {
    const user = userEvent.setup()
    vi.spyOn(navigator.clipboard, 'writeText').mockRejectedValue(new Error('Clipboard unavailable'))
    renderSalesTools()

    await screen.findByRole('button', { name: 'Copy link for Maria Cruz' })
    await user.click(screen.getByRole('button', { name: 'Copy link for Maria Cruz' }))

    const fallback = await screen.findByLabelText('Copy this link manually')
    expect(fallback).toHaveValue(`${eventLinkUrl('alumni-gala')}?ref=MARIA10`)
  })

  it('requires donations in the Sales Tools form to have a minimum of at least $0.50', async () => {
    const user = userEvent.setup()
    renderSalesTools()

    await screen.findByRole('heading', { name: 'Extras, merchandise and donations' })
    await user.type(screen.getByLabelText('Item name'), 'Tiny Donation')
    await user.selectOptions(screen.getByLabelText('Type'), 'donation')
    await user.type(screen.getByLabelText('Minimum donation ($)'), '0.25')
    await user.click(screen.getByRole('button', { name: 'Add item' }))

    expect(await screen.findByRole('alert')).toHaveTextContent('Donations require a minimum amount of at least $0.50.')
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('shows net commission when the API includes it and leaves money out for marketing-only staff', async () => {
    const view = renderSalesTools()
    expect(await screen.findByText(/3 orders · \$0\.00 net/)).toBeInTheDocument()
    view.unmount()

    const original = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation(path => path.endsWith('/promoters')
      ? Promise.resolve({ data: { promoters: [{ id: 5, name: 'Maria Cruz', category: 'bar', code: 'MARIA10', commission_bps: 0, attributed_orders: 3 }] } })
      : original(path))
    renderSalesTools()
    expect(await screen.findByRole('button', { name: 'Copy link for Maria Cruz' })).toBeInTheDocument()
    expect(screen.getByText(/0% commission · 3 orders/)).toBeInTheDocument()
    expect(screen.queryByText(/net/)).not.toBeInTheDocument()
    expect(screen.queryByText(/NaN/)).not.toBeInTheDocument()
  })
})
