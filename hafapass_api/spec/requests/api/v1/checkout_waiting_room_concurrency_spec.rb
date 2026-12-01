# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Waiting room admission concurrency", :non_transactional, type: :request do
  self.use_transactional_tests = false

  let(:event) { create(:event, :published, checkout_waiting_room_enabled: true, max_capacity: 2) }
  let(:room) { CheckoutWaitingRoom.create!(event: event, admissions_per_second: 1, next_admission_at: 1.hour.from_now) }

  before { clean_test_data }
  after { clean_test_data }

  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 2) }

  before { type }

  it "deduplicates a herd of joins and caps concurrent entries from the same network" do
    room
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_LIVE_ENTRIES_PER_IP").and_return("2")
    results = concurrently(4) do |index|
      queue(index.even? ? "a" : "b").status(join: true)
    end
    expect(results).to all(include(status: "waiting"))
    expect(room.current_entries.count).to eq(2)
    expect { queue("c").status(join: true) }.to raise_error(CheckoutWaitingRooms::Queue::NetworkLimit)

    room.update!(next_admission_at: 1.second.ago)
    concurrently(2) { |index| queue(index.zero? ? "a" : "b").status }
    entries = room.current_entries.order(:id).to_a
    expect(entries.first.admitted_at).to be_present
    expect(entries.last.admitted_at).to be_nil
  end

  it "joins while an issuer holds the room and while a different network join is uncommitted" do
    room.update!(next_admission_at: 1.second.ago)
    while_holding_transaction(-> {
      CheckoutWaitingRoom.lock("FOR NO KEY UPDATE").find(room.id)
    }) do
      expect(queue("a").status(join: true)).to include(status: "waiting")
    end

    room.update!(next_admission_at: 1.hour.from_now)
    while_holding_transaction(-> {
      queue("b").status(join: true)
    }) do
      expect(queue("c", network: "other").status(join: true)).to include(status: "waiting")
    end
    expect(room.current_entries.count).to eq(3)
  end

  it "bounds same-network join lock contention and returns a retryable 503" do
    room
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS").and_return("30")
    request_ip = "203.0.113.25"
    while_holding_transaction(-> {
      queue("a", network: Commerce::CheckoutIpDigest.call(request_ip)).status(join: true)
    }) do
      post "/api/v1/events/#{event.slug}/waiting_room",
        headers: { "X-Waiting-Room-Id" => "b" * 64, "CF-Connecting-IP" => request_ip }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "checkout_busy")
      expect(response.headers["Retry-After"]).to eq("1")
    end
  end

  it "serializes consumption on the admission entry without any event lock" do
    room.update!(next_admission_at: nil)
    token = queue("a").status(join: true).fetch(:admission_token)
    checked = Queue.new
    contender = nil
    while_holding_transaction(-> {
      entry = CheckoutWaitingRooms::Admission.check!(event: event, token: token, consume: true)
      entry.update!(consumed_at: Time.current)
    }) do
      contender = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do
          CheckoutWaitingRoomEntry.transaction do
            visible = CheckoutWaitingRooms::Admission.available_entry(room, token).present?
            checked << [ApplicationRecord.connection.select_value("SELECT pg_backend_pid()"), visible]
            CheckoutWaitingRooms::Admission.check!(event: event, token: token, consume: true)
          end
        rescue CheckoutWaitingRooms::Admission::Required
          :refused
        end
      end
      pid, visible = Timeout.timeout(5) { checked.pop }
      expect(visible).to be(true)
      Timeout.timeout(5) do
        loop do
          expect(contender).to be_alive
          break if ApplicationRecord.connection.select_value("SELECT cardinality(pg_blocking_pids(#{Integer(pid)}))").positive?

          Thread.pass
        end
      end
    end
    expect(Timeout.timeout(5) { contender.value }).to eq(:refused)
  end

  it "keeps the token usable when event lock contention returns checkout_busy" do
    room.update!(next_admission_at: nil)
    token = queue("a").status(join: true).fetch(:admission_token)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS").and_return("30")
    while_holding_transaction(-> {
      Event.lock("FOR NO KEY UPDATE").find(event.id)
    }) do
      expect(submit(0, token)).to eq([503, "checkout_busy"])
      expect(room.current_entries.sole).to be_available_admission
    end
    expect(submit(0, token)).to eq([201, nil])
    expect(room.current_entries.sole.order_id).to eq(event.orders.sole.id)
  end

  it "admits a qualified checkout alongside concurrent unadmitted posts" do
    room.update!(next_admission_at: nil)
    token = queue("a").status(join: true).fetch(:admission_token)
    outcomes = concurrently(4) do |index|
      if index.zero?
        [submit(0, token)]
      else
        8.times.map { |offset| submit(index * 8 + offset, nil) }
      end
    end
    expect(outcomes.flatten(1).tally).to eq([201, nil] => 1, [409, "waiting_room_required"] => 24)
    expect(CheckoutAttempt.count).to eq(1)
  end

  it "skips a locked returning entry during stale retirement without blocking or retiring it" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS").and_return("120")
    room
    returning_entry = room.current_entries.create!(
      visitor_digest: Digest::SHA256.hexdigest("a" * 64),
      ip_digest: "net-1",
      last_seen_at: 130.seconds.ago
    )
    abandoned_entry = room.current_entries.create!(
      visitor_digest: Digest::SHA256.hexdigest("b" * 64),
      ip_digest: "net-2",
      last_seen_at: 130.seconds.ago
    )

    while_holding_transaction(-> {
      locked = CheckoutWaitingRoomEntry.lock("FOR NO KEY UPDATE").find(returning_entry.id)
      locked.update!(last_seen_at: Time.current)
    }) do
      retired = CheckoutWaitingRooms::Queue.sweep_stale_entries!(room)
      expect(retired).to eq(1)
      expect(abandoned_entry.reload.retired_at).to be_present
      expect(returning_entry.reload.retired_at).to be_nil
    end
    expect(returning_entry.reload.retired_at).to be_nil
  end

  it "does not overwrite a retired entry when a returning buyer races with issuer retirement" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS").and_return("120")
    room
    original_seen_at = 90.seconds.ago.change(usec: 0)
    entry = room.current_entries.create!(
      visitor_digest: Digest::SHA256.hexdigest("a" * 64),
      ip_digest: "test-network",
      last_seen_at: original_seen_at
    )

    started = Queue.new
    contender = nil
    while_holding_transaction(-> {
      locked = CheckoutWaitingRoomEntry.lock("FOR NO KEY UPDATE").find(entry.id)
      locked.update!(retired_at: Time.current)
    }) do
      contender = Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do
          started << ApplicationRecord.connection.select_value("SELECT pg_backend_pid()")
          queue("a").status
        end
      end
      pid = Timeout.timeout(5) { started.pop }
      Timeout.timeout(5) do
        loop do
          expect(contender).to be_alive
          break if ApplicationRecord.connection.select_value("SELECT cardinality(pg_blocking_pids(#{Integer(pid)}))").positive?

          Thread.pass
        end
      end
    end

    result = Timeout.timeout(5) { contender.value }
    expect(result).to include(status: "rejoin", place_lost: true)
    expect(entry.reload.retired_at).to be_present
    expect(entry.last_seen_at).to eq(original_seen_at)
  end

  def queue(visitor, network: "test-network")
    CheckoutWaitingRooms::Queue.new(event: event, visitor_id: visitor * 64, ip_digest: network)
  end

  def submit(index, token)
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.post "/api/v1/orders", params: {
      event_id: event.id, buyer_name: "Buyer", waiting_room_token: token, terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version], line_items: [{ ticket_type_id: type.id, quantity: 1 }],
      checkout_key: index.to_s(16).rjust(64, "0"), buyer_email: "buyer#{index}@example.invalid"
    }, as: :json
    [session.response.status, session.response.parsed_body["code"]]
  end

  def while_holding_transaction(action)
    ready = Queue.new
    release = Queue.new
    holder = Thread.new do
      ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do
        ApplicationRecord.transaction do
          action.call
          ready << true
          Timeout.timeout(10) { release.pop }
        end
      end
    end
    Timeout.timeout(5) { ready.pop }
    yield
  ensure
    release << true
    holder&.value
  end

  def concurrently(count)
    ready = Queue.new
    start = Queue.new
    threads = count.times.map do |index|
      Thread.new do
        ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do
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
    threads&.each do |thread|
      thread.kill if thread.alive?
      thread.join(5)
    end
  end

  def clean_test_data
    raise "Isolated test database required" unless Rails.env.test? && Order.connection_db_config.database.end_with?("_test")

    Order.connection.execute(<<~SQL)
      TRUNCATE TABLE users, organizer_profiles, events, checkout_attempts, site_settings,
        audit_logs, audit_write_failures, public_cache_generations RESTART IDENTITY CASCADE
    SQL
  end
end
