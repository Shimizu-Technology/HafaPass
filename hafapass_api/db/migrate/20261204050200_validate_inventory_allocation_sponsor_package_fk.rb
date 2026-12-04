# frozen_string_literal: true

class ValidateInventoryAllocationSponsorPackageFk < ActiveRecord::Migration[8.1]
  def up
    validate_foreign_key :inventory_allocations, :sponsor_packages
  end

  # The allocation-link migration owns the FK. Leaving it validated is safe.
  def down; end
end
