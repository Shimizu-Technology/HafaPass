import { describe, it, expect } from 'vitest'
import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import { AgeBadge, OrderAgeNotice, PassAgeNotice } from './AgeDisclosureBadge'
import PassTicketCard from './PassTicketCard'

describe('AgeDisclosureBadge and PassTicketCard mixed-night disclosure', () => {
  it('renders baseline and acknowledged no-refund order notices truthfully', () => {
    const baseDisclosure = {
      no_refund_disclosed: false,
      photo_id_notice: 'Valid government-issued photo ID is required at the door.',
      no_refund_notice: null,
      entries: [
        {
          selling_ticket_type_id: 77,
          selling_ticket_type_name: '2-Night Mixed Pass',
          admission_event_id: 52,
          admission_event_title: 'Night 2: Late Lounge',
          admission_starts_at: '2026-12-13T10:00:00Z',
          is_pass_night: true,
          min_age: 21,
          timezone: 'Pacific/Guam',
          badge: '21+ · photo ID required',
        },
      ],
    }

    const { rerender } = render(<OrderAgeNotice disclosure={baseDisclosure} />)
    expect(screen.getByTestId('order-age-disclosure')).toHaveTextContent('2-Night Mixed Pass')
    expect(screen.getByTestId('order-age-disclosure')).toHaveTextContent('Night 2: Late Lounge')
    expect(screen.getByTestId('order-age-disclosure')).toHaveTextContent('21+ · photo ID required')
    expect(screen.queryByTestId('order-age-no-refund-notice')).not.toBeInTheDocument()

    rerender(
      <OrderAgeNotice
        disclosure={{
          ...baseDisclosure,
          no_refund_disclosed: true,
          no_refund_notice: 'Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.',
        }}
      />
    )
    expect(screen.getByTestId('order-age-no-refund-notice')).toHaveTextContent('non-refundable')
  })

  it('shows restricted nights truthfully in PassTicketCard without marking all-ages nights restricted', async () => {
    const user = userEvent.setup()
    const passTicket = {
      id: 100,
      pass_parent: true,
      is_pass: true,
      status: 'issued',
      admissions_per_night: 1,
      pass_nights_count: 2,
      ticket_type: { id: 77, name: '2-Night Mixed Pass' },
      age_disclosure: {
        is_pass: true,
        total_nights_count: 2,
        restricted_nights_count: 1,
        all_nights_restricted: false,
        summary_badge: null,
        entries: [
          {
            selling_ticket_type_id: 77,
            admission_event_id: 52,
            admission_event_title: 'Night 2: Late Lounge',
            min_age: 21,
            badge: '21+ · photo ID required',
          },
        ],
      },
      child_tickets: [
        {
          id: 101,
          status: 'issued',
          display_credential: 'cred-night-1',
          age_disclosure: null,
          event: { id: 51, status: 'published', title: 'Night 1: Family Opening', starts_at: '2026-12-12T08:00:00Z', timezone: 'Pacific/Guam' },
        },
        {
          id: 102,
          status: 'issued',
          display_credential: 'cred-night-2',
          age_disclosure: { min_age: 21, badge: '21+ · photo ID required' },
          event: { id: 52, status: 'published', title: 'Night 2: Late Lounge', starts_at: '2026-12-13T10:00:00Z', timezone: 'Pacific/Guam' },
        },
      ],
    }

    render(
      <MemoryRouter>
        <PassTicketCard ticket={passTicket} now={new Date('2026-12-11T00:00:00Z')} />
      </MemoryRouter>
    )

    expect(screen.getByTestId('pass-age-disclosure')).toHaveTextContent('Night 2: Late Lounge · 21+ · photo ID required')
    expect(screen.getByTestId('pass-age-disclosure')).not.toHaveTextContent('Night 1: Family Opening')

    await user.click(screen.getByRole('button', { name: /schedule|nights/i }))
    const badges = screen.getAllByTestId('age-disclosure-badge')
    expect(badges).toHaveLength(1)
    expect(badges[0]).toHaveTextContent('21+ · photo ID required')
  })

  it('renders nothing for null disclosures', () => {
    const { container } = render(
      <>
        <AgeBadge disclosure={null} />
        <PassAgeNotice disclosure={null} />
        <OrderAgeNotice disclosure={null} />
      </>
    )
    expect(container).toBeEmptyDOMElement()
  })
})
