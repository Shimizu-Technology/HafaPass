# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrderRecoveryRequestJob, type: :job do
  it "uses the emails queue and caps email-only recovery at 100 orders" do
    expect(described_class.queue_name).to eq("emails")
    expect(described_class::MAX_RECOVERY_ORDERS).to eq(100)
  end

  it "counts every non-failed MessageDelivery status toward the cooldown and allows retry after failure" do
    order = create(:order, user: nil, buyer_email: "states@example.com")
    allow(EmailService).to receive(:send_order_recovery_async)

    MessageDelivery.statuses.each_key do |status|
      next if status == "failed"

      delivery = create(:message_delivery, order: order, event: order.event, template: "order_recovery",
        recipient: "states@example.com", status: status)

      described_class.perform_now(email: "states@example.com")
      expect(EmailService).not_to have_received(:send_order_recovery_async),
        "expected status #{status.inspect} to enforce cooldown"
      delivery.destroy!
    end

    create(:message_delivery, order: order, event: order.event, template: "order_recovery",
      recipient: "states@example.com", status: :failed)

    described_class.perform_now(email: "states@example.com")
    expect(EmailService).to have_received(:send_order_recovery_async).once.with(order)
  end

  it "skips an order that was claimed by a user before the order lock was acquired" do
    user = create(:user)
    order = create(:order, user: nil, buyer_email: "claimed@example.com")
    allow(EmailService).to receive(:send_order_recovery_async)

    allow_any_instance_of(described_class).to receive(:find_recoverable_orders).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      Order.where(id: order.id).update_all(user_id: user.id)
      result
    end

    described_class.perform_now(email: "claimed@example.com")

    expect(EmailService).not_to have_received(:send_order_recovery_async)
  end
end
