import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import en from '../locales/en.json'
import SeatSelector from './SeatSelector'

vi.mock('../api/client', () => ({
  default: { get: vi.fn(), post: vi.fn() },
  subscribeApiAuthContext: () => () => {},
  getApiAuthContext: () => null,
}))
vi.mock('@clerk/clerk-react', () => ({ useAuth: () => ({ isLoaded: true, userId: null }) }))

const map = {
  suspended: false,
  hold_duration_seconds: 600,
  sections: [{
    id: 1,
    name: 'Main floor',
    rows: [{
      id: 2,
      label: 'A',
      seats: [
        { id: 10, label: '1', display_label: 'Main floor · Row A · Seat 1', price_cents: 2500,
          ticket_type_id: 7, ticket_type_name: 'Reserved', status: 'available', accessibility_kind: 'standard',
          requires_accessibility_attestation: false, obstructed_view: false },
        { id: 11, label: 'W1', display_label: 'Main floor · Row A · Seat W1', price_cents: 2500,
          ticket_type_id: 7, ticket_type_name: 'Reserved', status: 'available', accessibility_kind: 'wheelchair',
          requires_accessibility_attestation: true, obstructed_view: false },
      ],
    }],
  }],
}

describe('SeatSelector', () => {
  beforeEach(() => {
    apiClient.get.mockResolvedValue({ data: map })
    apiClient.post.mockResolvedValue({ data: { token: 'seat-token', expires_at: '2026-07-21T03:00:00Z' } })
  })

  it('shows online buyers all-in seat prices and the box office the seat price', async () => {
    const priced = { ...map, sections: map.sections.map(section => ({ ...section, rows: section.rows.map(row => ({ ...row,
      seats: row.seats.map(seat => ({ ...seat, all_in_price_cents: 2725, service_fee_cents: 225 })) })) })) }
    apiClient.get.mockResolvedValue({ data: priced })
    const { unmount } = render(<SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />)
    fireEvent.click(await screen.findByRole('button', { name: /Main floor, row A, seat 1, Reserved, \$27\.25/ }))
    expect(screen.getByText('Main floor · Row A · Seat 1 · $27.25')).toBeInTheDocument()
    expect(screen.getByText('Includes $2.25 service fee')).toBeInTheDocument()
    unmount()

    render(<SeatSelector event={{ slug: 'guam-show' }} source="box_office" onReserved={vi.fn()} />)
    fireEvent.click(await screen.findByRole('button', { name: /Main floor, row A, seat 1, Reserved, \$25\.00/ }))
    expect(screen.getByText('Main floor · Row A · Seat 1 · $25.00')).toBeInTheDocument()
    expect(screen.queryByText(/service fee/)).not.toBeInTheDocument()
  })

  it('loads and holds seats with the applied code, and never shows a locked seat a price', async () => {
    const locked = { ...map, sections: map.sections.map(section => ({ ...section, rows: section.rows.map(row => ({ ...row,
      seats: [row.seats[0], { id: 12, label: '2', display_label: 'Main floor · Row A · Seat 2', price_cents: null, all_in_price_cents: null,
        ticket_type_id: null, ticket_type_name: null, status: 'unavailable', accessibility_kind: 'standard',
        requires_accessibility_attestation: false, obstructed_view: false }] })) })) }
    apiClient.get.mockResolvedValue({ data: locked })
    const onReserved = vi.fn()
    const { unmount } = render(<SeatSelector event={{ slug: 'guam-show' }} code="VIP" onReserved={onReserved} />)

    const lockedSeat = await screen.findByRole('button', { name: 'Main floor, row A, seat 2, unavailable' })
    expect(lockedSeat).toBeDisabled()
    expect(apiClient.get).toHaveBeenCalledWith('/events/guam-show/seating', { params: { code: 'VIP' } })
    fireEvent.click(screen.getByRole('button', { name: /Main floor, row A, seat 1/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Reserve selected seats' }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/events/guam-show/seat_holds', expect.objectContaining({ code: 'VIP' })))
    unmount()

    render(<SeatSelector event={{ slug: 'guam-show' }} source="box_office" code="VIP" onReserved={vi.fn()} />)
    await screen.findByRole('button', { name: /Main floor, row A, seat 1/ })
    expect(apiClient.get).toHaveBeenLastCalledWith('/events/guam-show/seating', { params: { source: 'box_office' } })
  })

  it('reserves keyboard-selectable seats and returns grouped ticket lines', async () => {
    const onReserved = vi.fn()
    render(<SeatSelector event={{ slug: 'guam-show' }} onReserved={onReserved} />)

    const seat = await screen.findByRole('button', { name: /Main floor, row A, seat 1/ })
    fireEvent.click(seat)
    expect(seat).toHaveAttribute('aria-pressed', 'true')
    fireEvent.click(screen.getByRole('button', { name: 'Reserve selected seats' }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/events/guam-show/seat_holds', {
      event_seat_ids: [10], accessibility_attested: false, source: 'online',
    }))
    expect(onReserved).toHaveBeenCalledWith(expect.objectContaining({
      lineItems: [{ ticket_type_id: 7, quantity: 1 }], seatHoldToken: 'seat-token',
    }))
  })

  it('requires an attestation without requesting disability documentation', async () => {
    render(<SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />)
    fireEvent.click(await screen.findByRole('button', { name: /seat W1/ }))

    const reserve = screen.getByRole('button', { name: 'Reserve selected seats' })
    expect(reserve).toBeDisabled()
    fireEvent.click(screen.getByLabelText(/I attest that an accessible seating location is needed/))
    expect(reserve).toBeEnabled()
    expect(screen.queryByText(/medical proof is required/i)).toBeInTheDocument()
  })

  it('preserves server seat-map guidance for box-office staff while localizing buyer errors', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            buyer: {
              SeatSelector: {
                ...en.buyer.SeatSelector,
                thoseSeatsCouldNotBeReservedRefreshThe: '座席を仮予約できませんでした。座席表を更新して再試行してください。',
                reserve: '選択した座席を仮予約',
              },
            },
            buyerErrors: {
              ...en.buyerErrors,
              codes: {
                ...en.buyerErrors.codes,
                checkout_busy: '現在混み合っています。しばらくしてから再試行してください。',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 422,
        data: { error: 'Companion seats must be selected with their wheelchair location' },
      },
    })
    const { unmount: unmountStaff } = render(
      <I18nextProvider i18n={i18n}>
        <SeatSelector event={{ slug: 'guam-show' }} source="box_office" reserveLabel="Hold seats for this sale" onReserved={vi.fn()} />
      </I18nextProvider>,
    )
    fireEvent.click(await screen.findByRole('button', { name: /seat 1/i }))
    fireEvent.click(screen.getByRole('button', { name: 'Hold seats for this sale' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Companion seats must be selected with their wheelchair location')
    unmountStaff()

    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 503,
        data: { code: 'checkout_busy', error: "Another checkout just updated this event's tickets. Wait a moment and try again." },
      },
    })
    const { unmount: unmountBuyerCode } = render(
      <I18nextProvider i18n={i18n}>
        <SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />
      </I18nextProvider>,
    )
    fireEvent.click(await screen.findByRole('button', { name: /seat 1/i }))
    fireEvent.click(screen.getByRole('button', { name: '選択した座席を仮予約' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('現在混み合っています。しばらくしてから再試行してください。')
    unmountBuyerCode()

    apiClient.post.mockRejectedValueOnce({
      response: {
        status: 422,
        data: { error: 'Companion seats must be selected with their wheelchair location' },
      },
    })
    render(
      <I18nextProvider i18n={i18n}>
        <SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />
      </I18nextProvider>,
    )
    fireEvent.click(await screen.findByRole('button', { name: /seat 1/i }))
    fireEvent.click(screen.getByRole('button', { name: '選択した座席を仮予約' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('座席を仮予約できませんでした。座席表を更新して再試行してください。')
  })

  describe('while paid sales are limited to admins', () => {
    const answer = data => apiClient.get.mockImplementation(url => Promise.resolve({ data: url === '/config' ? { paid_checkout_admin_only: true } : data }))
    const pick = async () => fireEvent.click(await screen.findByRole('button', { name: /row A, seat 1,/ }))

    it('says so instead of holding a paid seat', async () => {
      answer(map)
      render(<SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />)
      await pick()
      expect(await screen.findByText('Paid ticket sales open soon')).toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /^Reserve/ })).toBeNull()
    })

    it('still holds a free seat, and leaves the box office alone', async () => {
      const free = JSON.parse(JSON.stringify(map))
      free.sections[0].rows[0].seats[0].price_cents = 0
      answer(free)
      const { unmount } = render(<SeatSelector event={{ slug: 'guam-show' }} onReserved={vi.fn()} />)
      await pick()
      expect(screen.getByRole('button', { name: /^Reserve/ })).toBeEnabled()
      unmount()
      answer(map)
      apiClient.get.mockClear()
      render(<SeatSelector event={{ slug: 'guam-show' }} source="box_office" onReserved={vi.fn()} />)
      await pick()
      expect(screen.getByRole('button', { name: /^Reserve/ })).toBeEnabled()
      expect(apiClient.get).not.toHaveBeenCalledWith('/config')
    })
  })
})
