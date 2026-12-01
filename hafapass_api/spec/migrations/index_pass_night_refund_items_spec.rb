# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160300_index_pass_night_refund_items")

# A full rollback runs this migration's down first, and its concurrent index
# drop commits outside a transaction. It must refuse before dropping anything
# whenever a later step of the rollback would refuse.
RSpec.describe IndexPassNightRefundItems do
  let(:order) { create(:order, :completed) }
  let(:index_name) { "index_cancellation_refund_items_on_pass_run_and_order" }

  def migrate_down
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
  end

  def pass_index_present?
    ActiveRecord::Base.connection.index_exists?(:event_cancellation_refund_items, [:pass_night_run_id, :order_id], name: index_name)
  end

  it "refuses before dropping the index while a pass has a bonus night, even with one refund item" do
    nights = Array.new(3) { create(:event, :published) }
    parent = create(:ticket, order: order)
    nights.each { |night| create(:ticket, order: order, ticket_type: parent.ticket_type, event: night, parent_ticket: parent) }
    parent.update_columns(pass_night_event_ids: nights.first(2).map(&:id).sort)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /night was added after purchase/)
    expect(pass_index_present?).to be(true)
  end

  it "refuses before dropping the index once a pass order has items in two runs" do
    runs = Array.new(2) { create(:event, :cancelled).create_event_cancellation_refund_run!(started_by: create(:user)) }
    runs.each do |run|
      EventCancellationRefundItem.create!(pass_night_run: run, order: order, kind: :pass_night, amount_cents: 1000,
        pass_ticket_shares: { "1" => 1000 })
    end

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /more than one run/)
    expect(pass_index_present?).to be(true)
  end
end
