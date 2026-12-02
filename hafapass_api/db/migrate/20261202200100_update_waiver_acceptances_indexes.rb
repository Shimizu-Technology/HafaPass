# frozen_string_literal: true

# Adds per-ticket waiver acceptance indexes concurrently and narrows the legacy
# per-order unique index to rows with ticket_id IS NULL so multiple tickets in
# one order can each hold their own acceptance while legacy rows stay unique.
class UpdateWaiverAcceptancesIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :waiver_acceptances, :ticket_id, algorithm: :concurrently, if_not_exists: true
    add_index :waiver_acceptances, :waiver_signing_link_id, algorithm: :concurrently, if_not_exists: true
    add_index :waiver_acceptances, [:ticket_id, :event_waiver_id, :holder_generation, :pass_admission_number],
      unique: true, where: "ticket_id IS NOT NULL",
      name: "index_waiver_acceptances_on_ticket_waiver_generation",
      algorithm: :concurrently, if_not_exists: true
    add_index :waiver_acceptances, [:order_id, :event_waiver_id],
      unique: true, where: "ticket_id IS NULL",
      name: "index_waiver_acceptances_on_order_and_waiver_legacy",
      algorithm: :concurrently, if_not_exists: true
    remove_index :waiver_acceptances, name: "index_waiver_acceptances_on_order_id_and_event_waiver_id",
      algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :waiver_acceptances, [:order_id, :event_waiver_id],
      unique: true,
      name: "index_waiver_acceptances_on_order_id_and_event_waiver_id",
      algorithm: :concurrently, if_not_exists: true
    remove_index :waiver_acceptances, name: "index_waiver_acceptances_on_order_and_waiver_legacy",
      algorithm: :concurrently, if_exists: true
    remove_index :waiver_acceptances, name: "index_waiver_acceptances_on_ticket_waiver_generation",
      algorithm: :concurrently, if_exists: true
    remove_index :waiver_acceptances, :waiver_signing_link_id, algorithm: :concurrently, if_exists: true
    remove_index :waiver_acceptances, :ticket_id, algorithm: :concurrently, if_exists: true
  end
end
