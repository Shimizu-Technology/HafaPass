# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 guest challenge defensive batch", :webmock do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(S3Service).to receive(:delete_upload!)
  end

  describe "Finding 1: ranked activation binding, subject/destination checks, and verification guards", type: :request do
    it "binds activation to normalized destination and current credential, keeps verified_emails empty until verification, and retains 201/200 semantics" do
      guest = create(:order, user: nil, buyer_email: "  Guest.Mixed@Example.TEST  ", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      emitted_code = nil
      open_tx_during_io = nil

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f1_normal_key")
      baseline_open_tx = ActiveRecord::Base.connection.open_transactions
      allow(Resend::Emails).to receive(:send) do |payload, **_opts|
        open_tx_during_io = ActiveRecord::Base.connection.open_transactions
        emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
        expect(payload["to"]).to eq("guest.mixed@example.test")
        { id: "re_f1_normal_ok" }
      end

      lock_sqls = []
      callback = ->(_name, _started, _finished, _id, payload) do
        sql = payload[:sql].to_s
        lock_sqls << sql if sql.match?(/FOR (KEY SHARE|UPDATE)/i)
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      end

      expect(response).to have_http_status(:created)
      expect(open_tx_during_io).to eq(baseline_open_tx)

      # Verify ranked lock order Org (KEY SHARE) -> Order (KEY SHARE) -> PrivacyRequest (FOR UPDATE)
      # during the activation transaction (after the submission transaction).
      pr_lock_idx = lock_sqls.rindex { |sql| sql.include?('"privacy_requests"') && sql.match?(/FOR UPDATE/i) }
      expect(pr_lock_idx).not_to be_nil
      order_lock_idx = lock_sqls[0...pr_lock_idx].rindex { |sql| sql.include?('"orders"') && sql.match?(/FOR KEY SHARE/i) }
      expect(order_lock_idx).not_to be_nil
      org_lock_idx = lock_sqls[0...order_lock_idx].rindex { |sql| sql.include?('"organizations"') && sql.match?(/FOR KEY SHARE/i) }
      expect(org_lock_idx).not_to be_nil

      item = PrivacyRequest.find(response.parsed_body.fetch("id"))
      expect(item.verified_emails).to eq([])
      expect(item.guest_challenge_digest).to eq(Digest::SHA256.hexdigest(emitted_code))
      expect(item.result).to include("guest_access_version" => guest.guest_access_version)

      post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: emitted_code }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("status" => "verified")
      expect(item.reload.verified?).to be(true)
      expect(item.verified_emails).to eq(["guest.mixed@example.test"])
      expect(item.result).not_to have_key("guest_access_version")
    end

    it "refuses activation with 403 and blocks the request if buyer_email changes during provider I/O" do
      guest = create(:order, user: nil, buyer_email: "original-guest@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      emitted_code = nil

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f1_email_change_key")
      allow(Resend::Emails).to receive(:send) do |payload, **_opts|
        emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
        guest.update_columns(buyer_email: "new-buyer@example.test")
        { id: "re_f1_email_changed" }
      end

      post "/api/v1/guest_privacy_requests", params: { kind: "deletion", order_id: guest.id, guest_token: token }
      expect(response).to have_http_status(:forbidden)

      created = PrivacyRequest.order(:id).last
      expect(created).to have_attributes(
        status: "blocked",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil,
        verified_emails: [],
        executed_at: nil
      )
      expect(created.result).to include("challenge_activation_blocked" => true)

      post "/api/v1/guest_privacy_requests/#{created.id}/verify", params: { code: emitted_code }
      expect(response).to have_http_status(:forbidden)
      expect(created.reload.verified?).to be(false)
    end

    it "refuses activation with 403 when guest access is rotated, order is claimed, or order is anonymized during I/O" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f1_stale_ctx_key")

      scenarios = {
        rotated: ->(order) { GuestOrderAccess.issue!(order, rotate: true) },
        claimed: ->(order) { order.update_columns(user_id: create(:user).id) },
        anonymized: ->(order) { DataRetention.anonymize_order!(order) }
      }

      scenarios.each do |name, mutate|
        guest = create(:order, user: nil, buyer_email: "stale-#{name}@example.test", event: create(:event, :past))
        token = GuestOrderAccess.issue!(guest)
        emitted_code = nil

        allow(Resend::Emails).to receive(:send) do |payload, **_opts|
          emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
          mutate.call(guest)
          { id: "re_f1_#{name}" }
        end

        post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
        expect(response).to have_http_status(:forbidden), "expected 403 for #{name}"

        created = PrivacyRequest.order(:id).last
        expect(created).to have_attributes(
          status: "blocked",
          guest_challenge_digest: nil,
          verified_emails: []
        )

        post "/api/v1/guest_privacy_requests/#{created.id}/verify", params: { code: emitted_code }
        expect(response).to have_http_status(:forbidden), "expected verify 403 for #{name}"
        expect(created.reload.verified?).to be(false)
      end
    end

    it "refuses activation when challenge delivery is suppressed and sends nothing" do
      guest = create(:order, user: nil, buyer_email: "suppressed-guest@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      PrivacyEmailSuppression.suppress!(guest.buyer_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      expect(Resend::Emails).not_to receive(:send)

      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      expect(response).to have_http_status(:forbidden)

      created = PrivacyRequest.order(:id).last
      expect(created).to have_attributes(status: "blocked", guest_challenge_digest: nil, verified_emails: [])
    end

    it "rejects later verification after revocation, rotation, recipient change, claim, or anonymization" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f1_verify_guard_key")

      mutations = {
        revoked: ->(order, _delivery) { GuestOrderAccess.revoke!(order) },
        rotated: ->(order, _delivery) do
          GuestOrderAccess.revoke!(order)
          GuestOrderAccess.issue!(order, rotate: true)
        end,
        recipient_changed: ->(order, _delivery) { order.update_columns(buyer_email: "other-recipient@example.test") },
        claimed: ->(order, _delivery) { order.update_columns(user_id: create(:user).id) },
        anonymized: ->(order, _delivery) { DataRetention.anonymize_order!(order) },
        delivery_redacted: ->(_order, delivery) { DataRetention.anonymize_message_delivery!(delivery) }
      }

      mutations.each_with_index do |(name, mutate), idx|
        guest = create(:order, user: nil, buyer_email: "verify-#{name}@example.test", event: create(:event, :past))
        token = GuestOrderAccess.issue!(guest)
        emitted_code = nil

        allow(Resend::Emails).to receive(:send) do |payload, **_opts|
          emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
          { id: "re_f1_verify_#{name}" }
        end

        post "/api/v1/guest_privacy_requests",
          params: { kind: "access", order_id: guest.id, guest_token: token },
          headers: { "REMOTE_ADDR" => "198.51.100.#{idx + 10}" }
        expect(response).to have_http_status(:created), "setup failed for #{name}: #{response.status}"
        item = PrivacyRequest.find(response.parsed_body.fetch("id"))
        delivery = MessageDelivery.find_by!(privacy_request: item)

        mutate.call(guest, delivery)

        post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: emitted_code }
        expect(response).to have_http_status(:forbidden), "expected verify 403 after #{name}"
        expect(item.reload.verified?).to be(false)
      end
    end

    it "preserves shipped valid legacy guest requests without guest_access_version or guest_access_expires_at" do
      legacy_order = create(:order, user: nil, buyer_email: "legacy-guest@example.test", event: create(:event, :past))
      expect(legacy_order.guest_access_expires_at).to be_nil
      legacy_item = PrivacyRequest.create!(
        kind: "access",
        order: legacy_order,
        requester_email: legacy_order.buyer_email,
        verified_emails: [legacy_order.buyer_email.downcase]
      )
      code = legacy_item.issue_guest_challenge!
      expect(legacy_item.result).to eq({})

      post "/api/v1/guest_privacy_requests/#{legacy_item.id}/verify", params: { code: code }
      expect(response).to have_http_status(:ok)
      expect(legacy_item.reload.verified?).to be(true)
      expect(legacy_item.verified_emails).to eq(["legacy-guest@example.test"])
    end
  end

  describe "Finding 2: bounded, hold-aware anonymization for failed and hard-interrupted guest challenges" do
    it "anonymizes failed, pre-send interrupted, and claimed-send interrupted guest challenges past retention without sending or forging state" do
      old_time = 8.years.ago

      # 1) Explicit failure (blocked request + failed unknown-outcome delivery)
      failed_order = create(:order, user: nil, buyer_email: "failed-guest@example.test", event: create(:event, :past))
      failed_req = PrivacyRequest.create!(
        kind: "access",
        order: failed_order,
        status: "blocked",
        requester_email: failed_order.buyer_email,
        verified_emails: [],
        result: { "challenge_delivery_failed" => true, "retryable" => true },
        created_at: old_time
      )
      failed_audit = AuditLogger.record!(action: "privacy_request.submitted", auditable: failed_req,
        metadata: { kind: "access", guest: true })
      failed_delivery = MessageDelivery.create!(
        privacy_request: failed_req,
        channel: "email",
        template: "guest_privacy_challenge",
        recipient: failed_order.buyer_email,
        provider: "resend",
        status: :failed,
        attempts: 1,
        provider_attempted_at: old_time,
        provider_outcome_unknown: true,
        failed_at: old_time,
        last_error: "Net::ReadTimeout",
        created_at: old_time
      )

      # 2) Hard interruption before send (submitted unactivated + queued unattempted delivery)
      pre_send_order = create(:order, user: nil, buyer_email: "presend-guest@example.test", event: create(:event, :past))
      pre_send_req = PrivacyRequest.create!(
        kind: "deletion",
        order: pre_send_order,
        status: "submitted",
        requester_email: pre_send_order.buyer_email,
        verified_emails: [],
        created_at: old_time
      )
      pre_send_delivery = MessageDelivery.create!(
        privacy_request: pre_send_req,
        channel: "email",
        template: "guest_privacy_challenge",
        recipient: pre_send_order.buyer_email,
        provider: "resend",
        status: :queued,
        attempts: 0,
        provider_outcome_unknown: false,
        created_at: old_time
      )

      # 3) Hard interruption during claimed send (submitted unactivated + queued expired-lease unknown delivery)
      claimed_order = create(:order, user: nil, buyer_email: "claimed-guest@example.test", event: create(:event, :past))
      claimed_req = PrivacyRequest.create!(
        kind: "access",
        order: claimed_order,
        status: "submitted",
        requester_email: claimed_order.buyer_email,
        verified_emails: [],
        created_at: old_time
      )
      claimed_delivery = MessageDelivery.create!(
        privacy_request: claimed_req,
        channel: "email",
        template: "guest_privacy_challenge",
        recipient: claimed_order.buyer_email,
        provider: "resend",
        status: :queued,
        attempts: 1,
        provider_attempted_at: old_time,
        provider_outcome_unknown: true,
        send_lease_token: "dead-worker-lease",
        send_lease_expires_at: old_time + 20.seconds,
        created_at: old_time
      )

      # Dry-run respects dry-run controls and performs zero writes.
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DRY_RUN").and_return("true")
      expect(Resend::Emails).not_to receive(:send)
      expect(MessageDeliveryJob).not_to receive(:perform_later)

      dry_counts = DataRetentionPurgeJob.perform_now
      expect(dry_counts["privacy_requests"]).to eq(3)
      expect(dry_counts["message_deliveries"]).to eq(3)
      expect(failed_req.reload.requester_email).to eq("failed-guest@example.test")
      expect(pre_send_delivery.reload).to be_queued
      expect(claimed_delivery.reload).to be_queued

      # Destructive run anonymizes all three pairs without sending or forging executed_at / provider_id.
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DRY_RUN").and_return(nil)
      counts = DataRetentionPurgeJob.perform_now
      expect(counts["privacy_requests"]).to eq(3)
      expect(counts["message_deliveries"]).to eq(3)

      [failed_req, pre_send_req, claimed_req].each do |req|
        req.reload
        expect(req.requester_email).to eq("deleted+request-#{req.id}@privacy.invalid")
        expect(req.verified_emails).to eq([])
        expect(req.result).to eq({})
        expect(req.guest_challenge_digest).to be_nil
        expect(req.executed_at).to be_nil
        expect(req.retention_anonymized_at).to be_present
      end

      expect(failed_delivery.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "cancelled",
        provider_outcome_unknown: true,
        provider_id: nil,
        sent_at: nil,
        content_replay_block_reason: "privacy_redacted"
      )
      expect(pre_send_delivery.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "cancelled",
        provider_outcome_unknown: false,
        provider_id: nil,
        sent_at: nil,
        content_replay_block_reason: "privacy_redacted"
      )
      expect(claimed_delivery.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "cancelled",
        provider_outcome_unknown: true,
        provider_id: nil,
        sent_at: nil,
        send_lease_token: nil,
        send_lease_expires_at: nil,
        content_replay_block_reason: "privacy_redacted"
      )
      expect(failed_audit.reload.retention_anonymized_at).to be_nil
    end

    it "preserves active in-flight attempts, legal holds, ongoing privacy work, and valid legacy verification requests", type: :request do
      old_time = 8.years.ago

      # Active in-flight attempt (active send lease)
      active_order = create(:order, user: nil, buyer_email: "active-attempt@example.test", event: create(:event, :past))
      active_req = PrivacyRequest.create!(
        kind: "access",
        order: active_order,
        status: "submitted",
        requester_email: active_order.buyer_email,
        created_at: old_time
      )
      active_delivery = MessageDelivery.create!(
        privacy_request: active_req,
        channel: "email",
        template: "guest_privacy_challenge",
        recipient: active_order.buyer_email,
        provider: "resend",
        status: :queued,
        attempts: 1,
        provider_attempted_at: Time.current,
        provider_outcome_unknown: true,
        send_lease_token: "live-lease-token",
        send_lease_expires_at: 2.minutes.from_now,
        created_at: old_time
      )

      # Legal hold on an explicitly failed guest challenge
      held_order = create(:order, user: nil, buyer_email: "held-failed@example.test", event: create(:event, :past))
      LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s, reason: "Hold failed challenge", actor: admin)
      held_req = PrivacyRequest.create!(
        kind: "deletion",
        order: held_order,
        status: "blocked",
        requester_email: held_order.buyer_email,
        result: { "challenge_delivery_failed" => true },
        created_at: old_time
      )
      held_delivery = MessageDelivery.create!(
        privacy_request: held_req,
        channel: "email",
        template: "guest_privacy_challenge",
        recipient: held_order.buyer_email,
        provider: "resend",
        status: :queued,
        attempts: 1,
        provider_attempted_at: old_time,
        provider_outcome_unknown: true,
        send_lease_expires_at: old_time + 20.seconds,
        created_at: old_time
      )

      # Valid legacy pending guest verification request (unexpired challenge)
      legacy_order = create(:order, user: nil, buyer_email: "legacy-pending@example.test", event: create(:event, :past))
      legacy_req = PrivacyRequest.create!(
        kind: "access",
        order: legacy_order,
        status: "submitted",
        requester_email: legacy_order.buyer_email,
        verified_emails: [legacy_order.buyer_email.downcase],
        created_at: old_time
      )
      legacy_code = legacy_req.issue_guest_challenge!

      # Ongoing verified guest request awaiting admin execution
      verified_order = create(:order, user: nil, buyer_email: "verified-pending@example.test", event: create(:event, :past))
      verified_req = PrivacyRequest.create!(
        kind: "deletion",
        order: verified_order,
        status: "verified",
        requester_email: verified_order.buyer_email,
        verified_at: 1.day.ago,
        guest_challenge_passed_at: 1.day.ago,
        created_at: old_time
      )

      # Unfinished account request awaiting admin verification
      account_user = create(:user, email: "account-pending@example.test")
      account_req = PrivacyRequest.create!(
        kind: "access",
        user: account_user,
        status: "submitted",
        requester_email: account_user.email,
        created_at: old_time
      )

      counts = DataRetentionPurgeJob.perform_now
      expect(counts.fetch("privacy_requests", 0)).to eq(0)
      expect(counts.fetch("message_deliveries", 0)).to eq(0)

      expect(active_req.reload.retention_anonymized_at).to be_nil
      expect(active_delivery.reload).to have_attributes(status: "queued", send_lease_token: "live-lease-token")
      expect(held_req.reload.requester_email).to eq("held-failed@example.test")
      expect(held_delivery.reload.recipient).to eq("held-failed@example.test")
      expect(verified_req.reload.retention_anonymized_at).to be_nil
      expect(account_req.reload.retention_anonymized_at).to be_nil

      # The preserved valid legacy request still verifies cleanly.
      post "/api/v1/guest_privacy_requests/#{legacy_req.id}/verify", params: { code: legacy_code }
      expect(response).to have_http_status(:ok)
      expect(legacy_req.reload.verified?).to be(true)
    end
  end

  describe "Finding 3: pre-transport lease/redaction fence, remaining-lease deadline, and guarded settlement" do
    it "aborts before provider transport on stale owner token without mutating the active owner's lease" do
      order = create(:order, user: nil, buyer_email: "f3-stale-owner@example.test")
      req = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_stale_key")
      expect(Resend::Emails).not_to receive(:send)
      expect(MessageDeliveryJob).not_to receive(:perform_later)

      allow(EmailService).to receive(:verify_transport_lease_fence!).and_wrap_original do |original, delivery, **kwargs|
        delivery.update_columns(send_lease_token: "newer-owner-token", send_lease_expires_at: 3.minutes.from_now)
        original.call(delivery, **kwargs)
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req, "654321")
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease changed/)

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(
        status: "queued",
        send_lease_token: "newer-owner-token",
        provider_outcome_unknown: true
      )
      expect(delivery.attributes.to_json).not_to include("654321")
    end

    it "aborts before provider transport if intervening redaction occurred and preserves redacted state" do
      order = create(:order, user: nil, buyer_email: "f3-pre-redact@example.test")
      req = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_redact_key")
      expect(Resend::Emails).not_to receive(:send)

      allow(EmailService).to receive(:verify_transport_lease_fence!).and_wrap_original do |original, delivery, **kwargs|
        delivery.update_columns(send_lease_expires_at: 1.second.ago)
        DataRetention.anonymize_message_delivery!(delivery)
        original.call(delivery, **kwargs)
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req, "777888")
      end.to raise_error(MessageWirePayload::Unavailable, /privacy_redacted/)

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(
        status: "cancelled",
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted",
        provider_outcome_unknown: true,
        send_lease_token: nil
      )
    end

    it "aborts before provider transport if lease expired, clears uncertainty without I/O, and refuses replay" do
      order = create(:order, user: nil, buyer_email: "f3-expired-lease@example.test")
      req = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_expired_key")
      expect(Resend::Emails).not_to receive(:send)
      expect(MessageDeliveryJob).not_to receive(:perform_later)

      allow(EmailService).to receive(:verify_transport_lease_fence!).and_wrap_original do |original, delivery, **kwargs|
        delivery.update_columns(send_lease_expires_at: 1.second.ago)
        original.call(delivery, **kwargs)
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req, "555666")
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /expired before transport/)

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(
        status: "failed",
        provider_outcome_unknown: false,
        provider_id: nil,
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      expect(delivery.retryable?).to be(false)
      expect(RuntimeRecoveryJob.recoverable_deliveries).not_to include(delivery)

      allow(EmailService).to receive(:verify_transport_lease_fence!).and_call_original
      expect do
        EmailService.send_guest_privacy_challenge_now(req, "555666")
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /already attempted/)
    end

    it "bounds provider deadline by remaining lease rather than the full 15s constant", type: :request do
      guest = create(:order, user: nil, buyer_email: "f3-short-deadline@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_short_deadline_key")
      allow(EmailService).to receive(:verify_transport_lease_fence!).and_wrap_original do |original, delivery, **kwargs|
        delivery.update_columns(send_lease_expires_at: 0.25.seconds.from_now)
        original.call(delivery, **kwargs)
      end
      allow(Resend::Emails).to receive(:send) do
        200.times { sleep 0.02 }
        { id: "re_too_slow" }
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(elapsed).to be < 2.0
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq("60")
      failed_delivery = MessageDelivery.find_by!(privacy_request_id: PrivacyRequest.order(:id).last.id)
      expect(failed_delivery).to have_attributes(status: "failed", provider_outcome_unknown: true, send_lease_token: nil)
    end

    it "protects both success and failure settlement from stale ownership and intervening redaction" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_settle_key")

      # 1) Success response after stale owner replacement
      order1 = create(:order, user: nil, buyer_email: "f3-settle-success-stale@example.test")
      req1 = PrivacyRequest.create!(kind: "access", order: order1, requester_email: order1.buyer_email)
      allow(Resend::Emails).to receive(:send) do
        MessageDelivery.find_by!(privacy_request: req1).update_columns(
          send_lease_token: "stolen-owner",
          send_lease_expires_at: 4.minutes.from_now
        )
        { id: "re_late_stale_owner" }
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req1, "111222")
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease changed/)
      expect(MessageDelivery.find_by!(privacy_request: req1)).to have_attributes(
        status: "queued",
        provider_id: nil,
        send_lease_token: "stolen-owner",
        provider_outcome_unknown: true
      )

      # 2) Success response after intervening redaction
      order2 = create(:order, user: nil, buyer_email: "f3-settle-success-redact@example.test")
      req2 = PrivacyRequest.create!(kind: "access", order: order2, requester_email: order2.buyer_email)
      allow(Resend::Emails).to receive(:send) do
        d = MessageDelivery.find_by!(privacy_request: req2)
        d.update_columns(send_lease_expires_at: 1.second.ago)
        DataRetention.anonymize_message_delivery!(d)
        { id: "re_late_redacted" }
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req2, "222333")
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /state changed/)
      expect(MessageDelivery.find_by!(privacy_request: req2)).to have_attributes(
        status: "cancelled",
        provider_id: nil,
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted",
        provider_outcome_unknown: true
      )

      # 3) Failure after stale owner replacement
      order3 = create(:order, user: nil, buyer_email: "f3-settle-fail-stale@example.test")
      req3 = PrivacyRequest.create!(kind: "access", order: order3, requester_email: order3.buyer_email)
      allow(Resend::Emails).to receive(:send) do
        MessageDelivery.find_by!(privacy_request: req3).update_columns(
          send_lease_token: "other-owner-failure",
          send_lease_expires_at: 4.minutes.from_now
        )
        raise Net::ReadTimeout
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req3, "333444")
      end.to raise_error(Net::ReadTimeout)
      expect(MessageDelivery.find_by!(privacy_request: req3)).to have_attributes(
        status: "queued",
        send_lease_token: "other-owner-failure",
        last_error: nil,
        provider_outcome_unknown: true
      )

      # 4) Failure after intervening redaction
      order4 = create(:order, user: nil, buyer_email: "f3-settle-fail-redact@example.test")
      req4 = PrivacyRequest.create!(kind: "access", order: order4, requester_email: order4.buyer_email)
      allow(Resend::Emails).to receive(:send) do
        d = MessageDelivery.find_by!(privacy_request: req4)
        d.update_columns(send_lease_expires_at: 1.second.ago)
        DataRetention.anonymize_message_delivery!(d)
        raise StandardError, "provider boom"
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req4, "444555")
      end.to raise_error(StandardError, "provider boom")
      expect(MessageDelivery.find_by!(privacy_request: req4)).to have_attributes(
        status: "cancelled",
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted",
        last_error: nil,
        provider_outcome_unknown: true
      )
    end

    it "accepts normally without persisting or logging the code and refuses any replay" do
      order = create(:order, user: nil, buyer_email: "f3-normal@example.test")
      req = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email)
      code = "890123"
      logged = []

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f3_normal_key")
      allow(Rails.logger).to receive(:info) { |msg = nil| logged << msg.to_s }
      allow(Rails.logger).to receive(:warn) { |msg = nil| logged << msg.to_s }
      allow(Rails.logger).to receive(:error) { |msg = nil| logged << msg.to_s }
      expect(MessageDeliveryJob).not_to receive(:perform_later)

      send_calls = 0
      allow(Resend::Emails).to receive(:send) do |payload, options:|
        send_calls += 1
        expect(payload["html"]).to include(code)
        expect(options).to eq(idempotency_key: "guest-privacy-challenge/#{req.id}")
        { id: "re_f3_accepted" }
      end

      delivery = EmailService.send_guest_privacy_challenge_now(req, code)
      expect(send_calls).to eq(1)
      expect(delivery.reload).to have_attributes(
        status: "sent",
        provider_id: "re_f3_accepted",
        provider_outcome_unknown: false,
        send_lease_token: nil,
        send_lease_expires_at: nil,
        outbound_payload: {},
        outbound_wire_body: nil,
        metadata: {}
      )
      expect(delivery.attributes.to_json).not_to include(code)
      expect(logged.join("\n")).not_to include(code)

      # Subsequent call never replays Resend::Emails.send
      again = EmailService.send_guest_privacy_challenge_now(req, "999999")
      expect(send_calls).to eq(1)
      expect(again.id).to eq(delivery.id)
    end
  end
end
