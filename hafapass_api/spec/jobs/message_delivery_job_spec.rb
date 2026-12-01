require "rails_helper"

RSpec.describe MessageDeliveryJob do
  let(:delivery) { create(:message_delivery) }

  it "records the provider id and sends with one durable delivery" do
    allow(EmailService).to receive(:send_delivery_payload).and_return({ id: "email_provider_123" })

    described_class.new.perform(delivery.id)

    expect(EmailService).to have_received(:send_delivery_payload).with(delivery)
    expect(delivery.reload).to have_attributes(status: "sent", provider_id: "email_provider_123", attempts: 1)
  end

  it "records a failure without changing the idempotency key" do
    original_key = delivery.idempotency_key
    allow(EmailService).to receive(:send_delivery_payload).and_raise(StandardError, "provider unavailable")

    expect { described_class.new.perform(delivery.id) }.to raise_error(StandardError, "provider unavailable")

    expect(delivery.reload).to have_attributes(status: "failed", attempts: 1, idempotency_key: original_key)
    expect(delivery.last_error).to include("provider unavailable")
  end

  it "suppresses a recipient after a prior hard bounce" do
    create(:message_delivery, order: delivery.order, recipient: delivery.recipient.upcase, status: :bounced)
    allow(EmailService).to receive(:send_delivery_payload)

    described_class.new.perform(delivery.id)

    expect(delivery.reload).to be_suppressed
    expect(EmailService).not_to have_received(:send_delivery_payload)
  end

  it "allows essential transactional mail, including cancellation notices, after a complaint" do
    complaint = create(:message_delivery, order: delivery.order, event: delivery.order.event,
      recipient: delivery.recipient.upcase, template: "waitlist_notification", status: :complained)
    expect(complaint).to be_complained
    change = delivery.order.event.event_changes.create!(change_type: "cancelled", occurred_at: Time.current,
      before_data: { status: "published" }, after_data: { status: "cancelled" })
    allow(EmailService).to receive(:prepare_delivery_payload).and_return({ "subject" => "Update", "html" => "Update" })
    allow(EmailService).to receive(:send_delivery_payload).and_return({ simulated: true })

    %w[order_confirmation ticket_delivery refund_notification event_change].each do |template|
      message = create(:message_delivery, order: delivery.order, event: delivery.order.event,
        recipient: delivery.recipient, template: template,
        metadata: template == "event_change" ? { event_change_id: change.id } : {})
      described_class.new.perform(message.id)
      expect(message.reload).to be_sent
    end
    expect(EmailService).to have_received(:send_delivery_payload).exactly(4).times
  end

  it "applies notice complaints only to broadcasts, for both single and batched suppression checks" do
    create(:message_delivery, recipient: delivery.recipient, template: "event_change", status: :complained)
    candidates = %w[event_change pass_event_change event_update communication_campaign].map do |template|
      create(:message_delivery, template: template, recipient: delivery.recipient)
    end

    blocked = candidates.select { |item| %w[event_update communication_campaign].include?(item.template) }
    expect(candidates.select(&:suppressed_recipient?)).to match_array(blocked)
    expect(MessageDelivery.suppressed_recipient_ids(candidates)).to eq(blocked.map(&:id).to_set)
  end

  it "keeps a marketing unsubscribe scoped to commercial templates" do
    event = delivery.order.event
    MarketingUnsubscribe.create!(organization: event.organization, email: delivery.recipient.downcase,
      unsubscribed_at: Time.current)
    commercial = create(:message_delivery, order: delivery.order, event: event,
      recipient: delivery.recipient, template: "communication_campaign")
    expect(commercial.marketing_unsubscribed?).to be(true)
    delivery.update!(event: event)
    allow(EmailService).to receive(:prepare_delivery_payload).and_return({ "subject" => "Receipt", "html" => "Receipt" })
    allow(EmailService).to receive(:send_delivery_payload).and_return({ simulated: true })

    described_class.new.perform(delivery.id)

    expect(delivery.reload).to be_sent
    expect(EmailService).to have_received(:send_delivery_payload).once
  end

  it "suppresses every template after a hard bounce" do
    create(:message_delivery, order: delivery.order, recipient: delivery.recipient, status: :bounced)
    allow(EmailService).to receive(:send_delivery_payload)

    MessageDelivery::EMAIL_TEMPLATE_CLASSIFICATION.each_key do |template|
      message = create(:message_delivery, order: delivery.order, event: delivery.order.event,
        recipient: delivery.recipient, template: template)
      expect(message.suppressed_recipient?).to be(true), template
    end
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_suppressed
    expect(EmailService).not_to have_received(:send_delivery_payload)
  end

  it "propagates a provider-rejected address to transactional mail without a provider message id" do
    rejected = create(:message_delivery, order: delivery.order, recipient: delivery.recipient)
    allow(EmailService).to receive(:send_delivery_payload)
      .and_raise(Resend::Error::InvalidRequestError.new("Recipient address does not exist", 422))

    expect { described_class.new.perform(rejected.id) }.to raise_error(Resend::Error::InvalidRequestError)
    expect(rejected.reload).to be_suppressed
    expect(rejected.metadata["provider_address_invalid"]).to be(true)

    candidate = create(:message_delivery, order: delivery.order, recipient: delivery.recipient,
      template: "refund_notification")
    expect(candidate.suppressed_recipient?).to be(true)
    described_class.new.perform(candidate.id)
    expect(candidate.reload).to be_suppressed
    expect(EmailService).to have_received(:send_delivery_payload).once
  end

  it "batches the suppressed-recipient check with the same answers as the per-row check" do
    other = "complainer@example.com"
    create(:message_delivery, order: delivery.order, recipient: delivery.recipient, status: :bounced)
    create(:message_delivery, order: delivery.order, recipient: other, status: :complained)
    candidates = [
      create(:message_delivery, order: delivery.order, recipient: " #{delivery.recipient.upcase}", status: :failed),
      create(:message_delivery, order: delivery.order, recipient: other, status: :failed),
      create(:message_delivery, order: delivery.order, recipient: other, status: :failed, template: "communication_campaign"),
      create(:message_delivery, order: delivery.order, recipient: "clean@example.com", status: :failed)
    ]

    expected = candidates.select(&:suppressed_recipient?).map(&:id)
    expect(expected).to contain_exactly(candidates[0].id, candidates[2].id)
    expect(MessageDelivery.suppressed_recipient_ids(candidates).to_a).to match_array(expected)
    expect(MessageDelivery.suppressed_recipient_ids([])).to be_empty
  end

  it "never sends to a reserved placeholder address" do
    delivery.update_columns(recipient: GuestListEntry::PLACEHOLDER_EMAIL)
    allow(EmailService).to receive(:send_delivery_payload)

    described_class.new.perform(delivery.id)

    expect(delivery.reload).to have_attributes(status: "cancelled", attempts: 0)
    expect(EmailService).not_to have_received(:send_delivery_payload)
  end

  it "cancels a queued legacy cosmetic event-change email before delivery" do
    change = delivery.order.event.event_changes.create!(change_type: "rescheduled", occurred_at: Time.current)
    EventChange.where(id: change.id).update_all(change_type: "customized")
    delivery.update!(template: "event_change", metadata: { event_change_id: change.id })
    allow(EmailService).to receive(:send_delivery_payload)

    described_class.new.perform(delivery.id)

    expect(delivery.reload).to have_attributes(status: "cancelled", attempts: 0)
    expect(EmailService).not_to have_received(:send_delivery_payload)
  end

  it "reauthorizes campaign deliveries after committing their send lease" do
    event = create(:event, :published)
    organization = event.organization
    organization.update!(marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910", marketing_address_certified_at: Time.current)
    order = create(:order, event: event, marketing_opt_in: true)
    sender = create(:user)
    campaign = create(:communication_campaign, event: event, status: :sending, sent_by_user: sender)
    membership = create(:organization_membership, organization: organization, user: sender, role: :marketer)
    message = create(:message_delivery, event: event, order: order, communication_campaign: campaign,
      requested_by: sender, template: "communication_campaign", recipient: order.buyer_email,
      metadata: { subject: campaign.subject, body: campaign.body, mailing_address: organization.marketing_mailing_address, organizer_name: organization.name })
    job = described_class.new
    allow(EmailService).to receive(:send_delivery_payload)
    allow(job).to receive(:dispatch_with_campaign_authorization).and_wrap_original do |method, *args, &block|
      expect(message.reload.send_lease_token).to be_present
      OrganizationTeam.revoke!(membership: membership, actor: event.organizer_profile.user)
      method.call(*args, &block)
    end
    job.perform(message.id)
    expect(message.reload).to have_attributes(status: "cancelled", send_lease_token: nil, provider_outcome_unknown: false)
    expect(message.last_error).to include("no longer has permission")
    expect(EmailService).not_to have_received(:send_delivery_payload)
    expect(campaign.reload).to have_attributes(status: "failed", sent_at: nil,
      last_error: CommunicationCampaign::AUTHORIZATION_ERROR)
    expect(AuditLog.where(auditable: campaign, action: "campaign.reauthorization_failed", outcome: "failed")).to exist
  end

  it "preserves uncertain acceptance when cancelling a revoked campaign sender" do
    event = create(:event)
    message = create(:message_delivery, event: event, template: "communication_campaign", requested_by: nil,
      provider_outcome_unknown: true)
    result = described_class.new.send(:dispatch_with_campaign_authorization, message, true) { raise "Must not send" }
    expect(result).to eq(:authorization_cancelled)
    expect(message.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true)
  end
  it "does not let an obsolete delivery cancel a reviewed future campaign schedule" do
    event = create(:event)
    campaign = create(:communication_campaign, event: event, status: :scheduled,
      scheduled_at: 1.day.from_now, scheduled_by_user: event.organizer_profile.user)
    message = create(:message_delivery, event: event, communication_campaign: campaign,
      template: "communication_campaign", requested_by: nil)
    result = described_class.new.send(:dispatch_with_campaign_authorization, message, false) { raise "Must not send" }
    expect(result).to eq(:authorization_cancelled)
    expect(message.reload).to be_cancelled
    expect(campaign.reload).to be_scheduled
    expect(AuditLog.where(auditable: campaign, action: "campaign.reauthorization_failed", outcome: "failed")).to exist
  end
end
