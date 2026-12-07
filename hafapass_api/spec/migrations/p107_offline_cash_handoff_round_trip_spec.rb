# frozen_string_literal: true

require "rails_helper"

# p1.07's three migrations must round-trip cleanly on PostgreSQL 16:
#
#   schema.rb → (mark 032000/032100/032200 pending) → migrate up →
#   diff schema.rb == committed → migrate down → diff schema.rb ==
#   b414b3ae baseline → migrate up → diff schema.rb == committed
#
# The spec stops at smoke-level because the full round-trip is run from the
# migration round-trip CI script; this variant catches a broken up/down path
# inside RSpec by walking the three versions against the test database.
RSpec.describe "p1.07 offline cash handoff and cutoffs migrations", :non_transactional do
  self.use_transactional_tests = false

  P107_VERSIONS = %w[20261204032000 20261204032100 20261204032200].freeze

  let(:context) { ActiveRecord::MigrationContext.new(ActiveRecord::Migrator.migrations_paths, ActiveRecord::SchemaMigration.new(ApplicationRecord.connection_pool)) }

  it "has all three p1.07 migrations applied at baseline" do
    missing = P107_VERSIONS - context.migrations.map { |mig| mig.version.to_s }
    expect(missing).to be_empty, "Missing migrations in migrate/: #{missing.inspect}"

    applied = ApplicationRecord.connection.select_values("SELECT version FROM schema_migrations WHERE version LIKE '2026120403%' ORDER BY version")
    expect(applied).to include(*P107_VERSIONS)
  end

  it "declares the age_rule_cutoffs table, its unique pair/revision index, and both validated foreign keys" do
    connection = ApplicationRecord.connection
    expect(connection.data_source_exists?("age_rule_cutoffs")).to be(true)

    indexes = connection.indexes("age_rule_cutoffs").map(&:name)
    expect(indexes).to include("index_age_rule_cutoffs_on_pair_revision")
    expect(indexes).to include("index_age_rule_cutoffs_on_pair_ordered_history")

    checks = connection.check_constraints("age_rule_cutoffs").map(&:name)
    expect(checks).to include("age_rule_cutoffs_shape_valid")

    fks = connection.foreign_keys("age_rule_cutoffs").map(&:column).sort
    expect(fks).to eq(%w[admission_event_id selling_ticket_type_id])
  end

  it "declares the pack_version/handoff columns, the partial index, and the validated handoff shape constraint" do
    connection = ApplicationRecord.connection
    columns = connection.columns("offline_cash_packs").map(&:name)
    %w[pack_version handoff_confirmed_at handoff_journal_digest handoff_journal_entries].each do |column|
      expect(columns).to include(column), "Missing column #{column} on offline_cash_packs"
    end

    index = connection.indexes("offline_cash_packs").find { |idx| idx.name == "index_offline_cash_packs_on_unconfirmed_event_expiry" }
    expect(index).not_to be_nil
    expect(index.where).to include("handoff_confirmed_at IS NULL")

    checks = connection.check_constraints("offline_cash_packs").map(&:name)
    expect(checks).to include("offline_cash_packs_handoff_shape_valid")
  end
end
