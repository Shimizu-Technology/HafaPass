# frozen_string_literal: true

class IndexPrivacyExternalCleanupRetry < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    ensure_concurrent_index :privacy_requests, :external_cleanup_review_at,
      name: "index_privacy_requests_on_external_cleanup_review_at",
      where: "external_cleanup_review_at IS NOT NULL"
    ensure_concurrent_index :privacy_external_cleanup_targets, [:privacy_request_id, :target_slot],
      name: "index_privacy_ext_cleanup_targets_on_request_and_slot",
      unique: true
    ensure_concurrent_index :privacy_external_cleanup_targets, [:privacy_request_id, :status],
      name: "index_privacy_ext_cleanup_targets_on_request_and_status"
  end

  def down
    drop_concurrent_index_if_present "index_privacy_ext_cleanup_targets_on_request_and_status"
    drop_concurrent_index_if_present "index_privacy_ext_cleanup_targets_on_request_and_slot"
    drop_concurrent_index_if_present "index_privacy_requests_on_external_cleanup_review_at"
  end

  private

  def ensure_concurrent_index(table, columns, name:, **options)
    status = pg_index_status(name)
    return if status == :valid

    drop_concurrent_index(name) if status == :invalid
    add_index table, columns, name: name, algorithm: :concurrently, **options
  end

  def drop_concurrent_index_if_present(name)
    return if pg_index_status(name) == :missing

    drop_concurrent_index(name)
  end

  def drop_concurrent_index(name)
    safety_assured do
      execute("DROP INDEX CONCURRENTLY IF EXISTS #{quote_table_name(name)}")
    end
  end

  def pg_index_status(name)
    sql = ActiveRecord::Base.sanitize_sql_array([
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
    ])
    value = select_value(sql)
    return :missing if value.nil?

    ActiveModel::Type::Boolean.new.cast(value) ? :valid : :invalid
  end
end
