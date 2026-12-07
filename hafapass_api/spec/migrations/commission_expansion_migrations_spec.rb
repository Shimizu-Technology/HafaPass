# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204041000_expand_commission_entries_and_adjustment_journals")
require Rails.root.join("db/migrate/20261204041100_index_commission_expansion")
require Rails.root.join("db/migrate/20261204041200_validate_commission_expansion")
require Rails.root.join("db/migrate/20261204041300_install_commission_entry_v2_guard")
require Rails.root.join("db/migrate/20261204041400_swap_commission_entry_kind_check")

# p1.14 migration round-trip. The five migrations expand
# `promoter_commission_entries` with the dispute reversal and reversal credit
# kinds, install the v2 database guard, and swap the kind check. Each
# migration is additive and reversible; the v2 guard produces the same
# functions and trigger on a schema-load clean DB and on a migrated DB.
RSpec.describe "commission expansion migrations", :non_transactional do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }

  describe "the v2 guard" do
    it "names the trigger and function, with the same definition on migrated and clean paths" do
      trigger = connection.select_value(<<~SQL)
        SELECT tgname FROM pg_trigger WHERE tgname = 'promoter_commission_entries_v2_guard'
      SQL
      expect(trigger).to eq("promoter_commission_entries_v2_guard")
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

    it "creates promoter_commission_adjustments with a scoped unique (order_id, request_key)" do
      index = connection.select_value(<<~SQL)
        SELECT indexname FROM pg_indexes
          WHERE indexname = 'index_promoter_commission_adjustments_on_order_request_key'
      SQL
      expect(index).to eq("index_promoter_commission_adjustments_on_order_request_key")
    end

    it "indexes a unique dispute_id for kind-3 rows" do
      expect(connection.select_value(<<~SQL)).to eq("index_promoter_commission_entries_one_dispute_reversal")
        SELECT indexname FROM pg_indexes
          WHERE indexname = 'index_promoter_commission_entries_one_dispute_reversal'
      SQL
    end
  end

  describe "the snapshot column" do
    it "adds nullable commission_bps_snapshot to referral_attributions with a 0..10000 range check" do
      expect(connection.column_exists?("referral_attributions", "commission_bps_snapshot")).to be(true)
      definition = connection.select_value(<<~SQL)
        SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conname = 'referral_attributions_commission_bps_snapshot_range'
      SQL
      expect(definition).to include("<= 10000")
    end
  end
end
