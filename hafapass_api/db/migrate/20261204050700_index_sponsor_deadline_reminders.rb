# frozen_string_literal: true

class IndexSponsorDeadlineReminders < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  DUE_INDEX = "index_sponsor_packages_on_reminder_due"
  DELIVERY_INDEX = "index_message_deliveries_on_sponsor_package_id"

  def up
    ensure_concurrent_index :sponsor_packages, :claim_deadline_at, name: DUE_INDEX,
      where: "state = 1 AND reminder_24h_sent_at IS NULL"
    ensure_concurrent_index :message_deliveries, :sponsor_package_id, name: DELIVERY_INDEX,
      where: "sponsor_package_id IS NOT NULL"
  end

  def down
    drop_concurrent_index_if_present DELIVERY_INDEX
    drop_concurrent_index_if_present DUE_INDEX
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
