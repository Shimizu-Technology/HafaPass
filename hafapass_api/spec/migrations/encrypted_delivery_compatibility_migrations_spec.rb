# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204021000_add_encrypted_delivery_content_and_replay_block")
require Rails.root.join("db/migrate/20261204021200_validate_encrypted_delivery_constraints")
require Rails.root.join("db/migrate/20261204021300_drop_legacy_wire_digest_constraint")

RSpec.describe "Encrypted delivery compatibility migrations (p1.03)" do
  let(:order) { create(:order) }
  let(:payload) do
    { "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Tickets", "html" => "<p>Håfa</p>" }
  end
  let(:wire) { JSON.generate(payload) }
  let(:digest) { Digest::SHA256.hexdigest(wire) }

  describe "validated PostgreSQL check constraints" do
    it "allows unprepared, payload-only simulated, legacy frozen, and encrypted frozen rows" do
      unprepared = create(:message_delivery, order: order)
      expect(unprepared).to be_persisted

      simulated = create(:message_delivery, order: order, provider: "simulated", outbound_payload: payload)
      expect(simulated).to be_persisted

      enc_simulated = create(:message_delivery, order: order, provider: "simulated",
        outbound_payload: {}, encrypted_outbound_payload: wire)
      expect(enc_simulated).to be_persisted

      legacy_frozen = create(:message_delivery, order: order, outbound_payload: payload,
        outbound_wire_body: wire, wire_body_digest: digest)
      expect(legacy_frozen).to be_persisted

      encrypted_frozen = create(:message_delivery, order: order, outbound_payload: {},
        encrypted_outbound_payload: wire, encrypted_outbound_wire_body: wire, wire_body_digest: digest)
      expect(encrypted_frozen).to be_persisted
    end

    def expect_check_violation(pattern, &block)
      expect do
        ActiveRecord::Base.transaction(requires_new: true, &block)
      end.to raise_error(ActiveRecord::StatementInvalid, pattern)
    end

    it "enforces dual wire/digest consistency in SQL" do
      delivery = create(:message_delivery, order: order)

      # Legacy wire without digest or wrong digest
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        delivery.update_columns(outbound_wire_body: wire, wire_body_digest: nil)
      end
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        delivery.update_columns(outbound_wire_body: wire, wire_body_digest: "0" * 64)
      end

      # Encrypted wire with malformed digest, missing digest, or empty string
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        delivery.update_columns(encrypted_outbound_wire_body: "ciphertext", wire_body_digest: nil)
      end
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        delivery.update_columns(encrypted_outbound_wire_body: "ciphertext", wire_body_digest: "not-a-sha256")
      end
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        ActiveRecord::Base.connection.execute(<<~SQL.squish)
          UPDATE message_deliveries
          SET encrypted_outbound_wire_body = '', wire_body_digest = #{ActiveRecord::Base.connection.quote(digest)}
          WHERE id = #{delivery.id}
        SQL
      end

      # Both legacy and encrypted wire populated simultaneously
      expect_check_violation(/message_deliveries_dual_wire_digest_valid/) do
        delivery.update_columns(outbound_wire_body: wire, encrypted_outbound_wire_body: "ciphertext",
          wire_body_digest: digest)
      end
    end

    it "enforces single-format content exclusivity in SQL" do
      delivery = create(:message_delivery, order: order)

      expect_check_violation(/message_deliveries_single_content_format/) do
        delivery.update_columns(outbound_payload: payload, encrypted_outbound_payload: "ciphertext")
      end
      expect_check_violation(/message_deliveries_single_content_format/) do
        delivery.update_columns(outbound_payload: payload, encrypted_outbound_wire_body: "ciphertext",
          wire_body_digest: digest)
      end
      expect_check_violation(/message_deliveries_single_content_format/) do
        delivery.update_columns(encrypted_outbound_payload: "ciphertext", outbound_wire_body: wire,
          wire_body_digest: digest)
      end
    end

    it "enforces content_replay_blocked_at and content_replay_block_reason consistency in SQL" do
      delivery = create(:message_delivery, order: order)

      expect_check_violation(/message_deliveries_content_replay_block_consistency/) do
        delivery.update_columns(content_replay_blocked_at: Time.current, content_replay_block_reason: nil)
      end
      expect_check_violation(/message_deliveries_content_replay_block_consistency/) do
        delivery.update_columns(content_replay_blocked_at: nil, content_replay_block_reason: "privacy_redacted")
      end
      expect_check_violation(/message_deliveries_content_replay_block_consistency/) do
        delivery.update_columns(content_replay_blocked_at: Time.current, content_replay_block_reason: "other")
      end

      %w[privacy_redacted content_purged].each do |reason|
        expect { delivery.update_columns(content_replay_blocked_at: Time.current, content_replay_block_reason: reason) }
          .not_to raise_error
      end
    end

    it "remains compatible with an outgoing legacy raw SQL writer using only pre-p1.03 columns" do
      conn = ActiveRecord::Base.connection
      id = conn.select_value(<<~SQL.squish)
        INSERT INTO message_deliveries
          (order_id, event_id, channel, template, recipient, provider, idempotency_key, status, attempts,
           outbound_payload, outbound_wire_body, wire_body_digest, metadata, created_at, updated_at)
        VALUES
          (#{order.id}, #{order.event_id}, 'email', 'order_confirmation', #{conn.quote(order.buyer_email)},
           'resend', 'outgoing-legacy-writer-test', 2, 1,
           #{conn.quote(payload.to_json)}::jsonb, #{conn.quote(wire)}, #{conn.quote(digest)},
           '{}'::jsonb, NOW(), NOW())
        RETURNING id
      SQL

      reloaded = MessageDelivery.find(id)
      expect(reloaded.content_format).to eq(:legacy)
      expect(reloaded.effective_outbound_payload).to eq(payload)
      expect(reloaded.effective_outbound_wire_body).to eq(wire)
      expect(reloaded.content_replay_blocked?).to be(false)
    end
  end

  describe "rollback safety guards" do
    it "refuses DropLegacyWireDigestConstraint#down when encrypted wire rows exist" do
      create(:message_delivery, order: order, outbound_payload: {},
        encrypted_outbound_payload: wire, encrypted_outbound_wire_body: wire, wire_body_digest: digest)
      migration = DropLegacyWireDigestConstraint.new
      expect(migration).not_to receive(:add_check_constraint)
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /encrypted wire/)
    end

    it "allows DropLegacyWireDigestConstraint#down when only legacy rows exist" do
      create(:message_delivery, order: order, outbound_payload: payload,
        outbound_wire_body: wire, wire_body_digest: digest)
      migration = DropLegacyWireDigestConstraint.new
      expect(migration).to receive(:add_check_constraint).with(
        :message_deliveries, a_string_including("outbound_wire_body IS NULL AND wire_body_digest IS NULL"),
        name: "message_deliveries_wire_digest_matches", validate: false
      )
      expect(migration).to receive(:validate_check_constraint).with(
        :message_deliveries, name: "message_deliveries_wire_digest_matches"
      )
      expect { migration.down }.not_to raise_error
    end

    it "refuses AddEncryptedDeliveryContentAndReplayBlock#down when encrypted or replay-blocked rows exist" do
      create(:message_delivery, order: order, content_replay_blocked_at: Time.current,
        content_replay_block_reason: "privacy_redacted")
      migration = AddEncryptedDeliveryContentAndReplayBlock.new
      expect(migration).not_to receive(:remove_check_constraint)
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /encrypted\/blocked/)
    end
  end
end
