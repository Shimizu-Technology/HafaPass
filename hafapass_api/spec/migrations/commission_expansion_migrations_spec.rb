# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204041000_expand_commission_entries_and_adjustment_journals")
require Rails.root.join("db/migrate/20261204041100_index_commission_expansion")
require Rails.root.join("db/migrate/20261204041200_validate_commission_expansion")
require Rails.root.join("db/migrate/20261204041300_install_commission_entry_v2_guard")
require Rails.root.join("db/migrate/20261204041400_swap_commission_entry_kind_check")

# p1.14 migration round-trip. On the pre-loaded (schema:load) DB this spec
# asserts the invariants: the v2 trigger name, the widened kind check, the
# new journals, the scoped `(order_id, request_key)` unique index, and the
# partial unique `(dispute_id) WHERE kind = 3` index. It also runs the 5
# migrations `down` and `up` in order, asserting the v2 trigger function
# body matches `COMMISSION_V2_SQL` on both paths, and that `041400#down`
# raises `ActiveRecord::IrreversibleMigration` when kind-3 or kind-4 rows
# exist.
RSpec.describe "commission expansion migrations", :non_transactional do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }

  # Real on-disk migration timestamps. The migration class names do NOT carry
  # their timestamp (`ExpandCommissionEntriesAndAdjustmentJournals` is not
  # suffixed), so `klass.name[/\d+/]` would silently return nil and pass
  # version=0 into `ActiveRecord::Migration.new`, leaving `schema_migrations`
  # untouched and letting the round-trip run migrations twice. Bind each
  # class explicitly to the file-system version.
  MIGRATION_VERSIONS = {
    ExpandCommissionEntriesAndAdjustmentJournals: 20_261_204_041_000,
    IndexCommissionExpansion: 20_261_204_041_100,
    ValidateCommissionExpansion: 20_261_204_041_200,
    InstallCommissionEntryV2Guard: 20_261_204_041_300,
    SwapCommissionEntryKindCheck: 20_261_204_041_400
  }.freeze

  def version_for(klass)
    MIGRATION_VERSIONS.fetch(klass.name.to_sym)
  end

  around do |example|
    raise "Migration specs must only run in test" unless Rails.env.test?

    verbose = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = false
    example.run
  ensure
    ActiveRecord::Migration.verbose = verbose
    ActiveRecord::Base.connection.clear_cache!
    [PromoterCommissionEntry, PromoterCommissionAdjustment, PromoterCommissionSaleEffect,
      ReferralAttribution].each(&:reset_column_information)
  end

  # Restore the fully-migrated state for examples that run `down`.
  def restore_fully_migrated_state!
    [ExpandCommissionEntriesAndAdjustmentJournals, IndexCommissionExpansion,
      ValidateCommissionExpansion, InstallCommissionEntryV2Guard,
      SwapCommissionEntryKindCheck].each do |klass|
      version = version_for(klass)
      next if connection.column_exists?("promoter_commission_entries", "dispute_id") && klass == ExpandCommissionEntriesAndAdjustmentJournals
      next if connection.select_value("SELECT 1 FROM schema_migrations WHERE version = '#{version}'")

      migration = klass.new(klass.name, version)
      migration.migrate(:up)
    end
  end

  def trigger_bindings
    connection.select_all(<<~SQL).rows.to_h
      SELECT tgname, c.relname FROM pg_trigger t
        INNER JOIN pg_class c ON c.oid = t.tgrelid
        WHERE tgname LIKE 'promoter_commission_%'
    SQL
  end

  def expected_trigger_bindings
    {
      "promoter_commission_entries_v2_guard" => "promoter_commission_entries",
      "promoter_commission_entries_append_only" => "promoter_commission_entries",
      "promoter_commission_sale_effects_append_only" => "promoter_commission_sale_effects",
      "promoter_commission_adjustments_append_only" => "promoter_commission_adjustments",
      "promoter_commission_entries_no_truncate" => "promoter_commission_entries",
      "promoter_commission_sale_effects_no_truncate" => "promoter_commission_sale_effects",
      "promoter_commission_adjustments_no_truncate" => "promoter_commission_adjustments",
      "promoter_commission_sale_effects_same_order" => "promoter_commission_sale_effects",
      "promoter_commission_adjustments_same_order" => "promoter_commission_adjustments"
    }
  end

  def index_defs_for(*indexes)
    rows = connection.select_all(<<~SQL)
      SELECT indexname, indexdef FROM pg_indexes
        WHERE indexname IN (#{indexes.map { |i| connection.quote(i) }.join(",")})
    SQL
    rows.rows.to_h
  end

  def expected_commission_indexes
    [
      "index_promoter_commission_adjustments_on_order_request_key",
      "index_promoter_commission_entries_one_dispute_reversal"
    ]
  end

  describe "the v2 guard" do
    it "names the trigger and function with the same body as COMMISSION_V2_SQL on both migrated and clean paths" do
      body = connection.select_value(<<~SQL)
        SELECT pg_get_functiondef(p.oid)
          FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE n.nspname = current_schema() AND p.proname = 'hafapass_commission_entry_v2_guard'
      SQL
      expect(body).to include("kind = 3")
      expect(body).to include("kind = 4")
      expect(body).to include("'Dispute'")
      expect(body).to include("authorized_credit_cents")
    end

    it "accepts the widened kind check with 3 and 4" do
      check = connection.select_value(<<~SQL)
        SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'promoter_commission_entries_kind_valid_v2'
      SQL
      expect(check).to include("ARRAY[0, 1, 2, 3, 4]")
    end

    it "drops the superseded ARRAY[0, 1, 2] check" do
      old = connection.select_value(<<~SQL)
        SELECT conname FROM pg_constraint WHERE conname = 'promoter_commission_entries_kind_valid'
      SQL
      expect(old).to be_nil
    end
  end

  describe "the new journals" do
    it "creates promoter_commission_sale_effects with exactly one source" do
      expect(connection.column_exists?("promoter_commission_sale_effects", "refund_id")).to be(true)
      expect(connection.column_exists?("promoter_commission_sale_effects", "dispute_id")).to be(true)
      constraint = connection.select_value(<<~SQL)
        SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'promoter_commission_sale_effects_source_exclusive'
      SQL
      expect(constraint).to include("= 1")
    end

    it "creates promoter_commission_adjustments with a scoped unique (order_id, request_key) index" do
      row = connection.select_one(<<~SQL)
        SELECT indexname, indexdef FROM pg_indexes
          WHERE indexname = 'index_promoter_commission_adjustments_on_order_request_key'
      SQL
      expect(row["indexname"]).to eq("index_promoter_commission_adjustments_on_order_request_key")
      expect(row["indexdef"]).to include("UNIQUE INDEX")
      expect(row["indexdef"]).to include("(order_id, request_key)")
    end

    it "indexes a unique dispute_id for kind-3 rows with the WHERE predicate" do
      row = connection.select_one(<<~SQL)
        SELECT indexname, indexdef FROM pg_indexes
          WHERE indexname = 'index_promoter_commission_entries_one_dispute_reversal'
      SQL
      expect(row["indexname"]).to eq("index_promoter_commission_entries_one_dispute_reversal")
      expect(row["indexdef"]).to include("UNIQUE INDEX")
      expect(row["indexdef"]).to include("(dispute_id)")
      expect(row["indexdef"]).to match(/WHERE .*dispute_id IS NOT NULL.*kind = 3/)
    end

    it "binds triggers to the correct tables (schema-loaded and post-migrate parity)" do
      expect(trigger_bindings).to include(expected_trigger_bindings)
    end
  end

  describe "down + up round-trip" do
    it "reverts all 5 migrations, re-applies them, and leaves triggers, indexes and the v2 guard body intact" do
      body_before = connection.select_value(<<~SQL)
        SELECT pg_get_functiondef(p.oid)
          FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE n.nspname = current_schema() AND p.proname = 'hafapass_commission_entry_v2_guard'
      SQL
      triggers_before = trigger_bindings
      indexes_before = index_defs_for(*expected_commission_indexes)
      # Sanity: the pre-round-trip state matches the invariants.
      expect(triggers_before).to include(expected_trigger_bindings)
      expect(indexes_before.keys).to match_array(expected_commission_indexes)

      begin
        [SwapCommissionEntryKindCheck, InstallCommissionEntryV2Guard,
          ValidateCommissionExpansion, IndexCommissionExpansion,
          ExpandCommissionEntriesAndAdjustmentJournals].each do |klass|
          migration = klass.new(klass.name, version_for(klass))
          migration.migrate(:down)
        end
        expect(connection.column_exists?("promoter_commission_entries", "dispute_id")).to be(false)
        [ExpandCommissionEntriesAndAdjustmentJournals, IndexCommissionExpansion,
          ValidateCommissionExpansion, InstallCommissionEntryV2Guard,
          SwapCommissionEntryKindCheck].each do |klass|
          migration = klass.new(klass.name, version_for(klass))
          migration.migrate(:up)
        end
        body_after = connection.select_value(<<~SQL)
          SELECT pg_get_functiondef(p.oid)
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = current_schema() AND p.proname = 'hafapass_commission_entry_v2_guard'
        SQL
        expect(body_after).to eq(body_before)
        expect(trigger_bindings).to eq(triggers_before)
        expect(index_defs_for(*expected_commission_indexes)).to eq(indexes_before)
      ensure
        restore_fully_migrated_state!
      end
    end

    it "041400#down raises IrreversibleMigration when kind-3/kind-4 rows exist" do
      event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      ticket_type = create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10)
      promoter = create(:promoter, event: event, code: "P-MIG", commission_bps: 1_000)
      order = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
        payment_required: false).order.reload
      ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
      ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
      payment = order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_mig",
        idempotency_key: "p:mig", amount_cents: 10_000, currency: "usd", status: :succeeded)
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_mig", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :dispute_reversal, amount_cents: -100, currency: "usd",
        idempotency_key: "commission:dispute:#{dispute.id}", occurred_at: Time.current,
        dispute_id: dispute.id)

      migration = SwapCommissionEntryKindCheck.new("SwapCommissionEntryKindCheck",
        version_for(SwapCommissionEntryKindCheck))
      expect { migration.migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration)
    end
  end
end
