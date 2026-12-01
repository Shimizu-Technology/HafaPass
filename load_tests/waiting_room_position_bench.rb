# frozen_string_literal: true

# Local PostgreSQL benchmark for CheckoutWaitingRooms::Queue deep-queue frontiers,
# poll latency, heartbeat HOT-update preservation, issuer pass time with an
# abandoned head block, and RetireStaleWaitingRoomEntriesJob sweep time.
#
# Usage (against a throwaway local database whose name contains 'bench'/'load'
# or ends with '_test'):
#
#   createdb -h localhost -U postgres hafapass_waiting_room_bench_test
#   cd hafapass_api
#   DATABASE_URL=postgres://postgres@localhost:5432/hafapass_waiting_room_bench_test \
#     RAILS_ENV=test bundle exec rails db:schema:load
#   DATABASE_URL=postgres://postgres@localhost:5432/hafapass_waiting_room_bench_test \
#     RAILS_ENV=test bundle exec rails runner ../load_tests/waiting_room_position_bench.rb
#   dropdb -h localhost -U postgres hafapass_waiting_room_bench_test
#
# Optional environment knobs:
#   QUEUE_SIZE=20000          # Total waiting entries per scenario (default: 20,000)
#   ABANDONED_HEAD=5000       # Abandoned entries at the head in scenario 2 (default: 5,000)
#   FRONTIER_ITERATIONS=20    # Iterations for compute_position_frontiers (default: 20)
#   POLL_SAMPLES=200          # Poll samples per bucket (default: 200)
#   HEARTBEAT_UPDATES=2000    # Heartbeat UPDATEs to verify PG HOT updates (default: 2,000)

require "benchmark"
require "digest"
require "json"

database = ActiveRecord::Base.connection_db_config
host = database.configuration_hash[:host].to_s
unless %w[localhost 127.0.0.1].include?(host) && database.database.to_s.match?(/bench|load|_test\z/) && !Rails.env.production?
  abort "Refusing to benchmark: use a local non-production database whose name contains 'bench', 'load', or ends in '_test' (got #{database.database}@#{host})"
end

queue_size = Integer(ENV.fetch("QUEUE_SIZE", "20000"), 10)
abandoned_head = [Integer(ENV.fetch("ABANDONED_HEAD", "5000"), 10), queue_size].min
frontier_iterations = Integer(ENV.fetch("FRONTIER_ITERATIONS", "20"), 10)
poll_samples = Integer(ENV.fetch("POLL_SAMPLES", "200"), 10)
heartbeat_updates = Integer(ENV.fetch("HEARTBEAT_UPDATES", "2000"), 10)

conn = ActiveRecord::Base.connection

def percentile(sorted, p)
  return 0.0 if sorted.empty?

  idx = ((sorted.length - 1) * p).round
  sorted[idx].round(3)
end

def summarize_ms(samples)
  sorted = samples.sort
  {
    count: sorted.length,
    min_ms: sorted.first&.round(3) || 0.0,
    median_ms: percentile(sorted, 0.50),
    p95_ms: percentile(sorted, 0.95),
    max_ms: sorted.last&.round(3) || 0.0
  }
end

