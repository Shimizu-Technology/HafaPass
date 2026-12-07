# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207120000_add_privacy_external_cleanup_retry")
require Rails.root.join("db/migrate/20261207120100_index_privacy_external_cleanup_retry")
require Rails.root.join("db/migrate/20261207120200_validate_privacy_external_cleanup_constraints")

RSpec.describe "Privacy external cleanup retry migrations (p1.03r)", :non_transactional do
  self.use_transactional_tests = false

  let(:conn) { ActiveRecord::Base.connection }

  let(:index_names) do
    %w[
      index_privacy_requests_on_external_cleanup_review_at
      index_privacy_ext_cleanup_targets_on_request_and_slot
      index_privacy_ext_cleanup_targets_on_request_and_status
    ]
  end

  before { clean_test_data }

  after do
    ensure_schema_restored!
    clean_test_data
  end

  def create_deletion_request!
    user = create(:user)
    PrivacyRequest.create!(
      kind: "deletion",
      user: user,
      requester_email: user.email,
      status: "partially_completed",
      verified_at: Time.current,
      executed_at: Time.current
    )
  end

  def insert_raw_target(privacy_request_id:, target_kind: "clerk_user", target_slot: "clerk_user",
    status: "pending", encrypted_reference: "ciphertext-ref", encrypted_hold_scope: "ciphertext-scope",
    attempt_count: 0, settled_at: nil)
    conn.execute(ActiveRecord::Base.sanitize_sql_array([
      <<~SQL.squish,
        INSERT INTO privacy_external_cleanup_targets
          (privacy_request_id, target_kind, target_slot, status, encrypted_reference, encrypted_hold_scope,
           attempt_count, settled_at, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, NOW(), NOW())
      SQL
      privacy_request_id, target_kind, target_slot, status, encrypted_reference, encrypted_hold_scope,
      attempt_count, settled_at
    ]))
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

  def expect_check_violation(pattern, &block)
    expect do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def ensure_schema_restored!
    unless conn.table_exists?(:privacy_external_cleanup_targets)
      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Base.transaction { AddPrivacyExternalCleanupRetry.new.migrate(:up) }
        IndexPrivacyExternalCleanupRetry.new.migrate(:up)
        ActiveRecord::Base.transaction { ValidatePrivacyExternalCleanupConstraints.new.migrate(:up) }
      end
      PrivacyRequest.reset_column_information
      PrivacyExternalCleanupTarget.reset_column_information
      return
    end

    if index_names.any? { |name| index_validity(name) != true }
      ActiveRecord::Migration.suppress_messages do
        IndexPrivacyExternalCleanupRetry.new.migrate(:up)
      end
    end
  end

  def clean_test_data
    unless Rails.env.test? && conn.pool.db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    tables = %w[
      privacy_external_cleanup_targets privacy_requests legal_holds image_upload_receipts
      audit_logs audit_write_failures organizations users organizer_profiles events
      site_settings webhook_events checkout_attempts
    ].select { |table| conn.table_exists?(table) }
    conn.execute("TRUNCATE TABLE #{tables.join(', ')} RESTART IDENTITY CASCADE") if tables.any?
  end

  describe "validated PostgreSQL check constraints, uniqueness, and FK" do
    it "enforces target_kind, status, attempt_count, and reference_consistency checks in SQL" do
      req = create_deletion_request!

      expect_check_violation(/privacy_external_cleanup_targets_kind_valid/) do
        insert_raw_target(privacy_request_id: req.id, target_kind: "invalid_kind")
      end

      expect_check_violation(/privacy_external_cleanup_targets_status_valid/) do
        insert_raw_target(privacy_request_id: req.id, status: "unknown_status")
      end

      expect_check_violation(/privacy_external_cleanup_targets_attempt_count_non_negative/) do
        insert_raw_target(privacy_request_id: req.id, attempt_count: -1)
      end

      # Unresolved rows MUST carry non-empty encrypted_reference & encrypted_hold_scope and NULL settled_at
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "pending", encrypted_reference: nil)
      end
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "failed", encrypted_reference: "")
      end
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "uncertain", encrypted_hold_scope: nil)
      end
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "held", settled_at: Time.current)
      end

      # Settled rows MUST have NULL encrypted_reference & encrypted_hold_scope and non-NULL settled_at
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "settled",
          encrypted_reference: "leftover", encrypted_hold_scope: nil, settled_at: Time.current)
      end
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "settled",
          encrypted_reference: nil, encrypted_hold_scope: "leftover", settled_at: Time.current)
      end
      expect_check_violation(/privacy_external_cleanup_targets_reference_consistency/) do
        insert_raw_target(privacy_request_id: req.id, status: "settled",
          encrypted_reference: nil, encrypted_hold_scope: nil, settled_at: nil)
      end

      # Valid unresolved and settled rows succeed; duplicate slot and parent deletion are rejected
      expect { insert_raw_target(privacy_request_id: req.id, target_slot: "clerk_user") }.not_to raise_error
      expect do
        insert_raw_target(privacy_request_id: req.id, target_kind: "s3_upload", target_slot: "s3_upload:1",
          status: "settled", encrypted_reference: nil, encrypted_hold_scope: nil, settled_at: Time.current)
      end.not_to raise_error

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          insert_raw_target(privacy_request_id: req.id, target_slot: "clerk_user")
        end
      end.to raise_error(ActiveRecord::RecordNotUnique)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          conn.execute("DELETE FROM privacy_requests WHERE id = #{Integer(req.id)}")
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end

    it "enforces privacy_requests lease consistency check constraint in SQL" do
      req = create_deletion_request!

      expect_check_violation(/privacy_requests_external_cleanup_lease_consistency/) do
        req.update_columns(external_cleanup_lease_token: "tok", external_cleanup_lease_expires_at: nil)
      end
      expect_check_violation(/privacy_requests_external_cleanup_lease_consistency/) do
        req.update_columns(external_cleanup_lease_token: nil, external_cleanup_lease_expires_at: 30.seconds.from_now)
      end
      expect_check_violation(/privacy_requests_external_cleanup_lease_consistency/) do
        req.update_columns(external_cleanup_lease_token: "", external_cleanup_lease_expires_at: 30.seconds.from_now)
      end

      expect do
        req.update_columns(external_cleanup_lease_token: "tok-valid", external_cleanup_lease_expires_at: 30.seconds.from_now)
      end.not_to raise_error
    end
  end

  describe "rollback floor refusal and full up/down round-trip" do
    it "refuses AddPrivacyExternalCleanupRetry#down when any row carries an encrypted reference or is unresolved" do
      req = create_deletion_request!
      insert_raw_target(privacy_request_id: req.id, status: "pending")

      migration = AddPrivacyExternalCleanupRetry.new
      expect(migration).not_to receive(:drop_table)
      expect do
        ActiveRecord::Base.transaction { migration.down }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /unresolved external cleanup targets/i)
      expect(conn.table_exists?(:privacy_external_cleanup_targets)).to be(true)
    end

    it "acquires ACCESS EXCLUSIVE lock before checking rows in AddPrivacyExternalCleanupRetry#down" do
      migration = AddPrivacyExternalCleanupRetry.new
      expect(migration).to receive(:execute)
        .with("LOCK TABLE privacy_external_cleanup_targets, privacy_requests IN ACCESS EXCLUSIVE MODE")
        .ordered
      expect(migration).to receive(:select_value).and_return(1).ordered
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration)
    end

    it "rolls back 20261207120200..20261207120000 cleanly when all rows are settled and migrates back up" do
      req = create_deletion_request!
      insert_raw_target(
        privacy_request_id: req.id,
        status: "settled",
        encrypted_reference: nil,
        encrypted_hold_scope: nil,
        settled_at: Time.current
      )

      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Base.transaction { ValidatePrivacyExternalCleanupConstraints.new.migrate(:down) }
        IndexPrivacyExternalCleanupRetry.new.migrate(:down)
        ActiveRecord::Base.transaction { AddPrivacyExternalCleanupRetry.new.migrate(:down) }
      end

      expect(conn.table_exists?(:privacy_external_cleanup_targets)).to be(false)
      expect(conn.column_exists?(:privacy_requests, :external_cleanup_review_at)).to be(false)
      expect(conn.column_exists?(:privacy_requests, :external_cleanup_lease_token)).to be(false)
      expect(conn.column_exists?(:privacy_requests, :external_cleanup_lease_expires_at)).to be(false)

      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Base.transaction { AddPrivacyExternalCleanupRetry.new.migrate(:up) }
        IndexPrivacyExternalCleanupRetry.new.migrate(:up)
        ActiveRecord::Base.transaction { ValidatePrivacyExternalCleanupConstraints.new.migrate(:up) }
      end
      PrivacyRequest.reset_column_information
      PrivacyExternalCleanupTarget.reset_column_information

      expect(conn.table_exists?(:privacy_external_cleanup_targets)).to be(true)
      index_names.each do |name|
        expect(index_validity(name)).to be(true), "Expected #{name} to be valid after re-migrating up"
      end
    end
  end

  describe "concurrent index validity, invalid-index repair, missing, and down" do
    it "handles valid, missing, invalid (pg_index.indisvalid = false), and idempotent down states" do
      # Valid indexes: up is a no-op
      index_names.each { |name| expect(index_validity(name)).to be(true) }
      expect do
        ActiveRecord::Migration.suppress_messages { IndexPrivacyExternalCleanupRetry.new.migrate(:up) }
      end.not_to raise_error

      # Down drops all 3 indexes and is idempotent when already missing
      ActiveRecord::Migration.suppress_messages { IndexPrivacyExternalCleanupRetry.new.migrate(:down) }
      index_names.each { |name| expect(index_validity(name)).to be_nil }
      expect do
        ActiveRecord::Migration.suppress_messages { IndexPrivacyExternalCleanupRetry.new.migrate(:down) }
      end.not_to raise_error

      # Create a genuine PostgreSQL invalid index (indisvalid = false) on
      # index_privacy_ext_cleanup_targets_on_request_and_status using two rows with identical (privacy_request_id, status).
      req = create_deletion_request!
      insert_raw_target(privacy_request_id: req.id, target_kind: "clerk_user", target_slot: "clerk_user", status: "pending")
      insert_raw_target(privacy_request_id: req.id, target_kind: "s3_upload", target_slot: "s3_upload:1", status: "pending")

      expect do
        conn.execute(<<~SQL)
          CREATE UNIQUE INDEX CONCURRENTLY index_privacy_ext_cleanup_targets_on_request_and_status
          ON privacy_external_cleanup_targets (privacy_request_id, status)
        SQL
      end.to raise_error(ActiveRecord::RecordNotUnique)
      expect(index_validity("index_privacy_ext_cleanup_targets_on_request_and_status")).to be(false)
      expect(index_validity("index_privacy_requests_on_external_cleanup_review_at")).to be_nil

      # Running up repairs the invalid index and creates the missing ones
      expect do
        ActiveRecord::Migration.suppress_messages { IndexPrivacyExternalCleanupRetry.new.migrate(:up) }
      end.not_to raise_error

      index_names.each do |name|
        expect(index_validity(name)).to be(true), "Expected #{name} to be valid after repair"
      end
    end
  end
end
