# frozen_string_literal: true

class AddDeliveryContentPurgeCandidateIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :message_deliveries, [:content_finalized_at, :id],
      where: "content_finalized_at IS NOT NULL AND content_purged_at IS NULL",
      name: "idx_message_deliveries_content_purge_candidates",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :message_deliveries,
      name: "idx_message_deliveries_content_purge_candidates",
      algorithm: :concurrently,
      if_exists: true
  end
end
