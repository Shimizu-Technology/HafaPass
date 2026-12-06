# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Admin dispute evidence packet export", type: :request do
  let(:admin) { create(:user, :admin) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, title: "Copa Night 1") }
  let(:ticket_type) { create(:ticket_type, event: event, name: "GA", price_cents: 5000, quantity_available: 50) }
  let(:order) do
    create(
      :order,
      event: event,
      status: :completed,
      buyer_name: "Kiana Torres",
      buyer_email: "kiana@example.com",
      subtotal_cents: 5000,
      service_fee_cents: 350,
      total_cents: 5350,
      buyer_terms_version: PolicyRegistry.version,
      buyer_terms_digest: Digest::SHA256.hexdigest("terms-v1"),
      buyer_terms_accepted_at: Time.utc(2026, 10, 1, 1, 0, 0),
      checkout_ip_digest: Digest::SHA256.hexdigest("ip-salt")
    )
  end
  let!(:ticket) { create(:ticket, order: order, event: event, ticket_type: ticket_type, attendee_name: "Kiana Torres") }
  let!(:guest_token) { GuestOrderAccess.issue!(order) }
  let!(:dispute) do
    Dispute.create!(
      order: order,
      provider: "stripe",
      provider_dispute_id: "dp_req_test_42",
      amount_cents: 5350,
      currency: "usd",
      status: :open,
      reason: "fraudulent",
      opened_at: Time.utc(2026, 10, 5, 3, 0, 0)
    )
  end

  describe "authorization" do
    it "returns 401 for unauthenticated requests" do
      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet", params: { format: "pdf" }

      expect(response).to have_http_status(:unauthorized)
      expect(AuditLog.where(action: "dispute.evidence_packet_exported")).not_to exist
    end

    it "returns 403 for organizer, event staff, support staff, and regular buyers" do
      organizer = profile.user
      staff = create(:user)
      EventStaffAssignment.create!(
        organization: organization,
        event: event,
        user: staff,
        role: :scanner,
        status: :active,
        assigned_by_user: organizer
      )
      support = create(:user, role: :support)
      buyer = create(:user)

      [organizer, staff, support, buyer].each do |user|
        %w[json pdf].each do |fmt|
          get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet",
            params: { format: fmt },
            headers: auth_headers(user)
          expect(response).to have_http_status(:forbidden)
        end
      end

      expect(AuditLog.where(action: "dispute.evidence_packet_exported")).not_to exist
    end
  end

  describe "admin exports" do
    it "exports JSON with no-store, attachment disposition, audit log, and zero secret leakage" do
      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet",
        params: { format: "json" },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/json")
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["Content-Disposition"]).to include("hafapass-dispute-evidence-dp_req_test_42.json")

      body = JSON.parse(response.body)
      expect(body.dig("dispute", "provider_dispute_id")).to eq("dp_req_test_42")
      expect(body.dig("order", "reference")).to eq(order.reference)
      expect(body.dig("buyer_terms", "accepted")).to be(true)
      expect(body["checkout_ip_digest"]).to eq(order.checkout_ip_digest)

      expect(response.body).not_to include(ticket.qr_code, ticket.scan_credential, ticket.display_credential, guest_token)

      audit = AuditLog.where(action: "dispute.evidence_packet_exported", auditable: dispute).sole
      expect(audit).to have_attributes(
        actor_user: admin,
        organization: organization,
        event: event
      )
      expect(audit.metadata).to eq(
        "dispute_id" => dispute.id,
        "order_id" => order.id,
        "format" => "json"
      )
      expect(JSON.generate(audit.metadata)).not_to include("kiana@example.com", "Kiana Torres", guest_token, ticket.qr_code)
      expect(AuditActions.visible_to?("dispute.evidence_packet_exported", :org_owner)).to be(false)
    end

    it "exports PDF with no-store, attachment disposition, audit log, and zero secret leakage" do
      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet",
        params: { format: "pdf" },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["Content-Disposition"]).to include("hafapass-dispute-evidence-dp_req_test_42.pdf")
      expect(response.body).to start_with("%PDF")

      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("dp_req_test_42", order.reference, "Copa Night 1", "Kiana Torres")
      expect(text).not_to include(ticket.qr_code, ticket.scan_credential, ticket.display_credential, guest_token)

      audit = AuditLog.where(action: "dispute.evidence_packet_exported", auditable: dispute).sole
      expect(audit.metadata).to eq(
        "dispute_id" => dispute.id,
        "order_id" => order.id,
        "format" => "pdf"
      )
    end

    it "omits current refund clauses from JSON and PDF exports when the accepted policy version is not current" do
      order.update!(buyer_terms_version: "2000-01-legacy-terms")

      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet", params: { format: "json" }, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      refund_policy = JSON.parse(response.body).fetch("refund_policy")
      expect(refund_policy).to include(
        "policy_version" => "2000-01-legacy-terms",
        "matches_current_registry" => false,
        "accepted_document_available" => false,
        "title" => nil,
        "default_rule" => nil,
        "chargeback_clause" => nil
      )

      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet", params: { format: "pdf" }, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
      expect(text).to include("Accepted Version Matches Registry: No", "Unavailable for the accepted version")
      expect(text).not_to include("Each event's organizer sets its refund rules")
    end

    it "defaults to json when format is omitted" do
      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/json")
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(JSON.parse(response.body).dig("dispute", "provider_dispute_id")).to eq("dp_req_test_42")
    end

    it "returns 404 for a nonexistent dispute without creating an audit log" do
      get "/api/v1/admin/disputes/999999/evidence_packet",
        params: { format: "pdf" },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:not_found)
      expect(AuditLog.where(action: "dispute.evidence_packet_exported")).not_to exist
    end

    it "returns 422 for an unsupported format without creating an audit log" do
      get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet",
        params: { format: "xml" },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:unprocessable_content)
      expect(AuditLog.where(action: "dispute.evidence_packet_exported")).not_to exist
    end

    it "fails closed with 500 and returns no packet bytes when audit logging raises" do
      allow(AuditLogger).to receive(:record!).and_raise(AuditLogger::WriteError, "Audit record could not be saved")

      env_config = Rails.application.env_config
      prev_show_exceptions = env_config["action_dispatch.show_exceptions"]
      prev_show_detailed = env_config["action_dispatch.show_detailed_exceptions"]
      env_config["action_dispatch.show_exceptions"] = :all
      env_config["action_dispatch.show_detailed_exceptions"] = false

      begin
        %w[json pdf].each do |fmt|
          get "/api/v1/admin/disputes/#{dispute.id}/evidence_packet",
            params: { format: fmt },
            headers: auth_headers(admin)

          expect(response).to have_http_status(:internal_server_error)
          expect(response.headers["Content-Disposition"]).to be_nil
          expect(response.body).not_to start_with("%PDF")
          expect(response.body).not_to include("dp_req_test_42", order.reference, "Kiana Torres", order.checkout_ip_digest)
        end
      ensure
        env_config["action_dispatch.show_exceptions"] = prev_show_exceptions
        env_config["action_dispatch.show_detailed_exceptions"] = prev_show_detailed
      end

      expect(AuditLog.where(action: "dispute.evidence_packet_exported")).not_to exist
    end
  end
end
