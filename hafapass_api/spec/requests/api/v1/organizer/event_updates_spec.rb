# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Operational event updates", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile, :verified) }
  let(:event) { create(:event, :published, organizer_profile: profile, title: "FD tournament") }
  let(:owner) { profile.user }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => event.organization_id.to_s) }
  let(:path) { "/api/v1/organizer/events/#{event.id}/event_updates" }
  let(:message) { "Storm delay. Tip-off is at 8 PM.\nUse the east entrance." }
  let!(:order) { create(:order, :completed, event: event, buyer_email: "buyer@example.test") }

  def preview(body = message, auth: headers)
    post "#{path}/preview", params: { body: body }, headers: auth, as: :json
    response.parsed_body["confirmation_token"]
  end

  def confirm(token, body = message, auth: headers)
    post path, params: { body: body, confirmation_token: token }, headers: auth, as: :json
  end

  it "previews, confirms once, audits full text, and shows the update to its buyer" do
    token = preview
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("body" => message, "recipient_count" => 1)
    expect(event.event_updates).to be_empty

    expect { confirm(token) }.to change(EventUpdate, :count).by(1)
    expect(response).to have_http_status(:accepted)
    update = event.event_updates.sole
    expect(AuditLog.find_by!(action: "event.update_queued", auditable: update).after_data)
      .to eq("body" => message, "recipient_count" => 1)
    expect(DispatchEventNoticeJob).to have_been_enqueued.with(update.notice_dispatch.id).at(:no_wait)
    expect { confirm(token) }.not_to change(EventUpdate, :count)
    expect(response).to have_http_status(:accepted)

    get path, headers: headers
    expect(response.parsed_body.fetch("updates").sole).to include("body" => message)

    guest_token = GuestOrderAccess.issue!(order)
    get "/api/v1/orders/#{order.id}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("latest_event_update")).to include("body" => message, "event_title" => event.title)

    2.times { DispatchEventNoticeJob.perform_now(update.notice_dispatch.id) }
    delivery = MessageDelivery.find_by!(template: "event_update", event: event)
    expect(delivery.recipient).to eq(order.buyer_email)
    payload = EmailService.prepare_delivery_payload(delivery)
    expect(payload.fetch("subject")).to eq("Event update: FD tournament")
    expect(payload.fetch("html")).to include("From #{event.organization.name}", "8 PM.<br>Use the east entrance.",
      PublicSiteUrl.event(event))
    expect(payload.fetch("html")).not_to include("guest_token")
  end

  it "rejects blank, long, sensitive and linked content without creating dispatches" do
    [" ", "a" * 501, "Use https://sale.example.test", "Visit sale.example.test", "password: never-log-this"].each do |body|
      expect { preview(body) }.not_to change(EventNoticeDispatch, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("invalid_body")
    end
  end

  it "binds the preview to the text and accepts it when new sales change the audience" do
    token = preview
    confirm(token, "Different text")
    expect(response).to have_http_status(:conflict)

    new_order = create(:order, :completed, event: event, buyer_email: "new-buyer@example.test")
    confirm(token)
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to include("recipient_count" => 1, "dispatched_at" => nil)

    DispatchEventNoticeJob.perform_now(event.event_updates.sole.notice_dispatch.id)
    expect(MessageDelivery.where(event: event, template: "event_update").pluck(:recipient))
      .to contain_exactly(order.buyer_email, new_order.buyer_email)
    get path, headers: headers
    expect(response.parsed_body.fetch("updates").sole).to include(
      "recipient_count" => 2, "dispatched_at" => be_present
    )
  end

  it "expires a preview ten minutes after it was issued" do
    token = preview
    travel 11.minutes do
      confirm(token)
      expect(response).to have_http_status(:conflict)
      expect(event.event_updates).to be_empty
    end
  end

  %i[sales_suspended_at organizer_sales_suspended_at].each do |column|
    it "refuses previews and confirmations while #{column} is set" do
      token = preview
      event.update!(column => Time.current)
      get path, headers: headers
      expect(response.parsed_body.fetch("can_send")).to be(false)
      preview
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("sales_suspended")
      confirm(token)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("sales are suspended")
      expect(event.event_updates).to be_empty
    end
  end

  it "lets an admin redact update and audit text while preserving metadata and cancelling unsent email" do
    confirm(preview)
    update = event.event_updates.sole
    DispatchEventNoticeJob.perform_now(update.notice_dispatch.id)
    delivery = MessageDelivery.find_by!(template: "event_update", event: event)
    before_metadata = update.attributes.except("body")
    expect(update.update(body: "Unauthorized edit")).to be(false)

    redact_path = "/api/v1/admin/event_updates/#{update.id}/redact"
    patch redact_path, headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(update.reload.body).to eq(message)

    admin = create(:user, role: :admin)
    2.times do
      patch redact_path, headers: auth_headers(admin)
      expect(response).to have_http_status(:no_content)
    end
    expect(update.reload.body).to eq("[removed]")
    expect(update.attributes.except("body")).to eq(before_metadata)
    audit = AuditLog.find_by!(action: "event.update_queued", auditable: update)
    expect(audit.after_data).to eq("body" => "[removed]", "recipient_count" => 1)
    redaction = AuditLog.where(action: "event.update_body_redacted", auditable: update).sole
    expect(redaction.actor_user).to eq(admin)
    expect(redaction.after_data).not_to have_key("body")

    MessageDeliveryJob.perform_now(delivery.id)
    expect(delivery.reload).to be_cancelled
    expect(delivery.outbound_payload).to be_blank
    get path, headers: headers
    expect(response.parsed_body.fetch("updates").sole.fetch("body")).to eq("[removed]")
  end

  it "allows organization managers but rejects marketers and event-only managers" do
    %i[manager marketer box_office].each do |role|
      member = create(:user)
      create(:organization_membership, organization: event.organization, user: member, role: role)
      if role == :box_office
        create(:event_staff_assignment, event: event, organization: event.organization, user: member, role: :manager)
      end
      auth = auth_headers(member).merge("X-Organization-Id" => event.organization_id.to_s)
      token = preview(auth: auth)
      expect(response).to have_http_status(role == :manager ? :ok : :forbidden)
      confirm(token, auth: auth)
      expect(response).to have_http_status(role == :manager ? :accepted : :forbidden)
    end
  end

  it "blocks sends when an event ends between preview and confirmation" do
    token = preview
    event.update!(starts_at: 2.hours.ago, ends_at: 1.hour.ago, doors_open_at: 3.hours.ago)
    confirm(token)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("unavailable")
    expect(event.event_updates).to be_empty
  end

  it "shows buyers the latest readable update, skipping a redacted one" do
    earlier = event.event_updates.create!(actor_user: owner, body: "Doors open at 6 PM.",
      organizer_name: event.organization.name, recipient_count: 1, confirmation_key: "earlier", created_at: 2.hours.ago)
    later = event.event_updates.create!(actor_user: owner, body: "Call this number for a refund.",
      organizer_name: event.organization.name, recipient_count: 1, confirmation_key: "redacted", created_at: 1.hour.ago)
    later.update_columns(body: EventUpdate::REDACTED_BODY) # what admin redaction leaves behind

    expect(EventUpdate.latest_for(event.id)).to include(id: earlier.id, body: "Doors open at 6 PM.")
  end

  it "enforces a rolling per-event limit at preview and confirmation" do
    token = preview
    EventUpdate::DAILY_LIMIT.times do |index|
      event.event_updates.create!(actor_user: owner, body: "Earlier update #{index}",
        organizer_name: event.organization.name, recipient_count: 1, confirmation_key: "previous-#{index}")
    end
    preview
    expect(response).to have_http_status(:too_many_requests)
    confirm(token)
    expect(response).to have_http_status(:too_many_requests)
    expect(event.event_updates.count).to eq(EventUpdate::DAILY_LIMIT)
  end

  it "uses the same attendance and suppression rules without marketing consent" do
    type = create(:ticket_type, event: event, attendee_info_mode: "name_and_email")
    create(:ticket, event: event, order: order, ticket_type: type, attendee_email: "friend@example.test")
    complaint = create(:order, :completed, event: event, buyer_email: "complained@example.test")
    create(:message_delivery, order: complaint, event: event, recipient: complaint.buyer_email, template: "event_change", status: :complained)
    waitlisted = create(:order, :completed, event: event, buyer_email: "waitlisted@example.test")
    create(:message_delivery, recipient: waitlisted.buyer_email, template: "waitlist_notification", status: :complained)
    MarketingUnsubscribe.create!(organization: event.organization, email: order.buyer_email, unsubscribed_at: Time.current)

    token = preview
    expect(response.parsed_body.fetch("recipient_count")).to eq(3)
    confirm(token)

    DispatchEventNoticeJob.perform_now(event.event_updates.sole.notice_dispatch.id)
    expect(MessageDelivery.where(event: event, template: "event_update").pluck(:recipient))
      .to contain_exactly(order.buyer_email, "friend@example.test", waitlisted.buyer_email)
  end
end
