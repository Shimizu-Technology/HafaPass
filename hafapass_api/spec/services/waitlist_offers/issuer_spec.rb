require "rails_helper"

RSpec.describe WaitlistOffers::Issuer do
  def certify_organization!(event)
    event.organization.update!(
      marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910",
      marketing_address_certified_at: Time.current
    )
  end

  it "refuses an uncertified organizer before creating an offer" do
    event = create(:event, :published, starts_at: 5.days.from_now)
    ticket = create(:ticket_type, event: event, quantity_available: 2)
    entry = create(:waitlist_entry, event: event, ticket_type: ticket)
    expect { described_class.call(entry: entry) }
      .to raise_error(described_class::OfferError, /certify.*Marketing postal address/)
    expect(entry.reload).to be_waiting
    expect(WaitlistOffer.where(waitlist_entry: entry)).not_to exist
  end

  it "reports exhausted inventory distinctly from an invalid ticket type" do
    event = create(:event, :published)
    certify_organization!(event)
    create(:ticket_type, :sold_out, event: event)
    entry = create(:waitlist_entry, event: event)

    expect { described_class.call(entry: entry) }
      .to raise_error(described_class::OfferError, "No inventory is available for this waitlist entry")
  end

  it "reserves the number of entire family passes that fit on the included night" do
    event = create(:event, :published)
    certify_organization!(event)
    night = create(:event, :published, organizer_profile: event.organizer_profile, max_capacity: 5)
    type = create(:ticket_type, event: event, admissions_per_night: 4, quantity_available: 10)
    TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: 0)
    entry = create(:waitlist_entry, event: event, ticket_type: type, quantity: 2)

    offer = described_class.call(entry: entry)

    expect(offer.quantity).to eq(1)
    expect(EventCapacity.committed_for_events([event, night])).to eq(event.id => 1, night.id => 4)
    expect(EventCapacity.pass_committed_by_event_ids([night.id])).to eq(night.id => 4)
    expect(EventCapacity.remaining_for(night)).to eq(1)
  end

  it "skips off-sale ticket types (ended or opening later) and picks an on-sale ticket type" do
    event = create(:event, :published, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours)
    certify_organization!(event)
    create(:ticket_type, event: event, name: "Early Bird", quantity_available: 5,
      sales_start_at: 2.days.ago, sales_end_at: 1.hour.ago)
    create(:ticket_type, event: event, name: "Late Release", quantity_available: 5,
      sales_start_at: 2.days.from_now, sales_end_at: 4.days.from_now)
    on_sale = create(:ticket_type, event: event, name: "General Admission", quantity_available: 5,
      sales_start_at: 1.hour.ago, sales_end_at: 4.days.from_now)
    entry = create(:waitlist_entry, event: event, ticket_type: nil)

    offer = described_class.call(entry: entry)

    expect(offer.ticket_type).to eq(on_sale)
    expect(entry.reload).to be_offered
  end

  it "reserves only available ticket types while a pass night is withheld" do
    event = create(:event, :published)
    certify_organization!(event)
    night = create(:event, :draft, organizer_profile: event.organizer_profile, age_restriction: :eighteen_plus)
    pass = create(:ticket_type, event: event, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night, position: 0)
    single = create(:ticket_type, event: event)
    pass_entry = create(:waitlist_entry, event: event, ticket_type: pass)
    unscoped_entry = create(:waitlist_entry, event: event, ticket_type: nil)

    allow(EmailService).to receive(:send_waitlist_offer_async)
    expect { described_class.call(entry: pass_entry) }
      .to raise_error(described_class::OfferError, Commerce::PublicPassAvailability::MESSAGE)
    expect(pass_entry.reload).to be_waiting
    expect(pass_entry.waitlist_offers).to be_empty
    expect(EmailService).not_to have_received(:send_waitlist_offer_async)

    expect(described_class.call(entry: unscoped_entry).ticket_type).to eq(single)
    night.update!(status: :published)
    expect(described_class.call(entry: pass_entry).ticket_type).to eq(pass)
    expect(EmailService).to have_received(:send_waitlist_offer_async).twice
  end

  it "does not issue an offer when available ticket types are only scheduled to open later" do
    event = create(:event, :published, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours)
    certify_organization!(event)
    create(:ticket_type, event: event, name: "Future Wave", quantity_available: 5,
      sales_start_at: 1.day.from_now, sales_end_at: 4.days.from_now)
    entry = create(:waitlist_entry, event: event, ticket_type: nil)

    expect { described_class.call(entry: entry) }
      .to raise_error(described_class::OfferError, "No ticket types with available inventory are currently on sale")
    expect(entry.reload).to be_waiting
    expect(WaitlistOffer.where(waitlist_entry: entry)).not_to exist
  end

  it "refuses an explicit or entry-linked ticket type whose sales window is closed or opens later" do
    event = create(:event, :published, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours)
    certify_organization!(event)
    closed_ticket = create(:ticket_type, event: event, name: "Early Bird", quantity_available: 5,
      sales_start_at: 2.days.ago, sales_end_at: 1.hour.ago)
    future_ticket = create(:ticket_type, event: event, name: "VIP Wave 2", quantity_available: 5,
      sales_start_at: 1.day.from_now, sales_end_at: 4.days.from_now)
    entry = create(:waitlist_entry, event: event, ticket_type: closed_ticket)

    expect { described_class.call(entry: entry) }
      .to raise_error(described_class::OfferError, "Early Bird is not currently on sale")
    expect { described_class.call(entry: entry, ticket_type: future_ticket) }
      .to raise_error(described_class::OfferError, "VIP Wave 2 is not currently on sale")
    expect(entry.reload).to be_waiting
    expect(WaitlistOffer.where(waitlist_entry: entry)).not_to exist
  end

  it "refuses to retry an unconfirmed offer whose ticket type is no longer on sale" do
    event = create(:event, :published, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours)
    certify_organization!(event)
    ticket = create(:ticket_type, event: event, name: "Flash Sale", quantity_available: 5,
      sales_start_at: 1.hour.ago, sales_end_at: 1.day.from_now)
    entry = create(:waitlist_entry, event: event, ticket_type: ticket)
    offer = described_class.call(entry: entry)
    entry.update!(delivery_failure: WaitlistDelivery::UNCONFIRMED)
    ticket.update_columns(sales_end_at: 5.minutes.ago)

    expect(WaitlistDelivery.retry_unconfirmed_offer!(entry)).to be(false)
    expect(offer.reload).to be_offered
  end

  it "refuses to retry an unconfirmed offer when event sales are closed" do
    event = create(:event, :published, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours)
    certify_organization!(event)
    ticket = create(:ticket_type, event: event, name: "General Admission", quantity_available: 5)
    entry = create(:waitlist_entry, event: event, ticket_type: ticket)
    offer = described_class.call(entry: entry)
    entry.update!(delivery_failure: WaitlistDelivery::UNCONFIRMED)
    event.update!(sales_suspended_at: Time.current)

    expect(WaitlistDelivery.retry_unconfirmed_offer!(entry)).to be(false)
    expect(offer.reload).to be_offered
  end
end
