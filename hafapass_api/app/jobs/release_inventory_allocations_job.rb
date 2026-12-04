# frozen_string_literal: true

class ReleaseInventoryAllocationsJob < ApplicationJob
  def perform
    at = Time.current
    InventoryAllocation.due_for_release(at: at, cutoff: at).find_each do |allocation|
      package_id = allocation.sponsor_package_id ||
        InventoryAllocationManager.new(allocation).release!(due_at: at)
      # A hold linked after selection is redispatched after generic locks commit.
      Sponsors::PackageManager.release_due!(allocation.id, package_id: package_id, due_at: at) if package_id
    rescue ActiveRecord::RecordNotFound
      # An organizer deleted the hold after the sweep selected it.
      next
    rescue StandardError => error
      Rails.logger.error({ event: "inventory_allocation_release_failed", allocation_id: allocation.id,
        error_class: error.class.name }.to_json)
    end
  end
end
