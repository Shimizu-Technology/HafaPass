# frozen_string_literal: true

# p1.14. Concurrent indexes on the new `promoter_commission_entries` columns,
# including the partial unique index that backs the duplicate kind-3
# (`dispute_reversal`) guard. Separated from the column expansion so the
# indexes can be added CONCURRENTLY without holding a strong lock on
# `promoter_commission_entries`.
class IndexCommissionExpansion < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    ensure_concurrent_index :promoter_commission_entries, :dispute_id,
      name: "index_promoter_commission_entries_on_dispute_id",
      where: "dispute_id IS NOT NULL"
    # A partial unique index on `(dispute_id)` where `kind = 3` backs the
    # duplicate-capture guard without racing a read-then-insert (N4).
    ensure_concurrent_index :promoter_commission_entries, :dispute_id,
      name: "index_promoter_commission_entries_one_dispute_reversal",
      unique: true, where: "dispute_id IS NOT NULL AND kind = 3"
    ensure_concurrent_index :promoter_commission_entries, :commission_adjustment_id,
      name: "index_promoter_commission_entries_on_adjustment_id",
      where: "commission_adjustment_id IS NOT NULL"
    ensure_concurrent_index :promoter_commission_entries, :authorized_by_user_id,
      name: "index_promoter_commission_entries_on_authorizer_id",
      where: "authorized_by_user_id IS NOT NULL"
  end

  def down
    drop_concurrent_index_if_present "index_promoter_commission_entries_on_authorizer_id"
    drop_concurrent_index_if_present "index_promoter_commission_entries_on_adjustment_id"
    drop_concurrent_index_if_present "index_promoter_commission_entries_one_dispute_reversal"
    drop_concurrent_index_if_present "index_promoter_commission_entries_on_dispute_id"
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
