# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160100_scope_cancellation_refund_items_to_run")

RSpec.describe ScopeCancellationRefundItemsToRun do
  it "refuses to roll back once a pass order has items for two cancelled nights, and keeps them" do
    order = create(:order, :completed)
    runs = Array.new(2) { create(:event, :cancelled).create_event_cancellation_refund_run!(started_by: create(:user)) }
    runs.each do |run|
      EventCancellationRefundItem.create!(pass_night_run: run, order: order, kind: :pass_night, amount_cents: 1000,
        pass_ticket_shares: { "1" => 1000 })
    end

    expect do
      ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /more than one run.*fix forward/)
    expect(EventCancellationRefundItem.where(order: order).count).to eq(2)
    expect(ActiveRecord::Base.connection.index_exists?(:event_cancellation_refund_items, [:event_cancellation_refund_run_id, :order_id],
      name: "index_cancellation_refund_items_on_run_and_order")).to be(true)
  end

  it "refuses to roll back while a single pass-night item exists" do
    order = create(:order, :completed)
    run = create(:event, :cancelled).create_event_cancellation_refund_run!(started_by: create(:user))
    EventCancellationRefundItem.create!(pass_night_run: run, order: order, kind: :pass_night, amount_cents: 1000,
      pass_ticket_shares: { "1" => 1000 })

    expect do
      ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /Pass-night refund items exist/)
    expect(EventCancellationRefundItem.where(order: order).count).to eq(1)
  end
end
