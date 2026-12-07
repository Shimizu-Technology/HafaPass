# frozen_string_literal: true

require "rails_helper"

# Two-connection PostgreSQL concurrency spec for partner stats links (p1.15).
# Verifies the partial unique index and locking prefix serialize concurrent
# create, rotate and revoke with zero duplicate active links and immediate
# old-token invalidation.
RSpec.describe "Partner stats link concurrency", :non_transactional do
  self.use_transactional_tests = false

  after do
    db = ActiveRecord::Base.connection_db_config.configuration_hash[:database]
    raise "Refusing cleanup on #{db}" unless Rails.env.test? && db.to_s.match?(/\Ahafapass_[a-z0-9_]+_test\z/)

    # Disable FK triggers for this connection so we can delete in bulk without
    # ordering every single child table (audit_logs is never touched here).
    conn = ActiveRecord::Base.connection
    conn.execute("SET session_replication_role = 'replica'")
    begin
      PartnerStatsLink.delete_all
      Promoter.delete_all
      Event.delete_all
      OrganizerProfile.delete_all
      OrganizationMembership.delete_all
      Organization.delete_all
      User.delete_all
    ensure
      conn.execute("RESET session_replication_role")
    end
  end

  def run_concurrently(count, ready_timeout: 15)
    ready = Queue.new
    go = Queue.new
    results = Array.new(count)
    threads = count.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5s'")
          ready << [:ready, idx]
          signal = go.pop
          next unless signal == :go

          results[idx] = begin
            [:ok, yield(idx)]
          rescue StandardError => e
            [:error, e]
          ensure
            conn.execute("RESET lock_timeout")
          end
        end
      rescue StandardError => e
        ready << [:setup_error, idx, e]
      end
    end

    setup_errors = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ready_timeout
    count.times do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      item = remaining.positive? ? ready.pop(timeout: remaining) : nil
      if item.nil?
        setup_errors << RuntimeError.new("Timed out waiting for concurrent worker readiness")
        break
      end
      setup_errors << item[2] if item[0] == :setup_error
    end

    if setup_errors.any?
      count.times { go << :abort }
      threads.each { |t| t.join(5) }
      raise setup_errors.first
    end

    count.times { go << :go }
    threads.each { |t| t.join(15) }
    results
  end

  it "serializes concurrent create operations — only one active link" do
    promoter = create(:promoter)
    event = promoter.event
    user = create(:user)

    results = run_concurrently(2) do |_idx|
      PartnerStatsLink.transaction do
        existing = PartnerStatsLink.active.lock.find_by(promoter_id: promoter.id, event_id: event.id)
        next :already_exists if existing

        PartnerStatsLink.create!(
          promoter: promoter, event: event, created_by_user: user,
          expires_at: event.effective_ends_at + 90.days
        )
        :created
      end
    end

    statuses = results.map(&:last)
    expect(statuses.count(:created)).to eq(1), "Exactly one thread should create: #{statuses}"
    active_links = PartnerStatsLink.where(promoter_id: promoter.id, event_id: event.id, revoked_at: nil)
    expect(active_links.count).to eq(1)
  end

  it "serializes concurrent rotations — no duplicate active links" do
    promoter = create(:promoter)
    event = promoter.event
    user = create(:user)
    original = PartnerStatsLink.create!(promoter: promoter, event: event, created_by_user: user,
      expires_at: event.effective_ends_at + 90.days)
    original_token = original.raw_token

    results = run_concurrently(2) do |_idx|
      PartnerStatsLink.transaction do
        old = PartnerStatsLink.active.lock.find_by(promoter_id: promoter.id, event_id: event.id)
        old&.update!(revoked_at: Time.current, revoked_by_user: user)

        PartnerStatsLink.create!(
          promoter: promoter, event: event, created_by_user: user,
          expires_at: event.effective_ends_at + 90.days
        )
        :rotated
      end
    end

    statuses = results.map(&:last)
    expect(statuses.count(:rotated)).to be >= 1
    active_links = PartnerStatsLink.where(promoter_id: promoter.id, event_id: event.id, revoked_at: nil)
    expect(active_links.count).to eq(1), "Exactly one active link after concurrent rotation"

    found = PartnerStatsLink.find_by_raw_token(original_token)
    expect(found&.active?).to be false
  end

  it "serializes concurrent revoke — old token immediately invalid" do
    promoter = create(:promoter)
    event = promoter.event
    user = create(:user)
    link = PartnerStatsLink.create!(promoter: promoter, event: event, created_by_user: user,
      expires_at: event.effective_ends_at + 90.days)
    token = link.raw_token

    results = run_concurrently(2) do |_idx|
      PartnerStatsLink.transaction do
        row = PartnerStatsLink.active.lock.find_by(promoter_id: promoter.id, event_id: event.id)
        next :not_found unless row

        row.update!(revoked_at: Time.current, revoked_by_user: user)
        :revoked
      end
    end

    statuses = results.map(&:last)
    expect(statuses.count(:revoked)).to eq(1), "Only one thread should revoke: #{statuses}"
    expect(PartnerStatsLink.find_by_raw_token(token)&.active?).to be false
  end

  it "proves lock prefix blocks concurrent rotation via pg_blocking_pids" do
    promoter = create(:promoter)
    event = promoter.event
    organization = event.organizer_profile.organization
    user = create(:user)
    link = PartnerStatsLink.create!(promoter: promoter, event: event, created_by_user: user,
      expires_at: event.effective_ends_at + 90.days)
    original_token = link.raw_token

    c1_pid_q = Queue.new
    c2_pid_q = Queue.new
    c1_holding_main = Queue.new
    c1_holding_t2   = Queue.new
    c1_release       = Queue.new

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |_conn|
        c1_pid_q << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM organizations WHERE id = #{organization.id.to_i} FOR NO KEY UPDATE"
          )
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM events WHERE id = #{event.id.to_i} FOR NO KEY UPDATE"
          )
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM promoters WHERE id = #{promoter.id.to_i} FOR UPDATE"
          )
          c1_holding_main << :holding
          c1_holding_t2   << :holding
          c1_release.pop
          link.update_columns(revoked_at: Time.current)
          PartnerStatsLink.create!(
            promoter: promoter, event: event, created_by_user: user,
            expires_at: event.effective_ends_at + 90.days
          )
        end
      end
    rescue StandardError => e
      c1_holding_main << :error
      c1_holding_t2   << :error
      raise e
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |_conn|
        c2_pid_q << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
        c1_holding_t2.pop
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET lock_timeout = '10s'")
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM organizations WHERE id = #{organization.id.to_i} FOR NO KEY UPDATE"
          )
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM events WHERE id = #{event.id.to_i} FOR NO KEY UPDATE"
          )
          ActiveRecord::Base.connection.execute(
            "SELECT id FROM promoters WHERE id = #{promoter.id.to_i} FOR UPDATE"
          )
          old = PartnerStatsLink.where(revoked_at: nil)
                                .find_by(promoter_id: promoter.id, event_id: event.id)
          old&.update_columns(revoked_at: Time.current)
          PartnerStatsLink.create!(
            promoter: promoter, event: event, created_by_user: user,
            expires_at: event.effective_ends_at + 90.days
          )
        end
      end
    end

    c1_pid = nil
    c2_pid = nil
    blocking_pids = []
    begin
      Timeout.timeout(5) { c1_pid = c1_pid_q.pop }
      Timeout.timeout(5) { c2_pid = c2_pid_q.pop }
      signal = c1_holding_main.pop
      raise "conn1 errored before holding locks" if signal == :error

      # Poll until conn2 appears in pg_blocking_pids for conn1 (proves it's genuinely blocked)
      Timeout.timeout(5) do
        loop do
          blocking_pids = ActiveRecord::Base.connection
            .select_values("SELECT unnest(pg_blocking_pids(#{c2_pid.to_i}))")
            .map(&:to_i)
          break unless blocking_pids.empty?
          sleep 0.1
        end
      end
    ensure
      c1_release << :go
      t1.join(10)
      t2.join(10)
    end

    expect(blocking_pids).to include(c1_pid),
      "conn2 (pid #{c2_pid}) should be blocked by conn1 (pid #{c1_pid}), got: #{blocking_pids}"

    active_links = PartnerStatsLink.where(promoter_id: promoter.id, event_id: event.id, revoked_at: nil)
    expect(active_links.count).to eq(1), "Exactly 1 active link after both threads complete"
    expect(PartnerStatsLink.find_by_raw_token(original_token)&.active?).to be false
  end
end
