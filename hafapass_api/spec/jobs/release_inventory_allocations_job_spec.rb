# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReleaseInventoryAllocationsJob do
  def due_hold(type, **attributes)
    hold = type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Retail", quantity: 1, purpose: "box_office",
      auto_release_at: 15.minutes.ago, **attributes)
    hold
  end

  it "releases a legacy location hold, skips settled holds, and notifies the waitlist" do
    event = create(:event, :published, box_office_locations: ["Door", "Retail"])
    type = create(:ticket_type, event: event, quantity_available: 2)
    settled = due_hold(type)
    InventoryAllocationManager.new(settled).release!
    stale = due_hold(type, quantity: 2, sales_location: "Retail")
    event.update_columns(box_office_locations: [{ name: "Door", admits_at_door: true }])
    entry = create(:waitlist_entry, event: event, ticket_type: type)
    allow(WaitlistDelivery).to receive(:address_ready?).and_return(true)
    allow(EmailService).to receive(:send_waitlist_notification_async)
    allow(InventoryAllocationManager).to receive(:new).and_call_original
    expect(InventoryAllocationManager).not_to receive(:new).with(settled)

    described_class.perform_now

    expect(stale.reload.released_quantity).to eq(2)
    expect(entry.reload).to be_notified
    expect(EmailService).to have_received(:send_waitlist_notification_async).with(entry).once
  end

  it "logs a failed hold, continues the batch, and exposes the overdue hold to operations" do
    type = create(:ticket_type)
    failed = due_hold(type)
    released = due_hold(type)
    allow(InventoryAllocationManager).to receive(:new).and_call_original
    manager = instance_double(InventoryAllocationManager)
    allow(InventoryAllocationManager).to receive(:new).with(failed).and_return(manager)
    allow(manager).to receive(:release!).and_raise(InventoryAllocationManager::Invalid)
    allow(Rails.logger).to receive(:error).and_call_original
    allow(Sentry).to receive(:capture_message)

    described_class.perform_now
    OperationalAlertJob.perform_now

    expect(failed.reload.released_quantity).to eq(0)
    expect(released.reload.released_quantity).to eq(1)
    expect(Rails.logger).to have_received(:error).with(a_string_including(
      '"event":"inventory_allocation_release_failed"', %("allocation_id":#{failed.id})))
    expect(Sentry).to have_received(:capture_message).with("Operational alert: overdue_inventory_allocation_releases",
      hash_including(extra: { count: 1 }))
  end
end
