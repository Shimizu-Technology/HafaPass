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

    expect(screen.getByTestId('pass-age-disclosure')).toHaveTextContent('Restricted night on this pass:')
    expect(screen.getByTestId('pass-age-disclosure')).toHaveTextContent('Night 2: Late Lounge · 21+ · photo ID required')
    expect(screen.getByTestId('pass-age-disclosure')).not.toHaveTextContent('Night 1: Family Opening')

    await user.click(screen.getByRole('button', { name: /schedule|nights/i }))
    const badges = screen.getAllByTestId('age-disclosure-badge')
    expect(badges).toHaveLength(1)
    expect(badges[0]).toHaveTextContent('21+ · photo ID required')
  })

  it('uses pluralized heading for multiple restricted pass nights', () => {
    render(
      <PassAgeNotice
        disclosure={{
          is_pass: true,
          total_nights_count: 3,
          restricted_nights_count: 2,
          all_nights_restricted: false,
          summary_badge: null,
          entries: [
            { selling_ticket_type_id: 77, admission_event_id: 52, admission_event_title: 'Night 2', min_age: 18, badge: '18+ · photo ID required' },
            { selling_ticket_type_id: 77, admission_event_id: 53, admission_event_title: 'Night 3', min_age: 21, badge: '21+ · photo ID required' },
          ],
        }}
      />
    )
    expect(screen.getByTestId('pass-age-disclosure')).toHaveTextContent('Restricted nights on this pass:')
  })

  it('renders explicitly historical recorded evidence when current entries are empty without synthesizing missing no-refund terms', () => {
    const historicalNoRefund = {
      no_refund_disclosed: false,
      photo_id_notice: null,
      no_refund_notice: null,
      entries: [],
      historical_acknowledgement: {
        acknowledged_at: '2026-12-04T10:00:00Z',
        disclosure_versions: ['age-no-refund-v1'],
        no_refund_disclosed: true,
        photo_id_notice: 'Valid government-issued photo ID is required at the door.',
        no_refund_notice: 'Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.',
        entries: [
          {
            selling_ticket_type_id: 77,
            selling_ticket_type_name: '2-Night Mixed Pass',
            admission_event_id: 52,
            admission_event_title: 'Night 2: Late Lounge',
            is_pass_night: true,
            min_age: 21,
            rule_version: 1,
            disclosure_version: 'age-no-refund-v1',
            no_refund_disclosed: true,
          },
        ],
      },
    }

    const { rerender } = render(<OrderAgeNotice disclosure={historicalNoRefund} />)
    expect(screen.queryByTestId('order-age-disclosure')).not.toBeInTheDocument()
    expect(screen.queryByTestId('order-age-no-refund-notice')).not.toBeInTheDocument()
    const historicalBox = screen.getByTestId('order-age-historical-disclosure')
    expect(historicalBox).toHaveTextContent('Age disclosure recorded at purchase')
    expect(historicalBox).toHaveTextContent('2-Night Mixed Pass — Night 2: Late Lounge')
    expect(historicalBox).toHaveTextContent('21+ · v1 · age-no-refund-v1')
    expect(screen.getByTestId('order-age-historical-no-refund-notice')).toHaveTextContent(
      'Recorded at purchase for the listed item(s): Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable.'
    )

    rerender(
      <OrderAgeNotice
        disclosure={{
          ...historicalNoRefund,
          historical_acknowledgement: {
            ...historicalNoRefund.historical_acknowledgement,
            disclosure_versions: ['age-photo-id-v1'],
            no_refund_disclosed: false,
            no_refund_notice: null,
            entries: [
              {
                ...historicalNoRefund.historical_acknowledgement.entries[0],
                disclosure_version: 'age-photo-id-v1',
                no_refund_disclosed: false,
              },
            ],
          },
        }}
      />
    )
    expect(screen.queryByTestId('order-age-historical-no-refund-notice')).not.toBeInTheDocument()
    expect(screen.getByTestId('order-age-historical-disclosure')).not.toHaveTextContent('non-refundable')
    expect(screen.getByTestId('order-age-historical-disclosure')).toHaveTextContent('Valid government-issued photo ID is required at the door.')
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
