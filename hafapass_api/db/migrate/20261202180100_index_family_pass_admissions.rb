# frozen_string_literal: true

class IndexFamilyPassAdmissions < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  OLD_INDEX = "index_tickets_on_parent_ticket_id_and_event_id"
  NEW_INDEX = "index_tickets_on_pass_night_and_admission"
  CONDITION = "parent_ticket_id IS NOT NULL"

  def up
    ensure_unique_index(NEW_INDEX, [:parent_ticket_id, :event_id, :pass_admission_number])
    remove_index :tickets, name: OLD_INDEX, algorithm: :concurrently, if_exists: true
  end

  def down
    if select_value("SELECT 1 FROM tickets WHERE parent_ticket_id IS NOT NULL AND pass_admission_number > 1 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Family admissions are already issued"
    end

    ensure_unique_index(OLD_INDEX, [:parent_ticket_id, :event_id])
    remove_index :tickets, name: NEW_INDEX, algorithm: :concurrently, if_exists: true
  end

  private

  def ensure_unique_index(name, columns)
    index = connection.indexes(:tickets).find { |candidate| candidate.name == name }
    return if index&.valid

    # A timed-out concurrent build can leave its catalog entry invalid.
    remove_index :tickets, name: name, algorithm: :concurrently if index
    add_index :tickets, columns, name: name, unique: true, where: CONDITION, algorithm: :concurrently
  end
end
