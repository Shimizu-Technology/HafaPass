# frozen_string_literal: true

class IndexAdmissionIdEvidence < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_admission_actions_on_ticket_day_id_evidence"

  def up
    index = connection.indexes(:admission_actions).find { |item| item.name == INDEX }
    down if index && !index.valid?
    add_index :admission_actions, [:ticket_id, :occupancy_day, :received_at], order: { received_at: :desc },
      where: "id_check_outcome IS NOT NULL", name: INDEX, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :admission_actions, name: INDEX, algorithm: :concurrently, if_exists: true
  end
end
