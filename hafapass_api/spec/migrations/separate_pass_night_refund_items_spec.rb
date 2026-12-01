# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160200_separate_pass_night_refund_items")

RSpec.describe SeparatePassNightRefundItems do
  let(:order) { create(:order, :completed) }
  let(:nights) { Array.new(3) { create(:event, :published) } }
  let!(:parent) { create(:ticket, order: order) }

  def add_nights(events)
    events.each { |night| create(:ticket, order: order, ticket_type: parent.ticket_type, event: night, parent_ticket: parent) }
  end

  def migrate_down
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
  end

  after do
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } unless Ticket.connection.column_exists?(:tickets, :pass_night_event_ids)
    Ticket.reset_column_information
    EventCancellationRefundItem.reset_column_information
  end

  it "refuses to roll back while a pass has a bonus night added after purchase, keeping the basis" do
    add_nights(nights)
    parent.update_columns(pass_night_event_ids: nights.first(2).map(&:id).sort)

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /night was added after purchase.*fix forward/)
    expect(parent.reload.pass_night_event_ids).to eq(nights.first(2).map(&:id).sort)
  end

  it "rolls back when every recorded basis matches what running up again would rebuild" do
    add_nights(nights)
    parent.update_columns(pass_night_event_ids: nights.map(&:id).sort)

    expect { migrate_down }.not_to raise_error
    expect(Ticket.connection.column_exists?(:tickets, :pass_night_event_ids)).to be(false)
  end

  it "refuses to roll back while a pass-night item exists, even with a matching basis" do
    add_nights(nights)
    parent.update_columns(pass_night_event_ids: nights.map(&:id).sort)
    run = create(:event, :cancelled).create_event_cancellation_refund_run!(started_by: create(:user))
    item = EventCancellationRefundItem.create!(pass_night_run: run, order: order, kind: :pass_night, amount_cents: 1000,
      pass_ticket_shares: { parent.id.to_s => 1000 })

    expect { migrate_down }.to raise_error(ActiveRecord::IrreversibleMigration, /Pass-night refund items exist/)
    expect(item.reload).to have_attributes(pass_night_run_id: run.id, event_cancellation_refund_run_id: nil)
  end
end
