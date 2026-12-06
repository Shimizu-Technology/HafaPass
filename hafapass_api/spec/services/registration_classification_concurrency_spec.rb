# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Registration classification lock ordering", webmock: true do
  self.use_transactional_tests = false

  before do
    clean_test_database!
    allow(LaunchCapabilities).to receive(:policy_allowlist).and_call_original
    allow(RegistrationClassification).to receive(:drained_at).and_return(1.hour.ago)
    allow(EmailService).to receive(:send_order_confirmation_async)
    @event = create(:event, :published, max_capacity: 2, doors_open_at: nil)
    @type = create(:ticket_type, :free, event: @event, quantity_available: 2)
    allow(LaunchCapabilities).to receive(:policy_allowlist)
      .with("HAFAPASS_ALLOWLIST_REGISTRATION_CLASSIFICATION").and_return([@event.organization_id])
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

  def reserve
    Commerce::OrderCreator.call(event: Event.find(@event.id),
      line_items: [{ ticket_type_id: @type.id, quantity: 2 }],
      buyer_email: "buyer@example.invalid", buyer_name: "Sample Buyer", payment_required: false).order
  end

  def while_blocking(operation, event: @event, lock_type: nil)
    pids = Queue.new
    worker = nil
    Event.transaction do
      Event.connection.execute("SET LOCAL lock_timeout = '2s'")
      event.lock!("FOR NO KEY UPDATE")
      lock_type&.lock!
      holder = Event.connection.select_value("SELECT pg_backend_pid()").to_i
      worker = Thread.new do
        Event.connection_pool.with_connection do |connection|
          connection.transaction do
            connection.execute("SET LOCAL lock_timeout = '8s'")
            pids << connection.select_value("SELECT pg_backend_pid()").to_i
            operation.call
          end
        end
      end
      waiter = Timeout.timeout(6) { pids.pop }
      expect(waiter).not_to eq(holder)
      Timeout.timeout(6) do
        until Event.connection.select_value("SELECT #{holder} = ANY(pg_blocking_pids(#{waiter}))")
          sleep 0.01
        end
      end
      yield
    end
    worker.value
  ensure
    worker&.join(9)
  end

  [
    [:event, { registration_only: true }, /after stock has been reserved/],
    [:type, { kind: "registration" }, /after stock has been reserved/],
    [:event, { max_capacity: 1 }, /sold and actively held/],
    [:type, { quantity_available: 1 }, /sold and actively held/]
  ].each do |record, attrs, refusal|
    it "rechecks the #{record} #{attrs.keys.first} edit after the first reservation commits" do
      if record == :type && attrs.key?(:kind)
        @event.update!(registration_only: true)
      end
      edit = -> {
        subject = record == :event ? Event.find(@event.id) : TicketType.find(@type.id)
        [subject.update(attrs), subject.errors.full_messages.join]
      }
      result = while_blocking(edit) { expect(reserve).to be_completed }

      expect(result.first).to be(false)
      expect(result.last).to match(refusal)
      expect(@event.reload.first_stock_reserved_at).to eq(@type.reload.first_stock_reserved_at)
      expect(@event.max_capacity).to eq(2)
      expect(@type.quantity_available).to eq(2)
    end
  end

  it "makes checkout respect capacity that a competing organizer edit lowered first" do
    checkout = -> do
      reserve
    rescue Commerce::OrderCreator::CheckoutError => error
      error.message
    end
    result = while_blocking(checkout) { @event.update!(max_capacity: 1) }

    expect(result).to match(/within event capacity/)
    expect(@event.reload.first_stock_reserved_at).to be_nil
    expect(@type.reload.first_stock_reserved_at).to be_nil
    expect(@type.quantity_sold).to eq(0)
  end

  it "reads the locked doors-open value when classification proposes no doors-open change" do
    stale = Event.find(@event.id)
    operation = -> { stale.update(registration_only: true) }

    expect(while_blocking(operation) { @event.update!(doors_open_at: @event.starts_at) }).to be(false)
    expect(stale.errors.full_messages.join).to include("Remove the doors-open time")
    expect(@event.reload).not_to be_registration_only
    expect(@event.update(registration_only: true, doors_open_at: nil)).to be(true)
  end

  it "rejects a doors-open edit after competing registration classification" do
    stale = Event.find(@event.id)
    operation = -> { stale.update(doors_open_at: stale.starts_at) }

    expect(while_blocking(operation) { @event.update!(registration_only: true) }).to be(false)
    expect(@event.reload.doors_open_at).to be_nil
  end

  [{ is_pass: true }, { admissions_per_night: 2 }, { door_allocation: 1 }, { offline_overflow_quantity: 1 }].each do |attrs|
    it "validates the locked #{attrs.keys.first} when setting the team-entry kind" do
      @event.update!(registration_only: true)
      stale = TicketType.find(@type.id)
      operation = -> { stale.update(kind: "registration") }

      result = while_blocking(operation) do
        if attrs.key?(:is_pass)
          # An outgoing writer could commit a pass flag on this event.
          @type.update_columns(attrs)
        else
          @type.update!(attrs)
        end
      end
      expect(result).to be(false)
      expect(@type.reload).not_to be_registration_kind
    end

    it "validates a proposed #{attrs.keys.first} against a newer team-entry kind" do
      @event.update!(registration_only: true)
      stale = TicketType.find(@type.id)
      operation = -> { stale.update(attrs) }

      expect(while_blocking(operation) { @type.update!(kind: "registration") }).to be(false)
      expect(@type.reload).to be_registration_kind
      expect(@type.update(name: "Updated team entry", quantity_available: 3)).to be(true)
    end
  end

  it "takes the new event in ID order before locking the type on an ordinary reparent" do
    later = create(:event, organizer_profile: @event.organizer_profile, doors_open_at: nil)
    @type.update!(event: later)
    stale = TicketType.find(@type.id)

    result = while_blocking(-> { stale.update(event: @event) }, event: later) do
      # A waiter that takes the type first would block this second lock.
      TicketType.lock.find(@type.id)
      # The waiter has already locked the lower-ID destination event.
      expect {
        Event.transaction(requires_new: true) { Event.lock("FOR NO KEY UPDATE NOWAIT").find(@event.id) }
      }.to raise_error(ActiveRecord::LockWaitTimeout)
    end
    expect(result).to be(true)
    expect(@type.reload.event_id).to eq(@event.id)
  end

  it "refuses a stale reparent when the locked type is no longer under its observed parent" do
    destination, other = create_list(:event, 2, organizer_profile: @event.organizer_profile, doors_open_at: nil)
    stale = TicketType.find(@type.id)

    result = while_blocking(-> { stale.update(event: destination) }) { @type.update!(event: other) }

    expect(result).to be(false)
    expect(stale.errors.full_messages.join).to include("changed. Refresh")
    expect(@type.reload.event_id).to eq(other.id)
  end

  it "refuses reparenting when a competing edit made the locked type a pass" do
    classified = create(:event, organizer_profile: @event.organizer_profile, doors_open_at: nil, registration_only: true)
    allow(RegistrationClassification).to receive(:enabled?).and_return(false)
    stale = TicketType.find(@type.id)

    result = while_blocking(-> { stale.update(event: classified) }) { @type.update!(is_pass: true) }

    expect(result).to be(false)
    expect(stale.errors.full_messages.join).to include("Registration events cannot be part of a multi-night pass")
    expect(@type.reload).to have_attributes(event_id: @event.id, is_pass: true)
  end

  it "checks a bearer hold against capacity just reserved on a different ticket type" do
    @event.update!(venue: create(:venue))
    configuration = create(:event_seating_configuration, event: @event)
    seat = create(:event_seat, event_seating_configuration: configuration)
    hold = -> do
      Seating::HoldAllocator.call(event: Event.find(@event.id), event_seat_ids: [seat.id], accessibility_attested: false)
    rescue Seating::HoldAllocator::HoldError => error
      error.message
    end

    expect(while_blocking(hold, lock_type: @type) { expect(reserve).to be_completed }).to match(/no longer available/)
    expect(configuration.seat_hold_sessions).not_to exist
    expect(seat.ticket_type.reload.first_stock_reserved_at).to be_nil
  end
end
