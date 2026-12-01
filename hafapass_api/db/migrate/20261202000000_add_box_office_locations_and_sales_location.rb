# frozen_string_literal: true

# Adds per-event box office sales locations (defaulting to
# [{"name" => "Door", "admits_at_door" => true}]) and stores the selected
# location on box-office orders so drawer reports and settlement statements
# can reconcile totals by location and seller. Additive and safe for a rolling
# deploy.
class AddBoxOfficeLocationsAndSalesLocation < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_orders_on_event_box_office_completed_at"

  def up
    unless column_exists?(:events, :box_office_locations)
      add_column :events, :box_office_locations, :jsonb, default: [{ "name" => "Door", "admits_at_door" => true }], null: false
    end
    unless column_exists?(:orders, :sales_location)
      add_column :orders, :sales_location, :string
    end
    return if index_name_exists?(:orders, INDEX) && index_valid?

    remove_index :orders, name: INDEX, algorithm: :concurrently if index_name_exists?(:orders, INDEX)
    add_index :orders, [:event_id, :completed_at, :id], name: INDEX, algorithm: :concurrently,
      where: "source = 'box_office'"
  end

  def down
    remove_index :orders, name: INDEX, algorithm: :concurrently if index_name_exists?(:orders, INDEX)
    remove_column :orders, :sales_location if column_exists?(:orders, :sales_location)
    remove_column :events, :box_office_locations if column_exists?(:events, :box_office_locations)
  end

  private

  def index_valid?
    value = select_value(ActiveRecord::Base.sanitize_sql_array([<<~SQL.squish, INDEX]))
      SELECT i.indisvalid FROM pg_class c
      INNER JOIN pg_index i ON i.indexrelid = c.oid
      INNER JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relname = ? AND c.relkind = 'i'
    SQL
    ActiveModel::Type::Boolean.new.cast(value) == true
  end
end
