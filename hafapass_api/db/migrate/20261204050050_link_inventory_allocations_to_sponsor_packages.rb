# frozen_string_literal: true

class LinkInventoryAllocationsToSponsorPackages < ActiveRecord::Migration[8.1]
  def up
    # Avoid pausing checkout behind a queued exclusive lock on allocations.
    safety_assured { execute "LOCK TABLE inventory_allocations IN ACCESS EXCLUSIVE MODE NOWAIT" }
    add_reference :inventory_allocations, :sponsor_package, index: false, foreign_key: { validate: false }
  end

  def down
    safety_assured { execute "LOCK TABLE inventory_allocations, sponsor_packages IN ACCESS EXCLUSIVE MODE NOWAIT" }
    remove_reference :inventory_allocations, :sponsor_package, index: false, foreign_key: true
  end
end
