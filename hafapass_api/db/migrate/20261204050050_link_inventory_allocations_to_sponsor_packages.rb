# frozen_string_literal: true

class LinkInventoryAllocationsToSponsorPackages < ActiveRecord::Migration[8.1]
  def up
    # Wait for the allocation lock in a separate transaction from the new-table FK locks.
    add_reference :inventory_allocations, :sponsor_package, index: false, foreign_key: { validate: false }
  end

  def down
    remove_reference :inventory_allocations, :sponsor_package, index: false, foreign_key: true
  end
end
