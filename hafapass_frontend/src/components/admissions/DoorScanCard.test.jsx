import { render, screen } from '@testing-library/react'
import { describe, expect, it, vi } from 'vitest'
import DoorScanCard from './DoorScanCard'

describe('DoorScanCard sponsor comp label', () => {
  it('shows the sponsor_comp_label when present', () => {
    render(
      <DoorScanCard
        ticket={{
          ticket_id: 20,
          attendee_name: 'Ana Flores',
          ticket_type_name: 'VIP Entry',
          sponsor_comp_label: 'Sponsor comp · Big Co',
        }}
      />,
    )

    expect(screen.getByText('Sponsor comp · Big Co')).toBeInTheDocument()
  })

  it('does not show a sponsor label when sponsor_comp_label is absent', () => {
    render(
      <DoorScanCard
        ticket={{
          ticket_id: 21,
          attendee_name: 'Ben Cruz',
          ticket_type_name: 'General Admission',
        }}
      />,
    )

    expect(screen.queryByText(/Sponsor comp/i)).not.toBeInTheDocument()
  })

  it('shows the sponsor label alongside the verifying state', () => {
    render(
      <DoorScanCard
        ticket={{
          ticket_id: 22,
          attendee_name: 'Carmen Maga',
          ticket_type_name: 'GA',
          sponsor_comp_label: 'Sponsor comp · Acme Corp',
          door_check_mode: 'instant',
        }}
        verifying
        onConfirm={vi.fn()}
        onCancel={vi.fn()}
      />,
    )

    expect(screen.getByText('Sponsor comp · Acme Corp')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Confirm & Admit' })).toBeInTheDocument()
  })
})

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

describe('DoorScanCard door fields emphasis', () => {
  it('renders graduation year and door fields large and bold below a small uppercase label with safe wrapping', () => {
    const { container } = render(
      <DoorScanCard
        ticket={{
          ticket_id: 14,
          attendee_name: 'Maria Cruz',
          ticket_type_name: 'Free Alumni',
          door_alert_label: 'FREE ALUMNI — CHECK ID',
          door_fields: [
            { label: 'Graduation Year', value: '1998' },
            { label: 'Notes', value: 'SuperLongUnbrokenAlumniVerificationNoteForMobileWrappingCheck' },
          ],
        }}
        verifying
        onConfirm={vi.fn()}
        onCancel={vi.fn()}
      />,
    )

    const yearValue = screen.getByText('1998')
    expect(yearValue.tagName).toBe('DD')
    expect(yearValue).toHaveClass('text-3xl', 'sm:text-4xl', 'font-black', 'break-words')

    const labelTerm = container.querySelector('dt')
    expect(labelTerm).toHaveClass('text-xs', 'uppercase')
    expect(labelTerm.parentElement).toHaveTextContent('Graduation Year: 1998')

    const longValue = screen.getByText('SuperLongUnbrokenAlumniVerificationNoteForMobileWrappingCheck')
    expect(longValue).toHaveClass('break-words')
  })
})
