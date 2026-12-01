# frozen_string_literal: true

class ReleaseInventoryAllocationsJob < ApplicationJob
  def perform
    at = Time.current
    due = InventoryAllocation.where(auto_release_at: ..at)
      .where(Arel.sql(InventoryAllocation::UNASSIGNED_POSITIVE_SQL, at: at))
    due.find_each do |allocation|
      InventoryAllocationManager.new(allocation).release!(due_at: at)
    end
  end
end
