# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204034000_index_admission_actions_for_night_summary")

RSpec.describe IndexAdmissionActionsForNightSummary, :non_transactional do
  self.use_transactional_tests = false

  let(:conn) { ActiveRecord::Base.connection }
  let(:index_name) { "index_admission_actions_on_event_day_id_check_outcome" }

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
    if Rails.env.test? && conn.pool.db_config.database.end_with?("_test")
      conn.execute(<<~SQL)
        TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts
        RESTART IDENTITY CASCADE
      SQL
    end
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
  end

  it "builds a valid partial index on admission_actions and drops it cleanly" do
    drop_index_if_present(index_name)
    expect(index_validity(index_name)).to be_nil

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    expect(index_validity(index_name)).to be(true)

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
    expect(index_validity(index_name)).to be_nil
  end

  it "repairs an invalid concurrent index on up" do
    drop_index_if_present(index_name)
    conn.execute(<<~SQL)
      CREATE INDEX CONCURRENTLY #{index_name}
      ON admission_actions (event_id, occupancy_day, kind, result, id_check_outcome)
      WHERE id_check_outcome IS NOT NULL
    SQL
    conn.execute("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{index_name}'::regclass")
    expect(index_validity(index_name)).to be(false)

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    expect(index_validity(index_name)).to be(true)
  end
end
