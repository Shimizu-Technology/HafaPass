# frozen_string_literal: true

class TrackEventNoticeDispatchRecoveryAndRecipients < ActiveRecord::Migration[8.0]
  def change
    add_column :event_notice_dispatches, :recovery_attempts, :integer, default: 0, null: false
    add_column :event_notice_dispatches, :recipient_count, :integer
  end
end
