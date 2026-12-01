# frozen_string_literal: true

class AddEventNoticeDispatch < ActiveRecord::Migration[8.0]
  def change
    add_column :event_changes, :urgent, :boolean, default: false, null: false

    create_table :event_updates do |t|
      t.references :event, null: false, foreign_key: true, index: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users }
      t.text :body, null: false
      t.string :organizer_name, null: false
      t.integer :recipient_count, null: false
      t.string :confirmation_key, null: false
      t.timestamps
      t.index [:event_id, :created_at, :id]
      t.index [:event_id, :confirmation_key], unique: true
    end

    create_table :event_notice_dispatches do |t|
      t.references :event_change, foreign_key: true, index: { unique: true }
      t.references :event_update, foreign_key: true, index: { unique: true }
      t.datetime :dispatch_at, null: false
      t.datetime :dispatched_at
      t.index [:dispatch_at, :id], where: "dispatched_at IS NULL", name: "index_pending_event_notice_dispatches"
      t.check_constraint "num_nonnulls(event_change_id, event_update_id) = 1", name: "event_notice_dispatch_subject"
    end
  end
end
