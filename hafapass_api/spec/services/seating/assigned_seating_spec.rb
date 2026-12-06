require "rails_helper"

RSpec.describe "Assigned seating lifecycle" do
  let(:organization) { create(:organization) }
  let(:actor) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, organization: organization, user: actor) }
  let(:venue) { create(:venue) }
  let(:event) do
    create(:event, :published, organization: organization, organizer_profile: profile, venue: venue,
      starts_at: 5.days.from_now, max_capacity: 6)
  end
  let!(:ticket_type) { create(:ticket_type, event: event, quantity_available: 6, price_cents: 2500) }
  let(:layout) { create(:venue_layout, organization: organization, venue: venue) }
  let!(:zone) { create(:seating_price_zone, venue_layout: layout, code: "MAIN") }
  let!(:section) { create(:seating_section, venue_layout: layout, name: "Main floor", code: "MAIN") }
  let!(:row) { create(:seating_row, seating_section: section, label: "A") }
  let!(:standard_one) { create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "1", position: 1) }
  let!(:standard_two) { create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "2", position: 2) }
  let!(:wheelchair) do
    create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "W1", position: 3,
      accessibility_kind: :wheelchair, companion_group: "A-W1")
  end
  let!(:companion) do
    create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "C1", position: 4,
      accessibility_kind: :companion, companion_group: "A-W1")
  end

  def activate!
    Seating::ConfigurationActivator.call(
      event: event,
      venue_layout: layout,
      zone_ticket_types: { zone.id => ticket_type.id },
      actor: actor
    )
  end

  it "snapshots a reusable layout and publishes a non-identifying accessible map" do
    configuration = activate!
    map = Seating::MapPresenter.call(configuration)

    expect(configuration).to be_status_active
    expect(configuration.event_seats.count).to eq(4)
    expect(ticket_type.reload.quantity_available).to eq(4)
    expect(map[:sections].first[:rows].first[:seats]).to include(
      include(display_label: "Main floor · Row A · Seat W1", accessibility_kind: "wheelchair",
        requires_accessibility_attestation: true, status: "available")
    )
    expect(map.to_json).not_to include("buyer_email", "attendee_name")
  end

  it "refuses to replace seating with team entries before writing any configuration rows" do
    configuration = activate!
    allow(RegistrationClassification).to receive(:enabled?).with(organization.id).and_return(true)
    allow(RegistrationClassification).to receive(:drained_at).and_return(1.hour.ago)
    event.update!(registration_only: true, doors_open_at: nil)
    team = create(:ticket_type, event: event, kind: "registration", quantity_available: 4)
    original_seat_ids = configuration.event_seats.ids
    original_zone_ids = configuration.event_price_zones.ids
    writes = []
    subscriber = ->(*args) do
      sql = args.last.fetch(:sql)
      writes << sql if sql.match?(/\A(?:INSERT|UPDATE|DELETE)\b/i)
    end

    expect {
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        Seating::ConfigurationActivator.call(event: event, venue_layout: layout,
          zone_ticket_types: { zone.id => team.id }, actor: actor)
      end
    }.to raise_error(Seating::ConfigurationActivator::ConfigurationError, /team-entry products/i)
    expect(writes).to be_empty
    expect(configuration.reload).to be_status_active
    expect(configuration.event_seats.ids).to match_array(original_seat_ids)
    expect(configuration.event_price_zones.ids).to match_array(original_zone_ids)
    expect(team.reload.quantity_available).to eq(4)
  end

  it "rejects a direct seat assignment using a type loaded before it became a team entry" do
    configuration = create(:event_seating_configuration, event: event, venue_layout: layout)
    stale_type = TicketType.find(ticket_type.id)
    allow(RegistrationClassification).to receive(:enabled?).with(organization.id).and_return(true)
    allow(RegistrationClassification).to receive(:drained_at).and_return(1.hour.ago)
    event.update!(registration_only: true, doors_open_at: nil)
    ticket_type.update!(kind: "registration")

    seat = configuration.event_seats.build(venue_seat: standard_one, ticket_type: stale_type)
    expect(seat.save).to be(false)
    expect(seat.errors[:ticket_type].join).to match(/team-entry products/i)
    expect(configuration.event_seats).not_to exist
  end

  it "shows switched-off seats as unavailable with no type or price, even with a code, but in full to staff" do
    configuration = activate!
    ticket_type.update!(visibility: "off")
    seat_of = ->(map) { map.dig(:sections, 0, :rows, 0, :seats, 0) }

    public_seat = seat_of.call(Seating::MapPresenter.call(configuration, unlocked_ticket_type_ids: [ticket_type.id]))
    expect(public_seat).to include(status: "unavailable", ticket_type_id: nil, ticket_type_name: nil, price_cents: nil)

    staff_seat = seat_of.call(Seating::MapPresenter.call(configuration, staff: true))
    expect(staff_seat).to include(ticket_type_id: ticket_type.id, price_cents: 2500)
  end

  it "prices the map from aggregate live holds instead of loading hold history per seat" do
    tier = create(:pricing_tier, ticket_type: ticket_type, tier_type: :quantity_based, quantity_limit: 1,
      price_cents: 1500, position: 0)
    configuration = activate!
    seat = configuration.event_seats.find_by!(venue_seat: standard_one)

    expect(Seating::MapPresenter.call(configuration).dig(:sections, 0, :rows, 0, :seats, 0, :price_cents)).to eq(1500)
    hold = Seating::HoldAllocator.call(event: event, event_seat_ids: [seat.id], accessibility_attested: false)
    expect(hold.session.seat_holds.first.pricing_tier_id).to eq(tier.id)

    prices = Seating::MapPresenter.call(configuration).fetch(:sections).flat_map { |item| item.fetch(:rows) }
      .flat_map { |item| item.fetch(:seats) }.pluck(:price_cents)
    expect(prices).to all(eq(ticket_type.price_cents))
  end

  it "requires attestation and a wheelchair location for protected companion inventory" do
    configuration = activate!
    wheelchair_seat = configuration.event_seats.find_by!(venue_seat: wheelchair)
    companion_seat = configuration.event_seats.find_by!(venue_seat: companion)

    expect do
      Seating::HoldAllocator.call(event: event, event_seat_ids: [wheelchair_seat.id], accessibility_attested: false)
    end.to raise_error(Seating::HoldAllocator::HoldError, /Confirm that accessible seating is needed/)
    expect do
      Seating::HoldAllocator.call(event: event, event_seat_ids: [companion_seat.id], accessibility_attested: true)
    end.to raise_error(Seating::HoldAllocator::HoldError, /selected with their wheelchair/)

    result = Seating::HoldAllocator.call(
      event: event,
      event_seat_ids: [wheelchair_seat.id, companion_seat.id],
      accessibility_attested: true
    )
    expect(result.session.seat_holds.count).to eq(2)
  end

  it "claims the exact seat hold at checkout and issues one seat-specific ticket" do
    allow(StripeService).to receive(:payment_enabled?).and_return(false)
    configuration = activate!
    event_seat = configuration.event_seats.find_by!(venue_seat: standard_one)
    result = Seating::HoldAllocator.call(event: event, event_seat_ids: [event_seat.id], accessibility_attested: false)

    expect do
      Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer"
      )
    end.to raise_error(Commerce::OrderCreator::CheckoutError, /Select and reserve seats/)

    checkout = Commerce::OrderCreator.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "buyer@example.com",
      buyer_name: "Buyer",
      seat_hold_token: result.token
    )
    ticket = checkout.order.tickets.first

    expect(checkout.order).to be_completed
    expect(ticket).to have_attributes(event_seat_id: event_seat.id, ticket_type_id: ticket_type.id)
    expect(ticket.seat_label).to eq("Main floor · Row A · Seat 1")
    expect(result.session.reload).to be_status_consumed
    expect(SeatAuditEvent.pluck(:action)).to include("seat_hold.created", "seat_hold.claimed", "seat_hold.consumed")
  end

  it "expires abandoned holds and makes the seat immediately reservable again" do
    configuration = activate!
    event_seat = configuration.event_seats.find_by!(venue_seat: standard_one)
    first = Seating::HoldAllocator.call(event: event, event_seat_ids: [event_seat.id], accessibility_attested: false)
    first.session.update!(expires_at: 1.minute.ago)

    ExpireSeatHoldsJob.perform_now(Time.current)
    second = Seating::HoldAllocator.call(event: event, event_seat_ids: [event_seat.id], accessibility_attested: false)

    expect(first.session.reload).to be_status_expired
    expect(second.session).to be_status_active
  end

  it "preserves expired hold history instead of crashing during configuration replacement" do
    configuration = activate!
    event_seat = configuration.event_seats.find_by!(venue_seat: standard_one)
    hold = Seating::HoldAllocator.call(event: event, event_seat_ids: [event_seat.id], accessibility_attested: false)
    Seating::SessionLifecycle.release!(hold.session, reason: "seat_hold_expired", expired: true)

    expect do
      activate!
    end.to raise_error(Seating::ConfigurationActivator::ConfigurationError, /operational history cannot be replaced/)
    expect(configuration.reload.event_seats.count).to eq(4)
    expect(hold.session.reload).to be_status_expired
  end

  it "exchanges an unused ticket atomically and rotates both credentials" do
    allow(StripeService).to receive(:payment_enabled?).and_return(false)
    configuration = activate!
    original = configuration.event_seats.find_by!(venue_seat: standard_one)
    target = configuration.event_seats.find_by!(venue_seat: standard_two)
    hold = Seating::HoldAllocator.call(event: event, event_seat_ids: [original.id], accessibility_attested: false)
    checkout = Commerce::OrderCreator.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "buyer@example.com",
      buyer_name: "Buyer",
      seat_hold_token: hold.token
    )
    ticket = checkout.order.tickets.first
    previous_versions = [ticket.scan_credential_version, ticket.display_credential_version]

    Seating::SeatExchange.call(
      ticket: ticket,
      target_event_seat: target,
      actor: nil,
      accessibility_attested: false
    )

    expect(ticket.reload.event_seat_id).to eq(target.id)
    expect([ticket.scan_credential_version, ticket.display_credential_version]).to eq(previous_versions.map { |value| value + 1 })
    expect(original.reload).to be_selectable
  end

  it "releases accessible inventory only after standard seats in a qualifying scope are sold" do
    configuration = activate!
    wheelchair_seat = configuration.event_seats.find_by!(venue_seat: wheelchair)
    configuration.event_seats.where(venue_seat: [standard_one, standard_two]).update_all(
      operational_status: EventSeat.operational_statuses[:blocked]
    )

    expect do
      Seating::AccessibleRelease.call(event: event, event_seats: [wheelchair_seat], actor: actor, reason: "Demand")
    end.to raise_error(Seating::AccessibleRelease::ReleaseError, /only after non-accessible seats sell out/)

    [standard_one, standard_two].each do |venue_seat|
      assigned = configuration.event_seats.find_by!(venue_seat: venue_seat)
      order = create(:order, event: event)
      create(:ticket, order: order, event: event, ticket_type: ticket_type, event_seat: assigned)
    end
    release = Seating::AccessibleRelease.call(
      event: event,
      event_seats: [wheelchair_seat],
      actor: actor,
      reason: "All standard seats in Main floor sold"
    ).first

    expect(release.release_scope).to eq("section")
    expect(wheelchair_seat.reload).to be_generally_released
  end

  it "enforces one active ticket per event seat at the database boundary" do
    configuration = activate!
    event_seat = configuration.event_seats.find_by!(venue_seat: standard_one)
    first_order = create(:order, event: event)
    create(:ticket, order: first_order, event: event, ticket_type: ticket_type, event_seat: event_seat)

    expect do
      Ticket.transaction(requires_new: true) do
        create(:ticket, order: create(:order, event: event), event: event,
          ticket_type: ticket_type, event_seat: event_seat)
      end
    end.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "pauses every online and box-office sale without disabling admission" do
    activate!
    event.update!(sales_suspended_at: Time.current, sales_suspension_reason: "Safety review")

    expect(event).not_to be_sales_open
    expect(event).not_to be_has_available_inventory
  end
  describe "wheelchair and companion pairing on activation" do
    it "activates a generated layout whose wheelchair spaces share a group with a companion seat" do
      second_wheelchair = create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "W2", position: 5,
        accessibility_kind: :wheelchair, companion_group: "front-2")
      create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "C2", position: 6,
        accessibility_kind: :companion, companion_group: "front-2")

      configuration = activate!

      expect(configuration).to be_status_active
      expect(configuration.event_seats.find_by!(venue_seat: second_wheelchair)).to be_present
    end

    it "refuses a published layout with an unpaired wheelchair space and changes nothing" do
      companion.update!(companion_group: "other-group")
      create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "W2", position: 5,
        accessibility_kind: :wheelchair, companion_group: nil)

      expect { activate! }.to raise_error(Seating::ConfigurationActivator::ConfigurationError,
        /2 wheelchair spaces without a companion seat: Main floor · Row A · Seat W1; Main floor · Row A · Seat W2/)
      expect(event.reload.event_seating_configuration).to be_nil
      expect(ticket_type.reload.quantity_available).to eq(6)
      expect(EventSeat.count).to eq(0)
      expect(SeatAuditEvent.where(event: event)).to be_empty
    end

    it "counts every unpaired wheelchair space but names only the first three" do
      companion.update!(companion_group: "other-group")
      %w[W2 W3 W4 W5].each_with_index do |label, index|
        create(:venue_seat, seating_row: row, seating_price_zone: zone, label: label, position: 10 + index,
          accessibility_kind: :wheelchair, companion_group: index.even? ? nil : "")
      end

      expect { activate! }.to raise_error(Seating::ConfigurationActivator::ConfigurationError,
        /5 wheelchair spaces without a companion seat: Main floor · Row A · Seat W1; Main floor · Row A · Seat W2; Main floor · Row A · Seat W3 and 2 more\./)
    end

    it "never pairs seats through a whitespace-only companion group, including rows saved before normalization" do
      # Raw SQL: model normalization would otherwise turn the value into nil.
      VenueSeat.where(id: [wheelchair.id, companion.id]).update_all("companion_group = ' '")

      expect { activate! }.to raise_error(Seating::ConfigurationActivator::ConfigurationError,
        /1 wheelchair space without a companion seat: Main floor · Row A · Seat W1/)
      expect(VenueSeat.new(companion_group: "  ").companion_group).to be_nil
      expect(VenueSeat.new(companion_group: " front-1 ").companion_group).to eq("front-1")
    end

    it "ignores inactive companions and keeps an existing configuration when the replacement is refused" do
      existing = activate!
      companion.update!(active: false)

      expect { activate! }.to raise_error(Seating::ConfigurationActivator::ConfigurationError, /without a companion seat/)
      expect(event.reload.event_seating_configuration).to eq(existing)
      expect(existing.event_seats.count).to eq(4)
      expect(ticket_type.reload.quantity_available).to eq(4)
    end

    it "rejects activating seating on a pass event or a pass-included night" do
      night_event = create(:event, :published, organization: organization, organizer_profile: profile, venue: venue,
        starts_at: 6.days.from_now, max_capacity: 6)
      night_ticket_type = create(:ticket_type, event: night_event, quantity_available: 6, price_cents: 1500)
      TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night_event, position: 0)

      expect { activate! }.to raise_error(
        Seating::ConfigurationActivator::ConfigurationError,
        /multi-night pass ticket types/i
      )
      expect(event.reload.event_seating_configuration).to be_nil

      expect do
        Seating::ConfigurationActivator.call(
          event: night_event,
          venue_layout: layout,
          zone_ticket_types: { zone.id => night_ticket_type.id },
          actor: actor
        )
      end.to raise_error(
        Seating::ConfigurationActivator::ConfigurationError,
        /included in a multi-night pass/i
      )
      expect(night_event.reload.event_seating_configuration).to be_nil
    end
  end
end
