import { render, screen } from '@testing-library/react'
import { describe, expect, it, vi } from 'vitest'
import DoorScanCard from './DoorScanCard'

describe('DoorScanCard waiver missing flag', () => {
  it('shows amber Waiver missing: verify prompt (not a rejection) when waiver_signed is false', () => {
    const onConfirm = vi.fn()
    const onCancel = vi.fn()
    render(
      <DoorScanCard
        ticket={{
          ticket_id: 12,
          code: 'HP-T12',
          attendee_name: 'Maria Santos',
          ticket_type_name: 'Player Entry',
          waiver_signed: false,
          door_check_mode: 'verify',
        }}
        verifying
        onConfirm={onConfirm}
        onCancel={onCancel}
      />,
    )

    expect(screen.getByRole('heading', { name: 'Waiver missing: verify' })).toBeInTheDocument()
    expect(screen.getByText(/No signed waiver is on file/i)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Confirm & Admit' })).toBeInTheDocument()
  })

  it('shows both custom door alert label and Waiver missing: verify when both apply', () => {
    render(
      <DoorScanCard
        ticket={{
          ticket_id: 13,
          code: 'HP-T13',
          attendee_name: 'Carlos Reyes',
          ticket_type_name: 'Alumni Player',
          door_alert_label: 'CHECK ALUMNI ID',
          waiver_signed: false,
          door_check_mode: 'verify',
        }}
        verifying
        onConfirm={vi.fn()}
        onCancel={vi.fn()}
      />,
    )

    expect(screen.getByRole('heading', { name: 'CHECK ALUMNI ID' })).toBeInTheDocument()
    expect(screen.getByText('Waiver missing: verify')).toBeInTheDocument()
  })
})
