# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Waiting room admission concurrency", :non_transactional, type: :request do
  self.use_transactional_tests = false

  let(:event) { create(:event, :published, checkout_waiting_room_enabled: true, max_capacity: 2) }
  let(:room) { CheckoutWaitingRoom.create!(event: event, admissions_per_second: 1, next_admission_at: 1.hour.from_now) }

  before { clean_test_data }
  after { clean_test_data }

  it "deduplicates concurrent joins and issues one token when two pollers race" do
    event_id = room.event_id
    results = concurrently(2) { CheckoutWaitingRooms::Queue.new(event: Event.find(event_id), visitor_id: "a" * 64).status(join: true) }
    expect(results).to all(include(status: "waiting", position: 1))
    expect(room.current_entries.count).to eq(1)

    CheckoutWaitingRooms::Queue.new(event: event, visitor_id: "b" * 64).status(join: true)
    room.update!(next_admission_at: 1.second.ago)
    concurrently(2) do |index|
      CheckoutWaitingRooms::Queue.new(event: Event.find(event_id), visitor_id: (index.zero? ? "a" : "b") * 64).status
    end

    entries = room.current_entries.order(:id).to_a
    expect(entries.first.admitted_at).to be_present
    expect(entries.last.admitted_at).to be_nil
    expect(room.reload.next_admission_at).to be > entries.first.admitted_at
  end

  it "uses a token only once even when two buyers submit distinct checkout keys concurrently" do
    room.update!(next_admission_at: nil)
    token = CheckoutWaitingRooms::Queue.new(event: event, visitor_id: "a" * 64).status(join: true).fetch(:admission_token)
    type = create(:ticket_type, :free, event: event, quantity_available: 2)
    payload = { event_id: event.id, buyer_name: "Buyer", waiting_room_token: token, terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version], line_items: [{ ticket_type_id: type.id, quantity: 1 }] }
    outcomes = concurrently(2) do |index|
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/orders", params: payload.merge(
        checkout_key: (index.zero? ? "a" : "b") * 64, buyer_email: "buyer#{index}@example.invalid"), as: :json
      [session.response.status, session.response.parsed_body["code"]]
    end

    expect(outcomes).to contain_exactly([201, nil], [409, "waiting_room_required"])
    order = event.orders.sole
    expect(room.current_entries.sole.order_id).to eq(order.id)
    expect(order.tickets.count).to eq(1)
    expect(type.reload.quantity_sold).to eq(1)
  end

  def concurrently(count)
    ready = Queue.new
    start = Queue.new
    threads = count.times.map do |index|
      Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          ready << true
          start.pop
          yield index
        end
      end
    end
    Timeout.timeout(15) do
      count.times { ready.pop }
      count.times { start << true }
      threads.map(&:value)
    end
  ensure
    threads&.each { |thread| thread.kill if thread.alive? }
  end

  def clean_test_data
    raise "Isolated test database required" unless Rails.env.test? && Order.connection_db_config.database.end_with?("_test")

    Order.connection.execute(<<~SQL)
      TRUNCATE TABLE users, organizer_profiles, events, checkout_attempts, site_settings,
        audit_logs, audit_write_failures, public_cache_generations RESTART IDENTITY CASCADE
    SQL
  end
end
