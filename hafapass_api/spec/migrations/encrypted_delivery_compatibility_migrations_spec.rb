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
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /encrypted or replay-blocked/)
    end

    it "refuses to restore the legacy check when only an encrypted simulated payload exists" do
      create(:message_delivery, order: order, provider: "simulated", outbound_payload: {},
        encrypted_outbound_payload: wire)
      migration = DropLegacyWireDigestConstraint.new

      expect(migration).not_to receive(:add_check_constraint)
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /encrypted or replay-blocked/)
    end

    it "refuses to restore the legacy check when a plaintext delivery is replay-blocked" do
      create(:message_delivery, order: order, status: :cancelled,
        content_replay_blocked_at: Time.current, content_replay_block_reason: "privacy_redacted")
      migration = DropLegacyWireDigestConstraint.new

      expect(migration).not_to receive(:add_check_constraint)
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /encrypted or replay-blocked/)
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

    it "acquires ACCESS EXCLUSIVE lock before checking in both down migrations" do
      drop_migration = DropLegacyWireDigestConstraint.new
      expect(drop_migration).to receive(:execute).with("LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE").ordered
      expect(drop_migration).to receive(:select_value).and_return(1).ordered
      expect { drop_migration.down }.to raise_error(ActiveRecord::IrreversibleMigration)

      add_migration = AddEncryptedDeliveryContentAndReplayBlock.new
      expect(add_migration).to receive(:execute).with("LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE").ordered
      expect(add_migration).to receive(:select_value).and_return(1).ordered
      expect { add_migration.down }.to raise_error(ActiveRecord::IrreversibleMigration)
    end
  end
end

RSpec.describe "Encrypted delivery rollback guard concurrency (two-connection)", :non_transactional do
  self.use_transactional_tests = false

  before { clean_test_data }
  after { clean_test_data }

  it "blocks rollback behind an in-flight encrypted writer and rejects rollback once the writer commits" do
    order = create(:order)
    payload = { "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Race", "html" => "<p>Race</p>" }
    wire = JSON.generate(payload)
    digest = Digest::SHA256.hexdigest(wire)

    rollback_pid = Queue.new
    rollback_error = Queue.new
    writer_row_id = nil
    rollback_thread = nil

    ActiveRecord::Base.transaction do
      # Hold ROW EXCLUSIVE on message_deliveries with an uncommitted encrypted row.
      created = create(:message_delivery, order: order, outbound_payload: {}, outbound_wire_body: nil,
        encrypted_outbound_payload: wire, encrypted_outbound_wire_body: wire, wire_body_digest: digest)
      writer_row_id = created.id

      rollback_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          rollback_pid << connection.select_value("SELECT pg_backend_pid()")
          connection.transaction do
            AddEncryptedDeliveryContentAndReplayBlock.new.down
          end
          rollback_error << nil
        rescue StandardError => error
          rollback_error << error
        end
      end

      pid = Timeout.timeout(10) { rollback_pid.pop }
      Timeout.timeout(10) do
        loop do
          waiting = ActiveRecord::Base.connection.select_value(
            "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
          break if waiting == "Lock"

          sleep 0.01
        end
      end
      # Writer commits while rollback is waiting on LOCK TABLE ... ACCESS EXCLUSIVE.
    end

    Timeout.timeout(10) { rollback_thread.join }
    error = rollback_error.pop
    expect(error).to be_a(ActiveRecord::IrreversibleMigration)
    expect(error.message).to include("encrypted/blocked")
    expect(MessageDelivery.find(writer_row_id).effective_outbound_wire_body).to eq(wire)
  ensure
    rollback_thread&.kill if rollback_thread&.alive?
    rollback_thread&.join
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end
end
