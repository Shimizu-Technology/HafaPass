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
    raise "Refusing cleanup on #{db}" unless db.to_s.match?(/\Ahafapass_(?:p115|api)_test\z/)

    PartnerStatsLink.delete_all
    Promoter.delete_all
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
end
