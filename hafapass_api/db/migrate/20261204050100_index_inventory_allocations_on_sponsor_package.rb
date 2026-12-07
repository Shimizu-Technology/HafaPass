# frozen_string_literal: true

class IndexInventoryAllocationsOnSponsorPackage < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_inventory_allocations_on_sponsor_package_id"

  def up
    index = connection.indexes(:inventory_allocations).find { |candidate| candidate.name == INDEX_NAME }
    down if index && !index.valid?
    add_index :inventory_allocations, :sponsor_package_id, name: INDEX_NAME,
      where: "sponsor_package_id IS NOT NULL", algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :inventory_allocations, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end
end
