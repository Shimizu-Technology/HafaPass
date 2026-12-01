# frozen_string_literal: true

class InventoryAllocationDraw < ApplicationRecord
  belongs_to :inventory_allocation
  belongs_to :inventory_hold
end
