# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204021400_add_delivery_content_finalization_and_purge")
require Rails.root.join("db/migrate/20261204021500_add_delivery_content_purge_candidate_index")
require Rails.root.join("db/migrate/20261204021600_validate_delivery_content_purge_constraints")

RSpec.describe "Delivery content finalization and purge migrations (p1.04)" do
  let(:order) { create(:order) }
  let(:payload) do
    { "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Tickets", "html" => "<p>Håfa</p>" }
  end
  let(:wire) { JSON.generate(payload) }
  let(:digest) { Digest::SHA256.hexdigest(wire) }

  def expect_check_violation(pattern, &block)
    expect do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  describe "validated PostgreSQL check constraints" do
    it "requires content_finalized_at <= content_purged_at whenever content_purged_at is set" do
      delivery = create(:message_delivery, order: order, status: :sent)
      now = Time.current

      expect_check_violation(/message_deliveries_content_purge_requires_finalized/) do
        delivery.update_columns(
          content_finalized_at: nil,
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      expect_check_violation(/message_deliveries_content_purge_requires_finalized/) do
        delivery.update_columns(
          content_finalized_at: now,
          content_purged_at: now - 1.second,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      expect do
        delivery.update_columns(
          content_finalized_at: now - 30.days,
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end.not_to raise_error
    end

    it "requires cleared payload/wire/digest and terminal replay block whenever content_purged_at is set" do
      now = Time.current
      finalized_at = now - 31.days

      # Missing replay block
      delivery = create(:message_delivery, order: order, status: :sent, content_finalized_at: finalized_at)
      expect_check_violation(/message_deliveries_content_purge_clears_content/) do
        delivery.update_columns(content_purged_at: now)
      end

      # Legacy outbound_payload still present
      expect_check_violation(/message_deliveries_content_purge_clears_content/) do
        delivery.update_columns(
          outbound_payload: payload,
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      # Legacy wire + digest still present with an empty payload: the row passes
      # the wire digest check, so only the purge check can reject the wire body.
      empty_wire = "{}"
      expect_check_violation(/message_deliveries_content_purge_clears_content/) do
        delivery.update_columns(
          outbound_payload: {},
          outbound_wire_body: empty_wire,
          wire_body_digest: Digest::SHA256.hexdigest(empty_wire),
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      # Encrypted payload still present
      expect_check_violation(/message_deliveries_content_purge_clears_content/) do
        delivery.update_columns(
          outbound_payload: {},
          encrypted_outbound_payload: "ciphertext",
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      # Encrypted wire + digest still present
      expect_check_violation(/message_deliveries_content_purge_clears_content/) do
        delivery.update_columns(
          outbound_payload: {},
          encrypted_outbound_wire_body: "ciphertext",
          wire_body_digest: digest,
          content_purged_at: now,
          content_replay_blocked_at: now,
          content_replay_block_reason: "content_purged"
        )
      end

      # Cleared content + replay block succeeds for both reasons
      %w[content_purged privacy_redacted].each do |reason|
        expect do
          delivery.update_columns(
            outbound_payload: {},
            encrypted_outbound_payload: nil,
            outbound_wire_body: nil,
            encrypted_outbound_wire_body: nil,
            wire_body_digest: nil,
            content_purged_at: now,
            content_replay_blocked_at: now,
            content_replay_block_reason: reason
          )
        end.not_to raise_error
      end
    end

    it "stays compatible with p1.03 rollback-floor writers that ignore finalization and purge columns" do
      conn = ActiveRecord::Base.connection
      id = conn.select_value(<<~SQL.squish)
        INSERT INTO message_deliveries
          (order_id, event_id, channel, template, recipient, provider, idempotency_key, status, attempts,
           outbound_payload, outbound_wire_body, wire_body_digest, content_replay_blocked_at, content_replay_block_reason,
           metadata, created_at, updated_at)
        VALUES
          (#{order.id}, #{order.event_id}, 'email', 'order_confirmation', #{conn.quote(order.buyer_email)},
           'resend', 'p103-rollback-compat-test', 8, 1,
           '{}'::jsonb, NULL, NULL, NOW(), 'content_purged',
           '{}'::jsonb, NOW(), NOW())
        RETURNING id
      SQL

      reloaded = MessageDelivery.find(id)
      expect(reloaded.content_finalized_at).to be_nil
      expect(reloaded.content_purged_at).to be_nil
      expect(reloaded.content_replay_block_reason).to eq("content_purged")
    end
  end

  describe "partial candidate index" do
    it "indexes (content_finalized_at, id) for finalized unpurged rows and serves keyset candidate queries" do
      index = ActiveRecord::Base.connection.indexes(:message_deliveries)
        .find { |candidate| candidate.name == "idx_message_deliveries_content_purge_candidates" }

      expect(index).to be_present
      expect(index.columns).to eq(%w[content_finalized_at id])
      expect(index.where).to include("content_finalized_at IS NOT NULL")
      expect(index.where).to include("content_purged_at IS NULL")

      create(:message_delivery, order: order, status: :sent, content_finalized_at: 35.days.ago)
      sql = MessageDelivery.content_purge_candidates(30.days.ago)
        .order(content_finalized_at: :asc, id: :asc)
        .limit(100)
        .to_sql

      plan = ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.connection.execute("SET LOCAL enable_seqscan = off")
        ActiveRecord::Base.connection.select_values("EXPLAIN #{sql}").join("\n")
      end

      expect(plan).to include("idx_message_deliveries_content_purge_candidates")
    end
  end

  describe "concurrent candidate index repair and reversibility" do
    it "skips creating the index when pg_index reports it as already valid" do
      migration = AddDeliveryContentPurgeCandidateIndex.new
      allow(migration).to receive(:pg_index_status)
        .with("idx_message_deliveries_content_purge_candidates")
        .and_return(:valid)
      expect(migration).not_to receive(:execute)
      expect(migration).not_to receive(:add_index)

      migration.up
    end

    it "drops an invalid concurrent index and rebuilds it when pg_index reports indisvalid=false" do
      migration = AddDeliveryContentPurgeCandidateIndex.new
      allow(migration).to receive(:pg_index_status)
        .with("idx_message_deliveries_content_purge_candidates")
        .and_return(:invalid)
      expect(migration).to receive(:execute)
        .with('DROP INDEX CONCURRENTLY IF EXISTS "idx_message_deliveries_content_purge_candidates"')
        .ordered
      expect(migration).to receive(:add_index).with(
        :message_deliveries,
        [:content_finalized_at, :id],
        where: "content_finalized_at IS NOT NULL AND content_purged_at IS NULL",
        name: "idx_message_deliveries_content_purge_candidates",
        algorithm: :concurrently
      ).ordered

      migration.up
    end

    it "creates the index concurrently when pg_index reports it as missing" do
      migration = AddDeliveryContentPurgeCandidateIndex.new
      allow(migration).to receive(:pg_index_status)
        .with("idx_message_deliveries_content_purge_candidates")
        .and_return(:missing)
      expect(migration).not_to receive(:execute)
      expect(migration).to receive(:add_index).with(
        :message_deliveries,
        [:content_finalized_at, :id],
        where: "content_finalized_at IS NOT NULL AND content_purged_at IS NULL",
        name: "idx_message_deliveries_content_purge_candidates",
        algorithm: :concurrently
      )

      migration.up
    end

    it "inspects real pg_index validity status accurately" do
      migration = AddDeliveryContentPurgeCandidateIndex.new
      expect(migration.send(:pg_index_status, "idx_message_deliveries_content_purge_candidates")).to eq(:valid)
      expect(migration.send(:pg_index_status, "idx_message_deliveries_nonexistent_test")).to eq(:missing)
    end

    it "defines clean down operations for all three p1.04 migrations" do
      validate_migration = ValidateDeliveryContentPurgeConstraints.new
      expect { validate_migration.down }.not_to raise_error

      index_migration = AddDeliveryContentPurgeCandidateIndex.new
      allow(index_migration).to receive(:pg_index_status)
        .with("idx_message_deliveries_content_purge_candidates")
        .and_return(:valid)
      expect(index_migration).to receive(:execute)
        .with('DROP INDEX CONCURRENTLY IF EXISTS "idx_message_deliveries_content_purge_candidates"')
      index_migration.down

      missing_index_migration = AddDeliveryContentPurgeCandidateIndex.new
      allow(missing_index_migration).to receive(:pg_index_status)
        .with("idx_message_deliveries_content_purge_candidates")
        .and_return(:missing)
      expect(missing_index_migration).not_to receive(:execute)
      missing_index_migration.down

      columns_migration = AddDeliveryContentFinalizationAndPurge.new
      expect(columns_migration).to receive(:remove_check_constraint)
        .with(:message_deliveries, name: "message_deliveries_content_purge_clears_content").ordered
      expect(columns_migration).to receive(:remove_check_constraint)
        .with(:message_deliveries, name: "message_deliveries_content_purge_requires_finalized").ordered
      expect(columns_migration).to receive(:remove_column).with(:message_deliveries, :content_purged_at).ordered
      expect(columns_migration).to receive(:remove_column).with(:message_deliveries, :content_finalized_at).ordered
      columns_migration.down
    end
  end
end
