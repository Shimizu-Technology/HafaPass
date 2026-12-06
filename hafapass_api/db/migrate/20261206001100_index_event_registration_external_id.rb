# frozen_string_literal: true

class IndexEventRegistrationExternalId < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_events_on_external_id"

  def up
    safety_assured { execute "SET lock_timeout = '2s'" }
    existing = connection.indexes(:events).find { |index| index.name == INDEX_NAME }
    return if existing&.valid?

    # PostgreSQL can leave an invalid index after a timed-out concurrent build.
    remove_index :events, name: INDEX_NAME, algorithm: :concurrently if existing
    add_index :events, :external_id, unique: true, where: "external_id IS NOT NULL",
      algorithm: :concurrently, name: INDEX_NAME
  ensure
    safety_assured { execute "RESET lock_timeout" }
  end

  def down
    safety_assured { execute "SET lock_timeout = '2s'" }
    remove_index :events, name: INDEX_NAME, algorithm: :concurrently
  ensure
    safety_assured { execute "RESET lock_timeout" }
  end
end
