# frozen_string_literal: true

require "rails_helper"

RSpec::Matchers.define_negated_matcher :not_have_enqueued_job, :have_enqueued_job

RSpec.describe Sponsors::CompIssuer do
  include ActiveSupport::Testing::TimeHelpers

  let(:actor) { create(:user) }
  let(:event) { create(:event, :published, max_capacity: 20) }
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 5000, quantity_available: 20) }
  let(:sponsor) { organization.sponsors.create!(name: "Demo Sponsor") }
  let(:package) do
    organization.sponsor_packages.create!(name: "Demo Package", sponsor: sponsor, event: event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
  end

  before do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
  end

  def manager
    Sponsors::PackageManager.new(SponsorPackage.find(package.id), actor: actor)
  end

  def hold_for(ticket_type = type, quantity: 4)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: quantity, purpose: "sponsor")
    hold
  end

  def link_and_open!(*holds)
    holds.each { |hold| manager.link!(hold) }
    manager.open!
  end

  def recipient(name, email, *lines)
    { name: name, email: email, lines: lines.map { |hold, quantity| { allocation_id: hold.id, quantity: quantity } } }
  end

  def issue(recipients, key: "comp-key-1", as: actor)
    described_class.call(package: SponsorPackage.find(package.id), actor: as, idempotency_key: key, recipients: recipients)
  end

  describe "bounded organizer issuance" do
    it "issues one $0 allocation-backed order per recipient and stamps the active public face value separately" do
      tier = create(:pricing_tier, :time_based, ticket_type: type, name: "Early", price_cents: 3500)
      hold = hold_for
      link_and_open!(hold)

      result = issue([recipient("Ana Cruz", "Ana@Example.test", [hold, 2]), recipient("Ben Reyes", "ben@example.test", [hold, 1])])

      expect(result.replayed).to be(false)
      expect(result.orders.map(&:buyer_name)).to eq(["Ana Cruz", "Ben Reyes"])
      ana, ben = result.orders
      expect(ana).to have_attributes(source: "sponsor_comp", status: "completed", total_cents: 0, subtotal_cents: 0,
        service_fee_cents: 0, buyer_email: "ana@example.test", sold_by_id: actor.id, checkout_recovery_expires_at: nil)
      item = ana.order_items.sole
      expect(item).to have_attributes(unit_price_cents: 0, subtotal_cents: 0, organizer_proceeds_cents: 0,
        pricing_tier_id: nil, face_value_cents: 3500, quantity: 2)
      expect(ana.tickets.map(&:face_value_cents)).to eq([3500, 3500])
      expect(ana.tickets.map(&:inventory_allocation_id).uniq).to eq([hold.id])
      expect(ben.tickets.sole.face_value_cents).to eq(3500)
      expect(hold.reload.issued_quantity).to eq(3)
      expect(tier.reload.quantity_sold).to eq(0)
      expect(type.reload.quantity_sold).to eq(3)
      expect(ana.fee_components.sum(:amount_cents)).to eq(0)

      journal = AuditLog.find_by!(action: "sponsor_package.comps_issued", auditable: package)
      expect(journal.metadata).to include("issued_order_count" => 2, "issued_ticket_count" => 3,
        "order_ids" => result.orders.map(&:id), "allocation_ids" => [hold.id])
      expect(journal.metadata.to_json).not_to include("ana@example.test", "Ana Cruz")
    end

    it "falls back to the base price and issues hidden or not-yet-on-sale types on a published event" do
      type.update!(visibility: "hidden", sales_start_at: 1.week.from_now)
      hold = hold_for
      link_and_open!(hold)

      order = issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])]).orders.sole

      expect(order.order_items.sole.face_value_cents).to eq(5000)
      expect(order.tickets.sole.face_value_cents).to eq(5000)
    end

    it "refuses switched-off, paused and ended types like sales do" do
      hold = hold_for
      link_and_open!(hold)

      { "switched off" => { visibility: "off" }, "paused" => { sales_paused_at: 1.minute.ago },
        "ended" => { sales_end_at: 1.minute.ago } }.each do |label, attributes|
        type.update_columns(visibility: "public", sales_paused_at: nil, sales_end_at: nil, **attributes)
        expect { issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])], key: "closed-#{label}") }
          .to raise_error(Commerce::OrderCreator::CheckoutError, /not currently on sale/), label
      end
      expect(hold.reload.issued_quantity).to eq(0)
    end

    it "stamps the active tier chosen from the locked tier rows" do
      create(:pricing_tier, ticket_type: type, name: "Early", price_cents: 2000, quantity_limit: 5, quantity_sold: 5, position: 0)
      create(:pricing_tier, ticket_type: type, name: "Regular", price_cents: 3000, quantity_limit: 50, position: 1)
      hold = hold_for
      link_and_open!(hold)

      order = issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])]).orders.sole

      expect(order.order_items.sole.face_value_cents).to eq(3000)
      expect(PricingTier.pluck(:quantity_sold)).to contain_exactly(5, 0)
    end

    it "parses quantities and hold IDs in base 10" do
      hold = hold_for(quantity: 20)
      link_and_open!(hold)
      lines = ->(quantity) { [{ allocation_id: "0#{hold.id}", quantity: quantity }] }

      orders = issue([{ name: "Ana", email: "ana@example.test", lines: lines.call("010") },
        { name: "Ben", email: "ben@example.test", lines: lines.call("08") }]).orders

      expect(orders.map { |order| order.tickets.count }).to eq([10, 8])
    end

    it "does not invalidate the public event cache for a draw the hold already removed from sale" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      # The hold's own issued-counter callback is the only bump; OrderCreator
      # adds none for a comp draw.
      expect(PublicEventCache).to receive(:bump_after_commit!).once.and_call_original

      issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])])
      expect(hold.reload.issued_quantity).to eq(1)
    end

    it "creates one order per selling event for a recipient across a series package" do
      series = create(:event_series, organization: organization)
      second = create(:event, :published, organizer_profile: event.organizer_profile, max_capacity: 10)
      series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)
      series.event_series_memberships.create!(event: second, role: :championship_night, position: 1)
      series_package = organization.sponsor_packages.create!(name: "Series", sponsor: sponsor, event_series: series,
        claim_deadline_at: 2.days.from_now)
      first_hold = hold_for
      second_hold = hold_for(create(:ticket_type, :free, event: second, quantity_available: 10))
      series_manager = Sponsors::PackageManager.new(series_package, actor: actor)
      series_manager.link!(first_hold)
      Sponsors::PackageManager.new(series_package.reload, actor: actor).link!(second_hold)
      Sponsors::PackageManager.new(series_package.reload, actor: actor).open!

      result = described_class.call(package: series_package.reload, actor: actor, idempotency_key: "series",
        recipients: [recipient("Ana Cruz", "ana@example.test", [second_hold, 1], [first_hold, 2])])

      expect(result.orders.map(&:event_id)).to eq([event.id, second.id].sort)
      expect(result.orders.map { |order| order.tickets.count }).to eq(event.id < second.id ? [2, 1] : [1, 2])
      expect([first_hold.reload.issued_quantity, second_hold.reload.issued_quantity]).to eq([2, 1])
    end

    it "keeps two names at one address as distinct recipients with separate orders" do
      hold = hold_for
      link_and_open!(hold)

      orders = issue([recipient("Ana Cruz", "family@example.test", [hold, 1]),
        recipient("Ben Cruz", "family@example.test", [hold, 1])]).orders

      expect(orders.size).to eq(2)
      expect(orders.map(&:buyer_name)).to eq(["Ana Cruz", "Ben Cruz"])
      expect(orders.map(&:reference).uniq.size).to eq(2)
    end

    it "bounds the request before taking any lock or attempt" do
      hold = hold_for
      link_and_open!(hold)
      too_many = Array.new(51) { |index| recipient("Guest #{index}", "guest#{index}@example.test", [hold, 1]) }

      expect { issue(too_many) }.to raise_error(Sponsors::PackageManager::Invalid, /between 1 and 50/)
      expect { issue([]) }.to raise_error(Sponsors::PackageManager::Invalid, /between 1 and 50/)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 11])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /between 1 and 10/)
      expect { issue([recipient("Ana", "not-an-email", [hold, 1])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /valid email/)
      expect { issue([recipient("", "ana@example.test", [hold, 1])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /needs a name/)
      expect { issue([recipient("An\u0007a", "ana@example.test", [hold, 1])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /invalid name/)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1], [hold, 1])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /same hold/)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "") }
        .to raise_error(Sponsors::PackageManager::Invalid, /Idempotency-Key/)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "k" * 256) }
        .to raise_error(Sponsors::PackageManager::Invalid, /too long/)
      expect(CheckoutAttempt.count).to eq(0)
      expect(Order.count).to eq(0)
    end
  end

  describe "idempotency" do
    it "replays the same key and payload without issuing again, and conflicts on a changed payload" do
      hold = hold_for
      link_and_open!(hold)
      recipients = [recipient("Ana Cruz", "ana@example.test", [hold, 2]), recipient("Ben Reyes", "ben@example.test", [hold, 1])]
      first = issue(recipients)

      replay = issue(recipients.map { |entry| entry.merge(email: entry[:email].upcase) })

      expect(replay.replayed).to be(true)
      expect(replay.orders.map(&:id)).to eq(first.orders.map(&:id))
      expect(hold.reload.issued_quantity).to eq(3)
      expect(Order.where(source: "sponsor_comp").count).to eq(2)
      expect(MessageDelivery.where(template: "order_confirmation").count).to eq(2)
      expect(AuditLog.where(action: "sponsor_package.comps_issued").count).to eq(1)

      expect { issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])]) }
        .to raise_error(CheckoutAttempt::RequestMismatch)
      expect(hold.reload.issued_quantity).to eq(3)
    end

    it "replays a completed key even after linking is switched off, but refuses new issuance" do
      hold = hold_for
      link_and_open!(hold)
      recipients = [recipient("Ana Cruz", "ana@example.test", [hold, 1])]
      first = issue(recipients)
      allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)

      expect(issue(recipients).orders.map(&:id)).to eq(first.orders.map(&:id))
      expect { issue(recipients, key: "new-key") }.to raise_error(Sponsors::PackageManager::Invalid, /unavailable/)
      expect(hold.reload.issued_quantity).to eq(1)
    end

    it "replays only for an actor with the same inventory and attendee authority as issuance" do
      hold = hold_for
      link_and_open!(hold)
      recipients = [recipient("Ana Cruz", "ana@example.test", [hold, 1])]
      issue(recipients)
      allow(OrganizationAuthorization).to receive(:allowed?).and_call_original

      allow(OrganizationAuthorization).to receive(:allowed?)
        .with(hash_including(user: actor, permission: :manage_inventory, event: event)).and_return(false)
      expect { issue(recipients) }.to raise_error(Sponsors::PackageManager::Forbidden)

      allow(OrganizationAuthorization).to receive(:allowed?)
        .with(hash_including(user: actor, permission: :manage_inventory, event: event)).and_call_original
      allow(OrganizationAuthorization).to receive(:allowed?)
        .with(hash_including(user: actor, permission: :manage_attendees)).and_return(false)
      expect { issue(recipients) }.to raise_error(Sponsors::PackageManager::Forbidden)
      expect(Order.where(source: "sponsor_comp").count).to eq(1)
    end

    it "fences a rejected key so a corrected request needs a new key" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      recipients = [recipient("Ana Cruz", "ana@example.test", [hold, 2])]

      expect { issue(recipients) }.to raise_error(Sponsors::PackageManager::Invalid, /not enough unassigned/)
      expect { issue(recipients) }.to raise_error(CheckoutAttempt::Conflict, /rejected/)
      expect(issue([recipient("Ana Cruz", "ana@example.test", [hold, 1])], key: "comp-key-2").orders.size).to eq(1)
    end
  end

  describe "deadline, permission and allocation enforcement" do
    it "stops new issuance at close, at the deadline and before opening" do
      hold = hold_for
      manager.link!(hold)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "draft") }
        .to raise_error(Sponsors::PackageManager::Invalid, /closed to new comps/)

      manager.open!
      manager.close!
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "closed") }
        .to raise_error(Sponsors::PackageManager::Invalid, /closed to new comps/)

      manager.open!
      travel_to(package.claim_deadline_at + 1.minute) do
        expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "late") }
          .to raise_error(Sponsors::PackageManager::Invalid, /closed to new comps/)
      end
      expect(hold.reload.issued_quantity).to eq(0)
    end

    it "requires inventory and attendee permission for every involved selling event" do
      hold = hold_for
      link_and_open!(hold)
      finance = create(:user)
      create(:organization_membership, organization: organization, user: finance, role: :finance)

      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "finance", as: finance) }
        .to raise_error(Sponsors::PackageManager::Forbidden)

      allow(OrganizationAuthorization).to receive(:allowed?).and_call_original
      allow(OrganizationAuthorization).to receive(:allowed?)
        .with(hash_including(user: actor, permission: :manage_attendees)).and_return(false)
      expect { issue([recipient("Ana", "ana@example.test", [hold, 1])], key: "attendees") }
        .to raise_error(Sponsors::PackageManager::Forbidden)
      expect(hold.reload.issued_quantity).to eq(0)
    end

    it "rejects holds that are not linked to the package, including other sponsor holds on the same event" do
      linked = hold_for
      link_and_open!(linked)
      other_type = create(:ticket_type, :free, event: event, quantity_available: 5)
      unlinked = hold_for(other_type)

      expect { issue([recipient("Ana", "ana@example.test", [unlinked, 1])]) }
        .to raise_error(Sponsors::PackageManager::Invalid, /not linked/)
      expect(unlinked.reload.issued_quantity).to eq(0)
    end

    it "draws only unassigned stock, keeps named reservations and rolls back every recipient when one cannot be issued" do
      hold = hold_for
      link_and_open!(hold)
      manager.assign!(hold, guest_name: "Reserved Guest", quantity: 2)

      expect do
        issue([recipient("Ana", "ana@example.test", [hold, 2]), recipient("Ben", "ben@example.test", [hold, 1])])
      end.to raise_error(Sponsors::PackageManager::Invalid, /not enough unassigned tickets/)
      expect(Order.where(source: "sponsor_comp")).to be_empty
      expect(MessageDelivery.count).to eq(0)
      expect(hold.reload).to have_attributes(issued_quantity: 0, released_quantity: 0)

      issue([recipient("Ana", "ana@example.test", [hold, 2])], key: "fits")
      expect(hold.reload.report).to include(issued_quantity: 2, guest_quantity: 2, remaining_quantity: 0)
    end

    it "rolls back earlier recipients when the final recipient fails inside OrderCreator" do
      hold = hold_for
      link_and_open!(hold)
      calls = 0
      allow(Commerce::OrderCreator).to receive(:call).and_wrap_original do |original, **arguments|
        calls += 1
        raise Commerce::OrderCreator::CheckoutError, "Final recipient refused" if calls == 2

        original.call(**arguments)
      end

      expect do
        issue([recipient("Ana", "ana@example.test", [hold, 1]), recipient("Ben", "ben@example.test", [hold, 1])])
      end.to raise_error(Commerce::OrderCreator::CheckoutError, "Final recipient refused")
        .and not_have_enqueued_job(MessageDeliveryJob)
      expect(Order.count).to eq(0)
      expect(Ticket.count).to eq(0)
      expect(MessageDelivery.count).to eq(0)
      expect(hold.reload.issued_quantity).to eq(0)
      expect(CheckoutAttempt.sole).to be_status_rejected
    end

    it "converts a pass hold's reserved night capacity into child admissions without counting it twice" do
      night_one = create(:event, :published, organization: organization, organizer_profile: event.organizer_profile,
        max_capacity: 3, starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours)
      night_two = create(:event, :published, organization: organization, organizer_profile: event.organizer_profile,
        max_capacity: 3, starts_at: 4.days.from_now, ends_at: 4.days.from_now + 2.hours)
      pass = create(:ticket_type, event: event, name: "Weekend Pass", price_cents: 9000, is_pass: true, quantity_available: 10)
      TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_one, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_two, position: 1)
      hold = hold_for(pass, quantity: 3)
      link_and_open!(hold)
      before = EventCapacity.committed_for_events([night_one, night_two])

      order = issue([recipient("Ana", "ana@example.test", [hold, 2])]).orders.sole

      parents = order.tickets.where(parent_ticket_id: nil)
      expect(parents.map(&:face_value_cents)).to eq([9000, 9000])
      expect(order.tickets.where.not(parent_ticket_id: nil).pluck(:face_value_cents).uniq).to eq([nil])
      expect(order.tickets.where.not(parent_ticket_id: nil).group(:event_id).count).to eq(night_one.id => 2, night_two.id => 2)
      expect(EventCapacity.committed_for_events([night_one, night_two])).to eq(before)
      expect { issue([recipient("Ben", "ben@example.test", [hold, 2])], key: "over") }
        .to raise_error(Sponsors::PackageManager::Invalid, /not enough unassigned/)

      [night_one, night_two].each { |night| night.update_columns(status: Event.statuses.fetch("cancelled")) }
      expect { issue([recipient("Ben", "ben@example.test", [hold, 1])], key: "nights-cancelled") }
        .to raise_error(Commerce::OrderCreator::CheckoutError, /cancelled/)
      expect(hold.reload.issued_quantity).to eq(2)
    end
  end

  describe "recipient access, waivers and post-commit delivery" do
    it "creates recipient-scoped access, sign-later waiver links and journaled mail for each recipient" do
      create(:event_waiver, event: event, title: "Courtside waiver", required: true, active: true)
      hold = hold_for
      link_and_open!(hold)

      ana, ben = issue([recipient("Ana Cruz", "ana@example.test", [hold, 1]),
        recipient("Ben Reyes", "ben@example.test", [hold, 2])]).orders

      [ana, ben].each do |order|
        expect(order.guest_access_expires_at).to be_present
        expect(order.guest_access_revoked_at).to be_nil
        expect(order.age_acknowledgement_status).to be_nil
      end
      confirmations = MessageDelivery.where(template: "order_confirmation").order(:order_id)
      expect(confirmations.map { |delivery| [delivery.order_id, delivery.recipient] })
        .to eq([[ana.id, "ana@example.test"], [ben.id, "ben@example.test"]])
      expect(confirmations.map(&:idempotency_key)).to eq(["order-confirmation/#{ana.id}", "order-confirmation/#{ben.id}"])
      links = WaiverSigningLink.where(order: [ana, ben]).order(:id)
      expect(links.map { |link| [link.order_id, link.recipient_email] })
        .to eq([[ana.id, "ana@example.test"], [ben.id, "ben@example.test"], [ben.id, "ben@example.test"]])
      expect(MessageDelivery.where(template: "waiver_sign_link").pluck(:recipient).sort)
        .to eq(%w[ana@example.test ben@example.test ben@example.test])
      expect(GuestOrderAccess.find(GuestOrderAccess.credential_for(ana))).to eq(ana)
      expect(GuestOrderAccess.find(GuestOrderAccess.credential_for(ana))).not_to eq(ben)
    end
  end

  describe "trusted prelocked OrderCreator path" do
    it "refuses the sponsor source without the package context and any context outside its transaction" do
      hold = hold_for
      link_and_open!(hold)
      base = { event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }], buyer_email: "ana@example.test",
        buyer_name: "Ana", payment_required: false, service_fee: false, complimentary: true }

      expect { Commerce::OrderCreator.call(**base, source: "sponsor_comp") }
        .to raise_error(ArgumentError, /trusted package context/)

      stale = nil
      SponsorPackage.transaction do
        stale = Sponsors::CompContext.build(package: package, events_by_id: { event.id => event },
          ticket_types_by_id: { type.id => type }, allocations_by_type_id: { type.id => hold.reload },
          tiers_by_type_id: {}, order_key_digest: "a" * 64, request_digest: "b" * 64)
      end
      expect { Commerce::OrderCreator.call(**base, source: "sponsor_comp", sponsor_comp_context: stale) }
        .to raise_error(ArgumentError, /open transaction/)
      expect { Commerce::OrderCreator.call(**base, source: "guest_list", sponsor_comp_context: stale) }
        .to raise_error(ArgumentError, /trusted complimentary package order/)
      expect { Commerce::OrderCreator.call(**base, source: "sponsor_comp", sponsor_comp_context: stale, inventory_allocation_id: hold.id) }
        .to raise_error(ArgumentError)
      expect { Sponsors::CompContext.new(transaction: nil) }.to raise_error(NoMethodError)
      expect(stale.events_by_id).to be_frozen
      expect { stale.events_by_id[0] = event }.to raise_error(FrozenError)
      expect(Order.count).to eq(0)
    end

    it "refuses a comp context combined with fees, payment, referral or attribution input" do
      hold = hold_for
      link_and_open!(hold)
      base = { event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }], buyer_email: "ana@example.test",
        buyer_name: "Ana", payment_required: false, service_fee: false, complimentary: true, source: "sponsor_comp" }
      SponsorPackage.transaction do
        context = Sponsors::CompContext.build(package: package, events_by_id: { event.id => event },
          ticket_types_by_id: { type.id => type }, allocations_by_type_id: { type.id => hold.reload },
          tiers_by_type_id: {}, order_key_digest: "a" * 64, request_digest: "b" * 64)
        [{ service_fee: true }, { payment_required: true }, { payment_required: nil }, { referral_code: "PARTNER" },
          { attribution: { "distribution_code" => "LINK" } }].each do |override|
          expect { Commerce::OrderCreator.new(**base, **override, sponsor_comp_context: context) }
            .to raise_error(ArgumentError, /trusted complimentary package order/), override.inspect
        end
      end
    end

    it "keeps guest-list redemption, ordinary allocation comps and public checkout on their existing paths" do
      hold = hold_for
      link_and_open!(hold)
      entry = manager.assign!(hold, guest_name: "Named Guest", quantity: 1)
      redeemed = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
        buyer_email: GuestListEntry::PLACEHOLDER_EMAIL, buyer_name: "Named Guest", payment_required: false,
        service_fee: false, complimentary: true, source: "guest_list", guest_list_entry: GuestListEntry.find(entry.id),
        guest_list_actor: actor).order
      expect(redeemed).to have_attributes(source: "guest_list", status: "completed")
      expect(redeemed.order_items.sole.face_value_cents).to be_nil
      expect(redeemed.tickets.sole.face_value_cents).to be_nil

      paid = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
        buyer_email: "buyer@example.test", buyer_name: "Buyer", payment_required: false, payment_method: "door_cash",
        source: "box_office").order
      expect(paid.order_items.sole).to have_attributes(unit_price_cents: 5000, face_value_cents: nil)
      expect(hold.reload.issued_quantity).to eq(1)
    end
  end
end
