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
      elsif sql.match?(/FROM "events".*FOR NO KEY UPDATE/i)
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

  { free: 45, paid: 27, cash: 64, pass: 60 }.each do |kind, budget|
    it "bounds the #{kind} checkout critical section" do
      SiteSetting.instance.update!(payment_mode: "simulate")
      event = create(:event, :published, max_capacity: 200)
      type = create(:ticket_type, price_cents: %i[paid cash].include?(kind) ? 2_500 : 0, event: event, is_pass: kind == :pass)
      buyer = create(:user) if kind == :cash
      if kind == :pass
        2.times do |index|
          night = create(:event, :published, organization: event.organization, organizer_profile: event.organizer_profile,
            max_capacity: 200)
          TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: index)
        end
      end
      if kind == :paid
        allow(StripeService).to receive(:payment_enabled?).and_return(true)
        allow(StripeService).to receive(:create_payment_intent).and_return(double(id: "sim_pi_budget", client_secret: "sim_secret"))
      end

      result = nil
      statements = statements_under_event_lock do
        if kind == :cash
          result = Commerce::CashSaleCreator.call(event: event, user: buyer, idempotency_key: "cash-budget",
            parameters: { line_items: [{ ticket_type_id: type.id, quantity: 1 }] })
        else
          result = checkout(event, type)
        end
      end
      warn "#{kind}: #{statements.length} statements" if ENV["REPORT_CHECKOUT_SQL"] == "1"
      expect(result.order.status).to eq(kind == :paid ? "pending" : "completed")
      expect(statements.length).to be_between(1, budget), "#{kind}: #{statements.length} SQL statements under the event lock (budget #{budget})"
    end
  end
end
