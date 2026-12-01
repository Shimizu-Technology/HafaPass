# frozen_string_literal: true

# A released order's PaymentIntent cancel that failed, or never ran because
# the process stopped after the release committed, is retried by
# ExpireInventoryHoldsJob (Commerce::ProviderCancelFollowUp) until Stripe
# reports it cancelled or succeeded. provider_cancel_due_at is set in the
# release's own payments UPDATE and cleared once the intent is settled.
class AddProviderCancelFollowUpToPayments < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_payments_on_provider_cancel_due_at"

  def up
    add_column :payments, :provider_cancel_due_at, :datetime unless column_exists?(:payments, :provider_cancel_due_at)
    unless column_exists?(:payments, :provider_cancel_attempts)
      add_column :payments, :provider_cancel_attempts, :integer, default: 0, null: false
    end
    return if index_name_exists?(:payments, INDEX) && index_valid?

    remove_index :payments, name: INDEX, algorithm: :concurrently if index_name_exists?(:payments, INDEX)
    add_index :payments, :provider_cancel_due_at, name: INDEX, algorithm: :concurrently,
      where: "provider_cancel_due_at IS NOT NULL"
  end

  def down
    remove_index :payments, name: INDEX, algorithm: :concurrently if index_name_exists?(:payments, INDEX)
    remove_column :payments, :provider_cancel_attempts if column_exists?(:payments, :provider_cancel_attempts)
    remove_column :payments, :provider_cancel_due_at if column_exists?(:payments, :provider_cancel_due_at)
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
