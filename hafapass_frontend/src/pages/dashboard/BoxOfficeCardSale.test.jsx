import { describe, expect, it, vi } from 'vitest'
import { render, screen } from '@testing-library/react'
import BoxOfficeCardSale from './BoxOfficeCardSale'

vi.mock('../../components/QRCode', () => ({ default: () => null }))
vi.mock('qrcode.react', () => ({ QRCodeSVG: () => null }))

function mountCardSale(initial, props = {}) {
  return render(
    <BoxOfficeCardSale
      path="/api/v1/organizer/events/37/box_office_card_sales/1"
      initial={initial}
      requestApi={vi.fn()}
      current={() => true}
      retrySetup={vi.fn()}
      onPaid={vi.fn()}
      onNext={vi.fn()}
      {...props}
    />
  )
}

describe('BoxOfficeCardSale restricted ticket type', () => {
  it('shows the pre-payment age alert and not scan_now for a pending restricted card sale', () => {
    mountCardSale({
      id: 1,
      reference: 'CARD-001',
      status: 'waiting',
      payment_method: 'door_card_link',
      total_cents: 1200,
      pending: true,
      expires_at: new Date(Date.now() + 1800000).toISOString(),
      age_alerts: ['CHECK ID · 18+'],
      tickets: [],
    })

    expect(screen.getByText('CHECK ID · 18+')).toBeInTheDocument()
    expect(screen.getByText('Check ID at the door after payment.')).toBeInTheDocument()
    expect(screen.queryByText('Scan now · check ID')).not.toBeInTheDocument()
  })

  it('shows the scan_now amber alert for a paid restricted card sale', () => {
    mountCardSale({
      id: 1,
      reference: 'CARD-002',
      status: 'paid',
      payment_method: 'door_card_keyed',
      total_cents: 1200,
      pending: false,
      terminal_state: 'completed',
      tickets: [{ id: 1, tier: 'General Admission', event: 'Concert Night', scan_credential: 'SCAN123' }],
      scan_now: {
        message: 'Scan now · check ID',
        restricted_types: [{ ticket_type_id: 7, admission_event_id: 37, name: 'General Admission', min_age: 18 }],
      },
    })

    const alert = screen.getByRole('alert')
    expect(alert).toHaveTextContent('Scan now · check ID')
    expect(alert).toHaveTextContent('General Admission')
    expect(alert).toHaveTextContent('18+')
    expect(screen.queryByText('Check ID at the door after payment.')).not.toBeInTheDocument()
  })
})
