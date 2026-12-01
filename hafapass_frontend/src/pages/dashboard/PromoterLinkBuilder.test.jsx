import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient, { setAuthTokenGetter } from '../../api/client'
import SalesToolsPage from './SalesToolsPage'
import { eventLinkUrl } from '../../utils/eventLink'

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

describe('promoter copy-link builder on SalesToolsPage', () => {
  let clearAuth

  beforeEach(() => {
    vi.clearAllMocks()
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
              { id: 5, name: 'Maria Cruz', code: 'MARIA10', commission_bps: 1000, attributed_orders: 3, net_commission_cents: 1500 },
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

  it('builds a ?ref= link and optional &code= link and copies it to the clipboard', async () => {
    const user = userEvent.setup()
    const writeText = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue(undefined)
    renderSalesTools()

    const baseLink = `${eventLinkUrl('alumni-gala')}?ref=MARIA10`
    expect(await screen.findByText(baseLink)).toBeInTheDocument()

    // Unusable (expired/used-up/future) and bulk single-use codes are omitted from the picker.
    const picker = screen.getByLabelText('Promo or access code for Maria Cruz')
    expect(picker).toHaveDisplayValue('Promoter link only')
    expect(screen.queryByRole('option', { name: /EXPIRED/ })).not.toBeInTheDocument()
    expect(screen.queryByRole('option', { name: /BULK0001/ })).not.toBeInTheDocument()
    expect(screen.getByRole('option', { name: /ALUMNI20/ })).toBeInTheDocument()
    expect(screen.getByRole('option', { name: /VIPDOOR/ })).toBeInTheDocument()

    // Copy base ?ref= link
    await user.click(screen.getByRole('button', { name: 'Copy link for Maria Cruz' }))
    expect(writeText).toHaveBeenCalledWith(baseLink)
    expect(await screen.findByRole('button', { name: 'Copy link for Maria Cruz' })).toHaveTextContent('Copied')

    // Select an optional access/promo code and copy combined ?ref=&code= link
    await user.selectOptions(picker, 'VIPDOOR')
    const combinedLink = `${eventLinkUrl('alumni-gala')}?ref=MARIA10&code=VIPDOOR`
    expect(screen.getByText(combinedLink)).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: 'Copy link for Maria Cruz' }))
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(combinedLink))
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
})
