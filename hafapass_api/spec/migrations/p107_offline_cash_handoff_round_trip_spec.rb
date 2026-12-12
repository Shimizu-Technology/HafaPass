# frozen_string_literal: true

require "rails_helper"

# p1.07's three migrations must round-trip cleanly on PostgreSQL 16:
#
#   schema.rb → (mark 032000/032100/032200 pending) → migrate up →
#   diff schema.rb == committed → migrate down → diff schema.rb ==
#   b414b3ae baseline → migrate up → diff schema.rb == committed
#
# The full numeric diff is run from the migration round-trip CI script.
# This spec catches a broken up/down path inside RSpec by walking the three
# versions against the test database and verifying that every check
# constraint and FK is both present AND validated (`validated?` true).
RSpec.describe "p1.07 offline cash handoff and cutoffs migrations", :non_transactional do
  self.use_transactional_tests = false

  p107_versions = %w[20261204032000 20261204032100 20261204032200].freeze

  let(:context) { ActiveRecord::MigrationContext.new(ActiveRecord::Migrator.migrations_paths, ActiveRecord::SchemaMigration.new(ApplicationRecord.connection_pool)) }

  it "has all three p1.07 migrations applied at baseline" do
    missing = p107_versions - context.migrations.map { |mig| mig.version.to_s }
    expect(missing).to be_empty, "Missing migrations in migrate/: #{missing.inspect}"

    applied = ApplicationRecord.connection.select_values("SELECT version FROM schema_migrations WHERE version LIKE '2026120403%' ORDER BY version")
    expect(applied).to include(*p107_versions)
  end

  it "declares the age_rule_cutoffs table, its unique pair/revision index, both validated foreign keys, and a validated shape constraint" do
    connection = ApplicationRecord.connection
    expect(connection.data_source_exists?("age_rule_cutoffs")).to be(true)

    indexes = connection.indexes("age_rule_cutoffs").map(&:name)
    expect(indexes).to include("index_age_rule_cutoffs_on_pair_revision")
    expect(indexes).to include("index_age_rule_cutoffs_on_pair_ordered_history")

    shape_check = connection.check_constraints("age_rule_cutoffs").find { |c| c.name == "age_rule_cutoffs_shape_valid" }
    expect(shape_check).not_to be_nil
    expect(shape_check.validated?).to be(true), "age_rule_cutoffs_shape_valid should be VALIDATED"

    fks = connection.foreign_keys("age_rule_cutoffs")
    event_fk = fks.find { |fk| fk.column == "admission_event_id" }
    type_fk = fks.find { |fk| fk.column == "selling_ticket_type_id" }
    expect(event_fk).not_to be_nil
    expect(type_fk).not_to be_nil
    expect(event_fk.options[:validate]).not_to eq(false)
    # Append-only 7-year history: parents must not cascade-delete it.
    expect(event_fk.on_delete).to eq(:restrict)
    expect(type_fk.on_delete).to eq(:restrict)
    expect(type_fk.options[:validate]).not_to eq(false)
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
    # Partial index MUST NOT include closed_at predicate: closed/voided
    # unconfirmed packs still block tightening and must be visible to the
    # fence through this index (design-p1.md:122).
    expect(index.where).not_to include("closed_at")

    handoff_check = connection.check_constraints("offline_cash_packs").find { |c| c.name == "offline_cash_packs_handoff_shape_valid" }
    expect(handoff_check).not_to be_nil
    expect(handoff_check.validated?).to be(true), "offline_cash_packs_handoff_shape_valid should be VALIDATED"
  end

  it "rolls back 032000/032100/032200 cleanly and re-migrates them to the same shape" do
    connection = ApplicationRecord.connection
    migrate = ->(direction, versions) do
      versions.each do |version|
        migration = context.migrations.find { |m| m.version.to_s == version }
        raise "migration #{version} not found" unless migration

        ActiveRecord::Migration.suppress_messages do
          ActiveRecord::Migrator.new(direction, [migration], ActiveRecord::SchemaMigration.new(connection.pool), ActiveRecord::InternalMetadata.new(connection.pool)).migrate
        end
      end
    end

    # Baseline — all applied.
    expect(connection.data_source_exists?("age_rule_cutoffs")).to be(true)

    # Down: apply 032200 → 032100 → 032000 in reverse.
    migrate.call(:down, p107_versions.reverse)
    expect(connection.data_source_exists?("age_rule_cutoffs")).to be(false)
    expect(connection.columns("offline_cash_packs").map(&:name)).not_to include("handoff_confirmed_at")

    # Up: re-apply in order.
    migrate.call(:up, p107_versions)
    expect(connection.data_source_exists?("age_rule_cutoffs")).to be(true)
    expect(connection.columns("offline_cash_packs").map(&:name)).to include("handoff_confirmed_at")

    # And both validated checks should again be `validated?`.
    shape = connection.check_constraints("age_rule_cutoffs").find { |c| c.name == "age_rule_cutoffs_shape_valid" }
    expect(shape&.validated?).to be(true)
    handoff = connection.check_constraints("offline_cash_packs").find { |c| c.name == "offline_cash_packs_handoff_shape_valid" }
    expect(handoff&.validated?).to be(true)
  ensure
    # Safety net: a mid-test failure must NOT leave later specs on this
    # database staring at an incomplete schema. Re-run any missing versions
    # so the round-trip never strands the DB in a partial state (Sonnet S-H).
    connection = ApplicationRecord.connection
    applied = connection.select_values("SELECT version FROM schema_migrations").to_set
    missing = p107_versions.reject { |version| applied.include?(version) }
    missing.each do |version|
      migration = context.migrations.find { |m| m.version.to_s == version }
      next unless migration

      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Migrator.new(:up, [migration], ActiveRecord::SchemaMigration.new(connection.pool), ActiveRecord::InternalMetadata.new(connection.pool)).migrate
      end
    end
  end
end
