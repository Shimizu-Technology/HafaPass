# frozen_string_literal: true

# Night summary ID-check accounting reads accepted admission actions grouped by
# event, service day, kind and recorded outcome. The partial concurrent index
# serves those bucket counts and keeps the probe column list small.
class IndexAdmissionActionsForNightSummary < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_admission_actions_on_event_day_id_check_outcome"

  def up
    index = connection.indexes(:admission_actions).find { |item| item.name == INDEX }
    down if index && !index.valid?
    # Five columns, covering the night-summary group-by (event, service day,
    # kind, result, outcome) exactly for an index-only scan. The partial
    # predicate limits size to actions that carry recorded ID evidence.
    safety_assured do
      add_index :admission_actions, [:event_id, :occupancy_day, :kind, :result, :id_check_outcome],
        where: "id_check_outcome IS NOT NULL", name: INDEX, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    remove_index :admission_actions, name: INDEX, algorithm: :concurrently, if_exists: true
  end
end
