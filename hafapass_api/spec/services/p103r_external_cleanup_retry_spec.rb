# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Phase 1 p1.03r external privacy cleanup retry", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:buyer_email) { "p103r-buyer@example.test" }
  let(:clerk_id) { "user_p103r_secret_987654" }
  let(:buyer) { create(:user, email: buyer_email, clerk_id: clerk_id, first_name: "Lina", last_name: "Cruz") }
  let(:event) { create(:event, :past) }
  let!(:order) { create(:order, user: buyer, buyer_email: buyer_email, buyer_name: "Lina Cruz", event: event) }
  let(:final_key) { "uploads/events/#{event.id}/11111111-2222-3333-4444-555555555555.jpg" }
  let(:source_key) { "pending/events/#{event.id}/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jpg" }
  let(:public_url) { "https://bucket.s3.us-west-2.amazonaws.com/#{final_key}" }
  let(:privacy_request) do
    PrivacyRequest.create!(
      kind: "deletion",
      user: buyer,
      requester_email: buyer_email,
      status: "verified",
      verified_at: Time.current,
      verified_by: admin
    )
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    allow(ENV).to receive(:[]).with("AWS_BUCKET").and_return("bucket")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(EmailService).to receive(:configured?).and_return(false)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(S3Service).to receive(:delete_upload!)
  end

  def create_upload_for_buyer!(attach_cover: true)
    event.update_columns(cover_image_url: public_url) if attach_cover
    ImageUploadReceipt.create!(
      user: buyer,
      organization: event.organization,
      event: event,
      final_key: final_key,
      source_key: source_key,
      public_url: public_url
    )
  end

  describe "encryption at rest, fail-closed write, and zero leakage" do
    it "fails closed before local erasure when encryption is unavailable for a required reference" do
      create_upload_for_buyer!
      allow(EncryptionConfiguration).to receive(:usable?).and_return(false)

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(PrivacyRequestProcessor::Blocked, /encryption/i)

      expect(privacy_request.reload.executed_at).to be_nil
      expect(buyer.reload.clerk_id).to eq(clerk_id)
      expect(buyer.email).to eq(buyer_email)
      expect(order.reload.buyer_email).to eq(buyer_email)
      expect(PrivacyExternalCleanupTarget.count).to eq(0)
    end

    it "stores ciphertext in raw SQL and never leaks references in responses, exports, logs, or audits" do
      upload = create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(Aws::S3::Errors::AccessDenied.new(nil, "secret-key-denied"))

      logged_lines = []
      allow(Rails.logger).to receive(:warn) { |msg| logged_lines << msg.to_s }
      allow(Rails.logger).to receive(:info) { |msg| logged_lines << msg.to_s }
      allow(Rails.logger).to receive(:error) { |msg| logged_lines << msg.to_s }

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      privacy_request.reload

      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.external_cleanup_targets.count).to eq(2)
      expect(privacy_request.external_cleanup_review_at).to be_within(5.seconds).of(7.days.from_now)

      raw_rows = ActiveRecord::Base.connection.select_all(<<~SQL.squish).to_a
        SELECT target_kind, status, encrypted_reference, encrypted_hold_scope
        FROM privacy_external_cleanup_targets
        WHERE privacy_request_id = #{Integer(privacy_request.id)}
      SQL
      expect(raw_rows.size).to eq(2)
      raw_rows.each do |row|
        expect(row["encrypted_reference"]).to be_present
        expect(row["encrypted_hold_scope"]).to be_present
        expect(row["encrypted_reference"]).not_to include(clerk_id, final_key, source_key, public_url, buyer_email)
        expect(row["encrypted_hold_scope"]).not_to include(clerk_id, final_key, source_key, public_url, buyer_email)
      end

      # Admin queue + detail + retry responses never leak raw provider IDs, S3 keys, or buyer email
      get "/api/v1/admin/privacy_requests", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(clerk_id, final_key, source_key, public_url, buyer_email, "secret-key-denied")

      get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(clerk_id, final_key, source_key, public_url, buyer_email, "secret-key-denied")
      ext = response.parsed_body.dig("request", "external_cleanup")
      expect(ext).to include(
        "state" => "action_required",
        "retry_eligible" => true,
        "review_overdue" => false,
        "legacy_reference_missing" => false
      )
      expect(ext.dig("providers", "clerk", "status")).to eq("failed")
      expect(ext.dig("providers", "s3", "status")).to eq("failed")

      # Buyer list and data export stay on explicit safe fields
      other_buyer = create(:user, email: "export-check@example.test")
      allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([other_buyer.email])
      access_req = PrivacyRequest.create!(
        kind: "access",
        user: buyer.reload,
        requester_email: buyer_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      export_json = JSON.generate(PrivacyRequestProcessor.new(access_req).export)
      expect(export_json).not_to include(clerk_id, final_key, source_key, "external_cleanup_lease_token", "encrypted_reference")

      get "/api/v1/me/privacy_requests", headers: auth_headers(buyer.reload)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(clerk_id, final_key, source_key, public_url, "external_cleanup_lease_token")

      # Retrying while still failing emits sanitized audit and logs
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(clerk_id, final_key, source_key, public_url, buyer_email, "secret-key-denied")

      retry_audit = AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).last!
      expect(retry_audit.metadata.to_json).not_to include(clerk_id, final_key, source_key, public_url, buyer_email, "secret-key-denied")
      expect(logged_lines.join("\n")).not_to include(clerk_id, final_key, source_key, public_url, buyer_email, "secret-key-denied")
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
    end
  end

  describe "authorization, switch-off, legal holds, and partial completion" do
    it "requires admin authorization (401 unauthenticated, 403 non-admin)" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup"
      expect(response).to have_http_status(:unauthorized)

      other_user = create(:user)
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(other_user)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses retry when deletion switches are off without calling providers or mutating targets" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      target = privacy_request.external_cleanup_targets.sole

      retry_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { retry_calls += 1; true }
      SiteSetting.instance.update_columns(retention_purge_enabled: false)

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(retry_calls).to eq(0)
      expect(target.reload.status).to eq("failed")
      expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "honors a buyer_email legal hold placed AFTER requester_email was scrubbed" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(privacy_request.reload.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")

      LegalHold.place!(scope_type: "buyer_email", scope_value: buyer_email,
        reason: "Litigation hold placed after local erasure", actor: admin)
      retry_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { retry_calls += 1; true }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to match(/legal hold/i)
      expect(retry_calls).to eq(0)
      expect(privacy_request.external_cleanup_targets.sole.reload.status).to eq("failed")
    end

    it "clears ONLY the settled target's encrypted reference on partial completion and preserves original review date on repeated failure" do
      upload = create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(Aws::S3::Errors::AccessDenied.new(nil, "denied"))

      initial_time = Time.zone.parse("2026-12-01T10:00:00Z")
      travel_to(initial_time) do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end

      privacy_request.reload
      clerk_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user")
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")

      expect(clerk_target.status).to eq("settled")
      expect(clerk_target.raw_encrypted_column_present?(:encrypted_reference)).to be(false)
      expect(clerk_target.raw_encrypted_column_present?(:encrypted_hold_scope)).to be(false)
      expect(s3_target.status).to eq("failed")
      expect(s3_target.last_outcome_code).to eq("permission_denied")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(privacy_request.result["manual_steps"]).to eq(["S3 upload deletion"])
      original_review_at = privacy_request.external_cleanup_review_at
      expect(original_review_at).to eq(initial_time + 7.days)

      # Retry 2 days later still fails: Clerk is NOT called again, confirmation NOT resent, original review date kept!
      clerk_retry_calls = 0
      confirmation_retry_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { clerk_retry_calls += 1; true }
      allow(EmailService).to receive(:send_privacy_request_confirmation_async) { confirmation_retry_calls += 1 }
      travel_to(initial_time + 2.days) do
        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      end
      expect(response).to have_http_status(:ok)
      expect(clerk_retry_calls).to eq(0)
      expect(confirmation_retry_calls).to eq(0)
      expect(privacy_request.reload.external_cleanup_review_at).to eq(original_review_at)
      expect(s3_target.reload.attempt_count).to eq(2)
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
    end

    it "surfaces overdue review without automatic retry or retention removal, then settles cleanly via 404/NoSuchKey and compare-before-clear" do
      upload = create_upload_for_buyer!(attach_cover: true)
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(Net::ReadTimeout)

      initial_time = Time.zone.parse("2026-12-01T10:00:00Z")
      travel_to(initial_time) do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end

      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.status).to eq("uncertain")
      expect(s3_target.last_outcome_code).to eq("transport_timeout")

      # Move past the 7-day review date and even past 8-year scheduled retention:
      # review_overdue becomes true, and scheduled retention MUST preserve the case & encrypted reference!
      overdue_time = initial_time + 8.years
      travel_to(overdue_time) do
        get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("request", "external_cleanup", "review_overdue")).to be(true)

        DataRetentionPurgeJob.perform_now(at: overdue_time)
        expect(privacy_request.reload.retention_anonymized_at).to be_nil
        expect(s3_target.reload.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
        expect(s3_target.status).to eq("uncertain")

        # Organizer replaced the event cover image before retry: compare-before-clear must keep the replacement!
        replacement_url = "https://bucket.s3.us-west-2.amazonaws.com/uploads/events/#{event.id}/replacement.jpg"
        event.update_columns(cover_image_url: replacement_url)

        # Provider confirms object is already absent (404 / NoSuchKey) for the exact bound key
        allow(S3Service).to receive(:delete_upload!).and_raise(Aws::S3::Errors::NoSuchKey.new(nil, "NoSuchKey"))

        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
        expect(response).to have_http_status(:ok)

        privacy_request.reload
        expect(privacy_request.status).to eq("completed")
        expect(privacy_request.result).to eq({})
        expect(privacy_request.external_cleanup_review_at).to be_nil
        expect(s3_target.reload.status).to eq("settled")
        expect(s3_target.last_outcome_code).to eq("verified_absent")
        expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(false)
        expect(s3_target.raw_encrypted_column_present?(:encrypted_hold_scope)).to be(false)
        expect(ImageUploadReceipt.exists?(upload.id)).to be(false)
        expect(event.reload.cover_image_url).to eq(replacement_url)
      end
    end

    it "clears a matching event cover image when S3 upload cleanup settles" do
      upload = create_upload_for_buyer!(attach_cover: true)
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "temporarily unavailable")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(event.reload.cover_image_url).to eq(public_url)

      allow(S3Service).to receive(:delete_upload!)
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(event.reload.cover_image_url).to be_nil
      expect(ImageUploadReceipt.exists?(upload.id)).to be(false)
      expect(privacy_request.reload.status).to eq("completed")
    end

    it "preserves unrelated manual steps and confirmation history when external cleanup settles" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_raise(StandardError, "mail outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      privacy_request.reload
      expect(privacy_request.result["manual_steps"]).to include("Clerk user deletion", "Confirmation email")

      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      confirmation_retry_calls = 0
      allow(EmailService).to receive(:send_privacy_request_confirmation_async) { confirmation_retry_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to eq(["Confirmation email"])
      expect(privacy_request.external_cleanup_targets.sole.reload.status).to eq("settled")
      expect(confirmation_retry_calls).to eq(0)
    end

    it "clearly identifies historical cases without stored references and refuses guessing" do
      legacy = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: "deleted+request-legacy@privacy.invalid",
        status: "partially_completed",
        verified_at: 10.days.ago,
        verified_by: admin,
        executed_at: 10.days.ago,
        executed_by: admin,
        result: { "manual_steps" => ["Clerk user deletion", "Confirmation email"] }
      )

      get "/api/v1/admin/privacy_requests/#{legacy.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      ext = response.parsed_body.dig("request", "external_cleanup")
      expect(ext).to include(
        "state" => "legacy_reference_missing",
        "retry_eligible" => false,
        "legacy_reference_missing" => true,
        "legacy_missing_steps" => ["Clerk user deletion"]
      )
      expect(ext.dig("providers", "clerk", "status")).to eq("legacy_reference_missing")
      expect(response.parsed_body.dig("request", "result", "manual_steps"))
        .to eq(["Clerk user deletion", "Confirmation email"])

      allow(ClerkIdentity).to receive(:delete_user)
      post "/api/v1/admin/privacy_requests/#{legacy.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to match(/no stored encrypted cleanup reference/i)
      expect(ClerkIdentity).not_to have_received(:delete_user)
      expect(legacy.reload.result["manual_steps"]).to eq(["Clerk user deletion", "Confirmation email"])
    end

    it "prevents related-case scrubbing from wiping an unresolved external cleanup case" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(privacy_request.reload.unresolved_external_cleanup?).to be(true)
      # Local erasure scrubbed the first case's requester email. Restore it so the case stays inside
      # related_privacy_requests' requester_email match when the second deletion scrubs related cases.
      privacy_request.update_columns(requester_email: buyer_email)

      # A second deletion request for the same buyer email (e.g. guest order) must NOT scrub the unresolved case!
      other_guest_order = create(:order, user: nil, buyer_email: buyer_email, event: create(:event, :past))
      second_req = PrivacyRequest.create!(
        kind: "deletion",
        order: other_guest_order,
        requester_email: buyer_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      PrivacyRequestProcessor.new(second_req).execute!(actor: admin)

      expect(privacy_request.reload.requester_email).to eq(buyer_email)
      expect(privacy_request.result["manual_steps"]).to eq(["Clerk user deletion"])
      expect(privacy_request.external_cleanup_targets.sole.reload.status).to eq("failed")
      expect(privacy_request.external_cleanup_targets.sole.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "handles a partial upload-only event legal hold by keeping the upload held while settling unheld Clerk cleanup" do
      other_event = create(:event, :past)
      held_upload_key = "uploads/events/#{other_event.id}/#{SecureRandom.uuid}.jpg"
      held_source_key = "pending/events/#{other_event.id}/#{SecureRandom.uuid}.jpg"
      held_upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: other_event.organization,
        event: other_event,
        final_key: held_upload_key,
        source_key: held_source_key,
        public_url: "https://bucket.s3.us-west-2.amazonaws.com/#{held_upload_key}"
      )
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      LegalHold.place!(scope_type: "event", scope_value: other_event.id.to_s,
        reason: "Preserve this upload event under legal hold", actor: admin)

      s3_retry_calls = 0
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!) { s3_retry_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(s3_retry_calls).to eq(0)

      clerk_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user")
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(clerk_target.status).to eq("settled")
      expect(clerk_target.raw_encrypted_column_present?(:encrypted_reference)).to be(false)
      expect(s3_target.status).to eq("held")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(ImageUploadReceipt.exists?(held_upload.id)).to be(true)
      expect(privacy_request.reload.result["manual_steps"]).to eq(["Protected S3 upload"])
    end

    it "rejects retry when an upload receipt was altered to no longer match the bound encrypted reference" do
      upload = create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      upload.update_columns(final_key: "uploads/events/#{event.id}/#{SecureRandom.uuid}.jpg")
      s3_retry_calls = 0
      allow(S3Service).to receive(:delete_upload!) { s3_retry_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(s3_retry_calls).to eq(0)
    end
  end

  describe "status/step synchronization, aborted retry auditing, bucket binding, and timeout budgeting" do
    it "never marks a case completed when deletion is switched off while the initial external cleanup attempt is in flight" do
      create_upload_for_buyer!
      allow(S3Service).to receive(:delete_upload!) do |_key|
        SiteSetting.instance.update_columns(retention_purge_enabled: false)
        nil
      end
      clerk_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { clerk_calls += 1; true }

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      privacy_request.reload

      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to include("S3 upload deletion", "Clerk user deletion")
      expect(privacy_request.external_cleanup_review_at).to be_present
      expect(clerk_calls).to eq(0)
      expect(privacy_request.external_cleanup_targets.unresolved.count).to eq(2)
      privacy_request.external_cleanup_targets.each do |target|
        expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      end
    end

    it "never resurrects stale manual steps when admin retries and settles before confirmation handoff recovery runs" do
      allow(ClerkIdentity).to receive(:delete_user).and_raise(RuntimeError, "simulated crash during initial clerk call")

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(RuntimeError, /simulated crash/)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_handoff_pending"]).to be(true)
      expect(privacy_request.result["pending_external_cleanup_steps"]).to eq(["Clerk user deletion"])
      expect(privacy_request.external_cleanup_targets.sole.status).to eq("uncertain")

      # Admin settles external cleanup via retry BEFORE confirmation handoff recovery runs.
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      privacy_request.reload
      expect(privacy_request.external_cleanup_targets.sole.status).to eq("settled")
      expect(privacy_request.result["manual_steps"]).to be_nil
      expect(privacy_request.result["pending_external_cleanup_steps"]).to be_nil
      expect(privacy_request.status).to eq("partially_completed")

      # Now recovery/handoff runs: zero stale manual steps resurrected and case finishes completed cleanly!
      PrivacyRequestProcessor.new(privacy_request).finish_confirmation_cleanup!
      privacy_request.reload
      expect(privacy_request.status).to eq("completed")
      expect(privacy_request.result).to eq({})
      expect(privacy_request.external_cleanup_review_at).to be_nil
    end

    it "recomputes manual_steps and records a sanitized retry audit when a legal hold interrupts a retry after partial settlement" do
      upload = create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      privacy_request.reload
      expect(privacy_request.result["manual_steps"]).to contain_exactly("S3 upload deletion", "Clerk user deletion")

      # S3 settles first (ordered by target id), then a legal hold is placed before Clerk finishes.
      allow(S3Service).to receive(:delete_upload!)
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        LegalHold.place!(
          scope_type: "buyer_email",
          scope_value: buyer_email,
          reason: "Mid-retry litigation hold after S3 settlement",
          actor: admin
        )
        true
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to eq(["Clerk user deletion"])
      expect(ImageUploadReceipt.exists?(upload.id)).to be(false)
      expect(privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload").status).to eq("settled")
      expect(privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user").status).to eq("uncertain")

      retry_audit = AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).last!
      expect(retry_audit.actor_user_id).to eq(admin.id)
      expect(retry_audit.metadata).to include(
        "aborted" => true,
        "aborted_reason" => "legal_hold",
        "settled_count" => 1,
        "remaining_count" => 1,
        "manual_steps" => ["Clerk user deletion"]
      )
      expect(retry_audit.metadata["attempted_targets"]).to eq([
        { "target_kind" => "s3_upload", "status" => "settled", "outcome_code" => "verified_deleted" }
      ])
      expect(retry_audit.metadata.to_json).not_to include(clerk_id, final_key, source_key, public_url, buyer_email)
    end

    it "recomputes manual_steps and records a sanitized retry audit when deletion is switched off after partial settlement" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      allow(S3Service).to receive(:delete_upload!)
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        SiteSetting.instance.update_columns(retention_purge_enabled: false)
        true
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to eq(["Clerk user deletion"])

      retry_audit = AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).last!
      expect(retry_audit.actor_user_id).to eq(admin.id)
      expect(retry_audit.metadata).to include(
        "aborted" => true,
        "aborted_reason" => "deletion_disabled",
        "settled_count" => 1,
        "remaining_count" => 1
      )
      expect(retry_audit.metadata.to_json).not_to include(clerk_id, final_key, source_key, public_url, buyer_email)
    end

    it "recomputes manual_steps and records a sanitized retry audit when the lease expires after partial settlement" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      allow(S3Service).to receive(:delete_upload!)
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        PrivacyRequest.where(id: privacy_request.id).update_all(external_cleanup_lease_expires_at: 2.seconds.ago)
        true
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to eq(["Clerk user deletion"])
      expect(privacy_request.external_cleanup_lease_token).to be_nil

      retry_audit = AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).last!
      expect(retry_audit.actor_user_id).to eq(admin.id)
      expect(retry_audit.metadata).to include(
        "aborted" => true,
        "aborted_reason" => "lease_expired",
        "settled_count" => 1,
        "remaining_count" => 1
      )
    end

    it "recomputes manual_steps, marks the interrupted target, and records a retry audit on an unexpected error after partial settlement" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      allow(S3Service).to receive(:delete_upload!)
      clerk_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user")
      allow_any_instance_of(PrivacyExternalCleanupSettler).to receive(:execute_provider_io!).and_wrap_original do |orig, work_item, **kwargs|
        raise RuntimeError, "unexpected crash #{clerk_id}" if work_item[:target_id] == clerk_target.id

        orig.call(work_item, **kwargs)
      end

      expect do
        PrivacyRequestProcessor.new(privacy_request).retry_external_cleanup!(actor: admin)
      end.to raise_error(RuntimeError, /unexpected crash/)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to eq(["Clerk user deletion"])
      expect(privacy_request.external_cleanup_lease_token).to be_nil
      expect(privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload").status).to eq("settled")
      clerk_target.reload
      expect(clerk_target.status).to eq("uncertain")
      expect(clerk_target.last_outcome_code).to eq("interrupted")

      retry_audit = AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).last!
      expect(retry_audit.actor_user_id).to eq(admin.id)
      expect(retry_audit.metadata).to include(
        "aborted" => true,
        "aborted_reason" => "unexpected_error",
        "settled_count" => 1,
        "remaining_count" => 1
      )
      expect(retry_audit.metadata.to_json).not_to include(clerk_id, final_key, source_key, public_url, buyer_email)
    end

    it "fails closed without calling S3 delete and keeps encrypted reference intact when the configured S3 bucket changes" do
      upload = create_upload_for_buyer!(attach_cover: true)
      allow(ENV).to receive(:[]).with("AWS_BUCKET").and_return("bucket")
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.decrypted_reference["bucket"]).to eq("bucket")

      # Configured bucket is switched to a different bucket before retry.
      allow(ENV).to receive(:[]).with("AWS_BUCKET").and_return("replacement-prod-bucket")
      s3_calls = 0
      allow(S3Service).to receive(:delete_upload!) { s3_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(s3_calls).to eq(0)

      s3_target.reload
      expect(s3_target.status).to eq("failed")
      expect(s3_target.last_outcome_code).to eq("bucket_mismatch")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
      expect(event.reload.cover_image_url).to eq(public_url)
      expect(privacy_request.reload.status).to eq("partially_completed")
    end

    it "bounds multi-key S3 cleanup strictly to remaining lease time and stops starting calls when <= 1s remains" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      monotonic_now = 1000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }

      observed_contexts = []
      called_keys = []
      allow(S3Service).to receive(:with_deletion_context).and_wrap_original do |orig, **kwargs, &block|
        observed_contexts << kwargs
        orig.call(**kwargs, &block)
      end
      allow(S3Service).to receive(:delete_upload!) do |key|
        called_keys << key
        # Simulate first key taking 29.5s of the 30s lease, leaving 0.5s <= 1s for the second key!
        monotonic_now += 29.5
        nil
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      expect(called_keys).to eq([final_key])
      expect(observed_contexts.size).to eq(1)
      ctx = observed_contexts.first
      expect(ctx[:open_timeout]).to be <= 3.0
      expect(ctx[:open_timeout] + ctx[:read_timeout]).to be <= 10.0

      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.status).to eq("uncertain")
      expect(s3_target.last_outcome_code).to eq("transport_timeout")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "gives a second S3 key that starts with two seconds left a timeout budget inside those two seconds" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      monotonic_now = 1000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }

      observed_contexts = []
      called_keys = []
      allow(S3Service).to receive(:with_deletion_context).and_wrap_original do |orig, **kwargs, &block|
        observed_contexts << kwargs
        orig.call(**kwargs, &block)
      end
      allow(S3Service).to receive(:delete_upload!) do |key|
        called_keys << key
        # The first key takes 28s of the 30s lease, leaving exactly 2s for the second key.
        monotonic_now += 28.0 if key == final_key
        nil
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      expect(called_keys).to eq([final_key, source_key])
      expect(observed_contexts.size).to eq(2)
      second = observed_contexts.last
      expect(second[:open_timeout]).to be > 0
      expect(second[:read_timeout]).to be > 0
      expect(second[:open_timeout] + second[:read_timeout]).to be <= 2.0
      expect(privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload").status).to eq("settled")
    end

    it "launches no S3 DELETE when waiting on the retention lock for the dispatch check uses up the lease" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      monotonic_now = 1000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }
      # The first organization-scoped retention lock is the first key's dispatch check; a LegalHold
      # writer holds it for 29.5s of the 30s lease.
      lock_waited = false
      allow(LegalHold).to receive(:with_retention_lock).and_wrap_original do |orig, **kwargs, &block|
        if kwargs[:organization_id] && !lock_waited
          lock_waited = true
          monotonic_now += 29.5
        end
        orig.call(**kwargs, &block)
      end
      s3_calls = 0
      allow(S3Service).to receive(:delete_upload!) { s3_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      expect(lock_waited).to be(true)
      expect(s3_calls).to eq(0)
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.status).to eq("uncertain")
      expect(s3_target.last_outcome_code).to eq("transport_timeout")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "launches no S3 DELETE when the persisted lease expired while the dispatch check waited on the retention lock" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      lock_waited = false
      allow(LegalHold).to receive(:with_retention_lock).and_wrap_original do |orig, **kwargs, &block|
        if kwargs[:organization_id] && !lock_waited
          lock_waited = true
          # The wall-clock lease runs out during the wait even though the monotonic budget remains.
          PrivacyRequest.where(id: privacy_request.id).update_all(external_cleanup_lease_expires_at: 1.second.ago)
        end
        orig.call(**kwargs, &block)
      end
      s3_calls = 0
      allow(S3Service).to receive(:delete_upload!) { s3_calls += 1 }

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      expect(lock_waited).to be(true)
      expect(s3_calls).to eq(0)
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.status).to eq("uncertain")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(privacy_request.reload.external_cleanup_lease_token).to be_nil
    end
  end

  describe "provider deadlines, retry rotation, handoff ownership, and recoverable finalization" do
    it "stops a provider call that keeps the connection open past its elapsed-time deadline and records it as uncertain" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      allow_any_instance_of(PrivacyExternalCleanupSettler).to receive(:provider_timeout_budget)
        .and_return({ total: 0.3, open_timeout: 0.1, read_timeout: 0.2 })
      # Slow progress never trips a per-read timeout, so only an enclosing deadline ends these calls.
      allow(ClerkIdentity).to receive(:delete_user) { sleep 3; true }
      allow(S3Service).to receive(:delete_upload!) { sleep 3 }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(response).to have_http_status(:ok)
      expect(elapsed).to be < 2.5
      privacy_request.external_cleanup_targets.each do |target|
        expect(target.status).to eq("uncertain")
        expect(target.last_outcome_code).to eq("transport_timeout")
        expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      end
      expect(privacy_request.reload.status).to eq("partially_completed")
    end

    it "rotates retries past targets that keep exhausting the run budget so a later Clerk target is reached" do
      create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      initial_time = Time.zone.parse("2026-12-01T10:00:00Z")
      travel_to(initial_time) { PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin) }

      monotonic_now = 1000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }
      # Every S3 attempt stalls for 29.5s of the 30s lease and then times out, on both clicks.
      allow(S3Service).to receive(:delete_upload!) do |_key|
        monotonic_now += 29.5
        raise Net::ReadTimeout
      end
      clerk_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { clerk_calls += 1; true }
      clerk_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user")
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")

      travel_to(initial_time + 1.hour) do
        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      end
      expect(response).to have_http_status(:ok)
      expect(clerk_calls).to eq(0)
      expect(clerk_target.reload.status).to eq("failed")
      expect(s3_target.reload.status).to eq("uncertain")

      travel_to(initial_time + 2.hours) do
        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      end
      expect(response).to have_http_status(:ok)
      expect(clerk_calls).to eq(1)
      expect(clerk_target.reload.status).to eq("settled")
      expect(s3_target.reload.status).to eq("uncertain")
      expect(s3_target.last_outcome_code).to eq("transport_timeout")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "starts the dispatch deadline before claim work so it never outlives the persisted lease" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      monotonic_now = 5000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }
      # Claim work after the lease's wall-clock start takes 1.5 seconds.
      allow_any_instance_of(PrivacyRequest).to receive(:external_cleanup_lease_active?).and_wrap_original do |orig, **kwargs|
        monotonic_now += 1.5
        orig.call(**kwargs)
      end

      claim = PrivacyExternalCleanupSettler.new(privacy_request.reload, mode: :manual_retry, actor: admin).send(:claim_lease!)

      expect(claim[:claimed]).to be(true)
      expect(claim[:deadline]).to eq(5000.0 + PrivacyRequest::EXTERNAL_CLEANUP_LEASE_DURATION.to_f)
      expect(privacy_request.reload.external_cleanup_lease_token).to start_with(PrivacyRequest::EXTERNAL_CLEANUP_MANUAL_LEASE_PREFIX)
    end

    it "continues the confirmation handoff when the initial run only runs out of provider budget" do
      create_upload_for_buyer!
      monotonic_now = 1000.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_now }
      allow(S3Service).to receive(:delete_upload!) do |key|
        monotonic_now += 29.5 if key == final_key
        raise Net::ReadTimeout
      end
      clerk_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { clerk_calls += 1; true }

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      privacy_request.reload

      expect(clerk_calls).to eq(0)
      expect(privacy_request.result["confirmation_handoff_pending"]).to be_nil
      expect(privacy_request.result["manual_steps"]).to include("S3 upload deletion", "Clerk user deletion")
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.external_cleanup_lease_token).to be_nil
      clerk_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "clerk_user")
      expect(clerk_target.status).to eq("pending")
      expect(clerk_target.attempt_count).to eq(0)
      expect(privacy_request.external_cleanup_summary[:retry_eligible]).to be(true)
    end

    it "does not claim provider work after confirmation recovery took over the initial handoff, and keeps manual retry available" do
      provider_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { provider_calls += 1; true }
      allow(PrivacyExternalCleanupSettler).to receive(:settle_initial!).and_wrap_original do |orig, **kwargs|
        # The initial worker pauses before claiming; its handoff lease expires and recovery takes over.
        stalled = PrivacyRequest.find(privacy_request.id)
        stalled.update_columns(result: stalled.result.merge("confirmation_handoff_lease_expires_at" => 1.minute.ago.iso8601))
        PrivacyRequestProcessor.new(stalled).finish_confirmation_cleanup!
        orig.call(**kwargs)
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      target = privacy_request.external_cleanup_targets.sole
      expect(provider_calls).to eq(0)
      expect(target.reload.status).to eq("pending")
      expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      privacy_request.reload
      expect(privacy_request.external_cleanup_lease_token).to be_nil
      expect(privacy_request.result["confirmation_handoff_pending"]).to be_nil
      expect(privacy_request.result["manual_steps"]).to include("Clerk user deletion")

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(provider_calls).to eq(1)
      expect(target.reload.status).to eq("settled")
    end

    it "keeps an operator's manual retry lease when confirmation recovery takes over an abandoned initial handoff" do
      allow(ClerkIdentity).to receive(:delete_user).and_raise(RuntimeError, "simulated crash during initial clerk call")
      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(RuntimeError, /simulated crash/)
      expect(privacy_request.reload.result["confirmation_handoff_pending"]).to be(true)

      lease_during_recovery = nil
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        # Confirmation recovery runs while the operator's provider call is in flight.
        PrivacyRequestProcessor.new(PrivacyRequest.find(privacy_request.id)).finish_confirmation_cleanup!
        lease_during_recovery = PrivacyRequest.find(privacy_request.id).external_cleanup_lease_token
        true
      end

      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(lease_during_recovery).to start_with(PrivacyRequest::EXTERNAL_CLEANUP_MANUAL_LEASE_PREFIX)
      expect(privacy_request.external_cleanup_targets.sole.reload.status).to eq("settled")
      privacy_request.reload
      expect(privacy_request.result["confirmation_handoff_pending"]).to be_nil
      expect(privacy_request.external_cleanup_lease_token).to be_nil
    end

    it "clears a stalled initial lease when recovery records a failed confirmation email, so the initial worker cannot settle" do
      lease_after_recovery = :unset
      initial_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        initial_calls += 1
        # The initial worker's provider call is in flight when its handoff lease expires. Recovery
        # takes over, and creating the confirmation email fails.
        stalled = PrivacyRequest.find(privacy_request.id)
        stalled.update_columns(result: stalled.result.merge("confirmation_handoff_lease_expires_at" => 1.minute.ago.iso8601))
        allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_raise(RuntimeError, "mail outage")
        PrivacyRequestProcessor.new(stalled).finish_confirmation_cleanup!
        lease_after_recovery = PrivacyRequest.find(privacy_request.id).external_cleanup_lease_token
        true
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(initial_calls).to eq(1)
      expect(lease_after_recovery).to be_nil
      target = privacy_request.external_cleanup_targets.sole
      expect(target.reload.status).to eq("uncertain")
      expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_handoff_pending"]).to be_nil
      expect(privacy_request.result["manual_steps"]).to include("Confirmation email", PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP)
      expect(privacy_request.external_cleanup_lease_token).to be_nil

      retry_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) { retry_calls += 1; true }
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(retry_calls).to eq(1)
      expect(target.reload.status).to eq("settled")
      expect(privacy_request.reload.result["manual_steps"]).not_to include(PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP)
    end

    it "refuses to start or settle initial provider work once the handoff is gone, even under a live initial lease" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      target = privacy_request.external_cleanup_targets.sole
      attempts_before = target.reload.attempt_count

      lease_token = "#{PrivacyRequest::EXTERNAL_CLEANUP_INITIAL_LEASE_PREFIX}#{SecureRandom.hex(24)}"
      privacy_request.reload.update_columns(
        external_cleanup_lease_token: lease_token,
        external_cleanup_lease_expires_at: 1.minute.from_now,
        result: privacy_request.result.except("confirmation_handoff_pending", "confirmation_handoff_lease_expires_at")
      )
      settler = PrivacyExternalCleanupSettler.new(privacy_request, mode: :initial, actor: admin)

      prep = settler.send(
        :prepare_target_attempt!,
        target_id: target.id,
        lease_token: lease_token,
        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 25.0
      )
      expect(prep).to eq({ action: :handoff_lost })
      expect(target.reload.attempt_count).to eq(attempts_before)

      work_item = {
        target_id: target.id,
        target_kind: target.target_kind,
        ref: target.decrypted_reference,
        scope: target.decrypted_hold_scope,
        dispatch_public_url: nil
      }
      settlement = settler.send(
        :settle_target_outcome!,
        target_id: target.id,
        lease_token: lease_token,
        work_item: work_item,
        outcome: { status: :settled, outcome_code: "verified_deleted" },
        final_target: true
      )
      expect(settlement).to eq({ action: :handoff_lost })
      expect(target.reload.status).not_to eq("settled")
      expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    end

    it "commits the last target's settlement with the request status and retry audit so a failed finalization stays retryable" do
      allow(ClerkIdentity).to receive(:delete_user).and_return(false)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      target = privacy_request.external_cleanup_targets.sole

      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(AuditLogger).to receive(:record!).and_call_original
      allow(AuditLogger).to receive(:record!)
        .with(hash_including(action: "privacy_request.external_cleanup_retried"))
        .and_raise(RuntimeError, "audit insert failed")

      expect do
        PrivacyRequestProcessor.new(privacy_request).retry_external_cleanup!(actor: admin)
      end.to raise_error(RuntimeError, /audit insert failed/)

      expect(target.reload.status).not_to eq("settled")
      expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(privacy_request.reload.status).to eq("partially_completed")
      expect(AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request)).to be_empty

      # Once audits work again and the stalled lease expires, a retry finishes the request and audit.
      allow(AuditLogger).to receive(:record!).and_call_original
      travel_to(1.minute.from_now) do
        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      end
      expect(response).to have_http_status(:ok)
      expect(target.reload.status).to eq("settled")
      expect(privacy_request.reload.status).to eq("completed")
      expect(AuditLog.where(action: "privacy_request.external_cleanup_retried", auditable: privacy_request).count).to eq(1)
    end

    it "reconciles a URL filled in by an authorized upload completion and keeps the target when completion races the deletes" do
      upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: event.organization,
        event: event,
        final_key: final_key,
        source_key: source_key,
        public_url: nil
      )
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.decrypted_reference["public_url"]).to be_nil
      expect(s3_target.decrypted_reference["bucket"]).to eq("bucket")

      # The paused completion commits while the first retry's deletes are in flight.
      allow(S3Service).to receive(:delete_upload!) do |key|
        if key == final_key && upload.reload.public_url.nil?
          upload.update_columns(public_url: public_url, completed_at: Time.current)
          event.update_columns(cover_image_url: public_url)
        end
        nil
      end
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(s3_target.reload.status).to eq("uncertain")
      expect(s3_target.last_outcome_code).to eq("storage_uncertain")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)

      # The next retry accepts the completed URL, deletes both keys again, and clears the matching cover.
      deleted_keys = []
      allow(S3Service).to receive(:delete_upload!) { |key| deleted_keys << key }
      post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(deleted_keys).to eq([final_key, source_key])
      expect(s3_target.reload.status).to eq("settled")
      expect(ImageUploadReceipt.exists?(upload.id)).to be(false)
      expect(event.reload.cover_image_url).to be_nil
      expect(privacy_request.reload.status).to eq("completed")
    end

    it "still rejects a completed receipt URL outside the bound bucket or final key, or with extra URL parts" do
      upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: event.organization,
        event: event,
        final_key: final_key,
        source_key: source_key,
        public_url: nil
      )
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial outage")
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      s3_calls = 0
      allow(S3Service).to receive(:delete_upload!) { s3_calls += 1 }

      [
        "https://other-bucket.s3.us-west-2.amazonaws.com/#{final_key}",
        "https://bucket.s3.us-west-2.amazonaws.com/uploads/events/#{event.id}/#{SecureRandom.uuid}.jpg",
        "https://bucket.s3.us-west-2.amazonaws.com/#{final_key}?versionId=abc",
        "https://bucket.s3.us-west-2.amazonaws.com/#{final_key}#fragment",
        "https://bucket.s3.us-west-2.amazonaws.com:8443/#{final_key}",
        "https://user@bucket.s3.us-west-2.amazonaws.com/#{final_key}"
      ].each do |url|
        upload.update_columns(public_url: url, completed_at: Time.current)
        post "/api/v1/admin/privacy_requests/#{privacy_request.id}/retry_external_cleanup", headers: auth_headers(admin)
        expect(response).to have_http_status(:conflict)
      end
      expect(s3_calls).to eq(0)
    end

    it "keeps the encrypted reference when a versioned bucket leaves object versions behind a delete marker" do
      upload = create_upload_for_buyer!
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::VersionRetainedError, "delete marker")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      s3_target = privacy_request.external_cleanup_targets.find_by!(target_kind: "s3_upload")
      expect(s3_target.status).to eq("failed")
      expect(s3_target.last_outcome_code).to eq("storage_error")
      expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
      expect(privacy_request.reload.result["manual_steps"]).to eq(["S3 upload deletion"])
    end

    it "sets the review date in the erasure transaction that creates the first unresolved targets" do
      erasure_time = Time.zone.parse("2026-12-02T09:00:00Z")
      allow(PrivacyExternalCleanupSettler).to receive(:settle_initial!).and_raise(RuntimeError, "worker stopped after local erasure")

      travel_to(erasure_time) do
        expect do
          PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
        end.to raise_error(RuntimeError, /worker stopped/)
      end

      privacy_request.reload
      expect(privacy_request.executed_at).to be_present
      expect(privacy_request.external_cleanup_targets.unresolved.count).to eq(1)
      expect(privacy_request.external_cleanup_review_at).to eq(erasure_time + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW)
    end

    it "leaves the review date unset for a deletion without external cleanup targets" do
      guest_order = create(:order, user: nil, buyer_email: "p103r-guest@example.test", event: create(:event, :past))
      guest_request = PrivacyRequest.create!(
        kind: "deletion",
        order: guest_order,
        requester_email: "p103r-guest@example.test",
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )

      PrivacyRequestProcessor.new(guest_request).execute!(actor: admin)

      expect(guest_request.reload.executed_at).to be_present
      expect(guest_request.external_cleanup_targets).to be_empty
      expect(guest_request.external_cleanup_review_at).to be_nil
    end
  end
end