def seed_room_entries!(conn:, room:, total:, abandoned_head: 0, now: Time.current)
  conn.execute(<<~SQL.squish)
    DELETE FROM checkout_waiting_room_entries WHERE checkout_waiting_room_id = #{conn.quote(room.id)}
  SQL

  stale_ts = now - (CheckoutWaitingRooms::Queue.return_grace + 5.minutes)
  fresh_ts = now - 5.seconds

  conn.execute(<<~SQL.squish)
    INSERT INTO checkout_waiting_room_entries
      (checkout_waiting_room_id, generation, visitor_digest, ip_digest, last_seen_at, created_at, updated_at)
    SELECT
      #{conn.quote(room.id)},
      #{conn.quote(room.generation)},
      md5('bench-visitor-a-' || room_seq::text) || md5('bench-visitor-b-' || room_seq::text),
      md5('bench-ip-a-' || (room_seq % 500)::text) || md5('bench-ip-b-' || (room_seq % 500)::text),
      CASE WHEN room_seq <= #{conn.quote(abandoned_head)} THEN #{conn.quote(stale_ts)}::timestamp ELSE #{conn.quote(fresh_ts)}::timestamp END,
      CASE WHEN room_seq <= #{conn.quote(abandoned_head)} THEN #{conn.quote(stale_ts)}::timestamp ELSE #{conn.quote(fresh_ts)}::timestamp END,
      #{conn.quote(now)}::timestamp
    FROM generate_series(1, #{conn.quote(total)}) AS room_seq
  SQL
end

def pg_table_hot_stats(conn)
  conn.execute("SELECT pg_stat_force_next_flush()")
  conn.execute("SELECT pg_stat_clear_snapshot()")
  row = conn.select_one(<<~SQL.squish)
    SELECT COALESCE(n_tup_upd, 0) AS upd,
           COALESCE(n_tup_hot_upd, 0) AS hot_upd
    FROM pg_stat_user_tables
    WHERE relname = 'checkout_waiting_room_entries'
  SQL
  [row["upd"].to_i, row["hot_upd"].to_i]
end

# Create a self-contained throwaway event and waiting room.
suffix = SecureRandom.hex(4)
owner = User.create!(clerk_id: "wr_bench_#{suffix}", email: "wr-bench-#{suffix}@example.invalid",
  first_name: "Bench", last_name: "Owner", role: :organizer)
org = Organization.create!(name: "WR Bench Org #{suffix}", timezone: "Pacific/Guam", currency: "usd", status: :active)
profile = OrganizerProfile.create!(user: owner, organization: org, business_name: "WR Bench #{suffix}",
  business_description: "Waiting room local benchmark")
start_time = 7.days.from_now.change(hour: 19)
event = Event.create!(
  organizer_profile: profile,
  organization: org,
  title: "[BENCH] Waiting Room #{suffix}",
  description: "Local waiting room benchmark",
  short_description: "bench",
  venue_name: "Bench Venue",
  venue_address: "1 Bench Rd",
  venue_city: "Hagatna",
  timezone: "Pacific/Guam",
  status: :published,
  published_at: Time.current,
  category: :sports,
  age_restriction: :all_ages,
  max_capacity: 50_000,
  starts_at: start_time,
  ends_at: start_time + 4.hours,
  doors_open_at: start_time - 30.minutes,
  checkout_waiting_room_enabled: true
)
TicketType.create!(event: event, name: "Bench GA", description: "bench", price_cents: 0,
  quantity_available: 50_000, max_per_order: 10)
room = CheckoutWaitingRoom.create!(event: event, admissions_per_second: 3, next_admission_at: 1.hour.from_now)

begin
  # ---------------------------------------------------------------------------
  # Scenario 1: Deep active queue (20,000 waiting entries + 5,000 previously admitted)
  # ---------------------------------------------------------------------------
  seed_room_entries!(conn: conn, room: room, total: queue_size + 5_000, abandoned_head: 0)
  conn.execute(<<~SQL.squish)
    UPDATE checkout_waiting_room_entries
    SET admitted_at = NOW() - INTERVAL '2 minutes',
        expires_at = NOW() + INTERVAL '13 minutes'
    WHERE id IN (
      SELECT id FROM checkout_waiting_room_entries
      WHERE checkout_waiting_room_id = #{conn.quote(room.id)}
      ORDER BY id
      LIMIT 5000
    )
  SQL
  conn.execute("VACUUM ANALYZE checkout_waiting_room_entries")

  depths = CheckoutWaitingRooms::Queue.frontier_depths
  explain_sql = CheckoutWaitingRoomEntry.sanitize_sql_array([<<~SQL.squish, room.id, room.generation, depths.max, depths])
    EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
    WITH ranked AS (
      SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn
      FROM checkout_waiting_room_entries
      WHERE checkout_waiting_room_id = ?
        AND generation = ?
        AND admitted_at IS NULL
        AND retired_at IS NULL
      ORDER BY id
      LIMIT ?
    )
    SELECT rn, id
    FROM ranked
    WHERE rn IN (?)
    ORDER BY rn
  SQL
  explain_json = JSON.parse(conn.select_value(explain_sql)).first
  plan_text = explain_json.to_json
  frontier_uses_index_only_scan = plan_text.include?("Index Only Scan") && plan_text.include?("checkout_waiting_room_fifo")
  frontier_shared_hit_blocks = explain_json.dig("Plan", "Shared Hit Blocks").to_i
  frontier_exec_ms = explain_json["Execution Time"].to_f.round(3)

  frontier_samples = frontier_iterations.times.map do
    CheckoutWaitingRoomEntry.uncached do
      Benchmark.realtime { CheckoutWaitingRooms::Queue.compute_position_frontiers(room) } * 1_000.0
    end
  end
  frontiers = CheckoutWaitingRooms::Queue.compute_position_frontiers(room)
  room.update!(CheckoutWaitingRooms::Queue.frontier_attributes(room))

  # Sample poll latency across head (<= 1,000) and deep (> 1,000) entries.
  all_ids = room.current_entries.waiting.order(:id).pluck(:id)
  head_ids = all_ids.first(1_000).sample([poll_samples, 1_000].min)
  deep_ids = all_ids.drop(1_000).sample([poll_samples, [all_ids.length - 1_000, 0].max].min)

  # Map visitor_id by looking up via Queue#position_info directly (same code path as GET status).
  queue_probe = CheckoutWaitingRooms::Queue.new(event: event, visitor_id: "a" * 64, ip_digest: "bench-ip")
  now = Time.current

  head_entries = CheckoutWaitingRoomEntry.where(id: head_ids).to_a
  deep_entries = CheckoutWaitingRoomEntry.where(id: deep_ids).to_a

  head_sql_counts = []
  head_poll_ms = head_entries.map do |entry|
    sql_count = 0
    counter = ->(*_args) { sql_count += 1 }
    elapsed = nil
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      elapsed = Benchmark.realtime { queue_probe.send(:position_info, room, entry, now) } * 1_000.0
    end
    head_sql_counts << sql_count
    elapsed
  end

  deep_sql_counts = []
  deep_bands = Hash.new(0)
  deep_poll_ms = deep_entries.map do |entry|
    sql_count = 0
    counter = ->(*_args) { sql_count += 1 }
    band = nil
    elapsed = nil
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      elapsed = Benchmark.realtime do
        _pos, band = queue_probe.send(:position_info, room, entry, now)
      end * 1_000.0
    end
    deep_sql_counts << sql_count
    deep_bands[band ? "#{band[:min]}-#{band[:max] || 'plus'}" : "none"] += 1
    elapsed
  end

  # Verify HOT updates on heartbeat last_seen_at writes.
  heartbeat_ids = all_ids.sample([heartbeat_updates, all_ids.length].min)
  upd_before, hot_before = pg_table_hot_stats(conn)
  hb_ms = Benchmark.realtime do
    heartbeat_ids.each do |id|
      CheckoutWaitingRoomEntry.waiting.where(id: id).update_all(last_seen_at: Time.current)
    end
  end * 1_000.0
  upd_after, hot_after = pg_table_hot_stats(conn)
  upd_delta = upd_after - upd_before
  hot_delta = hot_after - hot_before
  hot_pct = upd_delta.positive? ? ((hot_delta.to_f / upd_delta) * 100.0).round(1) : 0.0

  # ---------------------------------------------------------------------------
  # Scenario 2A: Abandoned head block — issuer pass time
  # ---------------------------------------------------------------------------
  seed_room_entries!(conn: conn, room: room, total: queue_size, abandoned_head: abandoned_head)
  conn.execute("VACUUM ANALYZE checkout_waiting_room_entries")
  room.update!(next_admission_at: 1.second.ago, position_frontier_id: nil, position_frontiers: {})

  passes_to_drain = (abandoned_head.to_f / CheckoutWaitingRooms::Queue::STALE_RETIRE_SCAN_LIMIT).ceil + 2
  issuer_passes = passes_to_drain.times.map do |idx|
    room.update_columns(next_admission_at: 1.second.ago)
    admitted_ids = nil
    elapsed = Benchmark.realtime do
      admitted_ids = queue_probe.send(:issue_under_lock!, room.reload, event)
    end * 1_000.0
    {
      pass: idx + 1,
      elapsed_ms: elapsed.round(3),
      admitted_count: admitted_ids.length,
      waiting_remaining: room.current_entries.waiting.count
    }
  end

  # ---------------------------------------------------------------------------
  # Scenario 2B: Abandoned head block — RetireStaleWaitingRoomEntriesJob sweep time
  # ---------------------------------------------------------------------------
  seed_room_entries!(conn: conn, room: room, total: queue_size, abandoned_head: abandoned_head)
  conn.execute("VACUUM ANALYZE checkout_waiting_room_entries")
  room.update!(next_admission_at: 1.hour.from_now, position_frontier_id: nil, position_frontiers: {})

  sweep_retired = 0
  sweep_ms = Benchmark.realtime do
    sweep_retired = CheckoutWaitingRooms::Queue.sweep_stale_entries!(room)
  end * 1_000.0
  room.reload

  report = {
    environment: {
      database: database.database,
      postgres_version: conn.select_value("SHOW server_version"),
      queue_size: queue_size,
      abandoned_head: abandoned_head
    },
    scenario_1_deep_queue: {
      frontier_depths: depths,
      frontiers: frontiers,
      frontier_index_only_scan: frontier_uses_index_only_scan,
      frontier_shared_hit_blocks: frontier_shared_hit_blocks,
      frontier_explain_exec_ms: frontier_exec_ms,
      frontier_compute: summarize_ms(frontier_samples),
      head_position_info: summarize_ms(head_poll_ms).merge(avg_sql_queries: (head_sql_counts.sum.to_f / [head_sql_counts.size, 1].max).round(2)),
      deep_position_info: summarize_ms(deep_poll_ms).merge(
        avg_sql_queries: (deep_sql_counts.sum.to_f / [deep_sql_counts.size, 1].max).round(2),
        band_distribution: deep_bands
      ),
      heartbeat_hot_updates: {
        updates: upd_delta,
        hot_updates: hot_delta,
        hot_percent: hot_pct,
        total_ms: hb_ms.round(2)
      }
    },
    scenario_2a_issuer_with_abandoned_head: {
      passes: issuer_passes,
      abandoned_pass_median_ms: summarize_ms(issuer_passes.first((abandoned_head.to_f / CheckoutWaitingRooms::Queue::STALE_RETIRE_SCAN_LIMIT).ceil).pluck(:elapsed_ms))[:median_ms],
      steady_state_pass_ms: issuer_passes.last[:elapsed_ms]
    },
    scenario_2b_sweep_with_abandoned_head: {
      retired_count: sweep_retired,
      sweep_total_ms: sweep_ms.round(3),
      waiting_remaining: room.current_entries.waiting.count,
      position_frontier_id: room.position_frontier_id,
      position_frontiers: room.position_frontiers
    }
  }

  puts JSON.pretty_generate(report)
ensure
  conn.execute("DELETE FROM checkout_waiting_room_entries WHERE checkout_waiting_room_id = #{conn.quote(room.id)}") if room&.persisted?
  room&.destroy
  event&.ticket_types&.delete_all
  event&.destroy
  profile&.destroy
  org&.destroy
  owner&.destroy
end
