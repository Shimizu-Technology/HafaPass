# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Checkout event-lock statement budget", :non_transactional do
  self.use_transactional_tests = false

  before { clean_test_data }
  after { clean_test_data }
  def clean_test_data
    raise "Isolated test database required" unless ActiveRecord::Base.connection_db_config.database.end_with?("_test")

    Order.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, users, organizer_profiles, events, site_settings,
        checkout_attempts, public_cache_generations RESTART IDENTITY CASCADE
    SQL
  end

  def statements_under_event_lock
    statements = []
    recording = false
    callback = lambda do |*_, payload|
      sql = payload[:sql]
      if sql.match?(/\ACOMMIT/i)
        recording = false
      elsif recording && !payload[:cached] && payload[:name] != "SCHEMA"
        statements << sql
      elsif sql.match?(/FROM "events".*FOR (?:NO KEY )?UPDATE/i)
        recording = true
      end
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      yield
    end
    statements
  end

  def checkout(event, type)
    Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
      buyer_name: "Rush Buyer", buyer_email: "buyer@example.invalid",
      checkout_key_digest: "a" * 64, checkout_request_digest: "b" * 64,
      checkout_ip_digest: "c" * 64, enforce_buyer_limits: true)
  end

  # The box office reads and locks all eligible named holds in one query.
  # An actual draw also writes its ledger row, reads the draws in issuance
  # order, links the tickets to their allocation, and records an audit.
  { free: 45, paid: 27, cash: 65, cash_draw: 71, cash_admit_now: 91, pass: 60 }.each do |kind, budget|
    it "bounds the #{kind} checkout critical section" do
      SiteSetting.instance.update!(payment_mode: "simulate")
      event = create(:event, :published, max_capacity: 200,
        starts_at: kind == :cash_admit_now ? 1.hour.ago : 3.days.from_now,
        ends_at: kind == :cash_admit_now ? 4.hours.from_now : 3.days.from_now + 4.hours)
      type = create(:ticket_type, price_cents: %i[paid cash cash_draw cash_admit_now].include?(kind) ? 2_500 : 0, event: event, is_pass: kind == :pass)
      buyer = if %i[cash cash_draw cash_admit_now].include?(kind)
        staff = create(:user)
        create(:organization_membership, organization: event.organization, user: staff, role: :box_office)
        create(:event_staff_assignment, event: event, user: staff, role: :box_office)
        staff
      end
      if kind == :pass
        2.times do |index|
          night = create(:event, :published, organization: event.organization, organizer_profile: event.organizer_profile,
            max_capacity: 200)
          TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: index)
        end
      end
      if kind == :cash_draw
        InventoryAllocationManager.new(type.inventory_allocations.build)
          .save!(name: "Event counter", purpose: "box_office", quantity: 2)
      end
      if kind == :paid
        allow(StripeService).to receive(:payment_enabled?).and_return(true)
        allow(StripeService).to receive(:create_payment_intent).and_return(double(id: "sim_pi_budget", client_secret: "sim_secret"))
      end

      result = nil
      statements = statements_under_event_lock do
        if %i[cash cash_draw].include?(kind)
          result = Commerce::CashSaleCreator.call(event: event, user: buyer, idempotency_key: "cash-budget",
            parameters: { line_items: [{ ticket_type_id: type.id, quantity: 1 }] })
        elsif kind == :cash_admit_now
          result = Commerce::CashSaleCreator.call(event: event, user: buyer, idempotency_key: "cash-admit-budget",
            parameters: { line_items: [{ ticket_type_id: type.id, quantity: 1 }], admit_now: true, sales_location: "Door" })
        else
          result = checkout(event, type)
        end
      end
      warn "#{kind}: #{statements.length} statements" if ENV["REPORT_CHECKOUT_SQL"] == "1"
      expect(result.order.status).to eq(kind == :paid ? "pending" : "completed")
      expect(result.order.tickets.sole).to be_checked_in if kind == :cash_admit_now
      expect(statements.length).to be_between(1, budget), "#{kind}: #{statements.length} SQL statements under the event lock (budget #{budget})"
    end
  end
end
