# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Organizer::RosterMailController", type: :request do
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:platform_admin) { create(:user, role: :admin) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa de Marianas 2027",
      status: :published,
      max_capacity: 500,
      starts_at: 7.days.from_now,
      ends_at: 7.days.from_now + 8.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp Pass",
      price_cents: 0,
      quantity_available: 100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Bulk Hold", purpose: "comps", quantity: 80) }
  let(:late_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Late Hold", purpose: "comps", quantity: 20) }
  let!(:roster_config) do
    RosterImports::ConfigurationManager.configure!(
      organization: organization,
      event: event,
      actor: owner,
      ticket_type_id: athlete_type.id,
      bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id
    )
  end

  def with_mail_release_enabled(enabled = true)
    previous = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = enabled ? "true" : nil
    yield
  ensure
    previous.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = previous
  end

  def issue_participant!(name:, email:, member_id:)
    res = RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: name,
      email: email,
      member_id: member_id,
      idempotency_key: "req-#{member_id}-#{SecureRandom.uuid}"
    )
    RosterParticipantTicket.find_by!(order_id: res.order.id)
  end

  def auth_headers_for(user, extra = {})
    allow(ClerkAuthenticator).to receive(:verify).with("token-#{user.id}").and_return({
      "sub" => user.clerk_id,
      "email" => user.email
    })
    {
      "Authorization" => "Bearer token-#{user.id}",
      "X-Organization-Id" => organization.id.to_s
    }.merge(extra)
  end

  before do
    clear_enqueued_jobs
    EmailRateSlot.delete_all
    allow(EmailRateSlot).to receive(:sleep)
  end

  it "enforces owner/event-manager authorization (refusing platform admin without org/event role) and sets Cache-Control: no-store" do
    get "/api/v1/organizer/events/#{event.id}/roster_mail", headers: auth_headers_for(platform_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "returns mail_release_enabled=false by default and refuses release mutations while disabled" do
    pt = issue_participant!(name: "API Athlete", email: "api@example.test", member_id: "API-1")
    org_headers = auth_headers_for(owner)

    with_mail_release_enabled(false) do
      get "/api/v1/organizer/events/#{event.id}/roster_mail", headers: org_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["mail_release_enabled"]).to be(false)
      expect(body.dig("counts", "held")).to eq(1)

      post "/api/v1/organizer/events/#{event.id}/roster_mail/release",
        params: { participant_ticket_ids: [pt.id] },
        headers: org_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("roster_mail_release_disabled")
    end
  end

  it "supports release, recipient correction, unknown replay, reconciliation, and single replacement via organizer endpoints" do
    pt = issue_participant!(name: "Lifecycle Athlete", email: "wrong@example.test", member_id: "API-2")
    org_headers = auth_headers_for(owner)

    with_mail_release_enabled(true) do
      # 1. Status & quota
      get "/api/v1/organizer/events/#{event.id}/roster_mail", headers: org_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["mail_release_enabled"]).to be(true)
      expect(response.parsed_body.dig("quota", "sufficient_headroom_for_held")).to be(true)
      expect(response.parsed_body["quota"]).not_to have_key("rate_slot_available_at")

      # 2. Release held ticket
      post "/api/v1/organizer/events/#{event.id}/roster_mail/release",
        params: { participant_ticket_ids: [pt.id], release_reference: "api-release-1" },
        headers: org_headers
      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body["released_count"]).to eq(1)
      first_delivery_id = response.parsed_body["items"].first["delivery_id"]

      # 3. Correct verified unsent recipient
      post "/api/v1/organizer/events/#{event.id}/roster_mail/correct_recipient",
        params: { participant_ticket_id: pt.id, new_email: "fixed@example.test", reason: "Verified typo" },
        headers: org_headers
      expect(response).to have_http_status(:accepted)
      second_delivery_id = response.parsed_body["replacement_delivery_id"]
      expect(second_delivery_id).not_to eq(first_delivery_id)
      expect(MessageDelivery.find(first_delivery_id).status).to eq("cancelled")

      # 4. Simulate unknown outcome on replacement -> replay_unknown -> reconcile not_sent -> authorize_replacement
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout, "timeout")
      MessageDeliveryJob.perform_now(second_delivery_id)

      post "/api/v1/organizer/events/#{event.id}/roster_mail/replay_unknown",
        params: { delivery_id: second_delivery_id },
        headers: org_headers
      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body["delivery_id"]).to eq(second_delivery_id)

      post "/api/v1/organizer/events/#{event.id}/roster_mail/reconcile",
        params: { delivery_id: second_delivery_id, outcome: "not_sent", rotate_credentials: true },
        headers: org_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["credentials_rotated"]).to be(true)

      post "/api/v1/organizer/events/#{event.id}/roster_mail/authorize_replacement",
        params: { delivery_id: second_delivery_id },
        headers: org_headers
      expect(response).to have_http_status(:accepted)
      third_delivery_id = response.parsed_body["replacement_delivery_id"]
      expect(third_delivery_id).not_to eq(second_delivery_id)

      # Second replacement for same delivery returns 409
      post "/api/v1/organizer/events/#{event.id}/roster_mail/authorize_replacement",
        params: { delivery_id: second_delivery_id },
        headers: org_headers
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_replaced")
    end
  end

  it "redacts erased participant name, email, and last_error from GET /roster_mail including active_delivery (SF2 / SF-A)" do
    pt = issue_participant!(name: "Erased Secret Athlete", email: "erased-secret@example.test", member_id: "API-ERASE-1")
    org_headers = auth_headers_for(owner)

    with_mail_release_enabled(true) do
      post "/api/v1/organizer/events/#{event.id}/roster_mail/release",
        params: { participant_ticket_ids: [pt.id], release_reference: "erase-redaction-check" },
        headers: org_headers
      expect(response).to have_http_status(:accepted)
      delivery_id = response.parsed_body["items"].first["delivery_id"]
      delivery = MessageDelivery.find(delivery_id)
      # Verify the delivery row holds raw recipient email and an error containing that email prior to async redaction
      expect(delivery.recipient).to eq("erased-secret@example.test")
      delivery.update!(last_error: "550 5.1.1 Mailbox unavailable for erased-secret@example.test")

      # Mark participant ticket erased
      pt.update!(status: "erased", confirmation_state: "erased", erased_at: Time.current)

      get "/api/v1/organizer/events/#{event.id}/roster_mail", headers: org_headers
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("erased-secret@example.test")
      expect(response.body).not_to include("Erased Secret Athlete")

      row = response.parsed_body["participant_tickets"].find { |item| item["id"] == pt.id }
      expect(row).to be_present
      expect(row["display_name"]).to be_nil
      expect(row["recipient_email"]).to be_nil
      expect(row["can_release"]).to be(false)
      expect(row["can_correct"]).to be(false)
      expect(row.dig("active_delivery", "id")).to eq(delivery_id)
      expect(row.dig("active_delivery", "recipient")).to be_nil
      expect(row.dig("active_delivery", "last_error")).to be_nil
    end
  end

  it "rejects explicit release requests exceeding MAX_BATCH_LIMIT (500) with 422 batch_too_large (SF-2)" do
    org_headers = auth_headers_for(owner)

    with_mail_release_enabled(true) do
      post "/api/v1/organizer/events/#{event.id}/roster_mail/release",
        params: { participant_ticket_ids: (1..501).to_a },
        headers: org_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("batch_too_large")
    end
  end
end
