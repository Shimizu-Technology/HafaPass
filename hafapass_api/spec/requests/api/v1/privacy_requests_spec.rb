require "rails_helper"

RSpec.describe "Privacy requests and holds", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:buyer) { create(:user) }
  let(:admin) { create(:user, :admin) }
  let(:order) { create(:order, user: buyer, buyer_email: buyer.email) }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend::Emails).to receive(:send) { { id: SecureRandom.uuid } }
    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([buyer.email.downcase])
  end

  it "lets an authenticated buyer submit a request and prevents another user reading the queue" do
    post "/api/v1/me/privacy_requests", params: { kind: "access" }, headers: auth_headers(buyer)
    expect(response).to have_http_status(:created)
    expect(PrivacyRequest.last.user).to eq(buyer)

    get "/api/v1/admin/privacy_requests", headers: auth_headers(buyer)
    expect(response).to have_http_status(:forbidden)
  end

  it "requires a current signed guest order link" do
    guest = create(:order)
    post "/api/v1/guest_privacy_requests", params: { kind: "deletion", order_id: guest.id,
      guest_token: "bad" }
    expect(response).to have_http_status(:forbidden)

    token = GuestOrderAccess.issue!(guest)
    post "/api/v1/guest_privacy_requests", params: { kind: "deletion", order_id: guest.id,
      guest_token: token }
    expect(response).to have_http_status(:created)
    expect(PrivacyRequest.last.order).to eq(guest)
    expect(PrivacyRequest.last.verified?).to be(false)
  end

  it "answers a guest promptly with a retryable error when the code email times out" do
    guest = create(:order)
    allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq("60")
    expect(response.parsed_body).to include("retryable" => true, "error" => /couldn't send your code/)
  end

  it "requires durable acceptance before activating a new challenge" do
    guest = create(:order)
    allow(EmailService).to receive(:send_guest_privacy_challenge_now).and_return({ id: "unpersisted" })

    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }

    expect(response).to have_http_status(:service_unavailable)
    expect(PrivacyRequest.last).to have_attributes(status: "blocked", guest_challenge_digest: nil)
  end

  it "keeps the original signed link deadline when a longer link exists for the order" do
    guest = create(:order)
    short_expiry = 2.minutes.from_now.change(usec: 0)
    short_token = GuestOrderAccess.issue!(guest, expires_at: short_expiry)
    GuestOrderAccess.issue!(guest, expires_at: 1.day.from_now)
    code = nil
    allow(Resend::Emails).to receive(:send) do |payload, **_options|
      code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
      { id: "short-link-accepted" }
    end

    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: short_token }

    expect(response).to have_http_status(:created)
    item = PrivacyRequest.last
    expect(item.guest_challenge_expires_at).to eq(short_expiry)
    travel_to(short_expiry) do
      expect(GuestOrderAccess.find(GuestOrderAccess.credential_for(guest.reload))).to eq(guest)
      post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: code }
      expect(response).to have_http_status(:forbidden)
    end
    expect(item.reload.guest_challenge_attempts).to eq(0)
  end

  it "preserves uncertainty and returns 503 when the provider response has no message ID" do
    guest = create(:order)
    allow(Resend::Emails).to receive(:send).and_return("unrecognized synthetic response")

    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.body).not_to include("unrecognized synthetic response")
    item = PrivacyRequest.last
    expect(item).to have_attributes(status: "blocked", guest_challenge_digest: nil)
    expect(MessageDelivery.find_by!(privacy_request: item)).to have_attributes(status: "failed", provider_id: nil,
      provider_outcome_unknown: true, send_lease_token: nil)
  end

  it "handles an HTTParty transport failure without leaving the guest challenge active" do
    guest = create(:order)
    allow(Resend::Emails).to receive(:send).and_raise(HTTParty::NetworkError, "Synthetic transport details")

    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.body).not_to include("Synthetic transport details")
    item = PrivacyRequest.last
    expect(item).to have_attributes(status: "blocked", guest_challenge_digest: nil)
    delivery = MessageDelivery.find_by!(privacy_request: item)
    expect(delivery).to have_attributes(status: "failed", provider_id: nil, provider_outcome_unknown: true,
      send_lease_token: nil, send_lease_expires_at: nil, last_error: "HTTParty::NetworkError")
    expect(RuntimeRecoveryJob.recoverable_deliveries).not_to include(delivery)
  end

  it "returns a sanitized 503 without simulation when deployed email is disabled" do
    guest = create(:order)
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(EmailService).to receive(:configured?).and_return(false)
    expect(Resend::Emails).not_to receive(:send)

    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to be_nil
    expect(PrivacyRequest.last).to have_attributes(status: "blocked", guest_challenge_digest: nil)
  end

  it "does not convert a database error to a guest challenge response" do
    guest = create(:order)
    allow(MessageDelivery).to receive(:find_or_create_by!).and_raise(ActiveRecord::StatementInvalid)
    expect(Resend::Emails).not_to receive(:send)

    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
        guest_token: GuestOrderAccess.issue!(guest) }
    end.to raise_error(ActiveRecord::StatementInvalid)
    expect(PrivacyRequest.last.guest_challenge_digest).to be_nil
  end

  it "durably closes a timed-out code email without activating or replaying it, so a retry starts clean" do
    guest = create(:order)
    token = GuestOrderAccess.issue!(guest)
    timed_out_code = nil
    allow(Resend::Emails).to receive(:send) do |payload, **_opts|
      timed_out_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
      raise Net::ReadTimeout
    end

    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
    end.to change(PrivacyRequest, :count).by(1)
      .and change(MessageDelivery, :count).by(1)
      .and change(AuditLog, :count).by(1)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq("60")
    expect(response.parsed_body).to include("retryable" => true, "error" => /couldn't send your code/)

    failed_request = PrivacyRequest.order(:id).last
    expect(failed_request).to have_attributes(
      status: "blocked",
      guest_challenge_digest: nil,
      guest_challenge_expires_at: nil
    )
    expect(failed_request.result).to include("challenge_delivery_failed" => true, "retryable" => true)
    expect(AuditLog.where(action: "privacy_request.submitted", auditable: failed_request)).to exist
    failed_delivery = MessageDelivery.find_by!(privacy_request: failed_request)
    expect(failed_delivery).to have_attributes(
      status: "failed",
      provider_outcome_unknown: true,
      last_error: "Net::ReadTimeout",
      send_lease_token: nil,
      send_lease_expires_at: nil
    )
    expect(failed_delivery.retryable?).to be(false)
    expect(MessageDelivery.retryable).not_to include(failed_delivery)
    expect(RuntimeRecoveryJob.recoverable_deliveries).not_to include(failed_delivery)

    # A code that reached the inbox despite the timeout can never verify the failed request.
    expect(timed_out_code).to match(/\A\d{6}\z/)
    post "/api/v1/guest_privacy_requests/#{failed_request.id}/verify", params: { code: timed_out_code }
    expect(response).to have_http_status(:forbidden)

    retry_code = nil
    allow(Resend::Emails).to receive(:send) do |payload, **_opts|
      retry_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
      { id: "re_privacy_retry" }
    end
    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
    end.to change(PrivacyRequest, :count).by(1)
    expect(response).to have_http_status(:created)
    request_row = PrivacyRequest.find(response.parsed_body["id"])
    expect(request_row.id).not_to eq(failed_request.id)
    expect(AuditLog.where(action: "privacy_request.submitted", auditable: request_row)).to exist
    expect(MessageDelivery.find_by!(privacy_request: request_row)).to have_attributes(status: "sent", provider_id: "re_privacy_retry")

    post "/api/v1/guest_privacy_requests/#{request_row.id}/verify", params: { code: retry_code }
    expect(response).to have_http_status(:ok)
    expect(request_row.reload.verified?).to be(true)
  end

  it "caps a trickling provider response at a total deadline and leaves no active or replayable challenge" do
    guest = create(:order)
    stub_const("EmailService::GUEST_CHALLENGE_SEND_DEADLINE", 0.3)
    # Each chunk arrives well inside a per-read timeout, but the exchange never finishes.
    transport_elapsed = nil
    allow(Resend::Emails).to receive(:send) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      200.times { sleep 0.02 }
      { id: "re_too_late" }
    ensure
      transport_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
        guest_token: GuestOrderAccess.issue!(guest) }
    end.to change(PrivacyRequest, :count).by(1)
      .and change(MessageDelivery, :count).by(1)
      .and change(AuditLog, :count).by(1)
    expect(transport_elapsed).to be < 2
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq("60")
    expect(response.parsed_body).to include("retryable" => true)
    failed_request = PrivacyRequest.order(:id).last
    expect(failed_request).to have_attributes(status: "blocked", guest_challenge_digest: nil, guest_challenge_expires_at: nil)
    failed_delivery = MessageDelivery.find_by!(privacy_request: failed_request)
    expect(failed_delivery).to have_attributes(status: "failed", provider_outcome_unknown: true)
    expect(RuntimeRecoveryJob.recoverable_deliveries).not_to include(failed_delivery)
  end

  it "requires admin verification before execution and audits the purge setting" do
    privacy_request = PrivacyRequest.create!(kind: "access", user: buyer, requester_email: buyer.email)
    post "/api/v1/admin/privacy_requests/#{privacy_request.id}/execute", headers: auth_headers(admin)
    expect(response).to have_http_status(:conflict)

    post "/api/v1/admin/privacy_requests/#{privacy_request.id}/verify", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(privacy_request.reload.verified_at).to be_present

    SiteSetting.instance.update_columns(retention_purge_enabled: false)
    patch "/api/v1/admin/settings", params: { retention_purge_enabled: true }, headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(SiteSetting.instance.reload.retention_purge_enabled).to be(true)
    expect(AuditLog.where(action: "site_settings.retention_purge_changed", actor_user: admin)).to exist
  end


  it "requires the emailed guest challenge and rejects admin-only verification" do
    guest = create(:order)
    code = nil
    allow(Resend::Emails).to receive(:send) do |payload, **_options|
      code = payload["html"][/<strong>(\d{6})<\/strong>/, 1]
      { id: "guest-privacy-verification" }
    end
    post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
      guest_token: GuestOrderAccess.issue!(guest) }
    item = PrivacyRequest.last
    post "/api/v1/admin/privacy_requests/#{item.id}/verify", headers: auth_headers(admin)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(item.reload.verified?).to be(false)
    post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: "invalid" }
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: code }
    expect(response).to have_http_status(:ok)
    expect(item.reload.verified?).to be(true)
    post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: code }
    expect(response).to have_http_status(:forbidden)
  end

  it "returns only a preview during dry-run even with admin confirmation" do
    item = PrivacyRequest.create!(kind: "access", user: buyer, requester_email: buyer.email,
      status: "verified", verified_at: Time.current, verified_by: admin)
    allow(DataRetention).to receive(:dry_run?).and_return(true)
    allow(EmailService).to receive(:send_privacy_request_confirmation_async)
    post "/api/v1/admin/privacy_requests/#{item.id}/execute", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["dry_run"]).to be(true)
    expect(item.reload.executed_at).to be_nil
    expect(EmailService).not_to have_received(:send_privacy_request_confirmation_async)

    post "/api/v1/admin/privacy_requests/#{item.id}/execute", params: { confirm_dry_run: true },
      headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["dry_run"]).to be(true)
    expect(item.reload.executed_at).to be_nil
  end

  it "returns a write-free preview when the environment forces dry run" do
    item = PrivacyRequest.create!(kind: "deletion", user: buyer, requester_email: buyer.email,
      status: "verified", verified_at: Time.current, verified_by: admin)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DRY_RUN").and_return("true")
    allow(S3Service).to receive(:delete_upload!)
    allow(ClerkIdentity).to receive(:delete_user)
    writes = []
    callback = ->(_name, _started, _finished, _id, payload) {
      writes << payload[:sql] if payload[:sql].to_s.match?(/\A\s*(INSERT|UPDATE|DELETE|ALTER|TRUNCATE)\b/i)
    }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      post "/api/v1/admin/privacy_requests/#{item.id}/execute", params: { confirm_dry_run: true },
        headers: auth_headers(admin)
    end
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["dry_run"]).to be(true)
    expect(writes).to be_empty
    expect(item.reload.executed_at).to be_nil
    expect(S3Service).not_to have_received(:delete_upload!)
    expect(ClerkIdentity).not_to have_received(:delete_user)
  end

  it "throttles guest challenges per order and buyer email" do
    guest = create(:order)
    token = GuestOrderAccess.issue!(guest)
    3.times do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
        guest_token: token }, as: :json
      expect(response).to have_http_status(:created)
    end
    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
        guest_token: token }, as: :json
    end.not_to change(PrivacyRequest, :count)
    expect(response).to have_http_status(:too_many_requests)
  end

  it "throttles guest challenge creation per IP across orders" do
    5.times do
      guest = create(:order)
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id,
        guest_token: GuestOrderAccess.issue!(guest) }
      expect(response).to have_http_status(:created)
    end
    another = create(:order)
    expect do
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: another.id,
        guest_token: GuestOrderAccess.issue!(another) }
    end.not_to change(PrivacyRequest, :count)
    expect(response).to have_http_status(:too_many_requests)
  end

  it "returns only the serialized request on destructive deletion and access POST execute" do
    allow(EmailService).to receive(:configured?).and_return(false)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(S3Service).to receive(:delete_upload!)
    past_order = create(:order, user: buyer, buyer_email: buyer.email, event: create(:event, :past))
    deletion = PrivacyRequest.create!(kind: "deletion", user: buyer, requester_email: buyer.email,
      status: "verified", verified_at: Time.current, verified_by: admin)

    post "/api/v1/admin/privacy_requests/#{deletion.id}/execute", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.keys).to eq(["request"])
    expect(response.parsed_body["dry_run"]).to be_nil
    expect(response.parsed_body["preview"]).to be_nil
    expect(response.parsed_body.dig("request", "status")).to eq("completed")
    expect(past_order.reload.buyer_email).to end_with("@privacy.invalid")

    other_buyer = create(:user)
    access = PrivacyRequest.create!(kind: "access", user: other_buyer, requester_email: other_buyer.email,
      status: "verified", verified_at: Time.current, verified_by: admin)
    post "/api/v1/admin/privacy_requests/#{access.id}/execute", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.keys).to eq(["request"])
    expect(response.parsed_body.dig("request", "status")).to eq("completed")
  end

  it "does not let a buyer place or release a hold" do
    post "/api/v1/admin/legal_holds", params: { scope_type: "order", scope_value: order.id,
      reason: "Preserve for the legal case" }, headers: auth_headers(buyer)
    expect(response).to have_http_status(:forbidden)
    expect(LegalHold.count).to eq(0)
  end
end
