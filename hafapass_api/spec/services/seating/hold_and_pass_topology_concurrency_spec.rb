# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Seating hold and pass topology lock ordering", :non_transactional, type: :request, webmock: true do
  self.use_transactional_tests = false

  before do
    clean_test_database!
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(LaunchCapabilities).to receive(:policy_allowlist).and_call_original
    allow(RegistrationClassification).to receive(:drained_at).and_return(1.hour.ago)
  end

  after { clean_test_database! }

  def clean_test_database!
    raise "Isolated test database required" unless Rails.env.test? &&
      ActiveRecord::Base.connection_db_config.database.end_with?("_test")

    ActiveRecord::Base.connection_pool.with_connection do |connection|
      tables = connection.tables - %w[schema_migrations ar_internal_metadata]
      connection.execute("TRUNCATE #{tables.map { |table| connection.quote_table_name(table) }.join(', ')} RESTART IDENTITY CASCADE")
    end
  end

  def setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
    user = create(:user, :organizer)
    profile = create(:organizer_profile, user: user)
    org = profile.organization
    venue = create(:venue)
    event = create(:event, :published, organization: org, organizer_profile: profile, venue: venue,
      starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours, doors_open_at: nil, max_capacity: max_capacity)
    ticket_type = create(:ticket_type, event: event, quantity_available: max_capacity, price_cents: price_cents)
    layout = create(:venue_layout, organization: org, venue: venue)
    zone = create(:seating_price_zone, venue_layout: layout, code: "MAIN")
    section = create(:seating_section, venue_layout: layout, name: "Floor", code: "FLR")
    row = create(:seating_row, seating_section: section, label: "A")
    seats.times do |idx|
      create(:venue_seat, seating_row: row, seating_price_zone: zone, label: (idx + 1).to_s, position: idx + 1)
    end
    config = Seating::ConfigurationActivator.call(
      event: event, venue_layout: layout, zone_ticket_types: { zone.id => ticket_type.id }, actor: user
    )
    { user: user, profile: profile, org: org, venue: venue, event: event.reload,
      ticket_type: ticket_type.reload, layout: layout, zone: zone, config: config,
      event_seats: config.event_seats.order(:id).to_a }
  end

  def wait_until_blocked_by(holder_pid, waiter_pid, timeout: 6)
    Timeout.timeout(timeout) do
      until ActiveRecord::Base.connection.select_value("SELECT #{Integer(holder_pid)} = ANY(pg_blocking_pids(#{Integer(waiter_pid)}))")
        sleep 0.01
      end
    end
  end

  def with_checkout_lock_timeout(ms)
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = ms.to_s
    yield
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  describe "Defect (1): Seating::HoldAllocator bearer lock order vs FreeTicketCancellation and event-first callers" do
    it "serializes bearer seat holds behind FreeTicketCancellation on the event lock without deadlocking at 3s" do
      ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
      seat_one, seat_two = ctx[:event_seats]
      first_hold = Seating::HoldAllocator.call(event: ctx[:event], event_seat_ids: [seat_one.id], accessibility_attested: false)
      order = Commerce::OrderCreator.call(
        event: ctx[:event],
        line_items: [{ ticket_type_id: ctx[:ticket_type].id, quantity: 1 }],
        buyer_email: "free-seat@example.invalid",
        buyer_name: "Seat Buyer",
        seat_hold_token: first_hold.token,
        payment_required: false
      ).order
      ticket = order.tickets.sole

      cancel_ready = Queue.new
      cancel_continue = Queue.new
      hold_pid_queue = Queue.new
      cancel_pid_queue = Queue.new

      allow_any_instance_of(Ticket).to receive(:cancel_unused_and_release_inventory!).and_wrap_original do |orig, **kwargs|
        cancel_ready << true
        Timeout.timeout(8) { cancel_continue.pop }
        orig.call(**kwargs)
      end

      cancel_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          cancel_pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i
          Commerce::FreeTicketCancellation.call(
            order: Order.find(order.id),
            tickets: [Ticket.find(ticket.id)],
            actor: User.find(ctx[:user].id),
            reason: "Organizer cancel",
            idempotency_key: "cancel-race-3s"
          )
        end
      end

      cancel_pid = Timeout.timeout(6) { cancel_pid_queue.pop }
      Timeout.timeout(6) { cancel_ready.pop }

      hold_statements = []
      hold_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          hold_pid = conn.select_value("SELECT pg_backend_pid()").to_i
          hold_pid_queue << hold_pid
          with_checkout_lock_timeout(3000) do
            ActiveSupport::Notifications.subscribed(->(*args) { hold_statements << args.last[:sql] }, "sql.active_record") do
              Seating::HoldAllocator.call(
                event: Event.find(ctx[:event].id),
                event_seat_ids: [seat_two.id],
                accessibility_attested: false
              )
            end
          end
        end
      end

      hold_pid = Timeout.timeout(6) { hold_pid_queue.pop }
      expect(hold_pid).not_to eq(cancel_pid)

      # Wait until hold_thread is blocked by cancel_thread (on events at Rank 2, not deadlocking on ticket_types -> events).
      wait_until_blocked_by(cancel_pid, hold_pid)
      cancel_continue << true

      cancel_result = Timeout.timeout(8) { cancel_thread.value }
      hold_result = Timeout.timeout(8) { hold_thread.value }

      expect(cancel_result[:status]).to eq("succeeded")
      expect(hold_result).to be_a(Seating::HoldAllocator::Result)
      expect(hold_result.session).to be_status_active
      expect(hold_statements.grep(/FROM "organizations".*FOR (?:NO KEY UPDATE|KEY SHARE|UPDATE)/i)).to be_empty
      event_lock_idx = hold_statements.index { |sql| sql.match?(/FROM "events".*FOR NO KEY UPDATE/i) }
      type_lock_idx = hold_statements.index { |sql| sql.match?(/FROM "ticket_types".*FOR NO KEY UPDATE/i) }
      expect(event_lock_idx).not_to be_nil
      expect(type_lock_idx).not_to be_nil
      expect(event_lock_idx).to be < type_lock_idx
    ensure
      cancel_continue << true if cancel_continue
      cancel_thread&.join(8)
      hold_thread&.join(8)
    end

    it "bounds bearer seat holds with checkout_busy at 400ms without locking ticket_types first" do
      ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
      seat_one = ctx[:event_seats].first
      ready = Queue.new
      release = Queue.new

      holder = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do
          Event.transaction do
            Event.lock("FOR UPDATE").find(ctx[:event].id)
            ready << true
            Timeout.timeout(8) { release.pop }
          end
        end
      end
      Timeout.timeout(6) { ready.pop }

      outcome = with_checkout_lock_timeout(80) do
        Seating::HoldAllocator.call(event: Event.find(ctx[:event].id), event_seat_ids: [seat_one.id], accessibility_attested: false)
      rescue Commerce::CheckoutLock::Busy => e
        e
      end
      expect(outcome).to be_a(Commerce::CheckoutLock::Busy)
      expect(ctx[:config].seat_hold_sessions).not_to exist
      expect(ctx[:event].reload.first_stock_reserved_at).to be_nil
      expect(ctx[:ticket_type].reload.first_stock_reserved_at).to be_nil
    ensure
      release << true if release
      holder&.join(8)
    end

    it "stamps both event and ticket_type on first bearer and box-office holds, with no org lock for plain bearer and no duplicate event lock in paid checkout" do
      ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 2500)
      seat_one, seat_two = ctx[:event_seats]

      bearer_statements = []
      bearer_hold = ActiveSupport::Notifications.subscribed(->(*args) { bearer_statements << args.last[:sql] }, "sql.active_record") do
        Seating::HoldAllocator.call(event: ctx[:event], event_seat_ids: [seat_one.id], accessibility_attested: false)
      end
      expect(bearer_statements.grep(/FROM "organizations".*FOR /i)).to be_empty
      expect(bearer_statements.grep(/FROM "events".*FOR NO KEY UPDATE/i).length).to eq(1)
      expect(ctx[:event].reload.first_stock_reserved_at).to eq(bearer_hold.session.created_at)
      expect(ctx[:ticket_type].reload.first_stock_reserved_at).to eq(bearer_hold.session.created_at)

      # Second hold (box office) takes event FOR NO KEY UPDATE once, no org lock, and emits zero UPDATE events/ticket_types stamps.
      bo_statements = []
      ActiveSupport::Notifications.subscribed(->(*args) { bo_statements << args.last[:sql] }, "sql.active_record") do
        Seating::HoldAllocator.call(event: ctx[:event], event_seat_ids: [seat_two.id], accessibility_attested: false,
          user: ctx[:user], source: "box_office", public_checkout: false)
      end
      expect(bo_statements.grep(/FROM "organizations".*FOR /i)).to be_empty
      expect(bo_statements.grep(/FROM "events".*FOR NO KEY UPDATE/i).length).to eq(1)
      expect(bo_statements.grep(/\bUPDATE "(events|ticket_types)"/i)).to be_empty

      # Paid checkout using the seat hold takes no duplicate event locks.
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent).and_return(double(id: "pi_seat_no_dup", client_secret: "cs_seat_no_dup"))
      paid_statements = []
      ActiveSupport::Notifications.subscribed(->(*args) { paid_statements << args.last[:sql] }, "sql.active_record") do
        Commerce::OrderCreator.call(
          event: ctx[:event],
          line_items: [{ ticket_type_id: ctx[:ticket_type].id, quantity: 1 }],
          buyer_email: "paid-seat@example.invalid",
          buyer_name: "Paid Seat Buyer",
          seat_hold_token: bearer_hold.token,
          enforce_buyer_limits: true
        )
      end
      expect(paid_statements.grep(/FROM "events".*FOR (?:NO KEY )?UPDATE/i).length).to eq(1)
    end

    it "takes org FOR KEY SHARE then event FOR NO KEY UPDATE when waiting room applies and catches mid-wait room enablement" do
      ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
      seat_one, seat_two = ctx[:event_seats]
      # Pre-load event before waiting room is enabled.
      stale_event = Event.find(ctx[:event].id)

      ready = Queue.new
      release = Queue.new
      holder_pid_q = Queue.new
      waiter_pid_q = Queue.new

      toggle_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          Event.transaction do
            holder_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
            Event.lock("FOR NO KEY UPDATE").find(ctx[:event].id)
            ready << true
            Timeout.timeout(8) { release.pop }
            CheckoutWaitingRoom.create!(event: ctx[:event], admissions_per_second: 5, enabled_at: Time.current)
            Event.where(id: ctx[:event].id).update_all(checkout_waiting_room_enabled: true)
          end
        end
      end
      holder_pid = Timeout.timeout(6) { holder_pid_q.pop }
      Timeout.timeout(6) { ready.pop }

      hold_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          waiter_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          with_checkout_lock_timeout(3000) do
            Seating::HoldAllocator.call(
              event: stale_event, event_seat_ids: [seat_one.id],
              accessibility_attested: false, public_checkout: true
            )
          rescue CheckoutWaitingRooms::Admission::Required => e
            e
          end
        end
      end
      waiter_pid = Timeout.timeout(6) { waiter_pid_q.pop }
      wait_until_blocked_by(holder_pid, waiter_pid)
      release << true

      Timeout.timeout(8) { toggle_thread.value }
      expect(Timeout.timeout(8) { hold_thread.value }).to be_a(CheckoutWaitingRooms::Admission::Required)
      expect(ctx[:config].seat_hold_sessions).not_to exist

      # With a valid waiting-room token, HoldAllocator takes org FOR KEY SHARE -> event FOR NO KEY UPDATE -> types.
      token = CheckoutWaitingRooms::Queue.new(
        event: ctx[:event].reload, visitor_id: "w" * 64, ip_digest: "test-net"
      ).status(join: true).fetch(:admission_token)
      wr_statements = []
      ActiveSupport::Notifications.subscribed(->(*args) { wr_statements << args.last[:sql] }, "sql.active_record") do
        Seating::HoldAllocator.call(
          event: ctx[:event].reload, event_seat_ids: [seat_two.id],
          accessibility_attested: false, public_checkout: true, waiting_room_token: token
        )
      end
      org_idx = wr_statements.index { |sql| sql.match?(/FROM "organizations".*FOR KEY SHARE/i) }
      ev_idx = wr_statements.index { |sql| sql.match?(/FROM "events".*FOR NO KEY UPDATE/i) }
      tt_idx = wr_statements.index { |sql| sql.match?(/FROM "ticket_types".*FOR NO KEY UPDATE/i) }
      expect(org_idx).not_to be_nil
      expect(ev_idx).to be > org_idx
      expect(tt_idx).to be > ev_idx
      expect(ctx[:event].reload.first_stock_reserved_at).to be_present
    ensure
      release << true if release
      toggle_thread&.join(8)
      hold_thread&.join(8)
    end
  end

  describe "Defect (2): TicketTypeIncludedEvent removal preserves earliest night stock timestamp" do
    let(:owner) { create(:user, :organizer) }
    let(:profile) { create(:organizer_profile, user: owner) }
    let(:org) { profile.organization }
    let(:headers) { auth_headers(owner).merge("X-Organization-Id" => org.id.to_s) }

    it "atomically stamps the night on direct link.destroy after a released/purged legacy pass allocation and blocks record_unused!" do
      night = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      seller = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      pass_type = create(:ticket_type, event: seller, quantity_available: 10, price_cents: 0)
      link = pass_type.ticket_type_included_events.create!(included_event: night, position: 0)

      # Simulate outgoing/legacy allocation created without stamping night or pass_type, then released & purged.
      allocation = pass_type.inventory_allocations.create!(name: "Legacy hold", purpose: "other", quantity: 2)
      audit = AuditLog.find_by!(auditable: allocation, action: "inventory_allocation.created")
      allocation.update!(released_quantity: 2)
      allocation.delete

      expect(night.reload.first_stock_reserved_at).to be_nil
      expected_at = RegistrationStockHistory.historical_reservation_at(night)
      expect(expected_at).to eq(audit.occurred_at)

      expect(link.destroy).to be_truthy
      expect(night.reload.first_stock_reserved_at).to eq(expected_at)
      expect(RegistrationStockHistory.historical_reservation_at(night)).to eq(expected_at)
      expect { RegistrationStockHistory.record_unused!(event_id: night.id, evidence: "probe/after-purge") }
        .to raise_error(ArgumentError, "Stock history already exists")
    end

    it "preserves earliest night timestamp across organizer PATCH link removal after a full refund and rolls back on failure" do
      night = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      seller = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      pass_type = create(:ticket_type, event: seller, quantity_available: 10, price_cents: 0)
      pass_type.ticket_type_included_events.create!(included_event: night, position: 0)

      # Simulate legacy completed-then-refunded pass order (quantity_sold back to 0, unstamped night).
      order = create(:order, :completed, event: seller, status: :refunded,
        subtotal_cents: 0, service_fee_cents: 0, discount_cents: 0, total_cents: 0)
      item = create(:order_item, order: order, ticket_type: pass_type, quantity: 1)
      create(:ticket, order: order, order_item: item, event: seller, ticket_type: pass_type, status: :cancelled)
      pass_type.update_columns(quantity_sold: 0, first_stock_reserved_at: nil)
      night.update_columns(first_stock_reserved_at: nil)

      expected_at = RegistrationStockHistory.historical_reservation_at(night.reload)
      expect(expected_at).to eq(item.created_at)

      # Rollback check: PATCH removing night while trying to add a cross-org event fails and leaves both link and nil stamp rolled back.
      other_org_event = create(:event, :published)
      patch "/api/v1/organizer/events/#{seller.id}/ticket_types/#{pass_type.id}",
        params: { included_event_ids: [other_org_event.id] }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(night.reload.first_stock_reserved_at).to be_nil
      expect(pass_type.ticket_type_included_events.where(included_event: night)).to exist

      # Allowed PATCH removing night preserves exact earliest timestamp atomically.
      patch "/api/v1/organizer/events/#{seller.id}/ticket_types/#{pass_type.id}",
        params: { included_event_ids: [] }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(pass_type.reload.ticket_type_included_events).to be_empty
      expect(night.reload.first_stock_reserved_at).to eq(expected_at)
      expect { RegistrationStockHistory.record_unused!(event_id: night.id, evidence: "probe/after-refund") }
        .to raise_error(ArgumentError, "Stock history already exists")
    end

    it "preserves earliest night timestamp during parent ticket_type and draft event cascade deletion (including night.id < seller.id)" do
      # Create night first so night.id < seller.id (verifies ascending event ID lock order).
      night = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      seller = create(:event, organization: org, organizer_profile: profile, status: :draft, doors_open_at: nil, created_at: 3.days.ago)
      expect(night.id).to be < seller.id
      pass_type = create(:ticket_type, event: seller, quantity_available: 10, price_cents: 0)
      pass_type.ticket_type_included_events.create!(included_event: night, position: 0)

      allocation = pass_type.inventory_allocations.create!(name: "Settled hold", purpose: "other", quantity: 2, released_quantity: 2)
      # Force allocation.created_at earlier than its audit to verify pre-deletion timestamp preservation.
      earlier = 2.days.ago.change(usec: 0)
      allocation.update_columns(created_at: earlier)
      night.update_columns(first_stock_reserved_at: nil)
      expect(RegistrationStockHistory.historical_reservation_at(night.reload)).to eq(earlier)

      delete "/api/v1/organizer/events/#{seller.id}/ticket_types/#{pass_type.id}", headers: headers
      expect(response).to have_http_status(:no_content)
      expect(night.reload.first_stock_reserved_at).to eq(earlier)
      expect { RegistrationStockHistory.record_unused!(event_id: night.id, evidence: "probe/after-type-destroy") }
        .to raise_error(ArgumentError, "Stock history already exists")

      # Parent draft event cascade deletion also preserves stamp on a second night.
      night2 = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      seller2 = create(:event, organization: org, organizer_profile: profile, status: :draft, doors_open_at: nil, created_at: 3.days.ago)
      pass_type2 = create(:ticket_type, event: seller2, quantity_available: 10, price_cents: 0)
      pass_type2.ticket_type_included_events.create!(included_event: night2, position: 0)
      alloc2 = pass_type2.inventory_allocations.create!(name: "Settled hold 2", purpose: "other", quantity: 1, released_quantity: 1)
      earlier2 = 36.hours.ago.change(usec: 0)
      alloc2.update_columns(created_at: earlier2)
      night2.update_columns(first_stock_reserved_at: nil)

      delete "/api/v1/organizer/events/#{seller2.id}", headers: headers
      expect(response).to have_http_status(:no_content)
      expect(night2.reload.first_stock_reserved_at).to eq(earlier2)
      expect { RegistrationStockHistory.record_unused!(event_id: night2.id, evidence: "probe/after-event-destroy") }
        .to raise_error(ArgumentError, "Stock history already exists")

      # When parent ticket_type.destroy is blocked by restrict_with_error (order_items exist), rollback leaves link and night stamp untouched.
      night3 = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil, created_at: 3.days.ago)
      seller3 = create(:event, organization: org, organizer_profile: profile, status: :draft, doors_open_at: nil, created_at: 3.days.ago)
      pass_type3 = create(:ticket_type, event: seller3, quantity_available: 10, price_cents: 0)
      link3 = pass_type3.ticket_type_included_events.create!(included_event: night3, position: 0)
      order3 = create(:order, :completed, event: seller3, status: :refunded,
        subtotal_cents: 0, service_fee_cents: 0, discount_cents: 0, total_cents: 0)
      create(:order_item, order: order3, ticket_type: pass_type3, quantity: 1)
      pass_type3.update_columns(quantity_sold: 0, first_stock_reserved_at: nil)
      night3.update_columns(first_stock_reserved_at: nil)

      expect(pass_type3.destroy).to be(false)
      expect(TicketTypeIncludedEvent.exists?(link3.id)).to be(true)
      expect(night3.reload.first_stock_reserved_at).to be_nil
    end

    it "refuses stale link.destroy when a concurrent reservation commits on the pass type" do
      night = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil)
      seller = create(:event, :published, organization: org, organizer_profile: profile, doors_open_at: nil)
      pass_type = create(:ticket_type, event: seller, quantity_available: 10, price_cents: 0)
      link = pass_type.ticket_type_included_events.create!(included_event: night, position: 0)
      stale_link = TicketTypeIncludedEvent.includes(:ticket_type).find(link.id)
      expect(stale_link.ticket_type.quantity_sold).to eq(0)

      ready = Queue.new
      release = Queue.new
      holder_pid_q = Queue.new
      waiter_pid_q = Queue.new

      sale_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          Event.transaction do
            holder_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
            Passes::Locking.lock_events!([seller, night])
            ready << true
            Timeout.timeout(8) { release.pop }
            TicketType.where(id: pass_type.id).update_all(quantity_sold: 1)
          end
        end
      end
      holder_pid = Timeout.timeout(6) { holder_pid_q.pop }
      Timeout.timeout(6) { ready.pop }

      destroy_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          waiter_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          stale_link.destroy
        end
      end
      waiter_pid = Timeout.timeout(6) { waiter_pid_q.pop }
      wait_until_blocked_by(holder_pid, waiter_pid)
      release << true

      Timeout.timeout(8) { sale_thread.value }
      expect(Timeout.timeout(8) { destroy_thread.value }).to be(false)
      expect(TicketTypeIncludedEvent.exists?(link.id)).to be(true)
    ensure
      release << true if release
      sale_thread&.join(8)
      destroy_thread&.join(8)
    end
  end

  describe "Defect (3): Sales suspension, policy hold, cancellation and postponement vs bearer seat holds" do
    {
      organizer_suspension: ->(event, _actor, _admin) {
        event.with_lock do
          event.update!(organizer_sales_suspended_at: Time.current, organizer_sales_suspension_reason: "Safety")
        end
      },
      policy_hold: ->(event, _actor, admin) {
        EventPolicyHold.place!(event: event, actor: admin, scope: "sales", reason: "Policy review")
      },
      postponement: ->(event, actor, _admin) {
        EventLifecycle.call(event: event, action: :postpone, actor: actor, reason: "Weather")
      },
      cancellation: ->(event, actor, _admin) {
        EventLifecycle.call(event: event, action: :cancel, actor: actor, reason: "Venue issue")
      }
    }.each do |label, close_sales|
      it "blocks a concurrent bearer hold when #{label} wins the event lock first, and prevents new holds after #{label}" do
        ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
        admin = create(:user, :admin)
        seat_one, seat_two = ctx[:event_seats]
        # Pre-load event BEFORE sales close (simulates in-flight request that passed pre-lock sales_open?).
        stale_event = Event.find(ctx[:event].id)
        expect(stale_event).to be_sales_open

        ready = Queue.new
        release = Queue.new
        holder_pid_q = Queue.new
        waiter_pid_q = Queue.new

        close_thread = Thread.new do
          ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
            Event.transaction do
              holder_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
              Event.lock("FOR UPDATE").find(ctx[:event].id)
              ready << true
              Timeout.timeout(8) { release.pop }
              close_sales.call(Event.find(ctx[:event].id), User.find(ctx[:user].id), User.find(admin.id))
            end
          end
        end
        holder_pid = Timeout.timeout(6) { holder_pid_q.pop }
        Timeout.timeout(6) { ready.pop }

        hold_thread = Thread.new do
          ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
            waiter_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
            with_checkout_lock_timeout(3000) do
              Seating::HoldAllocator.call(event: stale_event, event_seat_ids: [seat_one.id], accessibility_attested: false)
            rescue Seating::HoldAllocator::HoldError => e
              e
            end
          end
        end
        waiter_pid = Timeout.timeout(6) { waiter_pid_q.pop }
        wait_until_blocked_by(holder_pid, waiter_pid)
        release << true

        Timeout.timeout(8) { close_thread.value }
        outcome = Timeout.timeout(8) { hold_thread.value }

        expect(outcome).to be_a(Seating::HoldAllocator::HoldError)
        expect(outcome.message).to match(/not currently on sale/i)
        expect(ctx[:config].seat_hold_sessions).not_to exist
        expect(ctx[:event].reload.first_stock_reserved_at).to be_nil

        # Subsequent hold on already-closed event is also refused.
        expect {
          Seating::HoldAllocator.call(event: ctx[:event].reload, event_seat_ids: [seat_two.id], accessibility_attested: false)
        }.to raise_error(Seating::HoldAllocator::HoldError, /not currently on sale/i)
        expect(ctx[:config].seat_hold_sessions).not_to exist
      ensure
        release << true if release
        close_thread&.join(8)
        hold_thread&.join(8)
      end
    end

    it "serializes organizer suspension after a bearer hold that won the event lock first, then blocks new holds" do
      ctx = setup_seated_event(seats: 2, max_capacity: 2, price_cents: 0)
      seat_one, seat_two = ctx[:event_seats]
      hold_locked = Queue.new
      hold_continue = Queue.new
      hold_pid_q = Queue.new
      suspend_pid_q = Queue.new

      allow(Seating::Audit).to receive(:record!).and_wrap_original do |orig, **kwargs|
        if kwargs[:action] == "seat_hold.created"
          hold_locked << true
          Timeout.timeout(8) { hold_continue.pop }
        end
        orig.call(**kwargs)
      end

      hold_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          hold_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          Seating::HoldAllocator.call(event: Event.find(ctx[:event].id), event_seat_ids: [seat_one.id], accessibility_attested: false)
        end
      end
      hold_pid = Timeout.timeout(6) { hold_pid_q.pop }
      Timeout.timeout(6) { hold_locked.pop }

      suspend_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          suspend_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          ev = Event.find(ctx[:event].id)
          ev.with_lock { ev.update!(organizer_sales_suspended_at: Time.current, organizer_sales_suspension_reason: "Pause") }
        end
      end
      suspend_pid = Timeout.timeout(6) { suspend_pid_q.pop }
      wait_until_blocked_by(hold_pid, suspend_pid)
      hold_continue << true

      first_hold = Timeout.timeout(8) { hold_thread.value }
      Timeout.timeout(8) { suspend_thread.value }

      expect(first_hold).to be_a(Seating::HoldAllocator::Result)
      expect(ctx[:event].reload).to be_sales_suspended
      expect {
        Seating::HoldAllocator.call(event: ctx[:event], event_seat_ids: [seat_two.id], accessibility_attested: false)
      }.to raise_error(Seating::HoldAllocator::HoldError, /not currently on sale/i)
      expect(ctx[:config].seat_hold_sessions.count).to eq(1)
    ensure
      hold_continue << true if hold_continue
      hold_thread&.join(8)
      suspend_thread&.join(8)
    end
  end

  describe "Defect (4): TicketTypeIncludedEvent vs Seating::ConfigurationActivator concurrency and malformed topology safety" do
    def setup_unseated_night_and_pass(max_capacity: 1)
      user = create(:user, :organizer)
      profile = create(:organizer_profile, user: user)
      org = profile.organization
      venue = create(:venue)
      night = create(:event, :published, organization: org, organizer_profile: profile, venue: venue,
        starts_at: 5.days.from_now, ends_at: 5.days.from_now + 4.hours, max_capacity: max_capacity)
      night_type = create(:ticket_type, event: night, quantity_available: max_capacity, price_cents: 0)
      pass_event = create(:event, :published, organization: org, organizer_profile: profile, venue: venue,
        starts_at: 4.days.from_now, ends_at: 6.days.from_now, max_capacity: 10)
      pass_type = create(:ticket_type, event: pass_event, quantity_available: 10, price_cents: 0)
      layout = create(:venue_layout, organization: org, venue: venue)
      zone = create(:seating_price_zone, venue_layout: layout, code: "MAIN")
      section = create(:seating_section, venue_layout: layout, name: "Floor", code: "FLR")
      row = create(:seating_row, seating_section: section, label: "A")
      create(:venue_seat, seating_row: row, seating_price_zone: zone, label: "1", position: 1)
      { user: user, org: org, profile: profile, venue: venue, night: night, night_type: night_type,
        pass_event: pass_event, pass_type: pass_type, layout: layout, zone: zone }
    end

    it "prevents ConfigurationActivator and direct TicketTypeIncludedEvent.create! from both succeeding on a one-seat night" do
      ctx = setup_unseated_night_and_pass(max_capacity: 1)
      activator_locked = Queue.new
      activator_continue = Queue.new
      activator_pid_q = Queue.new
      link_pid_q = Queue.new

      allow_any_instance_of(Seating::ConfigurationActivator).to receive(:create_event_seats!).and_wrap_original do |orig, config|
        activator_locked << true
        Timeout.timeout(8) { activator_continue.pop }
        orig.call(config)
      end

      activator_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          activator_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          Seating::ConfigurationActivator.call(
            event: Event.find(ctx[:night].id),
            venue_layout: VenueLayout.find(ctx[:layout].id),
            zone_ticket_types: { ctx[:zone].id => ctx[:night_type].id },
            actor: User.find(ctx[:user].id)
          )
        end
      end
      activator_pid = Timeout.timeout(6) { activator_pid_q.pop }
      Timeout.timeout(6) { activator_locked.pop }

      # Direct inclusion races while ConfigurationActivator holds night FOR NO KEY UPDATE.
      stale_pass_type = TicketType.find(ctx[:pass_type].id)
      stale_night = Event.find(ctx[:night].id)
      link_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          link_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          TicketTypeIncludedEvent.create!(ticket_type: stale_pass_type, included_event: stale_night, position: 0)
        rescue ActiveRecord::RecordInvalid => e
          e
        end
      end
      link_pid = Timeout.timeout(6) { link_pid_q.pop }
      wait_until_blocked_by(activator_pid, link_pid)
      activator_continue << true

      config = Timeout.timeout(8) { activator_thread.value }
      link_outcome = Timeout.timeout(8) { link_thread.value }

      expect(config).to be_status_active
      expect(link_outcome).to be_a(ActiveRecord::RecordInvalid)
      expect(link_outcome.message).to match(/cannot use assigned seating when included in a multi-night pass/i)
      expect(TicketTypeIncludedEvent.where(included_event_id: ctx[:night].id)).not_to exist
    ensure
      activator_continue << true if activator_continue
      activator_thread&.join(8)
      link_thread&.join(8)
    end

    it "prevents ConfigurationActivator from activating seating when direct inclusion wins the night lock first" do
      ctx = setup_unseated_night_and_pass(max_capacity: 1)
      ready = Queue.new
      release = Queue.new
      holder_pid_q = Queue.new
      waiter_pid_q = Queue.new

      link_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          Event.transaction do
            holder_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
            TicketTypeIncludedEvent.create!(
              ticket_type: TicketType.find(ctx[:pass_type].id),
              included_event: Event.find(ctx[:night].id),
              position: 0
            )
            ready << true
            Timeout.timeout(8) { release.pop }
          end
        end
      end
      holder_pid = Timeout.timeout(6) { holder_pid_q.pop }
      Timeout.timeout(6) { ready.pop }

      activator_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          waiter_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          Seating::ConfigurationActivator.call(
            event: Event.find(ctx[:night].id),
            venue_layout: VenueLayout.find(ctx[:layout].id),
            zone_ticket_types: { ctx[:zone].id => ctx[:night_type].id },
            actor: User.find(ctx[:user].id)
          )
        rescue Seating::ConfigurationActivator::ConfigurationError => e
          e
        end
      end
      waiter_pid = Timeout.timeout(6) { waiter_pid_q.pop }
      wait_until_blocked_by(holder_pid, waiter_pid)
      release << true

      Timeout.timeout(8) { link_thread.value }
      outcome = Timeout.timeout(8) { activator_thread.value }

      expect(outcome).to be_a(Seating::ConfigurationActivator::ConfigurationError)
      expect(outcome.message).to match(/included in a multi-night pass/i)
      expect(EventSeatingConfiguration.where(event_id: ctx[:night].id)).not_to exist
    ensure
      release << true if release
      link_thread&.join(8)
      activator_thread&.join(8)
    end

    it "keeps capacity safe at 1 if malformed preexisting seating + pass topology exists on a one-seat night" do
      ctx = setup_unseated_night_and_pass(max_capacity: 1)
      config = Seating::ConfigurationActivator.call(
        event: ctx[:night], venue_layout: ctx[:layout],
        zone_ticket_types: { ctx[:zone].id => ctx[:night_type].id }, actor: ctx[:user]
      )
      seat = config.event_seats.sole

      # Inject malformed preexisting topology bypassing model validations (simulating pre-fix data).
      TicketTypeIncludedEvent.insert!({
        ticket_type_id: ctx[:pass_type].id, included_event_id: ctx[:night].id,
        position: 0, created_at: Time.current, updated_at: Time.current
      })
      ctx[:pass_type].update_columns(is_pass: true)

      pass_locked = Queue.new
      pass_continue = Queue.new
      pass_pid_q = Queue.new
      hold_pid_q = Queue.new

      allow(EventCapacity).to receive(:committed_for_events).and_wrap_original do |orig, events, **kwargs|
        pass_locked << true
        Timeout.timeout(8) { pass_continue.pop }
        orig.call(events, **kwargs)
      end

      pass_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          pass_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          Commerce::OrderCreator.call(
            event: Event.find(ctx[:pass_event].id),
            line_items: [{ ticket_type_id: ctx[:pass_type].id, quantity: 1 }],
            buyer_email: "pass-buyer@example.invalid",
            buyer_name: "Pass Buyer",
            payment_required: false
          )
        rescue Commerce::OrderCreator::CheckoutError => e
          e
        end
      end
      pass_pid = Timeout.timeout(6) { pass_pid_q.pop }
      Timeout.timeout(6) { pass_locked.pop }

      hold_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          hold_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          with_checkout_lock_timeout(3000) do
            Seating::HoldAllocator.call(
              event: Event.find(ctx[:night].id),
              event_seat_ids: [seat.id],
              accessibility_attested: false
            )
          rescue Seating::HoldAllocator::HoldError => e
            e
          end
        end
      end
      hold_pid = Timeout.timeout(6) { hold_pid_q.pop }
      wait_until_blocked_by(pass_pid, hold_pid)
      pass_continue << true

      pass_outcome = Timeout.timeout(8) { pass_thread.value }
      hold_outcome = Timeout.timeout(8) { hold_thread.value }

      expect(pass_outcome).to be_a(Commerce::OrderCreator::Result)
      expect(hold_outcome).to be_a(Seating::HoldAllocator::HoldError)
      expect(EventCapacity.committed_for(ctx[:night].reload)).to eq(1)
    ensure
      pass_continue << true if pass_continue
      pass_thread&.join(8)
      hold_thread&.join(8)
    end

    it "rejects reparenting a pass onto a seated or included event and preserves nested pass guards" do
      ctx = setup_unseated_night_and_pass(max_capacity: 2)
      other_night = create(:event, :published, organization: ctx[:org], organizer_profile: ctx[:profile], venue: ctx[:venue],
        starts_at: 7.days.from_now, ends_at: 7.days.from_now + 3.hours, max_capacity: 2)
      ctx[:pass_type].ticket_type_included_events.create!(included_event: other_night, position: 0)
      Seating::ConfigurationActivator.call(
        event: ctx[:night], venue_layout: ctx[:layout],
        zone_ticket_types: { ctx[:zone].id => ctx[:night_type].id }, actor: ctx[:user]
      )

      expect(ctx[:pass_type].reload.update(event: ctx[:night])).to be(false)
      expect(ctx[:pass_type].errors[:event].join).to match(/assigned seating/i)
      expect(ctx[:pass_type].reload.event_id).to eq(ctx[:pass_event].id)

      expect(ctx[:pass_type].update(event: other_night)).to be(false)
      expect(ctx[:pass_type].reload.event_id).to eq(ctx[:pass_event].id)

      expect(ctx[:night_type].reload.update(event: ctx[:pass_event])).to be(false)
      expect(ctx[:night_type].errors[:event].join).to match(/assigned seats/i)
    end

    it "prevents concurrent nested pass creation across two connections" do
      ctx = setup_unseated_night_and_pass(max_capacity: 2)
      third_event = create(:event, :published, organization: ctx[:org], organizer_profile: ctx[:profile], venue: ctx[:venue],
        starts_at: 8.days.from_now, ends_at: 8.days.from_now + 3.hours, max_capacity: 2)

      ready = Queue.new
      release = Queue.new
      holder_pid_q = Queue.new
      waiter_pid_q = Queue.new

      # Thread 1 creates pass_event -> night and holds night lock before commit.
      first_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          Event.transaction do
            holder_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
            TicketTypeIncludedEvent.create!(
              ticket_type: TicketType.find(ctx[:pass_type].id),
              included_event: Event.find(ctx[:night].id),
              position: 0
            )
            ready << true
            Timeout.timeout(8) { release.pop }
          end
        end
      end
      holder_pid = Timeout.timeout(6) { holder_pid_q.pop }
      Timeout.timeout(6) { ready.pop }

      # Thread 2 concurrently tries night -> third_event using stale loaded models.
      stale_night_type = TicketType.find(ctx[:night_type].id)
      stale_third = Event.find(third_event.id)
      second_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          waiter_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          TicketTypeIncludedEvent.create!(ticket_type: stale_night_type, included_event: stale_third, position: 0)
        rescue ActiveRecord::RecordInvalid => e
          e
        end
      end
      waiter_pid = Timeout.timeout(6) { waiter_pid_q.pop }
      wait_until_blocked_by(holder_pid, waiter_pid)
      release << true

      Timeout.timeout(8) { first_thread.value }
      outcome = Timeout.timeout(8) { second_thread.value }

      expect(outcome).to be_a(ActiveRecord::RecordInvalid)
      expect(outcome.message).to match(/already included in another multi-night pass/i)
      expect(TicketTypeIncludedEvent.where(ticket_type_id: ctx[:night_type].id)).not_to exist
    ensure
      release << true if release
      first_thread&.join(8)
      second_thread&.join(8)
    end
  end
end
