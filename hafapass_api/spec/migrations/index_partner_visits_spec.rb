# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204040100_index_partner_visits")

RSpec.describe IndexPartnerVisits, :non_transactional do
  self.use_transactional_tests = false

  let(:conn) { ActiveRecord::Base.connection }
  let(:index_names) do
    %w[
      index_marketplace_funnel_events_on_promoter_landing_daily
      index_marketplace_funnel_events_on_promoter_stage_local_date
    ]
  end

  def index_validity(name)
    conn.select_value(ActiveRecord::Base.sanitize_sql_array([
      <<~SQL.squish,
        SELECT i.indisvalid
        FROM pg_class c
        INNER JOIN pg_index i ON i.indexrelid = c.oid
        INNER JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema()
          AND c.relname = ?
          AND c.relkind = 'i'
        LIMIT 1
      SQL
      name
    ]))
  end

  def drop_index_if_present(name)
    conn.execute("DROP INDEX CONCURRENTLY IF EXISTS #{conn.quote_table_name(name)}")
  end

  after do
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    if Rails.env.test? && conn.pool.db_config.database.end_with?("_test")
      conn.execute(<<~SQL)
        TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts
        RESTART IDENTITY CASCADE
      SQL
    end
  end

  it "resumes cleanly when valid indexes exist and repairs an invalid concurrent unique index" do
    index_names.each { |name| drop_index_if_present(name) }

    event = create(:event, :published)
    promoter = create(:promoter, event: event)
    visitor_hash = Marketplace::VisitorIdentity.hash("visitor_dup_index_123456")
    today = Date.new(2026, 12, 4)

    first = MarketplaceFunnelEvent.create!(
      event: event, promoter: promoter, visitor_hash: visitor_hash, stage: :landing,
      event_local_date: today, occurred_at: Time.current
    )
    second = MarketplaceFunnelEvent.create!(
      event: event, promoter: promoter, visitor_hash: visitor_hash, stage: :landing,
      event_local_date: today, occurred_at: Time.current
    )

    expect do
      conn.execute(<<~SQL)
        CREATE UNIQUE INDEX CONCURRENTLY index_marketplace_funnel_events_on_promoter_landing_daily
        ON marketplace_funnel_events (promoter_id, visitor_hash, event_local_date)
        WHERE promoter_id IS NOT NULL AND stage = 0
      SQL
    end.to raise_error(ActiveRecord::RecordNotUnique)
    expect(index_validity("index_marketplace_funnel_events_on_promoter_landing_daily")).to be(false)

    second.destroy!

    expect do
      ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    end.not_to raise_error

    index_names.each do |name|
      expect(index_validity(name)).to be(true), "Expected #{name} to be valid"
    end

    first.destroy!
  end

  it "deduplicates concurrent partner landings across two PostgreSQL connections using the partial unique index" do
    event = create(:event, :published, timezone: "Pacific/Guam")
    create(:ticket_type, event: event, price_cents: 1000, quantity_available: 10)
    promoter = create(:promoter, event: event, code: "RACE10", active: true)
    visitor_id = "visitor_concurrent_1234567890"
    at = Time.utc(2026, 12, 4, 12, 0, 0)

    barrier = Queue.new
    go = Queue.new
    results = []
    mutex = Mutex.new

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << true
          go.pop
          res = PartnerLinks::RecordLanding.call(
            event_id: event.id,
            referral_code: promoter.code,
            anonymous_id: visitor_id,
            at: at
          )
          mutex.synchronize { results << res }
        end
      end
    end

    2.times { barrier.pop }
    2.times { go << true }
    threads.each(&:join)

    expect(results.size).to eq(2)
    expect(results.count(&:recorded)).to eq(1)
    expect(results.count { |r| !r.recorded }).to eq(1)
    expect(MarketplaceFunnelEvent.where(promoter: promoter).count).to eq(1)
  end
end
