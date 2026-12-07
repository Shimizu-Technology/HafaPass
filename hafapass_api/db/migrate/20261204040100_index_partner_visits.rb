# frozen_string_literal: true

class IndexPartnerVisits < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    ensure_concurrent_index :marketplace_funnel_events,
      [:promoter_id, :visitor_hash, :event_local_date],
      name: "index_marketplace_funnel_events_on_promoter_landing_daily",
      unique: true,
      where: "promoter_id IS NOT NULL AND stage = 0"
    ensure_concurrent_index :marketplace_funnel_events,
      [:promoter_id, :stage, :event_local_date],
      name: "index_marketplace_funnel_events_on_promoter_stage_local_date",
      where: "promoter_id IS NOT NULL"
  end

  def down
    drop_concurrent_index_if_present "index_marketplace_funnel_events_on_promoter_stage_local_date"
    drop_concurrent_index_if_present "index_marketplace_funnel_events_on_promoter_landing_daily"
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
