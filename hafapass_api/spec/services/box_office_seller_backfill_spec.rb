require "rails_helper"
require Rails.root.join("db/migrate/20261104000100_backfill_box_office_sellers")

RSpec.describe BackfillBoxOfficeSellers, :migration_spec do
  it "removes staff ownership, preserves transferred holders and can run twice" do
    seller = create(:user)
    recipient = create(:user)
    order = create(:order, source: "box_office", user: seller)
    original = create(:ticket, order: order, event: order.event, holder_user: seller)
    transferred = create(:ticket, order: order, event: order.event, holder_user: recipient)

    2.times { described_class.new.up }

    expect(order.reload).to have_attributes(user_id: nil, sold_by_id: seller.id)
    expect(original.reload.holder_user_id).to be_nil
    expect(transferred.reload.holder_user).to eq(recipient)
    expect(GuestOrderAccess.find(GuestOrderAccess.issue!(order))).to eq(order)
  end

  it "keeps the seller as holder of a ticket they received through an accepted transfer" do
    seller = create(:user)
    order = create(:order, source: "box_office", user: seller)
    returned = create(:ticket, order: order, event: order.event, holder_user: seller)
    create(:ticket_transfer, ticket: returned, status: :accepted, accepted_by_user: seller, recipient_email: seller.email)

    described_class.new.up

    expect(order.reload.user_id).to be_nil
    expect(returned.reload.holder_user).to eq(seller)
  end
end
