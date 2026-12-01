# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160300_index_pass_night_refund_items")

# A full rollback runs this migration's down first, and its concurrent index
# drop commits outside a transaction. It must refuse before dropping anything
# whenever a later step of the rollback would refuse, so the rollback sequence
# stops at its first step with the index, bases and refund items intact.
RSpec.describe IndexPassNightRefundItems do
  let(:order) { create(:order, :completed) }
  let(:nights) { Array.new(3) { create(:event, :published) } }
  let(:index_name) { "index_cancellation_refund_items_on_pass_run_and_order" }

  def migrate_down
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
  end

  def pass_index_present?
    ActiveRecord::Base.connection.index_exists?(:event_cancellation_refund_items, [:pass_night_run_id, :order_id], name: index_name)
  end

  def pass_with_nights(basis:)
    parent = create(:ticket, order: order)
    nights.each { |night| create(:ticket, order: order, ticket_type: parent.ticket_type, event: night, parent_ticket: parent) }
    parent.update_columns(pass_night_event_ids: basis.map(&:id).sort)
    parent
  end

  def refund_items(count)
    Array.new(count) do
      run = create(:event, :cancelled).create_event_cancellation_refund_run!(started_by: create(:user))
      EventCancellationRefundItem.create!(pass_night_run: run, order: order, kind: :pass_night, amount_cents: 1000,
        pass_ticket_shares: { "1" => 1000 })
    end
  end

  def expect_intact(parent, items, basis)
    expect(pass_index_present?).to be(true)
    expect(parent.reload.pass_night_event_ids).to eq(basis.map(&:id).sort)
    expect(EventCancellationRefundItem.where(id: items.map(&:id)).count).to eq(items.size)
  end

  it "refuses before any change while a pass has a bonus night and one refund item" do
    parent = pass_with_nights(basis: nights.first(2))
    items = refund_items(1)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /night was added after purchase/)
    expect_intact(parent, items, nights.first(2))
  end

  it "refuses before any change while a pass has a bonus night and items in two runs" do
    parent = pass_with_nights(basis: nights.first(2))
    items = refund_items(2)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /more than one run/)
    expect_intact(parent, items, nights.first(2))
  end

  it "refuses before any change once an order has items in two runs, with a matching basis" do
    parent = pass_with_nights(basis: nights)
    items = refund_items(2)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /more than one run/)
    expect_intact(parent, items, nights)
  end

  it "refuses before any change while one pass-night item exists, with a matching basis" do
    parent = pass_with_nights(basis: nights)
    items = refund_items(1)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /Pass-night refund items exist.*fix forward/)
    expect_intact(parent, items, nights)
  end
end
