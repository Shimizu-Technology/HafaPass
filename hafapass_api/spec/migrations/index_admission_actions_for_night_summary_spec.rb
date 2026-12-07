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

  def admission_attributes(event:, scanner_device:, scanner_user:, ticket:, outcome:, sequence:, day:)
    now = Time.current
    {
      organization: event.organization, event: event, ticket: ticket, scanner_device: scanner_device,
      actor_user: scanner_user, action_uuid: SecureRandom.uuid, kind: :admit, source: :online,
      result: :accepted, reason_code: "admitted", occurred_at: now, received_at: now,
      occupancy_day: day, sequence: sequence, id_check_outcome: outcome,
      credential_hash: Digest::SHA256.hexdigest(SecureRandom.hex(16)),
      id_check_min_age: 21, id_check_rule_version: event.age_rule_version, id_check_service_day: day
    }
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

  it "builds a valid partial index on admission_actions and drops it cleanly, idempotently" do
    drop_index_if_present(index_name)
    expect(index_validity(index_name)).to be_nil

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    expect(index_validity(index_name)).to be(true)

    # Second up over a valid index is a no-op.
    expect { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }
      .not_to raise_error
    expect(index_validity(index_name)).to be(true)

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
    expect(index_validity(index_name)).to be_nil

    # Second down is a no-op (if_exists on the drop).
    expect { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) } }
      .not_to raise_error
  end

  it "repairs an invalid concurrent index left behind by a conflicting build" do
    drop_index_if_present(index_name)
    # Two actions sharing (event_id, occupancy_day, kind, result, id_check_outcome)
    # so a UNIQUE CONCURRENTLY build over the same partial predicate aborts and
    # leaves the index invalid. The migration's up step must repair it.
    event = create(:event, :published)
    scanner_user = create(:user)
    create(:organization_membership, organization: event.organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
    device = create(:scanner_device, organization: event.organization, event: event, user: scanner_user)
    ticket_type = create(:ticket_type, event: event)
    order = create(:order, event: event)
    t1 = create(:ticket, order: order, ticket_type: ticket_type, event: event)
    t2 = create(:ticket, order: order, ticket_type: ticket_type, event: event)
    day = Date.current
    AdmissionAction.create!(admission_attributes(event: event, scanner_device: device,
      scanner_user: scanner_user, ticket: t1, outcome: "ok", sequence: 1, day: day))
    AdmissionAction.create!(admission_attributes(event: event, scanner_device: device,
      scanner_user: scanner_user, ticket: t2, outcome: "ok", sequence: 2, day: day))

    begin
      expect do
        conn.execute(<<~SQL)
          CREATE UNIQUE INDEX CONCURRENTLY #{index_name}
          ON admission_actions (event_id, occupancy_day, kind, result, id_check_outcome)
          WHERE id_check_outcome IS NOT NULL
        SQL
      end.to raise_error(ActiveRecord::RecordNotUnique)
      expect(index_validity(index_name)).to be(false)

      expect { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }
        .not_to raise_error
      expect(index_validity(index_name)).to be(true)
    ensure
      AdmissionAction.where(id: [t1, t2].flat_map { |ticket| ticket.admission_actions.pluck(:id) }).delete_all
    end
  end
end
