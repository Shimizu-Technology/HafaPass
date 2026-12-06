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

  def while_blocking(operation)
    pids = Queue.new
    worker = nil
    Event.transaction do
      @event.lock!("FOR NO KEY UPDATE")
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
end
