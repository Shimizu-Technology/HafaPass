# frozen_string_literal: true

require "rails_helper"

# The public event cache stays on during a rush, so a sell-out (and inventory
# coming back) must reach every Puma worker before the 15-second TTL ends.
RSpec.describe "Public event cache inventory freshness", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes) }
  let!(:organizer_profile) { create(:organizer_profile) }
  let!(:event) do
    create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
      title: "Copa Final", starts_at: 6.days.from_now, max_capacity: nil)
  end
  let!(:ticket_type) { create(:ticket_type, :free, event: event, quantity_available: 2, max_per_order: 1) }

  before do
    SiteSetting.instance
    allow(Rails).to receive(:cache).and_return(memory_cache)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
  end

  def show_ticket_type
    get "/api/v1/events/#{event.slug}"
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("ticket_types").find { |row| row["id"] == ticket_type.id }
  end

  def listed_event(**params)
    get "/api/v1/events", params: params
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("events").find { |row| row["id"] == event.id }
  end

  def buy!(index)
    Commerce::OrderCreator.call(event: Event.find(event.id), line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "cache-#{index}@example.invalid", buyer_name: "Cache Buyer #{index}", enforce_buyer_limits: true,
      checkout_ip_digest: Digest::SHA256.hexdigest("cache-#{index}"))
  end

  it "keeps serving the cached page for ordinary sales and shows sold out as soon as the last ticket goes" do
    expect(show_ticket_type).to include("quantity_remaining" => 2, "sold_out" => false)
    expect(listed_event.fetch("sold_out")).to be(false)

    expect { buy!(1) }.not_to(change { PublicEventCache.generation })
    # Within the TTL a non-exhausting sale may still show the earlier count.
    expect(show_ticket_type).to include("quantity_remaining" => 2)

    expect { buy!(2) }.to change { PublicEventCache.generation }.by(1)
    expect(show_ticket_type).to include("quantity_remaining" => 0, "sold_out" => true)
    # The default listing hides sold-out events; the hub view keeps them, marked.
    expect(listed_event).to be_nil
    hub = listed_event(organizer: organizer_profile.organization.slug, include_sold_out: "true")
    expect(hub.fetch("sold_out")).to be(true)
  end

  it "shows returned inventory promptly when a held order is cancelled" do
    paid = create(:ticket_type, event: event, name: "Paid GA", price_cents: 2500, quantity_available: 1, max_per_order: 1)
    allow(StripeService).to receive(:create_payment_intent) do |order, idempotency_key:, **|
      OpenStruct.new(id: "pi_cache_#{order.id}", client_secret: "#{idempotency_key}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    held = Commerce::OrderCreator.call(event: Event.find(event.id), line_items: [{ ticket_type_id: paid.id, quantity: 1 }],
      buyer_email: "held@example.invalid", buyer_name: "Held Buyer", payment_required: true)
    expect(held.order).to be_pending
    get "/api/v1/events/#{event.slug}"
    expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id }).to include("sold_out" => true)

    expect { Commerce::OrderLifecycle.cancel!(held.order) }.to change { PublicEventCache.generation }.by(1)

    get "/api/v1/events/#{event.slug}"
    expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id })
      .to include("quantity_remaining" => 1, "sold_out" => false)
  end

  it "shows an organizer capacity change without waiting for the TTL" do
    2.times { |index| buy!(index) }
    expect(show_ticket_type).to include("sold_out" => true)

    expect { ticket_type.update!(quantity_available: 5) }.to change { PublicEventCache.generation }.by(1)
    expect(show_ticket_type).to include("quantity_remaining" => 3, "sold_out" => false)
  end

  it "shows a cancelled ticket's returned inventory" do
    sold = 2.times.map { |index| buy!(index) }
    expect(show_ticket_type).to include("sold_out" => true)

    ticket = sold.first.order.tickets.first
    expect do
      Ticket.transaction do
        ticket.lock!
        ticket.cancel_unused_and_release_inventory!(reason: "spec")
      end
    end.to change { PublicEventCache.generation }.by(1)
    expect(show_ticket_type).to include("quantity_remaining" => 1, "sold_out" => false)
  end

  it "does not move the generation for checkout refusals or a rolled-back sale" do
    2.times { |index| buy!(index) }
    expect { expect { buy!(3) }.to raise_error(Commerce::OrderCreator::CheckoutError) }
      .not_to(change { PublicEventCache.generation })

    ticket_type.update!(quantity_available: 3)
    expect do
      ApplicationRecord.transaction do
        buy!(4)
        raise ActiveRecord::Rollback
      end
    end.not_to(change { PublicEventCache.generation })
    expect(ticket_type.reload.available_quantity).to eq(1)
  end

  def bump_statements
    statements = []
    callback = ->(*, payload) { statements << payload[:name] if payload[:name] == "PublicEventCache Bump" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    statements.size
  end

  it "turns the cache off, and its generation writes, with HAFAPASS_PUBLIC_EVENT_CACHE=off" do
    show_ticket_type
    original = ENV["HAFAPASS_PUBLIC_EVENT_CACHE"]
    ENV["HAFAPASS_PUBLIC_EVENT_CACHE"] = "off"
    event.update_column(:title, "Copa Final Updated")

    get "/api/v1/events/#{event.slug}"
    expect(response.parsed_body.fetch("title")).to eq("Copa Final Updated")

    writes = bump_statements do
      expect do
        ticket_type.update!(quantity_available: 3)
        3.times { |index| buy!(index) }
        PublicEventCache.bump_after_commit!
      end.not_to(change { PublicEventCache.generation })
    end
    expect(writes).to eq(0)
  ensure
    original.nil? ? ENV.delete("HAFAPASS_PUBLIC_EVENT_CACHE") : ENV["HAFAPASS_PUBLIC_EVENT_CACHE"] = original
  end

  it "bumps once for a transaction that returns many tickets" do
    ticket_type.update!(quantity_available: 5)
    tickets = 5.times.map { |index| buy!(index).order.tickets.first }
    expect(show_ticket_type).to include("sold_out" => true)

    writes = bump_statements do
      expect do
        Ticket.transaction do
          tickets.each do |ticket|
            ticket.lock!
            ticket.cancel_unused_and_release_inventory!(reason: "spec")
          end
        end
      end.to change { PublicEventCache.generation }.by(1)
    end
    expect(writes).to eq(1)
    expect(show_ticket_type).to include("quantity_remaining" => 5, "sold_out" => false)
  end

  it "keeps bumping after a rolled-back transaction or savepoint" do
    expect do
      ApplicationRecord.transaction do
        ticket_type.update!(quantity_available: 4)
        raise ActiveRecord::Rollback
      end
    end.not_to(change { PublicEventCache.generation })
    expect { ticket_type.update!(quantity_available: 5) }.to change { PublicEventCache.generation }.by(1)

    other = create(:ticket_type, :free, event: event, name: "Other", quantity_available: 2)
    writes = bump_statements do
      expect do
        ApplicationRecord.transaction do
          ApplicationRecord.transaction(requires_new: true) do
            ticket_type.update!(quantity_available: 6)
            raise ActiveRecord::Rollback
          end
          other.update!(quantity_available: 3)
          ticket_type.reload.update!(quantity_available: 7)
        end
      end.to change { PublicEventCache.generation }.by(1)
    end
    expect(writes).to eq(1)
  end

  describe "hold release and expiry boundary behavior" do
    before do
      allow(StripeService).to receive(:create_payment_intent) do |order, idempotency_key:, **|
        OpenStruct.new(id: "pi_cache_#{order.id}", client_secret: "#{idempotency_key}_secret",
          allowed_payment_method_types: ["card"], payment_method_types: ["card"])
      end
      allow(StripeService).to receive(:cancel_payment_intent)
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
    end

    def hold_paid!(target_ticket_type, index:, target_event: event)
      Commerce::OrderCreator.call(
        event: Event.find(target_event.id),
        line_items: [{ ticket_type_id: target_ticket_type.id, quantity: 1 }],
        buyer_email: "paid-hold-#{index}@example.invalid",
        buyer_name: "Paid Hold #{index}",
        payment_required: true
      )
    end

    it "does not bump the cache when cancelling or expiring a hold on a non-exhausted event" do
      paid = create(:ticket_type, event: event, name: "Paid GA", price_cents: 2500, quantity_available: 10, max_per_order: 2)
      held_cancel = hold_paid!(paid, index: 1)
      held_expire = hold_paid!(paid, index: 2)

      get "/api/v1/events", params: { organizer: organizer_profile.organization.slug, include_sold_out: "true" }
      expect(response).to have_http_status(:ok)
      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)

      expect { Commerce::OrderLifecycle.cancel!(held_cancel.order) }.not_to(change { PublicEventCache.generation })

      InventoryHold.where(order: held_expire.order).update_all(expires_at: 1.second.ago)
      held_expire.order.update_columns(expires_at: 1.second.ago)
      expect { Commerce::OrderLifecycle.expire!(held_expire.order.reload) }.not_to(change { PublicEventCache.generation })

      # Cached listing remains warm with zero event-table queries.
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        get "/api/v1/events", params: { organizer: organizer_profile.organization.slug, include_sold_out: "true" }
      end
      expect(response).to have_http_status(:ok)
      expect(queries.grep(/FROM "(?:events|ticket_types|inventory_holds)"/)).to be_empty
    end

    it "does not check or bump when expiring a hold that lapsed more than PUBLIC_CACHE_TTL ago" do
      paid = create(:ticket_type, event: event, name: "Paid Single", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 3)

      expect(InventoryHoldReopenRule::LOOKBACK).to be >= Api::V1::EventsController::PUBLIC_CACHE_TTL
      lapsed_at = (InventoryHoldReopenRule::LOOKBACK + 1.second).ago
      InventoryHold.where(order: held.order).update_all(expires_at: lapsed_at)
      held.order.update_columns(expires_at: lapsed_at)
      allow(InventoryHoldReopenRule).to receive(:call).and_call_original

      expect { Commerce::OrderLifecycle.expire!(held.order.reload) }.not_to(change { PublicEventCache.generation })
      expect(InventoryHoldReopenRule).not_to have_received(:call)

      get "/api/v1/events/#{event.slug}"
      expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id })
        .to include("quantity_remaining" => 1, "sold_out" => false)
    end

    it "bumps when promptly expiring a hold that reopens a sold-out ticket type" do
      paid = create(:ticket_type, event: event, name: "Paid Last", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 4)
      get "/api/v1/events/#{event.slug}"
      expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id }).to include("sold_out" => true)

      InventoryHold.where(order: held.order).update_all(expires_at: 2.seconds.ago)
      held.order.update_columns(expires_at: 2.seconds.ago)

      expect { Commerce::OrderLifecycle.expire!(held.order.reload) }.to change { PublicEventCache.generation }.by(1)

      get "/api/v1/events/#{event.slug}"
      expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id })
        .to include("quantity_remaining" => 1, "sold_out" => false)
    end

    it "bumps when releasing a hold that reopens an exhausted quantity pricing tier" do
      paid = create(:ticket_type, event: event, name: "Tiered GA", price_cents: 2500, quantity_available: 10, max_per_order: 1)
      create(:pricing_tier, ticket_type: paid, name: "Early Bird", tier_type: :quantity_based,
        price_cents: 1500, quantity_limit: 1, position: 0)

      held = hold_paid!(paid, index: 5)
      get "/api/v1/events/#{event.slug}"
      expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id })
        .to include("current_price_cents" => 2500)

      expect { Commerce::OrderLifecycle.cancel!(held.order) }.to change { PublicEventCache.generation }.by(1)

      get "/api/v1/events/#{event.slug}"
      row = response.parsed_body.fetch("ticket_types").find { |item| item["id"] == paid.id }
      expect(row).to include("current_price_cents" => 1500)
      expect(row.dig("active_tier", "name")).to eq("Early Bird")
    end

    it "bumps when releasing a hold that reopens full event max_capacity" do
      capped_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Capped Event", starts_at: 6.days.from_now, max_capacity: 1)
      paid = create(:ticket_type, event: capped_event, name: "Capped GA", price_cents: 2500, quantity_available: 10, max_per_order: 1)

      held = hold_paid!(paid, index: 6, target_event: capped_event)
      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

      expect { Commerce::OrderLifecycle.cancel!(held.order) }.to change { PublicEventCache.generation }.by(1)

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
    end

    it "bumps when releasing a hold that reopens a full pass-included night" do
      pass_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Pass Event", starts_at: 6.days.from_now, ends_at: 8.days.from_now, max_capacity: 50)
      night = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Bottleneck Night", starts_at: 6.days.from_now, ends_at: 6.days.from_now + 3.hours, max_capacity: 1)
      pass_tt = create(:ticket_type, event: pass_event, name: "All-Nights Pass", price_cents: 2500,
        quantity_available: 50, max_per_order: 1, is_pass: true)
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: night, position: 0)

      held = hold_paid!(pass_tt, index: 7, target_event: pass_event)
      get "/api/v1/events/#{pass_event.slug}"
      expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

      expect { Commerce::OrderLifecycle.cancel!(held.order) }.to change { PublicEventCache.generation }.by(1)

      get "/api/v1/events/#{pass_event.slug}"
      expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
    end

    it "bumps when cancelling a multi-ticket-type order whose combined holds filled event max_capacity" do
      capped_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Two Type Capped Event", starts_at: 6.days.from_now, max_capacity: 2)
      general = create(:ticket_type, event: capped_event, name: "General", price_cents: 2500, quantity_available: 10, max_per_order: 2)
      reserved = create(:ticket_type, event: capped_event, name: "Reserved", price_cents: 4500, quantity_available: 10, max_per_order: 2)
      held = Commerce::OrderCreator.call(
        event: Event.find(capped_event.id),
        line_items: [{ ticket_type_id: general.id, quantity: 1 }, { ticket_type_id: reserved.id, quantity: 1 }],
        buyer_email: "two-types@example.invalid", buyer_name: "Two Types", payment_required: true
      )
      expect(held.order.inventory_holds.active.count).to eq(2)

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

      allow(InventoryHoldReopenRule).to receive(:call).and_call_original
      # Neither hold alone filled the capacity; each hold's check sees both
      # releases in the window (2 freed, 2 remaining), so either may bump.
      expect { Commerce::OrderLifecycle.cancel!(held.order) }.to change { PublicEventCache.generation }.by_at_least(1)
      expect(InventoryHoldReopenRule).to have_received(:call).twice

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
    end

    it "completes a cancellation and its provider payment cleanup when the reopen check raises" do
      paid = create(:ticket_type, event: event, name: "Raising Check GA", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 12)
      allow_any_instance_of(InventoryHoldReopenRule).to receive(:reopened?).and_raise(TypeError, "boom")
      allow(Rails.logger).to receive(:warn).and_call_original

      expect { Commerce::OrderLifecycle.cancel!(held.order) }.not_to(change { PublicEventCache.generation })

      expect(held.order.reload).to be_cancelled
      expect(held.order.inventory_holds.pluck(:status)).to all(eq("released"))
      expect(StripeService).to have_received(:cancel_payment_intent).once
      expect(Rails.logger).to have_received(:warn).with(include("public_event_cache_reopen_check_failed", "TypeError"))
    end

    it "bumps when one transaction cancels two orders that together filled event max_capacity" do
      capped_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Shared Capacity Event", starts_at: 6.days.from_now, max_capacity: 3)
      general = create(:ticket_type, event: capped_event, name: "General", price_cents: 2500, quantity_available: 10, max_per_order: 2)
      one = Commerce::OrderCreator.call(event: Event.find(capped_event.id), line_items: [{ ticket_type_id: general.id, quantity: 1 }],
        buyer_email: "one@example.invalid", buyer_name: "One", payment_required: true)
      two = Commerce::OrderCreator.call(event: Event.find(capped_event.id), line_items: [{ ticket_type_id: general.id, quantity: 2 }],
        buyer_email: "two@example.invalid", buyer_name: "Two", payment_required: true)

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

      # Each order alone frees less than the 3 seats left after commit.
      expect do
        ApplicationRecord.transaction do
          Commerce::OrderLifecycle.cancel!(one.order)
          Commerce::OrderLifecycle.cancel!(two.order)
        end
      end.to change { PublicEventCache.generation }.by_at_least(1)

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
    end

    it "bumps for releases committed around a rolled-back savepoint" do
      capped_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Savepoint Event", starts_at: 6.days.from_now, max_capacity: 2)
      general = create(:ticket_type, event: capped_event, name: "General", price_cents: 2500, quantity_available: 10, max_per_order: 1)
      first = Commerce::OrderCreator.call(event: Event.find(capped_event.id), line_items: [{ ticket_type_id: general.id, quantity: 1 }],
        buyer_email: "first@example.invalid", buyer_name: "First", payment_required: true)
      second = Commerce::OrderCreator.call(event: Event.find(capped_event.id), line_items: [{ ticket_type_id: general.id, quantity: 1 }],
        buyer_email: "second@example.invalid", buyer_name: "Second", payment_required: true)
      unrelated = create(:ticket_type, event: event, name: "Unrelated", price_cents: 2500, quantity_available: 10, max_per_order: 1)
      other = hold_paid!(unrelated, index: 13)

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

      expect do
        ApplicationRecord.transaction do
          first.order.inventory_holds.first.release!(reason: "spec_parent")
          ApplicationRecord.transaction(requires_new: true) do
            other.order.inventory_holds.first.release!(reason: "spec_savepoint")
            raise ActiveRecord::Rollback
          end
          second.order.inventory_holds.first.release!(reason: "spec_parent")
        end
      end.to change { PublicEventCache.generation }.by_at_least(1)
      expect(other.order.inventory_holds.first.reload).to be_active

      get "/api/v1/events/#{capped_event.slug}"
      expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
    end

    it "caps cache TTL at hold expiry for sold-out events so availability refreshes as soon as the hold lapses" do
      paid = create(:ticket_type, event: event, name: "Short Hold GA", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 8)
      soon = 3.seconds.from_now
      InventoryHold.where(order: held.order).update_all(expires_at: soon)
      held.order.update_columns(expires_at: soon)

      get "/api/v1/events/#{event.slug}"
      expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id }).to include("sold_out" => true)
      get "/api/v1/events", params: { organizer: organizer_profile.organization.slug, include_sold_out: "true" }
      expect(response.parsed_body.fetch("events").find { |row| row["id"] == event.id }
        .fetch("ticket_types").find { |row| row["id"] == paid.id }).to include("sold_out" => true)

      travel 1.second do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
          get "/api/v1/events/#{event.slug}"
        end
        expect(queries.grep(/FROM "(?:events|ticket_types|inventory_holds)"/)).to be_empty
      end

      travel 4.seconds do
        get "/api/v1/events/#{event.slug}"
        expect(response.parsed_body.fetch("ticket_types").find { |row| row["id"] == paid.id })
          .to include("quantity_remaining" => 1, "sold_out" => false)

        get "/api/v1/events", params: { organizer: organizer_profile.organization.slug, include_sold_out: "true" }
        expect(response.parsed_body.fetch("events").find { |row| row["id"] == event.id }
          .fetch("ticket_types").find { |row| row["id"] == paid.id })
          .to include("quantity_remaining" => 1, "sold_out" => false)
      end
    end

    it "overwrites existing MemoryStore entries in place across repeated generation bumps" do
      get "/api/v1/events"
      get "/api/v1/events/#{event.slug}"
      initial_size = memory_cache.instance_variable_get(:@data).size
      expect(initial_size).to eq(2)

      10.times do
        PublicEventCache.bump!
        get "/api/v1/events"
        get "/api/v1/events/#{event.slug}"
      end

      expect(memory_cache.instance_variable_get(:@data).size).to eq(initial_size)
    end

    it "does not block a second request while another thread holds the cache-fill stripe mutex" do
      locked = Queue.new
      release = Queue.new
      holder = Thread.new do
        acquired = []
        Api::V1::EventsController::CACHE_FILL_STRIPES.each do |mutex|
          mutex.lock
          acquired << mutex
        end
        locked.push(true)
        release.pop
      ensure
        acquired&.reverse_each(&:unlock)
      end

      locked.pop

      Timeout.timeout(5) do
        get "/api/v1/events"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("events").map { |row| row["id"] }).to include(event.id)

        get "/api/v1/events/#{event.slug}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("slug")).to eq(event.slug)
      end

      # Only the lock holder writes to the cache.
      expect(memory_cache.instance_variable_get(:@data)).to be_empty
    ensure
      release.push(true)
      holder&.join(5)
    end

    it "defers hold reopen checks until after commit so locking transactions run zero extra reads" do
      paid = create(:ticket_type, event: event, name: "Deferred Check GA", price_cents: 2500, quantity_available: 10, max_per_order: 2)
      held = hold_paid!(paid, index: 9)
      hold = held.order.inventory_holds.first

      queries_inside_tx = []
      queries_after_tx = []
      in_tx = false
      callback = lambda do |*, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        sql = payload[:sql].to_s
        next if sql.match?(/\A\s*(?:BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT)/i)

        (in_tx ? queries_inside_tx : queries_after_tx) << sql
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        expect do
          ApplicationRecord.transaction do
            in_tx = true
            hold.release!(reason: "spec_cancel")
            in_tx = false
          end
        end.not_to(change { PublicEventCache.generation })
      end

      expect(queries_inside_tx.grep(/\ASELECT\b.*FROM "(?:ticket_types|inventory_holds|waitlist_offers|pricing_tiers|event_seating_configurations)"/i)).to be_empty
      expect(queries_after_tx.grep(/FROM "ticket_types"/i)).not_to be_empty
    end

    it "skips hold reopen checks on rollback and keeps one unconditional bump in the same transaction" do
      paid = create(:ticket_type, event: event, name: "Coalesced GA", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 10)
      hold = held.order.inventory_holds.first

      allow(InventoryHoldReopenRule).to receive(:call).and_call_original
      expect do
        ApplicationRecord.transaction do
          hold.release!(reason: "rolled_back")
          raise ActiveRecord::Rollback
        end
      end.not_to(change { PublicEventCache.generation })
      expect(InventoryHoldReopenRule).not_to have_received(:call)
      expect(hold.reload).to be_active

      # The organizer edit bumps unconditionally; the hold's check then sees 5
      # remaining against 1 freed and adds no second bump.
      writes = bump_statements do
        expect do
          ApplicationRecord.transaction do
            hold.reload.release!(reason: "cancelled_with_other_change")
            paid.update!(quantity_available: 5)
          end
        end.to change { PublicEventCache.generation }.by(1)
      end
      expect(writes).to eq(1)
    end

    it "bounds default discovery listing recovery at PUBLIC_CACHE_TTL when an excluded sold-out event's hold lapses without expiry job" do
      sole_event = create(:event, :published, organizer_profile: organizer_profile, organization: organizer_profile.organization,
        title: "Single Ticket Event", starts_at: 7.days.from_now, max_capacity: nil)
      paid = create(:ticket_type, event: sole_event, name: "Last Seat", price_cents: 2500, quantity_available: 1, max_per_order: 1)
      held = hold_paid!(paid, index: 11, target_event: sole_event)
      soon = 3.seconds.from_now
      InventoryHold.where(order: held.order).update_all(expires_at: soon)
      held.order.update_columns(expires_at: soon)

      # Default discovery listing (without include_sold_out) excludes sole_event and caches the result.
      get "/api/v1/events"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("events").map { |row| row["id"] }).not_to include(sole_event.id)

      # After the hold lapses without ExpireInventoryHoldsJob running, the cached
      # default listing may remain excluding sole_event until PUBLIC_CACHE_TTL.
      travel 4.seconds do
        get "/api/v1/events"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("events").map { |row| row["id"] }).not_to include(sole_event.id)
      end

      # Once PUBLIC_CACHE_TTL elapses, the default listing refreshes and surfaces sole_event.
      travel Api::V1::EventsController::PUBLIC_CACHE_TTL + 1.second do
        get "/api/v1/events"
        expect(response).to have_http_status(:ok)
        reopened = response.parsed_body.fetch("events").find { |row| row["id"] == sole_event.id }
        expect(reopened).to include("sold_out" => false, "purchasable" => true)
      end
    end
  end
