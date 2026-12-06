# frozen_string_literal: true

class AddRosterMailDeliveryLaneAndReferences < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_column :message_deliveries, :delivery_lane, :string, limit: 32, default: "standard", null: false
    add_column :message_deliveries, :roster_participant_ticket_id, :bigint
    add_column :message_deliveries, :supersedes_message_delivery_id, :bigint
    add_column :message_deliveries, :release_reference, :string, limit: 128
    add_column :message_deliveries, :correction_reference, :string, limit: 128
    add_column :message_deliveries, :superseded_at, :datetime
    add_column :message_deliveries, :superseded_reason, :string, limit: 64

    add_column :roster_participant_tickets, :confirmation_released_at, :datetime
    add_column :roster_participant_tickets, :confirmation_released_by_id, :bigint
    add_column :roster_participant_tickets, :confirmation_release_reference, :string, limit: 128
    add_column :roster_participant_tickets, :active_message_delivery_id, :bigint
    add_column :roster_participant_tickets, :last_corrected_at, :datetime
    add_column :roster_participant_tickets, :last_corrected_by_id, :bigint
    add_column :roster_participant_tickets, :last_correction_reference, :string, limit: 128

    add_index :message_deliveries, [:event_id, :delivery_lane],
      name: "index_message_deliveries_on_event_id_and_delivery_lane",
      algorithm: :concurrently
    add_index :message_deliveries, :roster_participant_ticket_id,
      name: "index_message_deliveries_on_roster_participant_ticket_id",
      where: "roster_participant_ticket_id IS NOT NULL",
      algorithm: :concurrently
    add_index :message_deliveries, :supersedes_message_delivery_id,
      unique: true,
      name: "index_message_deliveries_on_supersedes_unique",
      where: "supersedes_message_delivery_id IS NOT NULL",
      algorithm: :concurrently

    add_index :roster_participant_tickets, :active_message_delivery_id,
      name: "index_roster_participant_tickets_on_active_message_delivery_id",
      where: "active_message_delivery_id IS NOT NULL",
      algorithm: :concurrently
    add_index :roster_participant_tickets, [:event_id, :confirmation_state],
      name: "index_roster_participant_tickets_on_event_and_conf_state",
      algorithm: :concurrently

    add_foreign_key :message_deliveries, :roster_participant_tickets,
      column: :roster_participant_ticket_id, on_delete: :restrict, validate: false
    add_foreign_key :message_deliveries, :message_deliveries,
      column: :supersedes_message_delivery_id, on_delete: :restrict, validate: false

    add_foreign_key :roster_participant_tickets, :users,
      column: :confirmation_released_by_id, on_delete: :restrict, validate: false
    add_foreign_key :roster_participant_tickets, :users,
      column: :last_corrected_by_id, on_delete: :restrict, validate: false
    add_foreign_key :roster_participant_tickets, :message_deliveries,
      column: :active_message_delivery_id, on_delete: :restrict, validate: false

    add_check_constraint :message_deliveries,
      "delivery_lane::text = ANY (ARRAY['standard'::character varying::text, 'bulk_transactional'::character varying::text])",
      name: "message_deliveries_delivery_lane_valid",
      validate: false
    add_check_constraint :message_deliveries,
      "supersedes_message_delivery_id IS NULL OR supersedes_message_delivery_id <> id",
      name: "message_deliveries_no_self_supersede",
      validate: false
    add_check_constraint :message_deliveries,
      "(superseded_at IS NULL AND superseded_reason IS NULL) OR (superseded_at IS NOT NULL AND superseded_reason IS NOT NULL)",
      name: "message_deliveries_superseded_consistency",
      validate: false
  end

  def down
    remove_check_constraint :message_deliveries, name: "message_deliveries_superseded_consistency"
    remove_check_constraint :message_deliveries, name: "message_deliveries_no_self_supersede"
    remove_check_constraint :message_deliveries, name: "message_deliveries_delivery_lane_valid"

    remove_foreign_key :roster_participant_tickets, column: :active_message_delivery_id
    remove_foreign_key :roster_participant_tickets, column: :last_corrected_by_id
    remove_foreign_key :roster_participant_tickets, column: :confirmation_released_by_id
    remove_foreign_key :message_deliveries, column: :supersedes_message_delivery_id
    remove_foreign_key :message_deliveries, column: :roster_participant_ticket_id

    remove_index :roster_participant_tickets, name: "index_roster_participant_tickets_on_event_and_conf_state", algorithm: :concurrently
    remove_index :roster_participant_tickets, name: "index_roster_participant_tickets_on_active_message_delivery_id", algorithm: :concurrently
    remove_index :message_deliveries, name: "index_message_deliveries_on_supersedes_unique", algorithm: :concurrently
    remove_index :message_deliveries, name: "index_message_deliveries_on_roster_participant_ticket_id", algorithm: :concurrently
    remove_index :message_deliveries, name: "index_message_deliveries_on_event_id_and_delivery_lane", algorithm: :concurrently

    safety_assured do
      remove_column :roster_participant_tickets, :last_correction_reference
      remove_column :roster_participant_tickets, :last_corrected_by_id
      remove_column :roster_participant_tickets, :last_corrected_at
      remove_column :roster_participant_tickets, :active_message_delivery_id
      remove_column :roster_participant_tickets, :confirmation_release_reference
      remove_column :roster_participant_tickets, :confirmation_released_by_id
      remove_column :roster_participant_tickets, :confirmation_released_at

      remove_column :message_deliveries, :superseded_reason
      remove_column :message_deliveries, :superseded_at
      remove_column :message_deliveries, :correction_reference
      remove_column :message_deliveries, :release_reference
      remove_column :message_deliveries, :supersedes_message_delivery_id
      remove_column :message_deliveries, :roster_participant_ticket_id
      remove_column :message_deliveries, :delivery_lane
    end
  end
end