end

RSpec.describe "Public event cache concurrent hold releases", type: :request, non_transactional: true do
  self.use_transactional_tests = false

  let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes) }

  before do
    raise "Concurrency fixtures require test" unless Rails.env.test?

    clean_test_data
    SiteSetting.instance
    allow(Rails).to receive(:cache).and_return(memory_cache)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent) do |order, idempotency_key:, **|
      OpenStruct.new(id: "pi_concurrent_#{order.id}", client_secret: "#{idempotency_key}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:cancel_payment_intent)
    allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
      OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
    end
  end

  after { clean_test_data }

  it "reopens the detail page when two buyers cancel concurrently and both commit before either check runs" do
    profile = create(:organizer_profile)
    capped_event = create(:event, :published, organizer_profile: profile, organization: profile.organization,
      title: "Concurrent Capacity Event", starts_at: 6.days.from_now, max_capacity: 3)
    general = create(:ticket_type, event: capped_event, name: "General", price_cents: 2500, quantity_available: 10, max_per_order: 2)
    orders = [1, 2].map do |quantity|
      Commerce::OrderCreator.call(event: Event.find(capped_event.id), line_items: [{ ticket_type_id: general.id, quantity: quantity }],
        buyer_email: "concurrent-#{quantity}@example.invalid", buyer_name: "Concurrent #{quantity}", payment_required: true).order
    end

    get "/api/v1/events/#{capped_event.slug}"
    expect(response.parsed_body).to include("sold_out" => true, "purchasable" => false)

    # Hold each thread's check until both cancellations have committed: the
    # interleaving where each order alone frees less than what remains.
    both_committed = Concurrent::CyclicBarrier.new(2)
    allow(InventoryHoldReopenRule).to receive(:call).and_wrap_original do |original, hold|
      both_committed.wait(5)
      original.call(hold)
    end

    generation = PublicEventCache.generation
    results = Queue.new
    threads = orders.map do |order|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Commerce::OrderLifecycle.cancel!(Order.find(order.id))
          results << :cancelled
        rescue StandardError => e
          results << e
        end
      end
    end
    Timeout.timeout(15) { threads.each(&:join) }

    expect(Array.new(2) { results.pop }).to all(eq(:cancelled))
    expect(InventoryHoldReopenRule).to have_received(:call).twice
    expect(PublicEventCache.generation).to be > generation

    get "/api/v1/events/#{capped_event.slug}"
    expect(response.parsed_body).to include("sold_out" => false, "purchasable" => true)
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings,
        webhook_events, checkout_attempts, public_cache_generations
      RESTART IDENTITY CASCADE
    SQL
  end
end
